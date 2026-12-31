import AppKit
import BridgeCore
import BridgeKit
import Combine
import ServiceManagement

/// The user's choices, plus the bridge they apply to.
final class AppModel: ObservableObject {
    let bridge: Bridge
    let history: SetHistory
    private let defaults: UserDefaults
    private var bridgeChanges: AnyCancellable?

    @Published var role: Role? { didSet { defaults.set(role?.rawValue, forKey: "role") } }
    @Published var peerID: String? {
        didSet {
            picked = nil
            defaults.set(peerID, forKey: "peerID")
            if let peer = peers.first(where: { $0.id == peerID }) { remember(peer) }
            if otherPeerID == peerID { otherPeerID = nil }
        }
    }
    /// A second rekordbox computer, for sharing the decks.
    @Published var otherPeerID: String? {
        didSet {
            picked = nil
            defaults.set(otherPeerID, forKey: "otherPeerID")
        }
    }
    /// The one computer picked in the menu, for only this connection, while two are saved.
    private var picked: Peer?
    /// Computers left out of the menu. Has these and not the shown ones, so that new computers show up.
    @Published private(set) var hiddenPeerIDs: Set<String> { didSet { defaults.set(hiddenPeerIDs.sorted(), forKey: "hiddenPeerIDs") } }
    @Published var port: String? { didSet { defaults.set(port, forKey: "port") } }
    @Published var readsAhead: Bool { didSet { defaults.set(readsAhead, forKey: "readsAhead") } }
    @Published private(set) var peers: [Peer] = []
    @Published private(set) var ports: [EthernetPort] = []
    @Published private(set) var tailscaleIsOff = false
    @Published private(set) var localIP: String?
    @Published var allowedPC: String? {
        didSet { defaults.set(allowedPC, forKey: "allowedPC") }
    }
    @Published var allowedDeck: String? {
        didSet { defaults.set(allowedDeck, forKey: "allowedDeck") }
    }
    @Published var deckID: String? {
        didSet { defaults.set(deckID, forKey: "deckID") }
    }
    var deck: Peer? { deckID.flatMap { id in peers.first { $0.nodeID == id && $0.online } } }
    var permittedNode: String? {
        get { role == .decks ? allowedPC : allowedDeck }
        set {
            if role == .decks { allowedPC = newValue } else { allowedDeck = newValue }
        }
    }
    @Published var requestError: String?
    @Published var invitationNotice: String?
    private(set) var sessionID = UUID()
    private(set) var requestOwner: UUID?
    @Published private(set) var loginItemError: String?

    init(bridge: Bridge, defaults: UserDefaults = .standard, peers: [Peer] = [], ports: [EthernetPort] = [],
         history: SetHistory = SetHistory(file: nil)) {
        self.bridge = bridge
        self.history = history
        self.defaults = defaults
        deckID = defaults.string(forKey: "deckID")
        allowedDeck = defaults.string(forKey: "allowedDeck")
        allowedPC = defaults.string(forKey: "allowedPC")
        readsAhead = defaults.bool(forKey: "readsAhead")
        hiddenPeerIDs = Set(defaults.stringArray(forKey: "hiddenPeerIDs") ?? [])
        self.peers = peers
        self.ports = ports
        role = defaults.string(forKey: "role").flatMap(Role.init)
        peerID = defaults.string(forKey: "peerID")
        otherPeerID = defaults.string(forKey: "otherPeerID")
        port = defaults.string(forKey: "port")
        if self.peers.isEmpty, let id = peerID, let ip = defaults.string(forKey: "peerIP") {
            self.peers = [Peer(id: id, name: defaults.string(forKey: "peerName") ?? id, ip: ip, online: false)]
        }
        if let id = otherPeerID, !self.peers.contains(where: { $0.id == id }), let ip = defaults.string(forKey: "otherPeerIP") {
            self.peers.append(Peer(id: id, name: defaults.string(forKey: "otherPeerName") ?? id, ip: ip, online: false))
        }
        bridge.onStatus = { [weak self] in self?.history.update($0, role: self?.bridge.settings?.role) }
        bridgeChanges = bridge.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
    }

    var peer: Peer? { peers.first { $0.id == peerID } }
    var otherPeer: Peer? { peers.first { $0.id == otherPeerID } }

    /// Resolve explicit permission against the current Tailscale inventory.
    /// Never authorize by a saved display name or a remembered offline IP.
    var requestingPC: Peer? {
        guard role != nil, !tailscaleIsOff, let permittedNode, !permittedNode.isEmpty else { return nil }
        return peers.first { $0.nodeID == permittedNode && $0.online }
    }

    func acceptRequest(from ip: String, owner: UUID) -> Bool {
        guard let pc = requestingPC, pc.ip == ip, !phase.isActive, !isChangingHelper,
              let role else { return false }
        let requested = role == .decks ? settings(pc, nil) : BridgeSettings(role: .rekordbox, allowedPeerIP: ip)
        guard let connection = requested else { return false }
        findHelper()
        guard helperState == .ready else { return false }
        picked = pc
        start(connection, owner: owner)
        return phase.isActive
    }

    func stopRequest(_ owner: UUID) {
        guard requestOwner == owner else { return }
        disconnect()
    }

    /// Whether the menu offers computers to connect to. Not during a connection, because switching would stop the music.
    var offersComputers: Bool { role == .decks && !phase.isActive }

    /// The rows of computers in the menu, each with the ones it connects to: first both
    /// choices if there are two, then every computer on its own. Only has computers that
    /// are online and not hidden.
    var computersToConnect: [[Peer]] {
        guard offersComputers, !tailscaleIsOff else { return [] } // Then it isn't known who is online.
        let shown = peers.filter { $0.online && showsInMenu($0) }
        let single = (shown.filter { $0.id == peerID } + shown.filter { $0.id != peerID }).map { [$0] }
        guard let peer, let otherPeer, shown.contains(peer), shown.contains(otherPeer) else { return single }
        return [[peer, otherPeer]] + single
    }

    /// Why there are no computers in the menu.
    var noComputersReason: String {
        if tailscaleIsOff { return "Tailscale is off" }
        return peers.contains(where: \.online) ? "Online computers are hidden in Settings" : "No computers online"
    }

    func showsInMenu(_ peer: Peer) -> Bool { !hiddenPeerIDs.contains(peer.id) }

    func setShowsInMenu(_ shows: Bool, _ peer: Peer) {
        if shows { hiddenPeerIDs.remove(peer.id) } else { hiddenPeerIDs.insert(peer.id) }
    }

    /// The choices for the next connection, or nil until the user has made them.
    var settings: BridgeSettings? { settings(peer, otherPeer) }

    /// The choices, but for the computer picked in the menu if there is one.
    private var settingsWithPicked: BridgeSettings? { picked.map { settings($0, nil) } ?? settings }

    private func settings(_ peer: Peer?, _ otherPeer: Peer?) -> BridgeSettings? {
        switch role {
        case .none: return nil
        case .rekordbox:
            if deckID != nil && deck == nil { return nil }
            return BridgeSettings(role: .rekordbox, allowedPeerIP: deck?.ip)
        case .decks:
            guard let peer else { return nil }
            let names = Dictionary([peer, otherPeer].compactMap { $0 }.map { ($0.ip, $0.name) }) { name, _ in name }
            return BridgeSettings(role: .decks, peerIP: peer.ip, otherIP: otherPeer?.ip, names: names, port: port, readsAhead: readsAhead)
        }
    }

    /// What the app shows is about these: the connection's settings while there is one, and otherwise the choices.
    var shownSettings: BridgeSettings? { bridge.settings ?? settings }

    var phase: Phase {
        bridge.phase == .off && settings == nil ? .needsSetup : bridge.phase
    }

    var summary: Summary { Summary(phase: phase, settings: shownSettings, asksPassword: bridge.asksPassword) }

    /// The menu has no Connect button for the choices, so there it says to choose.
    var menuSummary: Summary {
        switch phase {
        case .off, .needsSetup: return offersComputers ? .chooseComputer : summary
        case .starting, .running, .failed: return summary
        }
    }

    var devices: [BridgeStatus.Device] {
        if case .running(let status) = phase { return status.devices.sorted { $0.name < $1.name } }
        return []
    }

    /// Players with a track loaded.
    var players: [BridgeStatus.Player] {
        if case .running(let status) = phase { return status.players }
        return []
    }

    /// What the running bridge last reported.
    var status: BridgeStatus? {
        if case .running(let status) = phase { return status }
        return nil
    }

    /// Whether the running bridge can prepare tracks, or the next one will.
    var preparesTracks: Bool { shownSettings?.readsAhead ?? readsAhead }

    var missingTracks: [String] {
        let missing = Set(status?.preparation?.missing ?? [])
        return bridge.playlist?.tracks.filter { missing.contains($0.path) }.map(\.name) ?? []
    }

    /// How the link is doing, while there is one.
    var link: LinkQuality? {
        guard case .running(let status) = phase, status.up else { return nil }
        return LinkQuality(status.links, names: shownSettings?.names ?? [:], routes: bridge.routes)
    }

    /// Whether the choices would start the bridge differently. A computer's new name doesn't.
    var needsReconnect: Bool { requestOwner == nil && (bridge.settings.map { $0.arguments() != settingsWithPicked?.arguments() } ?? false) }

    /// Changes how the bridge starts. Nil in the gallery.
    var launcher: HelperInstaller? { didSet { findHelper() } }
    @Published private(set) var helperState = Helper.State.missing
    @Published private(set) var isChangingHelper = false
    @Published private(set) var helperError: String?

    private func findHelper() {
        guard let launcher else { return }
        let state = launcher.helperState
        if state != helperState { helperState = state }
    }

    /// Installs or removes what starts the bridge without a password.
    func setHelper(installed: Bool, then next: @escaping (LaunchResult) -> Void = { _ in }) {
        guard let launcher, !isChangingHelper else { return }
        isChangingHelper = true
        helperError = nil
        let done: (LaunchResult) -> Void = { [weak self] result in
            guard let self else { return }
            self.isChangingHelper = false
            if case .failed(let message) = result { self.helperError = message }
            self.findHelper()
            next(result)
        }
        if installed { launcher.installHelper(done: done) } else { launcher.removeHelper(done: done) }
    }

    /// Connects with the choices.
    func connect() { connect(picked: nil) }

    private func connect(picked: Peer?) {
        guard !phase.isActive, !isChangingHelper else { return }
        self.picked = picked
        guard let settings = settingsWithPicked else { return }
        findHelper()
        // After an update of the app, the helper needs one too. That takes a password once.
        // The choices can change meanwhile, but this connection is for the ones from now.
        guard helperState == .outdated else { return start(settings) }
        setHelper(installed: true) { [weak self] in
            switch $0 {
            case .started: self?.start(settings)
            case .cancelled: break
            case .failed(let message): self?.bridge.fail("Can't update what connects without a password. \(message)")
            }
        }
    }

    /// Connects to only these one or two rekordbox computers, and chooses them. But one
    /// on its own doesn't replace two that are saved.
    func connect(to ids: [String]) {
        let picked = ids.compactMap { id in peers.first { $0.id == id } }
        guard offersComputers, let first = picked.first, picked.count == ids.count else { return }
        if picked.count == 1, peer != nil, otherPeer != nil { return connect(picked: first) }
        peerID = first.id
        otherPeerID = picked.dropFirst().first?.id
        connect()
    }

    private func start(_ settings: BridgeSettings, owner: UUID? = nil) {
        sessionID = UUID()
        invitationNotice = nil
        requestOwner = owner
        history.start()
        bridge.connect(settings, requireHelper: owner != nil)
    }

    func disconnect() {
        requestOwner = nil
        invitationNotice = nil
        bridge.disconnect()
        history.save()
    }

    /// Looks up computers and ports, trying again for a while if Tailscale is
    /// still starting.
    func refresh(retries: Int = 5) {
        DispatchQueue.global(qos: .userInitiated).async {
            DispatchQueue.main.async { self.findHelper() }
            let tailscale = Tailscale.current(), ports = EthernetPort.all()
            DispatchQueue.main.async {
                self.update(tailscale, ports: ports)
                guard self.tailscaleIsOff, retries > 0 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { self.refresh(retries: retries - 1) }
            }
        }
    }

    func update(_ tailscale: Tailscale?, ports: [EthernetPort]) {
        tailscaleIsOff = tailscale?.isRunning != true
        localIP = tailscale?.localIP
        self.ports = ports
        guard let tailscale, tailscale.isRunning || !tailscale.peers.isEmpty else { return }
        var found = tailscale.peers
        // Keep the chosen computer in the list even if Tailscale stops listing it.
        for peer in [peer, otherPeer].compactMap({ $0 }) where !found.contains(where: { $0.id == peer.id }) {
            found.append(Peer(id: peer.id, name: peer.name, ip: peer.ip, online: false))
        }
        peers = found
        if let peer { remember(peer) }
        if let otherPeer {
            defaults.set(otherPeer.name, forKey: "otherPeerName")
            defaults.set(otherPeer.ip, forKey: "otherPeerIP")
        }
    }

    private func remember(_ peer: Peer) {
        defaults.set(peer.name, forKey: "peerName")
        defaults.set(peer.ip, forKey: "peerIP")
    }

    var opensAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            objectWillChange.send()
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                loginItemError = nil
            } catch {
                loginItemError = "macOS didn't allow this: \(error.localizedDescription)"
            }
        }
    }
}
