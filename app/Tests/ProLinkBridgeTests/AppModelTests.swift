import BridgeKit
import XCTest
@testable import BridgeCore
@testable import ProLinkBridge

/// What the app shows follows the connection while there is one, and the
/// user's choices otherwise.
final class AppModelTests: XCTestCase {
    private var feed: StatusFeed?

    /// Each test has its own, because they run at the same time.
    private var suite: String { "prolink-tests-\(name.filter(\.isLetter))" }

    override func tearDown() {
        feed = nil
        UserDefaults.standard.removePersistentDomain(forName: suite)
    }

    private func model(launch: @escaping Bridge.Launcher) -> AppModel {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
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

    func testConnectsToAComputerPickedInTheMenu() {
        var launched: [String] = []
        let model = model { arguments, _ in launched = arguments }
        XCTAssertEqual(rows(model), [["ann"], ["ben"]])
        XCTAssertEqual(model.menuSummary, .chooseComputer)
        model.connect(to: ["ben"])
        XCTAssertEqual(model.peerID, "ben")
        XCTAssertEqual(model.phase, .starting)
        XCTAssertTrue(launched.contains("100.64.0.2"), "\(launched)")
        model.disconnect()
        XCTAssertEqual(rows(model), [["ben"], ["ann"]]) // The last one used comes first.
    }

    func testMenuConnectsToExactlyTheComputersInARow() {
        var launched: [String] = []
        let model = model { arguments, _ in launched = arguments }
        model.otherPeerID = "ben"
        XCTAssertEqual(rows(model), [["ann", "ben"], ["ann"], ["ben"]])
        model.connect(to: ["ann", "ben"])
        XCTAssertTrue(launched.contains("100.64.0.1") && launched.contains("100.64.0.2"), "\(launched)")
        model.disconnect()
        model.connect(to: ["ann"])
        XCTAssertTrue(launched.contains("100.64.0.1") && !launched.contains("100.64.0.2"), "\(launched)")
    }

    func testConnectingToOneComputerKeepsTheSavedPair() {
        var launched: [String] = []
        let model = model { arguments, _ in launched = arguments }
        let cat = Peer(id: "cat", name: "cat-mac", ip: "100.64.0.3", online: true)
        model.update(Tailscale(isRunning: true, peers: Self.peers("ann-mac") + [cat]), ports: [])
        model.otherPeerID = "ben"
        for (id, ip) in [("ann", "100.64.0.1"), ("ben", "100.64.0.2"), ("cat", "100.64.0.3")] {
            model.connect(to: [id])
            XCTAssertEqual(launched.filter { $0.hasPrefix("100.") }, [ip])
            XCTAssertEqual(model.shownSettings?.names.count, 1)
            XCTAssertFalse(model.needsReconnect, id) // The user changed nothing in Settings.
            model.update(Tailscale(isRunning: true, peers: Self.peers("ann-mac")), ports: [])
            XCTAssertFalse(model.needsReconnect, id) // Even if Tailscale stops listing it.
            model.update(Tailscale(isRunning: true, peers: Self.peers("ann-mac") + [cat]), ports: [])
            model.disconnect()
            XCTAssertEqual(rows(model), [["ann", "ben"], ["ann"], ["ben"], ["cat"]])
        }
        model.connect() // In Settings, which shows the pair.
        XCTAssertEqual(launched.filter { $0.hasPrefix("100.") }, ["100.64.0.1", "100.64.0.2"])
        XCTAssertFalse(model.needsReconnect)
    }

    func testChangingTheSavedPairDuringAConnectionToOneNeedsAReconnect() {
        let model = model { _, _ in }
        model.otherPeerID = "ben"
        model.connect(to: ["ben"])
        XCTAssertFalse(model.needsReconnect)
        model.readsAhead = true
        XCTAssertTrue(model.needsReconnect)
        model.readsAhead = false
        XCTAssertFalse(model.needsReconnect)
        model.otherPeerID = nil
        XCTAssertTrue(model.needsReconnect)
    }

    func testMenuOffersNoComputersDuringAConnection() {
        let model = linkedModel()
        XCTAssertEqual(rows(model), [])
        XCTAssertEqual(model.menuSummary, model.summary)
        model.connect(to: ["ben"]) // From a menu that was already open.
        XCTAssertEqual(model.peerID, "ann")
        model.disconnect()
        XCTAssertEqual(rows(model).count, 2)
    }

    func testMenuOffersOnlyComputersThatAreOnline() {
        let model = model { _, _ in }
        let ann = Peer(id: "ann", name: "ann-mac", ip: "100.64.0.1", online: false)
        let ben = Peer(id: "ben", name: "ben-mac", ip: "100.64.0.2", online: true)
        model.update(Tailscale(isRunning: true, peers: [ben, ann]), ports: [])
        XCTAssertEqual(rows(model), [["ben"]])
        XCTAssertEqual(model.peer, ann) // Still chosen.
        model.update(nil, ports: [])
        XCTAssertEqual(rows(model), [])
        XCTAssertEqual(model.noComputersReason, "Tailscale is off")
    }

    func testComputerThatLeftTailscaleIsNotOnline() {
        let model = model { _, _ in }
        model.update(Tailscale(isRunning: true, peers: []), ports: [])
        XCTAssertEqual(rows(model), [])
        XCTAssertEqual(model.noComputersReason, "No computers online")
        XCTAssertEqual(model.peer?.name, "ann-mac")
    }

    func testMenuLeavesOutHiddenComputers() {
        let model = model { _, _ in }
        model.setShowsInMenu(false, model.peers[0])
        XCTAssertEqual(rows(model), [["ben"]])
        let defaults = UserDefaults(suiteName: suite)!
        let next = AppModel(bridge: Bridge { _, _ in }, defaults: defaults, peers: model.peers
            + [Peer(id: "new", name: "new-mac", ip: "100.64.0.3", online: true)])
        XCTAssertEqual(rows(next), [["ben"], ["new"]]) // It remembers, and shows new computers.
        next.peers.forEach { next.setShowsInMenu(false, $0) }
        XCTAssertEqual(next.noComputersReason, "Online computers are hidden in Settings")
        next.peers.forEach { next.setShowsInMenu(true, $0) }
        XCTAssertEqual(rows(next).count, 3)
    }

    func testMenuOffersBothComputersOnlyIfBothAreShown() {
        let model = model { _, _ in }
        let ann = model.peers[0], ben = model.peers[1]
        model.otherPeerID = "ben"
        model.setShowsInMenu(false, ben)
        XCTAssertEqual(rows(model), [["ann"]])
        model.setShowsInMenu(false, ann)
        XCTAssertEqual(rows(model), [])
        XCTAssertEqual(model.noComputersReason, "Online computers are hidden in Settings")
        model.setShowsInMenu(true, ben)
        XCTAssertEqual(rows(model), [["ben"]])
        model.setShowsInMenu(true, ann)
        XCTAssertEqual(rows(model), [["ann", "ben"], ["ann"], ["ben"]])
    }

    func testMenuOffersBothComputersOnlyIfBothAreOnline() {
        let model = model { _, _ in }
        let ann = model.peers[0], ben = model.peers[1]
        func offline(_ peer: Peer) -> Peer { Peer(id: peer.id, name: peer.name, ip: peer.ip, online: false) }
        model.otherPeerID = "ben"
        model.update(Tailscale(isRunning: true, peers: [ann, offline(ben)]), ports: [])
        XCTAssertEqual(rows(model), [["ann"]])
        model.update(Tailscale(isRunning: true, peers: [ben, offline(ann)]), ports: [])
        XCTAssertEqual(rows(model), [["ben"]])
        model.update(Tailscale(isRunning: true, peers: [ann, ben]), ports: [])
        XCTAssertEqual(rows(model), [["ann", "ben"], ["ann"], ["ben"]]) // Both are still chosen.
    }

    func testMenuOffersNoComputersOnTheRekordboxSide() {
        let model = model { _, _ in }
        model.role = .rekordbox
        XCTAssertEqual(rows(model), [])
        XCTAssertEqual(model.menuSummary, model.summary)
    }

    private func rows(_ model: AppModel) -> [[String]] { model.computersToConnect.map { $0.map(\.id) } }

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

    func testConnectsToTheComputerPickedBeforeTheHelperUpdate() {
        let helper = OutdatedHelper()
        var launched: [String] = []
        let model = model { arguments, _ in launched = arguments }
        model.otherPeerID = "ben"
        model.launcher = helper
        model.connect(to: ["ben"])
        model.connect(to: ["ann"]) // While macOS asks for the password.
        helper.finish?(.started)
        XCTAssertEqual(launched.filter { $0.hasPrefix("100.") }, ["100.64.0.2"])
        XCTAssertFalse(model.needsReconnect)
        model.disconnect()
        XCTAssertEqual(rows(model).first, ["ann", "ben"])
    }

    func testRequestOnlyFromApprovedOnlineComputer() {
        let model = model { _, _ in XCTFail("Unexpected manual launch") }
        let pc = Peer(id: "studio", name: "studio", ip: "100.64.0.8", online: true, nodeID: "node1")
        model.update(Tailscale(isRunning: true, peers: [pc]), ports: [])
        XCTAssertNil(model.requestingPC)
        model.allowedPC = "node1"
        XCTAssertEqual(model.requestingPC, pc)
        XCTAssertFalse(model.acceptRequest(from: "100.64.0.9", owner: UUID()))
        XCTAssertFalse(model.acceptRequest(from: pc.ip, owner: UUID())) // No helper
        model.role = .rekordbox
        XCTAssertNil(model.requestingPC)
        model.role = .decks
        model.update(Tailscale(isRunning: false, peers: []), ports: [])
        XCTAssertNil(model.requestingPC)
        let replacement = Peer(id: pc.id, name: pc.name, ip: pc.ip, online: true, nodeID: "node2")
        model.update(Tailscale(isRunning: true, peers: [replacement]), ports: [])
        XCTAssertNil(model.requestingPC)
    }

    func testApprovedRequestStartsOnlyItsOwnSession() {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let helper = OutdatedHelper()
        helper.helperState = .ready
        let listener = NSXPCListener.anonymous()
        let bridge = Bridge(helper: { NSXPCConnection(listenerEndpoint: listener.endpoint) }) { _, _ in
            XCTFail("A remote request should never ask for a password")
        }
        let pc = Peer(id: "pc", name: "pc", ip: "100.64.0.8", online: true, nodeID: "node")
        let model = AppModel(bridge: bridge, defaults: defaults, peers: Self.peers("ann-mac") + [pc])
        model.role = .decks
        model.peerID = "ann"
        model.otherPeerID = "ben"
        model.port = "en7"
        model.launcher = helper
        model.allowedPC = "node"
        let owner = UUID()
        XCTAssertTrue(model.acceptRequest(from: pc.ip, owner: owner))
        XCTAssertEqual(bridge.settings?.peerIP, pc.ip)
        XCTAssertNil(bridge.settings?.otherIP)
        XCTAssertEqual(bridge.settings?.port, "en7")
        model.stopRequest(UUID())
        XCTAssertTrue(bridge.phase.isActive)
        model.stopRequest(owner)
        XCTAssertEqual(bridge.phase, .off)
        XCTAssertEqual(model.peerID, "ann")
        XCTAssertEqual(model.otherPeerID, "ben")
        model.role = .rekordbox
        XCTAssertNil(model.permittedNode)
        model.permittedNode = "node"
        let secondOwner = UUID()
        XCTAssertTrue(model.acceptRequest(from: pc.ip, owner: secondOwner))
        XCTAssertEqual(bridge.settings?.arguments(), ["rekordbox", "--from-computer", pc.ip])
        model.stopRequest(secondOwner)
        model.deckID = "node"
        XCTAssertEqual(model.settings?.allowedPeerIP, pc.ip)
        model.update(Tailscale(isRunning: true, peers: []), ports: [])
        XCTAssertNil(model.settings)
        listener.invalidate()
    }
    func testRequestCannotInterruptManualConnection() {
        let model = linkedModel()
        let pc = Peer(id: "pc", name: "pc", ip: "100.64.0.8", online: true, nodeID: "node")
        model.update(Tailscale(isRunning: true, peers: [pc]), ports: [])
        model.allowedPC = "node"
        let id = UUID()
        XCTAssertFalse(model.acceptRequest(from: pc.ip, owner: id))
        model.stopRequest(id)
        XCTAssertEqual(model.bridge.settings?.peerIP, "100.64.0.1")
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
