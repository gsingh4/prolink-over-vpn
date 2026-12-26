import XCTest
@testable import BridgeCore

/// What a deck and rekordbox say while finding a track.
enum NFSSample {
    static let deckIP = IPv4("10.77.83.129")!, serverIP = IPv4("10.77.83.183")!
    static let root = Bytes(repeating: 0, count: 32)

    static func handle(_ number: UInt8) -> Bytes { Bytes(repeating: 0, count: 31) + [number] }

    static func lookup(_ transaction: UInt32, in parent: Bytes, _ name: String, port: UInt16 = 40000) -> Bytes {
        let text = name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let start = words(transaction, 0, 2, 100_003, 2, 4, 0, 0, 0, 0)
        return ask(start + parent + Bytes(UInt32(text.count)) + text.padded(to: (text.count + 3) & ~3), port)
    }

    static func read(_ transaction: UInt32, _ handle: Bytes) -> Bytes {
        ask(NFS.readCall(transaction, header: LinkSimulation.header, handle, offset: 0, count: 8192), 40000)
    }

    static func mount() -> Bytes { ask(words(9, 0, 2, 100_005, 1, 1, 0, 0, 0, 0), 40000) }

    static func found(_ transaction: UInt32, handle number: UInt8, port: UInt16 = 40000) -> Bytes {
        answer(words(transaction, 1, 0, 0, 0, 0, 0) + handle(number) + Bytes(repeating: 0, count: 68), port)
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

    /// Finds each folder in turn, and returns the handle of the last.
    @discardableResult
    private func walk(_ names: String..., at now: TimeInterval = 0) -> Bytes {
        names.reduce(NFSSample.root) { parent, name in
            transaction += 1
            number += 1
            watch.fromDeck(NFSSample.lookup(transaction, in: parent, name), now: now)
            watch.fromRekordbox(NFSSample.found(transaction, handle: number), now: now + 0.04)
            return NFSSample.handle(number)
        }
    }

    private func fail(_ parent: Bytes, _ name: String, _ status: UInt32 = 2, at now: TimeInterval = 0) {
        transaction += 1
        watch.fromDeck(NFSSample.lookup(transaction, in: parent, name), now: now)
        watch.fromRekordbox(NFSSample.failed(transaction, status), now: now + 0.04)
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
    }

    func testNamesAreSafeToShow() {
        fail(walk("Users"), "a\nb\u{1B}[31m/c")
        XCTAssertEqual(watch.failure(now: 1)?.name, "ab[31m:c")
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
        for (time, frame) in try Recording.frames() {
            watch.fromDeck(frame, now: time)
            watch.fromRekordbox(frame, now: time)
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
}
