import XCTest
@testable import BridgeCore

final class LinkMeterTests: XCTestCase {
    private var meter = LinkMeter()

    override func setUp() { meter = LinkMeter() }

    /// Ten numbers a second, except those that got lost.
    private func receive(_ numbers: ClosedRange<UInt32>, from start: TimeInterval = 0, lost: (UInt32) -> Bool = { _ in false }) {
        for number in numbers where !lost(number) {
            meter.received(number, bytes: 1000, now: start + Double(number - numbers.lowerBound) / 10)
        }
    }

    func testCountsGaps() throws {
        receive(5001 ... 5200) { $0 % 20 == 7 }
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 20)), 0.05, accuracy: 0.001)
    }

    func testNothingLost() {
        receive(1 ... 200)
        XCTAssertEqual(meter.loss(now: 20), 0)
    }

    func testWaitsForEnoughFrames() {
        receive(1 ... 90)
        XCTAssertNil(meter.loss(now: 9))
        XCTAssertNil(LinkMeter().loss(now: 9))
    }

    /// Without a track loading there can be fewer than 100 frames in half a minute.
    func testLooksFurtherBackWhenLittleIsSent() throws {
        for number in 1 ... 120 where number != 60 { meter.received(UInt32(number), bytes: 100, now: Double(number) / 2) }
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 61)), 0.01, accuracy: 0.002)
        XCTAssertNil(meter.loss(now: 200))
    }

    func testLateFramesAreNotLost() {
        for pair in 0 ..< 100 { // 2, 1, 4, 3 and so on.
            for number in [pair * 2 + 2, pair * 2 + 1] { meter.received(UInt32(number), bytes: 1, now: Double(pair) / 5) }
        }
        XCTAssertEqual(meter.loss(now: 20), 0)
    }

    /// The gap they fill was counted earlier, and may be out of the window by now.
    func testLateFramesDoNotHideLaterLoss() throws {
        let cases: [(gap: UInt32, lost: [UInt32])] = [(3, [50]), (21, [50, 60, 70, 80, 90])]
        for (gap, lost) in cases {
            for start in [UInt32(1), UInt32.max - 60] { // The numbers can wrap around meanwhile.
                setUp()
                for number in [UInt32(1), gap] { meter.received(start &+ number, bytes: 1, now: 0) }
                for number in UInt32(2) ... 130 where number != gap && !lost.contains(number) {
                    meter.received(start &+ number, bytes: 1, now: 1)
                }
                for time in [2, 30, 31, 60] as [TimeInterval] {
                    let expected = Double(lost.count) / Double(time > 30 ? 130 - gap : 130) // By then, only the later second counts.
                    XCTAssertEqual(try XCTUnwrap(meter.loss(now: time)), expected, accuracy: 0.0001, "at \(time)")
                }
                XCTAssertEqual(meter.topSpeed(now: 31), 128 - lost.count) // Bytes count when they arrive.
            }
        }
    }

    /// Then it's not part of what is being counted any more.
    func testAFrameThatIsMinutesLateChangesNothing() throws {
        for number in 1 ... 10 where number != 5 { meter.received(UInt32(number), bytes: 1, now: 0) }
        for number in 11 ... 210 where number != 100 { meter.received(UInt32(number), bytes: 1, now: 130) }
        meter.received(5, bytes: 1, now: 131)
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 132)), 0.005, accuracy: 0.0001)
    }

    func testRepeatsDoNotHideLoss() throws {
        for number in 1 ... 200 where number % 10 != 0 {
            for _ in 0 ..< 2 { meter.received(UInt32(number), bytes: 1, now: Double(number) / 10) }
        }
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 21)), 0.1, accuracy: 0.006)
        for number in 201 ... 6000 where number % 10 != 0 { // Long enough to forget the oldest.
            for late in [0, number > 700 ? 500 : 10] { meter.received(UInt32(number - late), bytes: 1, now: 20 + Double(number) / 200) }
        }
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 51)), 0.1, accuracy: 0.006)
    }

    /// Hellos can still get through, so the link stays up.
    func testLargeGapIsLoss() throws {
        receive(1 ... 200)
        receive(20_201 ... 20_400, from: 20)
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 40)), 0.98, accuracy: 0.01)
    }

    func testForgetsOldLoss() {
        receive(1 ... 200) { $0 < 100 && $0 % 2 == 0 }
        XCTAssertGreaterThan(meter.loss(now: 20)!, 0.2)
        receive(201 ... 600, from: 20)
        XCTAssertEqual(meter.loss(now: 60), 0)
    }

    func testNumbersWrapAround() {
        for step in 0 ..< 200 { meter.received(UInt32.max - 100 &+ UInt32(step), bytes: 1, now: Double(step) / 10) }
        XCTAssertEqual(meter.loss(now: 20), 0)
    }

    func testRestartOfTheOtherSideIsNotLoss() {
        receive(50001 ... 50200)
        receive(1 ... 200, from: 20)
        XCTAssertEqual(meter.loss(now: 40), 0)
    }

    /// Whatever came before the restart, what gets lost after it shows.
    func testLossShowsAfterAnyRestart() throws {
        for highest in [50, 150, 500, 999, 5000] as [UInt32] {
            meter = LinkMeter()
            receive(1 ... highest)
            let restart = Double(highest) / 10 + 1
            receive(1 ... 400, from: restart) { $0 % 5 == 0 }
            XCTAssertEqual(try XCTUnwrap(meter.loss(now: restart + 40)), 0.2, accuracy: 0.02, "after \(highest)")
        }
        meter = LinkMeter()
        receive(1 ... 2000)
        receive(150 ... 550, from: 201) { $0 % 5 == 0 } // Its first frames got lost.
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 242)), 0.2, accuracy: 0.02)
        for highest in [250, 500, 999] as [UInt32] {
            meter = LinkMeter()
            receive(1 ... highest)
            let start = Double(highest) / 10 + 1
            receive(100 ... 500, from: start) { $0 % 5 == 0 }
            XCTAssertEqual(try XCTUnwrap(meter.loss(now: start + 41)), 0.2, accuracy: 0.02, "after \(highest)")
        }
    }

    /// However short the run before it was, and even if its first frames got lost while hellos kept the link up.
    func testARestartFromAnotherNumberShowsAtOnce() throws {
        for highest in [1, 20, 29, 2000] as [UInt32] {
            for start in [1_500_000_000, 3_000_000_000] as [UInt32] { // Ahead of the last number, and behind it.
                meter = LinkMeter()
                receive(1 ... highest) { $0 % 2 == 0 }
                let restart = Double(highest) / 10 + 1
                receive(start ... start + 40, from: restart) { $0 % 5 == 0 }
                XCTAssertNil(meter.loss(now: restart + 5), "after \(highest)")
                receive(start + 41 ... start + 400, from: restart + 5) { $0 % 5 == 0 }
                XCTAssertEqual(try XCTUnwrap(meter.loss(now: restart + 42)), 0.2, accuracy: 0.02, "after \(highest)")
            }
        }
    }

    /// After so few frames, the meter doesn't notice when an older copy starts from 1 again. It only
    /// misses the numbers that it already had.
    func testLossIsRightAfterAnOlderCopyRestartsEarly() throws {
        for highest in [1, 5, 20, 29] as [UInt32] {
            for start in [1, 15, 60] as [UInt32] { // Its first frames may have got lost.
                meter = LinkMeter()
                receive(1 ... highest)
                let last = start + 258 // One that arrives.
                receive(start ... last, from: 4) { $0 % 5 == 0 }
                let lost = (1 ... last).filter { $0 > highest && ($0 < start || $0 % 5 == 0) }.count
                XCTAssertEqual(try XCTUnwrap(meter.loss(now: 30)), Double(lost) / Double(last), accuracy: 0.001,
                               "after \(highest), from \(start)")
            }
        }
    }

    func testRepeatsOfOneFrameAreNotARestart() throws {
        receive(1 ... 200) { $0 % 10 == 0 || $0 == 195 }
        for _ in 0 ..< 29 { meter.received(199, bytes: 1, now: 20) }
        meter.received(195, bytes: 1, now: 20) // Late, but new.
        for _ in 0 ..< 40 { meter.received(199, bytes: 1, now: 20) }
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 21)), 0.1, accuracy: 0.006)
    }

    /// So that the meter can tell when one of them starts again, and parts of old and new frames never fit together.
    func testEachRunOfATunnelStartsFromAnotherNumber() throws {
        let remote = try Tunnel(bind: here)
        let first = try (0 ..< 2).map { _ -> UInt32 in
            let decks = try Tunnel(bind: here, peer: remote.socket.local)
            _ = decks.handle(Tunnel.magic + [Tunnel.Kind.helloReply.rawValue, 0, 0, 0, 0, 1], from: remote.socket.local)
            decks.send(Sample.unicast(Sample.deck, Sample.remote, size: 100))
            return try XCTUnwrap(remote.socket.receive()?.data.uint32(at: 4))
        }
        XCTAssertNotEqual(first[0], first[1])
    }

    /// One that is very late doesn't mean that the other side started again, and the next isn't a gap.
    func testOneOldFrameChangesNothing() {
        for old in [5, 900, 2500] as [UInt32] { // Repeats, and numbers that are no longer remembered.
            meter = LinkMeter()
            receive(1 ... 3000)
            meter.received(old, bytes: 1, now: 300)
            receive(3001 ... 3300, from: 300)
            XCTAssertEqual(meter.loss(now: 330), 0, "after \(old)")
        }
        meter = LinkMeter()
        receive(1 ... 250) { $0 == 99 }
        meter.received(99, bytes: 1, now: 25)
        receive(251 ... 400, from: 25)
        XCTAssertEqual(meter.loss(now: 40), 0)
    }

    /// Even if it's so late that its number is no longer remembered.
    func testVeryLateRepeatsDoNotHideLoss() throws {
        for number in 1 ... 6000 where number % 10 != 0 {
            meter.received(UInt32(number), bytes: 1, now: Double(number) / 200)
            if number > 1500 { meter.received(UInt32(number - 1500), bytes: 1, now: Double(number) / 200) }
        }
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 31)), 0.1, accuracy: 0.006)
    }

    func testFramesFromBeforeTheFirstDoNotHideLoss() throws {
        meter.received(100, bytes: 1, now: 0)
        for number in 80 ..< 100 { meter.received(UInt32(number), bytes: 1, now: 0) }
        receive(101 ... 300) { $0 % 10 == 0 }
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 21)), 0.1, accuracy: 0.006)
    }

    func testFramesDelayedByAnotherRouteAreNotARestart() {
        for number in 1000 ... 1400 where !(1100 ..< 1300 ~= number) { meter.received(UInt32(number), bytes: 1, now: 1) }
        for number in 1100 ..< 1300 { meter.received(UInt32(number), bytes: 1, now: 2) }
        XCTAssertEqual(meter.loss(now: 3), 0)
    }

    func testSpeedIsForTheBusierDirection() {
        for second in 0 ..< 5 {
            meter.sent(bytes: second == 2 ? 500_000 : 100_000, now: Double(second))
            meter.received(UInt32(second), bytes: 50, now: Double(second))
        }
        XCTAssertEqual(meter.speed(now: 5), 180_000)
        XCTAssertEqual(meter.topSpeed(now: 5), 500_000)
        XCTAssertEqual(meter.speed(now: 20), 0)
        XCTAssertEqual(meter.topSpeed(now: 60), 0)
    }

    func testSpeedCountsRepeatsOnce() {
        for number in 0 ..< 500 {
            for _ in 0 ..< 2 { meter.received(UInt32(number), bytes: 1000, now: Double(number) / 100) }
        }
        XCTAssertEqual(meter.speed(now: 5), 100_000)
        XCTAssertEqual(meter.topSpeed(now: 5), 100_000)
    }

    /// The other side can start again while this one is still waiting.
    func testTunnelStartsCountingAgainWithANewLink() throws {
        let tailnet = Tunnel.tailnet
        Tunnel.tailnet = IPv4Network(IPv4("127.0.0.0")!, prefix: 8)
        defer { Tunnel.tailnet = tailnet }
        let remote = try Tunnel(bind: here)
        var now = 100.0
        remote.clock = { now }
        func frame(_ number: UInt32) -> Bytes { Tunnel.magic + [Tunnel.Kind.frame.rawValue, 1] + Bytes(number) + Sample.unicast(Sample.deck, Sample.remote, size: 100) }
        for (port, numbers) in [(1, 1 ... 200), (1, 5001 ... 5200), (2, 9001 ... 9200)] as [(UInt16, ClosedRange<UInt32>)] {
            let sender = Endpoint(ip: here.ip, port: port)
            _ = remote.handle(Tunnel.magic + [Tunnel.Kind.hello.rawValue, 0, 0, 0, 0, 1], from: sender)
            for number in numbers where number % 10 != 0 {
                for _ in 0 ..< 2 { XCTAssertNotNil(remote.handle(frame(number), from: sender)) } // The network repeats some.
                now += 0.1
            }
            XCTAssertEqual(try XCTUnwrap(remote.meter.loss(now: now + 1)), 0.1, accuracy: 0.006)
            now += Tunnel.timeout + 1
        }
    }

    private let here = Endpoint(ip: IPv4("127.0.0.1")!, port: 0)

    /// A frame that lost only one of its datagrams is lost too.
    func testTunnelNoticesLostDatagrams() throws {
        let tailnet = Tunnel.tailnet
        Tunnel.tailnet = IPv4Network(IPv4("127.0.0.0")!, prefix: 8)
        defer { Tunnel.tailnet = tailnet }
        let remote = try Tunnel(bind: here), decks = try Tunnel(bind: here, peer: remote.socket.local)
        var now = 100.0
        remote.clock = { now }
        decks.clock = { now }
        for number in 0 ..< 200 {
            now += 0.1
            decks.hello()
            remote.poll()
            remote.send(Sample.unicast(Sample.remote, Sample.deck, size: 1472)) // Two datagrams.
            for _ in 0 ..< 3 { // With the answer to the hello.
                guard let (data, sender) = decks.socket.receive() else { return XCTFail("nothing arrived") }
                if data[2] == Tunnel.Kind.frame.rawValue, data[3] >> 4 == 1, number % 10 == 0 { continue }
                _ = decks.handle(data, from: sender)
            }
        }
        XCTAssertEqual(try XCTUnwrap(decks.meter.loss(now: now + 1)), 0.1, accuracy: 0.006)
        XCTAssertGreaterThan(decks.meter.speed(now: now + 1), 10_000)
    }
}
