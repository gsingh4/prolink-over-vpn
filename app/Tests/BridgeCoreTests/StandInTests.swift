import XCTest
@testable import BridgeCore

final class StandInTests: XCTestCase {
    private var standIn = StandIn()
    private let rekordbox = Sample.announcement(Sample.remote, "rekordbox", ip: "10.77.83.183")

    override func setUp() { standIn = StandIn() }

    /// A deck asks who has an address.
    static func whoHas(_ ip: String) -> Bytes {
        var frame: Bytes = MAC.broadcast.bytes + Sample.deck.bytes
        frame += [8, 6, 0, 1, 8, 0, 6, 4, 0, 1]
        frame += Sample.deck.bytes + IPv4("10.77.83.129")!.bytes
        return frame + [0, 0, 0, 0, 0, 0] + IPv4(ip)!.bytes
    }

    private func status(_ kind: UInt8, device: UInt8, port: UInt16 = 50002) -> Bytes {
        var payload = (ProLink.magic + [kind] as Bytes).padded(to: 0x38)
        payload[0x21] = device
        return UDPPacket.build(from: Sample.remote, IPv4("10.77.83.183")!, port, to: .broadcast, IPv4("10.77.83.255")!, port, payload)
    }

    /// What is repeated from `start` on, every 0.1 s, if the link dropped at 10.
    private func repeated(from start: Double, to end: Double, limit: TimeInterval = 60) -> [Bytes] {
        stride(from: start, to: end, by: 0.1).flatMap { standIn.due(now: $0, silence: $0 - 10, limit: limit) }
    }

    func testRepeatsRegularMessagesAtTheirOwnPace() {
        let state = status(0x29, device: 17)
        for step in 0 ... 100 {
            if step % 20 == 0 { standIn.heard(rekordbox, now: Double(step) / 10) }
            standIn.heard(state, now: Double(step) / 10)
        }
        XCTAssertEqual(repeated(from: 10, to: 11.4), []) // It may only be slow.
        XCTAssertFalse(standIn.isActive)
        let frames = repeated(from: 11.5, to: 31.5)
        XCTAssertTrue(standIn.isActive)
        XCTAssertTrue(9 ... 12 ~= frames.filter { $0 == rekordbox }.count)
        XCTAssertTrue(180 ... 201 ~= frames.filter { $0 == state }.count)
    }

    func testEachPlayerCounts() {
        let players = [status(0x0A, device: 1), status(0x0A, device: 2)]
        players.forEach { standIn.heard($0, now: 10) }
        XCTAssertEqual(Set(standIn.due(now: 12, silence: 2, limit: 60)), Set(players))
    }

    func testOnlyRepeatsRegularMessages() {
        for frame in [status(0x05, device: 1), status(0x1B, device: 17), status(0x28, device: 1, port: 50001),
                      Sample.unicast(Sample.remote, Sample.deck), Sample.arp(Sample.remote)] { standIn.heard(frame, now: 10) }
        XCTAssertEqual(repeated(from: 11.5, to: 20), [])
        XCTAssertFalse(standIn.isActive)
    }

    func testWhoeverLeftBeforeStaysGone() {
        standIn.heard(rekordbox, now: 2)
        XCTAssertEqual(repeated(from: 11.5, to: 20), [])
        standIn.heard(status(0x0A, device: 1), now: 10) // Another one, at the same address.
        standIn.heard(Sample.announcement(Sample.router, "CDJ-3000", ip: "10.77.83.60"), now: 2)
        XCTAssertFalse(repeated(from: 11.5, to: 20).isEmpty)
        XCTAssertNotNil(standIn.answer(Self.whoHas("10.77.83.183")))
        XCTAssertNil(standIn.answer(Self.whoHas("10.77.83.60")))
    }

    func testTooManyDevicesDoNotPushOutTheRealOnes() {
        standIn.heard(rekordbox, now: 9)
        for number in 0 ..< 200 { standIn.heard(status(0x0A, device: UInt8(number)), now: 10) }
        XCTAssertTrue(repeated(from: 11.5, to: 15).contains(rekordbox))
        standIn.heard(status(0x29, device: 17), now: 30) // The others are long gone, so there's room.
        XCTAssertEqual(standIn.due(now: 32, silence: 2, limit: 60), [status(0x29, device: 17)])
    }

    func testStopsWhenTheLinkIsBackOrGoneForGood() {
        standIn.heard(rekordbox, now: 10)
        XCTAssertFalse(repeated(from: 11.5, to: 15).isEmpty)
        XCTAssertEqual(standIn.due(now: 30, silence: 0.1, limit: 60), [])
        XCTAssertFalse(standIn.isActive)
        XCTAssertEqual(repeated(from: 70.1, to: 80), [])
        XCTAssertFalse(standIn.isActive)
        XCTAssertFalse(repeated(from: 80, to: 85, limit: 900).isEmpty)
    }

    func testAnswersForAddressesOnlyDuringADropout() throws {
        standIn.heard(rekordbox, now: 10)
        XCTAssertNil(standIn.answer(Self.whoHas("10.77.83.183")))
        _ = standIn.due(now: 12, silence: 2, limit: 60)
        XCTAssertNil(standIn.answer(Self.whoHas("10.77.83.1")))
        let reply = try XCTUnwrap(standIn.answer(Self.whoHas("10.77.83.183")))
        XCTAssertEqual(reply.count, 60)
        var expected: Bytes = Sample.deck.bytes + Sample.remote.bytes
        expected += [8, 6, 0, 1, 8, 0, 6, 4, 0, 2]
        expected += Sample.remote.bytes + IPv4("10.77.83.183")!.bytes
        expected += Sample.deck.bytes + IPv4("10.77.83.129")!.bytes
        XCTAssertEqual(Bytes(reply.prefix(42)), expected)
    }

    func testMalformedFramesNeverCrash() {
        for frame in [rekordbox, status(0x29, device: 1), Self.whoHas("10.77.83.183")] {
            for size in 0 ... frame.count {
                standIn.heard(Bytes(frame[..<size]), now: 10)
                _ = standIn.due(now: 12, silence: 2, limit: 60)
                _ = standIn.answer(Bytes(frame[..<size]))
            }
        }
    }

    /// What is repeated during 20 quiet seconds, by port and type.
    private func covered(_ standIn: StandIn, from start: TimeInterval) -> Set<Bytes> {
        var standIn = standIn, kinds: Set<Bytes> = []
        for time in stride(from: start, to: start + 20, by: 0.1) {
            for frame in standIn.due(now: time, silence: time - start, limit: 60) {
                let udp = UDPPacket(frame)!
                kinds.insert([UInt8(udp.destinationPort - 50000), udp.payload[10]])
            }
        }
        return kinds
    }

    /// The same as below, with made-up traffic of the kinds and at the pace of the recording.
    func testCoversForBothEnds() {
        let deck = Sample.announcement(Sample.deck, "XDJ-XZ", ip: "10.77.83.129")
        for (hello, kind, device) in [(rekordbox, UInt8(0x29), UInt8(17)), (deck, 0x0A, 1)] {
            var standIn = StandIn()
            for step in 0 ... 100 {
                let now = Double(step) / 10
                if step % 15 == 0 { standIn.heard(hello, now: now) }
                if step % 2 == 0 { standIn.heard(status(kind, device: device), now: now) }
                if step % 5 == 0 { standIn.heard(status(0x28, device: device, port: 50001), now: now) } // A beat.
            }
            XCTAssertEqual(covered(standIn, from: 10), [[0, 6], [2, kind]])
        }
    }

    /// Both ends stay visible through a gap in the recording, at their usual pace.
    func testCoversForBothEndsInTheRecording() throws {
        let frames = try Recording.frames(), start = frames[0].0 + 1100
        for host in [UInt8(183), 129] {
            var standIn = StandIn()
            for (time, frame) in frames where time < start && frame.count > 52 && frame[12] == 8 && frame[13] == 0 && frame[29] == host {
                standIn.heard(frame, now: time)
            }
            XCTAssertEqual(covered(standIn, from: start), host == 183 ? [[0, 6], [2, 0x29]] : [[0, 6], [2, 0x0A]])
        }
    }
}
