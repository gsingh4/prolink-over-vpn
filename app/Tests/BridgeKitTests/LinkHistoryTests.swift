import BridgeCore
import BridgeKit
import XCTest

final class LinkHistoryTests: XCTestCase {
    private var now = Date(timeIntervalSince1970: 1_800_000_000)
    private lazy var history = LinkHistory { [unowned self] in now }

    private func report(_ links: BridgeStatus.Link..., seconds: Int = 1) {
        for _ in 0 ..< seconds {
            now += 1
            history.update(BridgeStatus(links: links))
        }
    }

    private func up(_ ip: String = "1", rtt: Int? = 40, loss: Double? = 0, speed: Int? = 900) -> BridgeStatus.Link {
        .init(ip: ip, up: true, rtt: rtt, loss: loss, speed: speed)
    }

    private let down = BridgeStatus.Link(ip: "1", up: false)

    private func steps() -> [LinkHistory.Step?] { history.steps(of: "1", until: now) }

    func testHealth() {
        XCTAssertEqual([100, 101, 200, 201].map { LinkHealth(delay: $0) }, [.good, .fair, .fair, .poor])
        XCTAssertEqual([0, 0.01, 0.011, 0.03, 0.031].map { LinkHealth(loss: $0) }, [.good, .good, .fair, .fair, .poor])
    }

    func testIdleLinkIsGood() {
        report(up(speed: 0), seconds: 10)
        XCTAssertEqual(steps().compactMap { $0?.health }.max(), .good)
    }

    func testHealthIsTheWorseOfDelayAndLoss() {
        report(up(rtt: 150, loss: 0.05))
        let step = steps().last!!
        XCTAssertEqual([step.delayHealth, step.lossHealth, step.health], [.fair, .poor, .poor])
    }

    func testNothingBeforeTheFirstConnection() {
        report(down, seconds: 10)
        XCTAssertEqual(history.computers, [])
        XCTAssertTrue(steps().allSatisfy { $0 == nil })
    }

    func testDropout() {
        report(up(), seconds: 30)
        report(down, seconds: 30)
        let last = steps().last!!
        XCTAssertTrue(last.isDropped)
        XCTAssertEqual(last.health, .poor)
        XCTAssertNil(last.delay)
        XCTAssertEqual(history.latest(of: "1")?.isDropped, true)
    }

    /// Or the lines would go on through the dropout.
    func testStepWithADropoutHasNoValues() {
        for links in [[up(), down], [down, up()]] {
            report(up(), seconds: 3)
            links.forEach { report($0) }
            let step = steps().last!!
            XCTAssertTrue(step.isDropped)
            XCTAssertNil(step.speed)
            XCTAssertNil(step.delay)
            XCTAssertNil(step.loss)
            now += 1
        }
    }

    /// Waiting for a new connection isn't a dropout, but what came before stays.
    func testReconnecting() {
        report(up(), seconds: 30)
        history.start()
        report(down, seconds: 30)
        XCTAssertFalse(steps().contains { $0?.isDropped == true })
        XCTAssertNil(steps().last!)
        XCTAssertNotNil(steps().compactMap { $0 }.first)
        XCTAssertEqual(history.computers, ["1"])
    }

    /// One bad second shows.
    func testStepsKeepTheWorst() {
        report(up(), seconds: 100)
        report(up(rtt: 500, loss: 0.2, speed: 2_000_000))
        report(up(), seconds: 100)
        let steps = steps().compactMap { $0 }
        XCTAssertEqual(steps.compactMap(\.delay).max(), 500)
        XCTAssertEqual(steps.compactMap(\.loss).max(), 0.2)
        XCTAssertEqual(steps.compactMap(\.speed).max(), 2_000_000)
    }

    func testStepsFillTheRange() {
        report(up(), seconds: 400)
        XCTAssertEqual(steps().count, 100)
        XCTAssertTrue(steps().allSatisfy { $0 != nil })
    }

    func testForgetsWhatTheChartNoLongerShows() {
        report(up(rtt: 500))
        now += 310
        report(up())
        XCTAssertEqual(steps().compactMap { $0?.delay }.max(), 40)
        XCTAssertEqual(history.sampleCount(of: "1"), 1)
    }

    func testTwoComputers() {
        report(up("1"), up("2", rtt: 300))
        XCTAssertEqual(history.computers, ["1", "2"])
        XCTAssertEqual(history.latest(of: "1")?.health, .good)
        XCTAssertEqual(history.latest(of: "2")?.health, .poor)
        report(up("2"))
        XCTAssertEqual(history.computers, ["2"])
    }

    func testDetails() {
        report(up(loss: nil, speed: 1_200_000))
        XCTAssertEqual(history.latest(of: "1")?.details, "1.2 MB/s, 40 ms")
        report(up())
        XCTAssertEqual(history.latest(of: "1")?.details, "Idle, 40 ms, no loss")
        report(down)
        XCTAssertEqual(history.latest(of: "1")?.details, "Connection dropped")
    }
}
