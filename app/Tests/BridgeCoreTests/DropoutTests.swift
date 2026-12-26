import XCTest
@testable import BridgeCore

/// One side of the bridge, on a pretend clock, while the other end goes quiet.
final class DropoutTests: LoopbackTestCase {
    private var now = 1000.0
    private let port = FakePort()
    private let other = Endpoint(ip: IPv4("127.0.0.1")!, port: 9)
    private let rekordbox = Sample.announcement(Sample.remote, "rekordbox", ip: "10.77.83.183")
    private let deck = Sample.announcement(Sample.deck), player = DatabaseSample.status(1, track: 42)

    private func prepare<Side: BridgeSide>(_ side: Side) throws -> Side {
        side.tunnel = try Tunnel(bind: Endpoint(ip: other.ip, port: 0), peer: side is DecksSide ? other : nil)
        side.port = port
        side.clock = { [unowned self] in now }
        side.tunnel!.clock = side.clock
        return side
    }

    /// The devices here always speak, and those at the other end while the link is up.
    private func run(_ side: BridgeSide, for seconds: Int, here: [Bytes], there: [Bytes], linked: Bool) {
        side.state.sync {
            for step in 0 ..< seconds * 10 {
                now += 0.1
                if step % 10 == 0 {
                    here.forEach(side.fromPort)
                    if linked {
                        let kind = side is DecksSide ? Tunnel.Kind.helloReply : .hello
                        _ = side.tunnel!.handle(Tunnel.magic + [kind.rawValue, 0, 0, 0, 0, 0] + Bytes(Tunnel.version.utf8), from: other)
                        there.forEach(side.fromTunnel)
                    }
                }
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
        run(side, for: 40, here: here, there: there, linked: false) // Far longer than devices count as here.
        XCTAssertFalse(status(side).up)
        XCTAssertTrue(status(side).isBridgingGap)
        XCTAssertEqual(Set(status(side).devices.map(\.name)), ["CDJ-3000", "rekordbox"])
        XCTAssertEqual(status(side).players.map(\.track), [42])
        XCTAssertTrue(answersForAddress(side, address))

        run(side, for: 2, here: here, there: there, linked: true)
        XCTAssertTrue(status(side).up)
        XCTAssertFalse(status(side).isBridgingGap)
        XCTAssertFalse(answersForAddress(side, address))
        let repeated = port.written.count
        run(side, for: 1, here: [], there: [], linked: true)
        XCTAssertEqual(port.written.count, repeated)

        run(side, for: 75, here: here, there: there, linked: false) // Too long.
        XCTAssertFalse(status(side).isBridgingGap)
        XCTAssertEqual(status(side).devices.map(\.name), left)
        XCTAssertFalse(answersForAddress(side, address))
    }

    func testDecksSideKeepsShowingRekordbox() throws {
        try check(prepare(DecksSide(to: "")), here: [deck, player], there: [rekordbox], address: "10.77.83.183",
                  left: ["CDJ-3000"])
    }

    func testRekordboxSideKeepsShowingTheDecks() throws {
        try check(prepare(RekordboxSide()), here: [rekordbox], there: [deck, player], address: "10.77.83.50",
                  left: ["rekordbox"])
    }
}
