import XCTest
@testable import BridgeCore

/// For tests with one rekordbox.
extension LoadWatch.Failure {
    init(reason: Reason, name: String) { self.init(reason: reason, name: name, server: NFSSample.serverIP) }
}

/// What a deck and rekordbox say while finding a track.
enum NFSSample {
    static let deckIP = IPv4("10.77.83.129")!, serverIP = IPv4("10.77.83.183")!
    static let root = Bytes(repeating: 0, count: 32)

    /// As rekordbox makes them: only the start differs.
    static func handle(_ number: UInt8) -> Bytes { [0, 0, 0, number] + Bytes(repeating: 0, count: 28) }

    static func lookup(_ transaction: UInt32, in parent: Bytes, _ name: String, port: UInt16 = 40000) -> Bytes {
        let text = name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let start = words(transaction, 0, 2, 100_003, 2, 4, 0, 0, 0, 0)
        return ask(start + parent + Bytes(UInt32(text.count)) + text.padded(to: (text.count + 3) & ~3), port)
    }

    static func read(_ transaction: UInt32, _ handle: Bytes, port: UInt16 = 40000) -> Bytes {
        ask(NFS.readCall(transaction, header: LinkSimulation.header, handle, offset: 0, count: 8192), port)
    }

    static func data(_ transaction: UInt32, count: Int) -> Bytes {
        answer(NFS.readReply(transaction, attributes: Bytes(repeating: 0, count: 68), Bytes(repeating: 1, count: count)), 40000)
    }

    /// Asks for a file's details.
    static func attributes(_ transaction: UInt32, _ handle: Bytes) -> Bytes {
        ask(words(transaction, 0, 2, 100_003, 2, 1, 0, 0, 0, 0) + handle, 40000)
    }

    static func mount() -> Bytes { ask(words(9, 0, 2, 100_005, 1, 1, 0, 0, 0, 0), 40000) }

    static func found(_ transaction: UInt32, handle number: UInt8, port: UInt16 = 40000, isFile: Bool = false) -> Bytes {
        answer(words(transaction, 1, 0, 0, 0, 0, 0) + handle(number) + (isFile ? file : folder), port)
    }

    /// The details of a folder, and of a file of 100 bytes.
    private static let folder = words(2) + Bytes(repeating: 0, count: 64)
    private static let file = words(1, 0, 0, 0, 0, 100) + Bytes(repeating: 0, count: 44)

    /// All of that file.
    static func content(_ transaction: UInt32) -> Bytes {
        answer(NFS.readReply(transaction, attributes: file, Bytes(repeating: 1, count: 100)), 40000)
    }

    static func failed(_ transaction: UInt32, _ status: UInt32, port: UInt16 = 40000) -> Bytes {
        answer(words(transaction, 1, 0, 0, 0, 0, status), port)
    }

    private static func words(_ words: UInt32...) -> Bytes { words.flatMap { Bytes($0) } }

    private static func ask(_ payload: Bytes, _ port: UInt16) -> Bytes {
        UDPPacket.build(from: Sample.deck, deckIP, port, to: Sample.remote, serverIP, NFS.port, payload)
    }

    private static func answer(_ payload: Bytes, _ port: UInt16) -> Bytes {
        UDPPacket.build(from: Sample.remote, serverIP, NFS.port, to: Sample.deck, deckIP, port, payload)
    }
}

final class LoadWatchTests: XCTestCase {
    private var watch = LoadWatch(), transaction: UInt32 = 0, number: UInt8 = 0

    override func setUp() { (watch, transaction, number) = (LoadWatch(), 0, 0) }

    func testADropoutIsNotAFailedLoad() {
        watch.fromDeck(NFSSample.lookup(1, in: NFSSample.root, "Users"), now: 0)
        watch.linkDropped()
        XCTAssertNil(watch.failure(now: 10))
        watch.fromDeck(NFSSample.lookup(1, in: NFSSample.root, "Users"), now: 11) // The link is back, and it asks again.
        XCTAssertNil(watch.failure(now: 13))
        XCTAssertEqual(watch.failure(now: 14), .init(reason: .blocked, name: "Users"))
    }

    func testAnswersThatAreLateBecauseOfADropoutStillCount() {
        watch.fromDeck(NFSSample.lookup(1, in: NFSSample.root, "Volumes"), now: 0)
        watch.linkDropped()
        watch.fromRekordbox(NFSSample.found(1, handle: 1), now: 4)
        XCTAssertNil(watch.failure(now: 4))
        watch.fromDeck(NFSSample.lookup(2, in: NFSSample.handle(1), "USB"), now: 4)
        watch.linkDropped()
        watch.fromRekordbox(NFSSample.failed(2, 2), now: 8)
        XCTAssertEqual(watch.failure(now: 8), .init(reason: .missingDrive, name: "USB"))
    }

    /// The deck may have given up by then, so what was wrong before still counts until it reads the file.
    func testAFileFoundLongAfterADropoutMayNotLoad() {
        let folder = walk("Users")
        fail(folder, "Gone.wav")
        watch.fromDeck(NFSSample.lookup(50, in: folder, "Song.wav"), now: 1)
        watch.linkDropped()
        watch.fromRekordbox(NFSSample.found(50, handle: 90, isFile: true), now: 9)
        XCTAssertEqual(watch.failure(now: 9), .init(reason: .missingFile, name: "Gone.wav"))
        watch.fromDeck(NFSSample.read(51, NFSSample.handle(90)), now: 9)
        XCTAssertNil(watch.failure(now: 9))
    }

    func testTheSameNumberForAnotherNameIsAnotherRequest() {
        watch.fromDeck(NFSSample.lookup(1, in: NFSSample.root, "Old"), now: 0)
        watch.fromDeck(NFSSample.lookup(1, in: NFSSample.root, "New"), now: 2)
        XCTAssertNil(watch.failure(now: 3))
        XCTAssertEqual(watch.failure(now: 5), .init(reason: .blocked, name: "New"))
    }

    /// Finds each folder in turn, and returns the handle of the last.
    @discardableResult
    private func walk(_ names: String..., at now: TimeInterval = 0, port: UInt16 = 40000) -> Bytes {
        names.reduce(NFSSample.root) { parent, name in
            transaction += 1
            number += 1
            watch.fromDeck(NFSSample.lookup(transaction, in: parent, name, port: port), now: now)
            let reply = NFSSample.found(transaction, handle: number, port: port, isFile: name.hasSuffix(".wav"))
            watch.fromRekordbox(reply, now: now + 0.04)
            return NFSSample.handle(number)
        }
    }

    private func fail(_ parent: Bytes, _ name: String, _ status: UInt32 = 2, at now: TimeInterval = 0, port: UInt16 = 40000) {
        transaction += 1
        watch.fromDeck(NFSSample.lookup(transaction, in: parent, name, port: port), now: now)
        watch.fromRekordbox(NFSSample.failed(transaction, status, port: port), now: now + 0.04)
    }

    func testTellsDrivesFromFiles() {
        fail(walk("Volumes"), "Music SSD")
        XCTAssertEqual(watch.failure(now: 1), .init(reason: .missingDrive, name: "Music SSD"))
        fail(walk("Volumes", "Music SSD"), "Übergang 夜.wav")
        XCTAssertEqual(watch.failure(now: 1), .init(reason: .missingFile, name: "Übergang 夜.wav"))
        fail(walk("Users", "me", "Volumes"), "Song.wav") // Only the real one holds drives.
        XCTAssertEqual(watch.failure(now: 1), .init(reason: .missingFile, name: "Song.wav"))
        fail(walk("Users", "me"), "Desktop", 13)
        XCTAssertEqual(watch.failure(now: 1), .init(reason: .blocked, name: "Desktop"))
    }

    func testAskingForPermissionShowsUpWhileTheDeckWaits() {
        let home = walk("Users", "me")
        for time in [0, 0.3, 0.9, 2.1] { watch.fromDeck(NFSSample.lookup(50, in: home, "Downloads"), now: time) }
        XCTAssertNil(watch.failure(now: 2.4))
        XCTAssertEqual(watch.failure(now: 2.6), .init(reason: .blocked, name: "Downloads"))
        // Answered after the deck gave up, so there's still something to say.
        watch.fromRekordbox(NFSSample.found(50, handle: 90), now: 7.5)
        XCTAssertEqual(watch.failure(now: 8), .init(reason: .blocked, name: "Downloads"))
        // Or just in time, and the deck carries on.
        watch.fromDeck(NFSSample.lookup(51, in: NFSSample.handle(90), "Song.wav"), now: 8)
        XCTAssertNil(watch.failure(now: 8))
    }

    func testAnotherTrackLoadingClearsIt() {
        let playing = walk("Users", "Old.wav")
        watch.fromDeck(NFSSample.read(200, playing), now: 0)
        fail(walk("Volumes"), "Music SSD")
        watch.fromDeck(NFSSample.read(201, playing), now: 1) // The other player, on an older track.
        XCTAssertNotNil(watch.failure(now: 1))
        watch.fromDeck(NFSSample.read(202, walk("Users", "New.wav", at: 2)), now: 2)
        XCTAssertNil(watch.failure(now: 2))
    }

    /// Each player in a deck asks from its own port.
    func testPlayersDoNotHideEachOthersFailures() {
        fail(walk("Volumes"), "Music SSD")
        let other = walk("Users", "New.wav", at: 1, port: 40001)
        XCTAssertEqual(watch.failure(now: 1)?.name, "Music SSD")
        watch.fromDeck(NFSSample.read(200, other, port: 40001), now: 2)
        XCTAssertEqual(watch.failure(now: 2)?.name, "Music SSD") // The other player loaded, but not this one.
        fail(walk("Users", port: 40001), "Gone.wav", at: 3, port: 40001)
        XCTAssertEqual(watch.failure(now: 4)?.name, "Gone.wav") // The latest.
        watch.fromDeck(NFSSample.read(201, walk("Users", "Other.wav", at: 5, port: 40001), port: 40001), now: 5)
        XCTAssertEqual(watch.failure(now: 6)?.name, "Music SSD")
        walk("Users", at: 7)
        XCTAssertNotNil(watch.failure(now: 7)) // Only on its way to a track.
        walk("Users", "Song.wav", at: 7)
        XCTAssertNil(watch.failure(now: 7))
    }

    /// The deck gave up on a track when its answer got lost. Once it has another, that's old news.
    func testAnUnansweredLookupEndsWithThePlayersNextTrack() {
        enum Next: CaseIterable { case found, read, missing, blocked }
        for next in Next.allCases {
            setUp()
            let folder = walk("Users"), others = walk("Users", port: 40001)
            watch.fromDeck(NFSSample.lookup(100, in: folder, "Lost.wav"), now: 1) // Never answered.
            watch.fromDeck(NFSSample.lookup(101, in: others, "Waiting.wav", port: 40001), now: 1.1) // Nor is this one.
            let hasFailed = next == .missing || next == .blocked
            if hasFailed {
                fail(folder, "Gone.wav", next == .missing ? 2 : 13, at: 1.5)
            } else {
                watch.fromDeck(NFSSample.lookup(102, in: folder, "New.wav"), now: 1.5)
                // One that isn't known to be a file only counts once it's read.
                watch.fromRekordbox(NFSSample.found(102, handle: 90, isFile: next == .found), now: 1.6)
                if next == .read { watch.fromDeck(NFSSample.read(103, NFSSample.handle(90)), now: 1.7) }
            }
            XCTAssertEqual(watch.failure(now: 5)?.name, "Waiting.wav", "\(next)")
            watch.fromRekordbox(NFSSample.found(101, handle: 91, port: 40001, isFile: true), now: 5)
            watch.fromDeck(NFSSample.read(104, NFSSample.handle(91), port: 40001), now: 5)
            XCTAssertEqual(watch.failure(now: 5)?.name, hasFailed ? "Gone.wav" : nil, "\(next)")
        }
    }

    /// The deck may still use a late answer. Then nothing is left to warn about.
    func testAnUnansweredLookupEndsWithALateAnswerToo() {
        let folder = walk("Users"), others = walk("Users", port: 40001)
        watch.fromDeck(NFSSample.lookup(100, in: folder, "Lost.wav"), now: 1) // Never answered.
        watch.fromDeck(NFSSample.lookup(101, in: folder, "Slow"), now: 1.5)
        watch.fromDeck(NFSSample.lookup(102, in: others, "Waiting.wav", port: 40001), now: 1.6) // Nor is this one.
        watch.fromRekordbox(NFSSample.found(101, handle: 90), now: 5.6)
        XCTAssertEqual(watch.failure(now: 5.7)?.name, "Slow")
        watch.fromDeck(NFSSample.lookup(103, in: NFSSample.handle(90), "New.wav"), now: 5.8)
        XCTAssertEqual(watch.failure(now: 5.9)?.name, "Waiting.wav")
        watch.fromRekordbox(NFSSample.failed(102, 2, port: 40001), now: 6)
        watch.fromDeck(NFSSample.read(104, walk("Users", "Other.wav", at: 6, port: 40001), port: 40001), now: 6.1)
        XCTAssertNil(watch.failure(now: 6.2))
    }

    /// Such as when a player asks for its next track before the last one is read.
    func testALaterLookupIsStillWaitedFor() {
        let folder = walk("Users")
        watch.fromDeck(NFSSample.lookup(100, in: folder, "New.wav"), now: 1)
        watch.fromDeck(NFSSample.lookup(101, in: folder, "Next.wav"), now: 1.1) // Never answered.
        watch.fromRekordbox(NFSSample.found(100, handle: 90, isFile: true), now: 1.2)
        watch.fromDeck(NFSSample.read(102, NFSSample.handle(90)), now: 1.3)
        XCTAssertEqual(watch.failure(now: 5)?.name, "Next.wav")
    }

    func testTheLatestProblemIsShown() {
        watch.fromDeck(NFSSample.lookup(100, in: walk("Users"), "Lost.wav"), now: 0) // Shown from 2.5 s on.
        XCTAssertEqual(watch.failure(now: 3)?.name, "Lost.wav")
        fail(walk("Users", at: 4, port: 40001), "Gone.wav", at: 4, port: 40001)
        XCTAssertEqual(watch.failure(now: 5)?.name, "Gone.wav")
    }

    /// Those don't say which player they're for, so another player's own lookup has to stay.
    func testABridgesLookupOnlyEndsItsOwn() {
        let folder = walk("Users")
        watch.fromDeck(NFSSample.lookup(100, in: folder, "Waiting.wav"), now: 1)
        watch.fromDeck(NFSSample.lookup(101, in: folder, "Lost.wav", port: ReadAhead.ownPort), now: 1.1)
        walk("Users", "New.wav", at: 2, port: ReadAhead.ownPort)
        XCTAssertEqual(watch.failure(now: 5)?.name, "Waiting.wav")
        watch.fromDeck(NFSSample.lookup(102, in: folder, "Lost too.wav", port: ReadAhead.ownPort), now: 5)
        walk("Users", "Other.wav", at: 6)
        XCTAssertNil(watch.failure(now: 10))
    }

    /// The other computer never sees the player read a track that read-ahead already has.
    func testBothEndsClearItWithReadAhead() {
        var atDecks = LoadWatch(), atRekordbox = LoadWatch(), readsAtRekordbox = 0
        let readAhead = ReadAhead(), track = NFSSample.handle(2)
        readAhead.toRekordbox = {
            atRekordbox.fromDeck($0, now: 0)
            if case .read? = NFS.Call(UDPPacket($0)!.payload)?.kind { readsAtRekordbox += 1 }
        }
        func ask(_ call: Bytes, _ reply: Bytes? = nil) {
            atDecks.fromDeck(call, now: 0)
            readAhead.fromDeck(call, now: 0)
            guard let reply else { return }
            atRekordbox.fromRekordbox(reply, now: 0)
            atDecks.fromRekordbox(reply, now: 0)
            readAhead.fromRekordbox(reply, now: 0)
        }
        for round in [UInt32(0), 10] {
            ask(NFSSample.lookup(round + 1, in: NFSSample.root, "Volumes"), NFSSample.found(round + 1, handle: 1))
            ask(NFSSample.lookup(round + 2, in: NFSSample.handle(1), "Music SSD"), NFSSample.failed(round + 2, 2))
            XCTAssertNotNil(atDecks.failure(now: 0))
            XCTAssertNotNil(atRekordbox.failure(now: 0))
            ask(NFSSample.lookup(round + 3, in: NFSSample.root, "Song.wav"), NFSSample.found(round + 3, handle: 2, isFile: true))
            ask(NFSSample.read(round + 4, track), round == 0 ? NFSSample.content(round + 4) : nil)
            XCTAssertNil(atDecks.failure(now: 0))
            XCTAssertNil(atRekordbox.failure(now: 0))
        }
        XCTAssertEqual(readAhead.answered, 1)
        XCTAssertEqual(readsAtRekordbox, 1)
    }

    /// Decks wait longer than we do before we say that something is wrong.
    func testBothEndsClearATrackThatWasFoundJustInTime() {
        var atDecks = LoadWatch(), atRekordbox = LoadWatch(), now: TimeInterval = 0, readsAtRekordbox = 0
        atDecks.roundTrip = 0.2
        let readAhead = ReadAhead()
        readAhead.toRekordbox = {
            atRekordbox.fromDeck($0, now: now)
            if case .read? = NFS.Call(UDPPacket($0)!.payload)?.kind { readsAtRekordbox += 1 }
        }
        func ask(_ call: Bytes) {
            atDecks.fromDeck(call, now: now)
            readAhead.fromDeck(call, now: now)
        }
        func answer(_ reply: Bytes) {
            atRekordbox.fromRekordbox(reply, now: now)
            atDecks.fromRekordbox(reply, now: now)
            readAhead.fromRekordbox(reply, now: now)
        }
        for (round, delay) in [(UInt32(0), 0.1), (10, 3.5)] {
            ask(NFSSample.lookup(round + 1, in: NFSSample.root, "Song.wav"))
            now += delay
            XCTAssertEqual(atDecks.failure(now: now) != nil, delay > 1)
            XCTAssertEqual(atRekordbox.failure(now: now) != nil, delay > 1)
            answer(NFSSample.found(round + 1, handle: 2, isFile: true))
            ask(NFSSample.read(round + 2, NFSSample.handle(2)))
            if round == 0 { answer(NFSSample.content(round + 2)) }
            XCTAssertNil(atDecks.failure(now: now))
            XCTAssertNil(atRekordbox.failure(now: now))
        }
        XCTAssertEqual(readsAtRekordbox, 1) // The second time, it was here already.
    }

    /// It looks for tracks that no deck may ever open, and doesn't say which player they're for.
    func testTracksThatTheBridgeFindsChangeNothing() {
        fail(walk("Volumes"), "Music SSD")
        let track = walk("Users", "New.wav", at: 1, port: ReadAhead.ownPort)
        XCTAssertEqual(watch.failure(now: 1)?.name, "Music SSD")
        watch.fromDeck(NFSSample.read(200, track, port: ReadAhead.ownPort), now: 2)
        XCTAssertEqual(watch.failure(now: 2)?.name, "Music SSD")
        // The deck asks for the file itself when it opens it, but read-ahead answers for the folder.
        watch.fromDeck(NFSSample.lookup(201, in: NFSSample.handle(number - 1), "New.wav"), now: 3)
        watch.fromRekordbox(NFSSample.found(201, handle: number, isFile: true), now: 3.1)
        XCTAssertNil(watch.failure(now: 4))
    }

    /// If a deck wants it too, it asks for itself.
    func testTracksThatTheBridgeCannotFindAreNotFailedLoads() {
        let own = ReadAhead.ownPort, volumes = walk("Volumes", port: own)
        for status in [UInt32(2), 13] {
            fail(volumes, "Music SSD", status, port: own)
            XCTAssertNil(watch.failure(now: 1), "\(status)")
        }
        watch.fromDeck(NFSSample.lookup(200, in: volumes, "Music SSD", port: own), now: 1)
        XCTAssertNil(watch.failure(now: 10)) // Not answered yet.
        watch.fromRekordbox(NFSSample.found(200, handle: 90, port: own), now: 11)
        XCTAssertNil(watch.failure(now: 11)) // Late.
        fail(volumes, "Other SSD", at: 12) // A deck, in a folder that only the bridge has looked up.
        XCTAssertEqual(watch.failure(now: 13), .init(reason: .missingDrive, name: "Other SSD"))
    }

    /// The deck may have given up on a track that took too long to find.
    func testTrackFoundTooLateHasNotLoaded() {
        let folder = walk("Users")
        watch.fromDeck(NFSSample.lookup(50, in: folder, "Song.wav"), now: 0)
        watch.fromRekordbox(NFSSample.found(50, handle: 90, isFile: true), now: 5)
        XCTAssertEqual(watch.failure(now: 6), .init(reason: .blocked, name: "Song.wav"))
        watch.fromDeck(NFSSample.read(51, NFSSample.handle(90)), now: 6)
        XCTAssertNil(watch.failure(now: 6))
    }

    func testDistanceIsNotRekordboxBeingSlow() {
        watch.roundTrip = 1.5
        watch.fromDeck(NFSSample.lookup(1, in: NFSSample.root, "Users"), now: 0)
        XCTAssertNil(watch.failure(now: 3.9))
        XCTAssertEqual(watch.failure(now: 4.1)?.reason, .blocked)
        watch.fromDeck(NFSSample.lookup(2, in: NFSSample.root, "Users"), now: 100)
        watch.fromRekordbox(NFSSample.found(2, handle: 1), now: 103.9)
        XCTAssertNil(watch.failure(now: 104))
    }

    func testOtherAnswersAreNotForTheLookup() {
        let volumes = walk("Volumes")
        watch.fromDeck(NFSSample.lookup(50, in: volumes, "Music SSD"), now: 0)
        watch.fromRekordbox(NFSSample.data(50, count: 200), now: 0.1)
        watch.fromRekordbox(NFSSample.failed(50, 2), now: 0.2) // The real one.
        XCTAssertEqual(watch.failure(now: 1)?.reason, .missingDrive)

        setUp()
        watch.fromDeck(NFSSample.lookup(60, in: NFSSample.root, "Users"), now: 0)
        watch.fromDeck(NFSSample.read(60, NFSSample.root), now: 1) // The number is in use for something else.
        watch.fromRekordbox(NFSSample.failed(60, 5), now: 1.1)
        XCTAssertNil(watch.failure(now: 10))
        watch.fromDeck(NFSSample.lookup(61, in: NFSSample.root, "Users"), now: 20)
        watch.fromDeck(NFSSample.attributes(61, NFSSample.root), now: 21)
        watch.fromRekordbox(NFSSample.failed(61, 5), now: 21.1)
        XCTAssertNil(watch.failure(now: 30))

        watch.fromDeck(NFSSample.lookup(62, in: NFSSample.root, "Users"), now: 40)
        watch.fromDeck(NFSSample.read(62, NFSSample.root), now: 41)
        watch.fromRekordbox(NFSSample.data(62, count: 28), now: 44) // As long as a lookup's reply.
        XCTAssertNil(watch.failure(now: 45))
    }

    /// Some players are said to change the end of a handle.
    func testFollowsHandlesWithADifferentEnd() {
        func changed(_ handle: Bytes) -> Bytes { handle.prefix(12) + Bytes(repeating: 0xEE, count: 20) }
        walk("Users") // So that there are others to confuse it with.
        fail(changed(walk("Volumes")), "Music SSD")
        XCTAssertEqual(watch.failure(now: 1), .init(reason: .missingDrive, name: "Music SSD"))
        watch.fromDeck(NFSSample.lookup(200, in: changed(walk("Users", at: 100)), "New.wav"), now: 100)
        watch.fromRekordbox(NFSSample.found(200, handle: 90, isFile: true), now: 105)
        XCTAssertNotNil(watch.failure(now: 105))
        watch.fromDeck(NFSSample.read(201, changed(NFSSample.handle(90))), now: 105)
        XCTAssertNil(watch.failure(now: 105))
    }

    /// Not if the end is what tells them apart.
    func testDoesNotGuessBetweenSimilarHandles() {
        for (number, name) in [(UInt8(1), "Volumes"), (2, "Users")] {
            watch.fromDeck(NFSSample.lookup(UInt32(number), in: Bytes(repeating: 9, count: 32), name), now: 0)
            var reply = NFSSample.found(UInt32(number), handle: 0)
            reply[42 + 28 + 31] = number
            watch.fromRekordbox(reply, now: 0.1)
        }
        fail(Bytes(repeating: 0, count: 31) + [3], "Music SSD")
        XCTAssertEqual(watch.failure(now: 1)?.reason, .missingFile)
        fail(Bytes(repeating: 0, count: 31) + [1], "Music SSD")
        XCTAssertEqual(watch.failure(now: 1)?.reason, .missingDrive)
    }

    func testForgetsAfterAWhile() {
        fail(walk("Volumes"), "Music SSD")
        XCTAssertNotNil(watch.failure(now: 59))
        XCTAssertNil(watch.failure(now: 61))
        watch.fromDeck(NFSSample.lookup(99, in: NFSSample.root, "Users"), now: 100) // Never answered.
        XCTAssertNotNil(watch.failure(now: 110))
        XCTAssertNil(watch.failure(now: 161))
    }

    func testRestartedRekordboxStartsAfresh() {
        let volumes = walk("Volumes")
        watch.fromDeck(NFSSample.mount(), now: 1)
        fail(volumes, "Song.wav", at: 1) // The same handle, but not the same folder.
        XCTAssertEqual(watch.failure(now: 2)?.reason, .missingFile)
        watch.fromDeck(NFSSample.mount(), now: 3)
        XCTAssertNil(watch.failure(now: 3))
    }

    func testNamesAreSafeToShow() {
        fail(walk("Users"), "a\nb\u{1B}[31m/c")
        XCTAssertEqual(watch.failure(now: 1)?.name, "ab[31m:c")
        fail(walk("Users"), "a\u{202E}vaw.b\u{2066}") // These would turn the text around.
        XCTAssertEqual(watch.failure(now: 1)?.name, "avaw.b")
    }

    func testMalformedFramesNeverCrash() {
        let real = [NFSSample.lookup(1, in: NFSSample.root, "Volumes"), NFSSample.found(1, handle: 1), NFSSample.failed(1, 2),
                    NFSSample.mount(), NFSSample.read(1, NFSSample.root), NFSSample.lookup(1, in: NFSSample.root, "")]
        var random = SeededRandom(state: 5)
        for frame in real {
            for size in 0 ... frame.count {
                watch.fromDeck(Bytes(frame[..<size]), now: 0)
                watch.fromRekordbox(Bytes(frame[..<size]), now: 0)
            }
        }
        for step in 0 ..< 20000 {
            var frame = real.randomElement(using: &random)!
            for _ in 0 ..< 3 { frame[Int.random(in: 0 ..< frame.count, using: &random)] = .random(in: 0 ... 255, using: &random) }
            watch.fromDeck(frame, now: Double(step))
            watch.fromRekordbox(frame, now: Double(step))
            _ = watch.failure(now: Double(step))
        }
    }

    /// The deck says how each load in the recording went, without saying why.
    func testAgreesWithTheDeckInTheRecording() throws {
        var loading: Set<UInt8> = [], state: [UInt8: UInt8] = [:], failed = 0, loaded = 0
        var status: UInt32?, asked: TimeInterval = 0
        var folder: Bytes = [], name = "", handles: Set<Bytes> = [], volumes: Set<Bytes> = [] // What was last looked up.
        for (time, frame) in try Recording.frames() {
            watch.fromDeck(frame, now: time)
            watch.fromRekordbox(frame, now: time)
            if let udp = UDPPacket(frame), case .lookup(let parent, let text, _)? = NFS.Call(udp.payload)?.kind {
                (status, asked, folder, name) = (nil, time, parent, text)
            }
            if let udp = UDPPacket(frame), udp.sourcePort == NFS.port {
                status = NFS.status(udp.payload)
                if let reply = NFS.LookupReply(udp.payload) {
                    if name == "Volumes", !handles.contains(folder) { volumes.insert(reply.handle) } // At the top.
                    handles.insert(reply.handle)
                }
            }
            guard let udp = UDPPacket(frame), udp.destinationPort == 50002, udp.payload.starts(with: ProLink.magic + [0x0A]),
                  udp.payload.count > 0x7B, let track = udp.payload.uint32(at: 0x2C) else { continue }
            let player = udp.payload[0x21], now = udp.payload[0x7B]
            defer { state[player] = now }
            guard state[player] != now else { continue }
            if now == 2 { loading.insert(player) } else if loading.remove(player) != nil {
                if track == 0 {
                    failed += 1
                    let failure = watch.failure(now: time)
                    XCTAssertNotNil(failure, "player \(player) gave up at \(time)")
                    // What rekordbox last said, or that it said nothing.
                    XCTAssertEqual(failure?.reason == .blocked, status != NFS.notFound, "at \(time)")
                    if status == NFS.notFound {
                        XCTAssertEqual(failure?.reason, volumes.contains(folder) ? .missingDrive : .missingFile, "at \(time)")
                    } else {
                        XCTAssertGreaterThan(time - asked, 2)
                    }
                    print("DIDN'T LOAD", failure.map { "\($0.reason): \($0.name)" } ?? "")
                } else {
                    loaded += 1
                    XCTAssertNil(watch.failure(now: time), "player \(player) loaded at \(time)")
                }
            }
        }
        print("LOADED", loaded, "FAILED", failed)
        XCTAssertGreaterThan(loaded + failed, 0)
    }

    /// So following a load doesn't depend on `given` with these players.
    func testHandlesComeBackUnchangedInTheRecording() throws {
        var given: Set<Bytes> = [], reads = 0, folders = 0
        for (_, frame) in try Recording.frames() {
            guard let udp = UDPPacket(frame) else { continue }
            if udp.sourcePort == NFS.port, let reply = NFS.LookupReply(udp.payload) { given.insert(reply.handle) }
            switch NFS.Call(udp.payload)?.kind {
            case .read(let handle, _, _, _)?:
                reads += 1
                XCTAssertTrue(given.contains(handle))
            case .lookup(let parent, _, _)?:
                if given.contains(parent) { folders += 1 } else { // The top, which comes from mounting.
                    XCTAssertFalse(given.contains { $0.prefix(12) == parent.prefix(12) })
                }
            default: break
            }
        }
        XCTAssertGreaterThan(reads, 0)
        XCTAssertGreaterThan(folders, 0)
    }
}
