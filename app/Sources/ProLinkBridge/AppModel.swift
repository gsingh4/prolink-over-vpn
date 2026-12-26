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
            defaults.set(peerID, forKey: "peerID")
            if let peer = peers.first(where: { $0.id == peerID }) { remember(peer) }
            if otherPeerID == peerID { otherPeerID = nil }
        }
    }
    /// A second rekordbox computer, for sharing the decks.
    @Published var otherPeerID: String? { didSet { defaults.set(otherPeerID, forKey: "otherPeerID") } }
    @Published var port: String? { didSet { defaults.set(port, forKey: "port") } }
    @Published var readsAhead: Bool { didSet { defaults.set(readsAhead, forKey: "readsAhead") } }
    @Published private(set) var peers: [Peer] = []
    @Published private(set) var ports: [EthernetPort] = []
    @Published private(set) var tailscaleIsOff = false
    @Published private(set) var loginItemError: String?
    /// The computers at the other end while their links are up, and how Tailscale reaches them.
    private var linkedIPs: [String] = []
    private var routes: [String: Route] = [:]
    private var routeTimer: Timer?
    private var linkChanges: AnyCancellable?
    /// What the running bridge was started with.
    @Published private(set) var usedSettings: BridgeSettings?

    init(bridge: Bridge, defaults: UserDefaults = .standard, peers: [Peer] = [], ports: [EthernetPort] = [],
         routes: [String: Route] = [:], history: SetHistory = SetHistory(file: nil), playlist: Playlist? = nil) {
        self.bridge = bridge
        self.history = history
        self.playlist = playlist
        self.defaults = defaults
        readsAhead = defaults.bool(forKey: "readsAhead")
        self.peers = peers
        self.ports = ports
        self.routes = routes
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
        bridge.onStatus = { [weak self] in
            self?.history.update($0, role: self?.usedSettings?.role)
            self?.sendPlaylist()
        }
        bridgeChanges = bridge.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
        linkChanges = bridge.$phase.dropFirst().map { phase -> [String] in
            guard case .running(let status) = phase, status.up else { return [] }
            return status.links.isEmpty ? [status.peer].compactMap { $0 } : status.links.filter(\.up).map(\.ip)
        }.removeDuplicates().sink { [weak self] in self?.follow($0) }
    }

    private func follow(_ ips: [String]) {
        linkedIPs = ips
        routes = routes.filter { ips.contains($0.key) }
        routeTimer?.invalidate()
        guard !ips.isEmpty else { return }
        findRoute()
        routeTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.findRoute() }
    }

    var peer: Peer? { peers.first { $0.id == peerID } }
    var otherPeer: Peer? { peers.first { $0.id == otherPeerID } }

    /// The rekordbox computers by address, if there are two.
    private var names: [String: String] {
        guard let peer, let otherPeer, role == .decks else { return [:] }
        return [peer.ip: peer.name, otherPeer.ip: otherPeer.name]
    }

    /// The settings to connect with, or nil until the user has made their choices.
    var settings: BridgeSettings? {
        switch role {
        case .none: return nil
        case .rekordbox: return BridgeSettings(role: .rekordbox)
        case .decks: return peer.map { BridgeSettings(role: .decks, peerIP: $0.ip, otherIP: otherPeer?.ip, port: port, readsAhead: readsAhead) }
        }
    }

    var phase: Phase {
        bridge.phase == .off && settings == nil ? .needsSetup : bridge.phase
    }

    var summary: Summary { Summary(phase: phase, role: usedSettings?.role ?? role, peer: peer?.name, names: names,
                                         asksPassword: bridge.asksPassword) }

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
    var preparesTracks: Bool { usedSettings?.readsAhead ?? readsAhead }

    /// The playlist to have ready before a set.
    @Published private(set) var playlist: Playlist?
    private var hasSentPlaylist = false

    var missingTracks: [String] {
        let missing = Set(status?.preparation?.missing ?? [])
        return playlist?.tracks.filter { missing.contains($0.path) }.map(\.name) ?? []
    }

    func prepare(_ playlist: Playlist?) {
        self.playlist = playlist
        hasSentPlaylist = false
        if playlist == nil { bridge.send(.prepare([])) } else if status != nil { sendPlaylist() }
    }

    func removePreparedTracks() {
        playlist = nil
        bridge.send(.removePrepared)
    }

    /// Once for each connection.
    private func sendPlaylist() {
        guard let playlist, !hasSentPlaylist else { return }
        hasSentPlaylist = true
        bridge.send(.prepare(playlist.tracks.map(\.path)))
    }

    /// How the link is doing, while there is one.
    var link: LinkQuality? {
        guard case .running(let status) = phase, status.up else { return nil }
        if !status.links.isEmpty { return LinkQuality(status.links, names: names, routes: routes) }
        return LinkQuality(status, route: status.peer.flatMap { routes[$0] })
    }

    var needsReconnect: Bool { phase.isActive && usedSettings != nil && settings != usedSettings }

    /// Changes how the bridge starts. Nil in the gallery.
    var launcher: AdminLauncher? { didSet { findHelper() } }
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

    func connect() {
        guard !phase.isActive, !isChangingHelper else { return }
        findHelper()
        // After an update of the app, the helper needs one too. That takes a password once.
        guard helperState == .outdated else { return start() }
        setHelper(installed: true) { [weak self] in
            switch $0 {
            case .started: self?.start()
            case .cancelled: break
            case .failed(let message): self?.bridge.fail("Can't update what connects without a password. \(message)")
            }
        }
    }

    private func start() {
        guard let settings else { return }
        usedSettings = settings
        hasSentPlaylist = false
        history.start()
        bridge.connect(settings)
    }

    /// Asks Tailscale here, because it may not answer the bridge, which runs as root.
    private func findRoute() {
        let ips = linkedIPs
        guard !ips.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            let tailscale = Tailscale.current(), routes = Dictionary(ips.map { ($0, tailscale?.route(to: $0)) }) { $1 }.compactMapValues { $0 }
            DispatchQueue.main.async {
                guard ips == self.linkedIPs, routes != self.routes else { return } // They may have changed meanwhile.
                self.objectWillChange.send()
                self.routes = routes
            }
        }
    }

    func disconnect() {
        bridge.disconnect()
        history.save()
        usedSettings = nil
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

    private func update(_ tailscale: Tailscale?, ports: [EthernetPort]) {
        tailscaleIsOff = tailscale?.isRunning != true
        self.ports = ports
        guard var found = tailscale?.peers, !found.isEmpty else { return }
        // Keep the chosen computer in the list even if Tailscale stops listing it.
        for peer in [peer, otherPeer].compactMap({ $0 }) where !found.contains(where: { $0.id == peer.id }) { found.append(peer) }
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
