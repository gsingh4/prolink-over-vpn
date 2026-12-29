import XCTest
@testable import BridgeCore

/// One side of the bridge, on a pretend clock, while the other end goes quiet.
final class DropoutTests: LoopbackTestCase {
    private var now = 1000.0
    private let port = FakePort()
    private let other = Endpoint(ip: IPv4("127.0.0.1")!, port: 9)
    private let rekordbox = Sample.announcement(Sample.remote, "rekordbox", ip: "10.77.83.183")
    private let deck = Sample.announcement(Sample.deck), player = DatabaseSample.status(1, track: 42)

    private func surroundings(peer: Endpoint?) throws -> Surroundings {
        let tunnel = try Tunnel(bind: loopback, peer: peer)
        tunnel.clock = { [unowned self] in now }
        return .fake(port, tunnels: [tunnel], clock: tunnel.clock)
    }

    private func decksSide(readAhead: Bool = false) throws -> DecksSide {
        try DecksSide(readAhead: readAhead, in: surroundings(peer: other)).started(in: self)
    }

    private func rekordboxSide() throws -> RekordboxSide { try RekordboxSide(in: surroundings(peer: nil)).started(in: self) }

    /// The devices here always speak, and those at the other end while the link is up.
    private func run(_ side: BridgeSide, for seconds: Int, here: [Bytes], there: [Bytes], linked: Bool) {
        side.state.sync {
            for step in 0 ..< seconds * 10 {
                now += 0.1
                if step % 10 == 0 {
                    here.forEach(side.fromPort)
                    if linked {
                        let kind = side is DecksSide ? Tunnel.Kind.helloReply : .hello
                        _ = side.tunnel.handle(Tunnel.magic + [kind.rawValue, 0, 0, 0, 0, 0] + Bytes(Tunnel.version.utf8), from: other)
                        there.forEach(side.fromTunnel)
                    }
                }
                if side.tunnel.isUp { side.whileUp() }
                side.bridgeGap()
            }
        }
    }

    private func status(_ side: BridgeSide) -> BridgeStatus { side.state.sync { side.status() } }

    private func answersForAddress(_ side: BridgeSide, _ ip: String) -> Bool {
        let before = port.written.count
        side.state.sync { side.fromPort(StandInTests.whoHas(ip)) }
        return port.written.dropFirst(before).contains { $0.etherType == EtherType.arp }
    }

    private func check(_ side: BridgeSide, here: [Bytes], there: [Bytes], address: String, left: [String]) {
        run(side, for: 5, here: here, there: there, linked: true)
        XCTAssertFalse(answersForAddress(side, address))
        XCTAssertFalse(status(side).isRepeating)
        run(side, for: 3, here: here, there: there, linked: false) // Not long enough to count as down.
        XCTAssertTrue(status(side).up)
        XCTAssertTrue(status(side).isRepeating)
        XCTAssertFalse(status(side).isBridgingGap)
        run(side, for: 40, here: here, there: there, linked: false) // Far longer than devices count as here.
        XCTAssertFalse(status(side).up)
        XCTAssertTrue(status(side).isBridgingGap && status(side).isRepeating)
        XCTAssertEqual(Set(status(side).devices.map(\.name)), ["CDJ-3000", "rekordbox"])
        XCTAssertEqual(status(side).players.map(\.track), [42])
        XCTAssertTrue(answersForAddress(side, address))

        run(side, for: 2, here: here, there: there, linked: true)
        XCTAssertTrue(status(side).up)
        XCTAssertFalse(status(side).isBridgingGap || status(side).isRepeating)
        XCTAssertFalse(answersForAddress(side, address))
        let repeated = port.written.count
        run(side, for: 1, here: [], there: [], linked: true)
        XCTAssertEqual(port.written.count, repeated)

        run(side, for: 75, here: here, there: there, linked: false) // Too long.
        XCTAssertFalse(status(side).isBridgingGap || status(side).isRepeating)
        XCTAssertEqual(status(side).devices.map(\.name), left)
        XCTAssertFalse(answersForAddress(side, address))
    }

    func testDecksSideKeepsShowingRekordbox() throws {
        try check(decksSide(), here: [deck, player], there: [rekordbox], address: "10.77.83.183",
                  left: ["CDJ-3000"])
    }

    func testRekordboxSideKeepsShowingTheDecks() throws {
        try check(rekordboxSide(), here: [rekordbox], there: [deck, player], address: "10.77.83.50",
                  left: ["rekordbox"])
    }

    /// The bridge repeats its messages too, for the sake of the numbers they agree on.
    func testTheOtherComputersRekordboxIsNotADeck() throws {
        let side = try rekordboxSide(), second = Sample.announcement(Sample.router, "rekordbox", ip: "10.77.83.184")
        run(side, for: 5, here: [rekordbox], there: [deck, second], linked: true)
        let before = port.written.filter { $0 == second }.count
        run(side, for: 20, here: [rekordbox], there: [], linked: false)
        XCTAssertGreaterThan(port.written.filter { $0 == second }.count, before)
        XCTAssertEqual(status(side).devices.map(\.ip).sorted(), ["10.77.83.183", "10.77.83.50"])
    }

    /// The deck can go on playing it, so that's worth covering for longer.
    func testATrackThatIsPartlyHereWaitsForTheLink() throws {
        let side = try decksSide(readAhead: true), size = 2_000_000
        let attributes = Bytes(repeating: 0, count: 20) + Bytes(UInt32(size)) + Bytes(repeating: 0, count: 44)
        var asked: [UDPPacket] = [], id: UInt16 = 0
        side.conversation.toRekordbox = { if let udp = UDPPacket($0), udp.sourcePort == ReadAhead.ownPort { asked.append(udp) } }
        /// Only what was asked before this, because each answer leads to more requests.
        func answer() {
            let calls = asked.compactMap { NFS.Call($0.payload) }
            asked = []
            for call in calls {
                var reply = [call.transaction, 1, 0, 0, 0, 0, 0].flatMap { Bytes($0) } + NFSSample.handle(1) + attributes
                if case .read(_, let offset, let count, _) = call.kind {
                    reply = NFS.readReply(call.transaction, attributes: attributes, Bytes(repeating: 1, count: min(count, size - offset)))
                }
                id += 1
                UDPPacket.fragments(from: Sample.remote, NFSSample.serverIP, NFS.port, to: Sample.deck, NFSSample.deckIP,
                                    ReadAhead.ownPort, reply, id: id).forEach(side.fromTunnel)
            }
        }
        func run(_ seconds: Int, linked: Bool) { self.run(side, for: seconds, here: [deck, player], there: [rekordbox], linked: linked) }

        run(2, linked: true)
        side.fromTunnel(DatabaseSample.segment(DatabaseSample.item(1, DatabaseStreams.Item.path, 42, "/Song.wav"), at: 0))
        side.fromPort(NFSSample.lookup(1, in: NFSSample.root, "Song.wav"))
        for _ in 0 ..< 3 { answer() }
        let before = try XCTUnwrap(status(side).players.first?.fetched)
        XCTAssertTrue(0.01 ..< 0.9 ~= before)

        run(1, linked: false)
        asked = []
        run(4, linked: false) // Not long enough to count as down, but nothing gets through.
        XCTAssertTrue(status(side).up)
        XCTAssertEqual(asked.count, 0)
        run(100, linked: false)
        XCTAssertTrue(status(side).isBridgingGap)
        XCTAssertEqual(status(side).players.first?.fetched, before)

        for _ in 0 ..< 10 {
            run(1, linked: true)
            for _ in 0 ..< 10 { answer() }
        }
        XCTAssertEqual(status(side).players.first?.fetched, 1)
        XCTAssertEqual(side.conversation.readAhead?.abandoned, 0)
        run(1000, linked: false)
        XCTAssertFalse(status(side).isBridgingGap)
    }
}
