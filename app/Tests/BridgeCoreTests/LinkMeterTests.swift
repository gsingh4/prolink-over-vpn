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

    func testLateFramesAreNotLost() {
        for pair in 0 ..< 100 { // 2, 1, 4, 3 and so on.
            for number in [pair * 2 + 2, pair * 2 + 1] { meter.received(UInt32(number), bytes: 1, now: Double(pair) / 5) }
        }
        XCTAssertEqual(try XCTUnwrap(meter.loss(now: 20)), 0, accuracy: 0.006)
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
        receive(90001 ... 90200, from: 40)
        XCTAssertEqual(meter.loss(now: 60), 0)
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

    /// A frame that lost only one of its datagrams is lost too.
    func testTunnelNoticesLostDatagrams() throws {
        let tailnet = Tunnel.tailnet
        Tunnel.tailnet = IPv4Network(IPv4("127.0.0.0")!, prefix: 8)
        defer { Tunnel.tailnet = tailnet }
        let here = Endpoint(ip: IPv4("127.0.0.1")!, port: 0)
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
