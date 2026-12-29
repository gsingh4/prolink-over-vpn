import XCTest
@testable import BridgeCore

final class PreparationPlanTests: XCTestCase {
    private let one = IPv4("10.77.83.183")!, two = IPv4("10.77.83.184")!
    private var plan = PreparationPlan<String>()

    override func setUp() { plan = PreparationPlan() }

    /// The next step in words, so that it can be compared.
    private func next(_ reachable: Set<IPv4>, isAllHere: Bool = false, at now: TimeInterval = 0) -> String {
        switch plan.next(reachable: reachable, isAllHere: isAllHere, now: now) {
        case .wait: return "wait"
        case .find(let path, let server): return "find \(path) on \(server == one ? "one" : "two")"
        case .save(let file): return "save \(file)"
        case .letGo(let file): return "let go of \(file ?? "nothing")"
        }
    }

    private func status(known: Set<IPv4>, reachable: Set<IPv4>) -> BridgeStatus.Preparation? {
        plan.status(known: known, reachable: reachable)
    }

    func testOneTrackAfterAnother() {
        XCTAssertEqual(next([one]), "wait")
        XCTAssertNil(status(known: [one], reachable: [one]))
        plan.start(["/a", "/b"])
        XCTAssertEqual(next([one]), "find /a on one")
        XCTAssertEqual(next([one]), "wait") // Still looking.
        plan.found("A")
        XCTAssertEqual(next([one]), "save A")
        plan.startAgain() // The file was lost.
        XCTAssertEqual(next([one]), "find /a on one")
        plan.found("A")
        plan.saved()
        XCTAssertEqual(next([one]), "find /b on one")
        plan.notFoundAnywhere()
        XCTAssertEqual(next([one]), "wait")
        XCTAssertEqual(status(known: [one], reachable: [one]), .init(total: 2, ready: 1, missing: ["/b"]))
        plan.start([])
        XCTAssertNil(status(known: [one], reachable: [one]))
    }

    func testOnlyStartsAgainIfItsOwnComputerRestarted() {
        plan.start(["/a"])
        XCTAssertEqual(next([one]), "find /a on one")
        plan.restarted(two)
        XCTAssertEqual(next([one]), "wait") // Still looking.
        plan.found("A")
        plan.restarted(two)
        XCTAssertEqual(next([one]), "save A")
        plan.restarted(one)
        XCTAssertEqual(next([one]), "find /a on one")
    }

    func testHasWorkUntilItIsDoneOrStopped() {
        XCTAssertFalse(plan.hasWork)
        for isStopped in [false, true] {
            plan.start(["/a"])
            XCTAssertTrue(plan.hasWork)
            _ = next([one])
            plan.found("A")
            XCTAssertTrue(plan.hasWork)
            if isStopped { plan.stop(.noRoom) } else { plan.saved() }
            XCTAssertFalse(plan.hasWork)
        }
    }

    func testGoesPastAComputerThatDidNotAnswer() {
        plan.start(["/a", "/b"])
        XCTAssertEqual(next([one]), "find /a on one")
        plan.gotNoAnswer(from: one, now: 0)
        XCTAssertEqual(next([one, two], at: 1), "find /b on two") // The other track goes first, too.
        plan.notFound(on: two, of: 2)
        XCTAssertEqual(next([one, two], at: 1), "find /a on two")
        plan.notFound(on: two, of: 2)
        XCTAssertEqual(next([one, two], at: 1), "find /b on one") // Nothing else is left to ask.
        plan.gotNoAnswer(from: one, now: 1)
        plan.start(["/c"]) // Still worth knowing for another list.
        XCTAssertEqual(next([one, two], at: 2), "find /c on two")
    }

    func testAsksAgainOnceItAnswersOrAfterAWhile() {
        for answers in [true, false] {
            plan.start(["/a", "/b"])
            _ = next([one])
            plan.gotNoAnswer(from: one, now: 0)
            _ = next([two], at: 1)
            plan.notFound(on: two, of: 2) // So only the first computer can have /b.
            if answers { plan.gotAnswer(from: one) }
            XCTAssertEqual(next([one, two], at: answers ? 1 : 30), "find /b on one")
        }
    }

    func testMissingOnlyOnceAllWereAsked() {
        plan.start(["/a"])
        XCTAssertEqual(next([one]), "find /a on one")
        plan.notFound(on: one, of: 2)
        XCTAssertEqual(next([one]), "wait")
        XCTAssertEqual(status(known: [one], reachable: [one])?.missing, [])
        XCTAssertEqual(next([one, two]), "find /a on two")
        plan.notFound(on: two, of: 2)
        XCTAssertEqual(status(known: [one, two], reachable: [one, two])?.missing, ["/a"])
    }

    func testLetsGoOfAComputerThatIsGoneForTooLong() {
        plan.start(["/a"])
        XCTAssertEqual(next([one]), "find /a on one")
        plan.found("A")
        XCTAssertEqual(next([two], at: 10), "wait")
        XCTAssertEqual(next([one], at: 39), "save A") // It was only a short dropout.
        XCTAssertEqual(next([two], at: 40), "wait")
        XCTAssertEqual(next([two], isAllHere: true, at: 69), "save A") // Only the disk has to finish.
        XCTAssertEqual(next([two], at: 70), "wait")
        XCTAssertEqual(next([], at: 100), "wait") // There is nothing better to do.
        XCTAssertEqual(next([two], at: 100), "let go of A")
        XCTAssertEqual(next([two], at: 100), "find /a on two")
    }

    func testStatus() {
        plan.start(["/a"])
        XCTAssertEqual(status(known: [], reachable: []), .init(total: 1, ready: 0, isWaiting: true))
        XCTAssertEqual(status(known: [one], reachable: []), .init(total: 1, ready: 0, isDisconnected: true))
        XCTAssertEqual(status(known: [one], reachable: [one]), .init(total: 1, ready: 0))
        _ = next([one])
        XCTAssertEqual(status(known: [one], reachable: []), .init(total: 1, ready: 0)) // It may only be a short dropout.
        plan.notFound(on: one, of: 2)
        // A deck has to load something from the other one first.
        XCTAssertEqual(status(known: [one], reachable: [one]), .init(total: 1, ready: 0, isWaiting: true))
        XCTAssertEqual(status(known: [one, two], reachable: [one]), .init(total: 1, ready: 0, isDisconnected: true))
        XCTAssertEqual(status(known: [one, two], reachable: [one, two]), .init(total: 1, ready: 0))
    }

    func testStopsWhenTheDiskFails() {
        for failure in [TrackStore.Failure.noRoom, .diskError] {
            plan.start(["/a"])
            XCTAssertEqual(next([one]), "find /a on one") // A new list tries again.
            plan.stop(failure)
            XCTAssertEqual(next([one]), "wait")
            XCTAssertEqual(status(known: [one], reachable: [one]),
                           .init(total: 1, ready: 0, isFull: failure == .noRoom, hasDiskError: failure == .diskError))
        }
    }
}
