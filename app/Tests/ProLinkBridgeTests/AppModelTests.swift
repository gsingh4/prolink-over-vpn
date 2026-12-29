import BridgeKit
import XCTest
@testable import BridgeCore
@testable import ProLinkBridge

/// What the app shows follows the connection while there is one, and the
/// user's choices otherwise.
final class AppModelTests: XCTestCase {
    private var feed: StatusFeed?

    override func tearDown() { feed = nil }

    private func model(launch: @escaping Bridge.Launcher) -> AppModel {
        let defaults = UserDefaults(suiteName: "prolink-tests")!
        defaults.removePersistentDomain(forName: "prolink-tests")
        let model = AppModel(bridge: Bridge(launch: launch), defaults: defaults, peers: Self.peers("ann-mac"))
        model.role = .decks
        model.peerID = "ann"
        return model
    }

    private static func peers(_ name: String) -> [Peer] {
        [Peer(id: "ann", name: name, ip: "100.64.0.1", online: true), Peer(id: "ben", name: "ben-mac", ip: "100.64.0.2", online: true)]
    }

    private func linkedModel() -> AppModel {
        let model = model { [self] arguments, done in
            feed = try! StatusFeed(path: arguments.last!)
            feed!.send(.status(BridgeStatus(links: [.init(ip: "100.64.0.1", up: true)])))
            done(.started)
        }
        model.connect()
        let deadline = Date().addingTimeInterval(10)
        while model.status == nil, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertNotNil(model.status)
        return model
    }

    func testCancelledConnectionLeavesTheChoices() {
        let model = model { _, done in done(.cancelled) }
        model.connect()
        model.role = .rekordbox
        XCTAssertEqual(model.summary.detail, "Connect to use this Mac's rekordbox on your decks.")
    }

    func testFailedConnectionLeavesTheChoices() {
        let model = model { _, done in done(.failed("No.")) }
        model.connect()
        XCTAssertFalse(model.preparesTracks)
        model.readsAhead = true
        XCTAssertTrue(model.preparesTracks)
        XCTAssertFalse(model.needsReconnect)
    }

    func testChoicesWaitForTheNextConnection() {
        let model = linkedModel()
        XCTAssertEqual(model.summary.detail, "Your decks can play from ann-mac.")
        model.peerID = "ben"
        XCTAssertEqual(model.summary.detail, "Your decks can play from ann-mac.")
        XCTAssertTrue(model.needsReconnect)
        model.role = .rekordbox
        XCTAssertEqual(model.summary.detail, "Your decks can play from ann-mac.")
        XCTAssertEqual(model.shownSettings?.role, .decks)
        model.disconnect()
        XCTAssertEqual(model.shownSettings?.role, .rekordbox)
    }

    func testConnectsWithTheChoicesFromWhenConnectWasPressed() {
        let helper = OutdatedHelper()
        var launched: [[String]] = []
        let model = model { arguments, _ in launched.append(arguments) }
        model.launcher = helper
        model.connect()
        XCTAssertEqual(launched, [])
        model.peerID = "ben" // While macOS asks for the password.
        model.port = "en9"
        helper.finish?(.started)
        XCTAssertEqual(model.bridge.settings?.peerIP, "100.64.0.1")
        XCTAssertEqual(launched.map { Array($0.prefix(3)) }, [["decks", "--to", "100.64.0.1"]])
        XCTAssertFalse(launched.joined().contains("en9"))
        XCTAssertTrue(model.needsReconnect)
        model.disconnect()
    }

    func testRenamedComputerNeedsNoReconnect() {
        let model = linkedModel()
        model.update(Tailscale(isRunning: true, peers: Self.peers("new-name")), ports: [])
        XCTAssertFalse(model.needsReconnect)
        model.disconnect()
        XCTAssertEqual(model.summary.detail, "Connect to use rekordbox on new-name.")
    }
}

/// Needs an update, which takes until the test finishes it.
private final class OutdatedHelper: HelperInstaller {
    var helperState = Helper.State.outdated
    var finish: ((LaunchResult) -> Void)?

    func installHelper(done: @escaping (LaunchResult) -> Void) { finish = done }
    func removeHelper(done: @escaping (LaunchResult) -> Void) {}
}
