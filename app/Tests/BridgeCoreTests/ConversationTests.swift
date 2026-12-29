import XCTest
@testable import BridgeCore

/// The rules that tie loads, players and read-ahead together. Each of those has its own tests.
final class ConversationTests: XCTestCase {
    private var now: TimeInterval = 100
    /// By the decks, with read-ahead, and at the other end, where rekordbox is.
    private lazy var decks = Conversation(readAhead: ReadAhead())
    private lazy var remote = Conversation()
    private var toDeck: [Bytes] = [], toRekordbox: [Bytes] = []

    override func setUp() {
        for end in [decks, remote] { end.clock = { [unowned self] in now } }
        decks.toRekordbox = { [unowned self] in remote.fromDeck($0) }
        remote.toRekordbox = { [unowned self] in toRekordbox.append($0) }
        remote.toDeck = { [unowned self] in decks.fromRekordbox($0) }
        decks.toDeck = { [unowned self] in toDeck.append($0) }
    }

    private var failures: [LoadWatch.Failure.Reason?] { [decks, remote].map { $0.failure(roundTrip: 0)?.reason } }

    private var reads: Int {
        toRekordbox.filter { if case .read? = NFS.Call(UDPPacket($0)!.payload)?.kind { true } else { false } }.count
    }

    func testPassesEverythingOnWithoutReadAhead() {
        let plain = Conversation(), call = NFSSample.lookup(1, in: NFSSample.root, "Users"), other: Bytes = [1, 2, 3]
        var sent: [Bytes] = [], given: [Bytes] = []
        plain.toRekordbox = { sent.append($0) }
        plain.toDeck = { given.append($0) }
        [call, other].forEach(plain.fromDeck)
        [NFSSample.found(1, handle: 1), other].forEach(plain.fromRekordbox)
        plain.tick()
        XCTAssertEqual(sent, [call, other])
        XCTAssertEqual(given, [NFSSample.found(1, handle: 1), other])
    }

    /// The other computer never sees the player read a track that read-ahead already has.
    func testBothEndsClearAFailureWithReadAhead() {
        for round in [UInt32(0), 10] {
            decks.fromDeck(NFSSample.lookup(round + 1, in: NFSSample.root, "Volumes"))
            remote.fromRekordbox(NFSSample.found(round + 1, handle: 1))
            decks.fromDeck(NFSSample.lookup(round + 2, in: NFSSample.handle(1), "Music SSD"))
            remote.fromRekordbox(NFSSample.failed(round + 2, 2))
            XCTAssertEqual(failures, [.missingDrive, .missingDrive])
            decks.fromDeck(NFSSample.lookup(round + 3, in: NFSSample.root, "Song.wav"))
            remote.fromRekordbox(NFSSample.found(round + 3, handle: 2, isFile: true))
            XCTAssertEqual(failures, [nil, nil]) // Finding the file is enough.
            decks.fromDeck(NFSSample.read(round + 4, NFSSample.handle(2)))
            if round == 0 { remote.fromRekordbox(NFSSample.content(round + 4)) }
            XCTAssertEqual(failures, [nil, nil])
        }
        XCTAssertEqual(decks.readAhead?.answered, 1)
        XCTAssertEqual(reads, 1)
    }

    /// Read-ahead found the folder first, so the deck's own lookup never reaches rekordbox.
    func testAnAnswerFromReadAheadEndsALookup() throws {
        load()
        let path = DatabaseSample.item(1, DatabaseStreams.Item.path, 6, "/Users/Other.wav")
        let first = DatabaseSample.item(1, DatabaseStreams.Item.path, 5, "/Users/Song.wav")
        remote.fromRekordbox(DatabaseSample.segment(path, at: UInt32(first.count)))
        let call = try XCTUnwrap(toRekordbox.last.flatMap(UDPPacket.init))
        XCTAssertEqual(call.sourcePort, ReadAhead.ownPort)
        remote.fromRekordbox(NFSSample.found(try XCTUnwrap(call.payload.uint32(at: 0)), handle: 1, port: ReadAhead.ownPort))
        (toRekordbox, toDeck) = ([], [])
        decks.fromDeck(NFSSample.lookup(2, in: NFSSample.root, "Users"))
        XCTAssertEqual(toRekordbox, [])
        XCTAssertEqual(toDeck.count, 1)
        now += LoadWatch.patience + 1
        XCTAssertNil(decks.failure(roundTrip: 0))
    }

    /// Decks wait longer than we do before we say that something is wrong.
    func testBothEndsClearATrackThatWasFoundJustInTime() {
        for (round, delay) in [(UInt32(0), 0.1), (10, 3.5)] {
            decks.fromDeck(NFSSample.lookup(round + 1, in: NFSSample.root, "Song.wav"))
            now += delay
            XCTAssertEqual(failures, delay > 1 ? [.blocked, .blocked] : [nil, nil])
            remote.fromRekordbox(NFSSample.found(round + 1, handle: 2, isFile: true))
            decks.fromDeck(NFSSample.read(round + 2, NFSSample.handle(2)))
            if round == 0 { remote.fromRekordbox(NFSSample.content(round + 2)) }
            XCTAssertEqual(failures, [nil, nil])
        }
        XCTAssertEqual(reads, 1) // The second time, it was here already.
    }

    func testDistanceIsNotAFailure() {
        decks.fromDeck(NFSSample.lookup(1, in: NFSSample.root, "Users"))
        now += LoadWatch.patience + 1
        XCTAssertNil(decks.failure(roundTrip: 1.5))
        XCTAssertEqual(decks.failure(roundTrip: 0.5)?.reason, .blocked)
    }

    /// Only what was asked of a computer that's gone can have been lost with it.
    func testLostAnswersAreNotFailures() {
        for isGone in [false, true] {
            decks.isReachable = { $0 == NFSSample.serverIP ? !isGone : isGone }
            decks.fromDeck(NFSSample.lookup(isGone ? 2 : 1, in: NFSSample.root, "Users"))
            decks.linkDropped()
            now += LoadWatch.patience + 1
            XCTAssertEqual(decks.failure(roundTrip: 0)?.reason, isGone ? nil : .blocked)
            now += LoadWatch.memory
        }
    }

    /// What we repeat for a deck keeps its player in the list, but isn't sent again.
    func testRepeatedMessagesOnlyCountAsHeard() {
        remote.fromDeck(DatabaseSample.status(1, track: 5))
        XCTAssertEqual(toRekordbox.count, 1)
        now += BridgeSide.deviceTimeout - 1
        remote.repeated(fromDeck: DatabaseSample.status(1, track: 5))
        now += 2
        XCTAssertEqual(remote.players.map(\.track), [5])
        XCTAssertEqual(toRekordbox.count, 1)
    }

    /// What read-ahead asked for itself, in the deck's name.
    private var ours: Int { toRekordbox.filter { UDPPacket($0)?.sourcePort == ReadAhead.ownPort }.count }

    /// Shows read-ahead where paths start, by loading something.
    private func load() {
        let path = DatabaseSample.item(1, DatabaseStreams.Item.path, 5, "/Users/Song.wav")
        remote.fromRekordbox(DatabaseSample.segment(path, at: 0))
        decks.fromDeck(NFSSample.lookup(1, in: NFSSample.root, "Users"))
        remote.fromRekordbox(NFSSample.found(1, handle: 1))
    }

    func testReadAheadWaitsForAComputerThatIsGone() {
        load()
        let before = ours
        XCTAssertGreaterThan(before, 0)
        now += 1
        decks.isReachable = { _ in false }
        decks.tick()
        XCTAssertEqual(ours, before)
        decks.isReachable = { _ in true }
        decks.tick()
        XCTAssertGreaterThan(ours, before)
    }

    /// Another computer may have it, even one that no deck has loaded anything from yet.
    func testATrackIsOnlyMissingOnceEveryComputerWasAsked() throws {
        load()
        let readAhead = try XCTUnwrap(decks.readAhead)
        for count in [2, 1] {
            decks.computers = { count }
            now += ReadAhead.freshness
            readAhead.prepare(["/Gone.wav"])
            decks.tick()
            let call = try XCTUnwrap(toRekordbox.last.flatMap(UDPPacket.init)?.payload.uint32(at: 0))
            remote.fromRekordbox(NFSSample.failed(call, 2, port: ReadAhead.ownPort))
            decks.tick()
            XCTAssertEqual(readAhead.preparation?.missing, count == 1 ? ["/Gone.wav"] : [])
        }
    }

    func testTheDecksSideKnowsWhichComputersCanAnswer() throws {
        let peer = Endpoint(ip: loopback.ip, port: 9), tunnels = try (0 ..< 2).map { _ in try Tunnel(bind: loopback, peer: peer) }
        let side = DecksSide(readAhead: true, computers: 2, in: .fake(tunnels: tunnels))
        XCTAssertEqual(side.conversation.computers(), 1) // Before it has started.
        _ = try side.started(in: self)
        XCTAssertEqual(side.conversation.computers(), 2)
        for link in side.links {
            XCTAssertFalse(side.conversation.isReachable(NFSSample.serverIP))
            _ = link.tunnel.handle(Tunnel.magic + [Tunnel.Kind.helloReply.rawValue, 0, 0, 0, 0, 0], from: peer)
        }
        XCTAssertTrue(side.conversation.isReachable(NFSSample.serverIP))
    }
}
