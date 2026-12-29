import Foundation

/// One end of the bridge: a reader thread for the network adapter, plus a loop
/// for the tunnel.
///
/// Mutable state belongs to the `state` queue. Threads do their blocking
/// outside it and enter it to handle what they got. Methods marked "On
/// `state`" must be called there.
public class BridgeSide {
    static let deviceTimeout: TimeInterval = 10

    struct SeenDevice {
        let device: BridgeStatus.Device
        let seen: TimeInterval
    }

    let state = DispatchQueue(label: "prolink-bridge.state")
    public var feed: StatusFeed? {
        didSet { feed?.onCommand = { [weak self] command in self?.state.async { self?.handle(command) } } }
    }
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var retryDelay: TimeInterval = 2
    var port: FramePort?
    var tunnel: Tunnel?
    private(set) var devices: [MAC: SeenDevice] = [:]
    var loads = LoadWatch()
    private var reportedFailure: LoadWatch.Failure?
    var players = PlayerWatch()
    private var reportedTracks: [Int: String] = [:]
    var standIn = StandIn()
    private var lostAt: TimeInterval?
    /// What is holding up the start.
    private(set) var waiting: BridgeStatus.Problem?
    private var failure: Error?
    private var stopping = false
    private var wasUp = false, hasConnected = false
    private var nextHello: TimeInterval = 0, nextStatus: TimeInterval = 0, nextReport: TimeInterval = 0

    /// Runs until `stop` is called, or something fails.
    public func run() throws {
        defer { cleanUp() }
        Log.write("ProLink bridge version \(Tunnel.version)")
        do {
            try start()
            try loop()
        } catch {
            // Taking the adapter away while stopping makes its reader fail.
            if !isStopping { throw error }
        }
    }

    /// Stops the loop and undoes changes to this Mac.
    public final func stop() {
        state.sync { stopping = true }
        cleanUp()
    }

    final var isStopping: Bool { state.sync { stopping } }

    // For each side to fill in.
    func start() throws {}
    func cleanUp() {} // More than once does no harm.
    func fromPort(_ frame: Bytes) {} // On `state`.
    func fromTunnel(_ frame: Bytes) {} // On `state`.
    func handle(_ command: BridgeCommand) {} // On `state`, from the app.
    func preparation() -> BridgeStatus.Preparation? { nil } // On `state`.
    /// Counts a message we repeated as heard, so the status shows what devices here see. On `state`.
    func coveredWith(_ frame: Bytes) {}
    func connected() {} // On `state`, the first time the tunnel comes up.
    func whileUp(now: TimeInterval) {} // On `state`, at least twice a second while the tunnel is up.
    /// How long to cover for the other side when the link drops. On `state`.
    var longestGap: TimeInterval { 60 }
    func extraReport() -> String? { nil } // On `state`, for the log every 30 seconds.
    /// What is stopping this from working, most important first. On `state`.
    func problems() -> [BridgeStatus.Problem] { [] }

    func startReader() {
        guard let port else { return }
        Thread.detachNewThread { [weak self] in
            do {
                while true {
                    let frames = try port.read()
                    guard let self, !self.isStopping else { return }
                    for frame in frames { self.state.sync { self.fromPort(frame) } }
                }
            } catch {
                self?.state.sync { self?.failure = error }
            }
        }
    }

    /// On `state`.
    func writePort(_ frame: Bytes) {
        try? port?.write(frame) // Fails if the cable is unplugged. Ethernet may drop frames.
    }

    /// Notes a device, and reports it if it's new or has a new address. On `state`.
    func announce(_ frame: Bytes, _ kind: BridgeStatus.Device.Kind, _ message: (_ name: String, _ ip: String) -> String) {
        guard let name = ProLink.name(frame), let udp = UDPPacket(frame), let mac = frame.source else { return }
        let now = clock(), known = devices[mac]
        let device = BridgeStatus.Device(name: name, ip: udp.source.description, kind: kind)
        devices[mac] = SeenDevice(device: device, seen: now)
        if known?.device != device || now - (known?.seen ?? now) > Self.deviceTimeout {
            Log.write(message(name, device.ip))
        }
    }

    /// Devices heard from recently. They all speak every 2 seconds. On `state`.
    func present(_ kind: BridgeStatus.Device.Kind? = nil) -> [BridgeStatus.Device] {
        let now = clock()
        return devices.values.filter { now - $0.seen <= Self.deviceTimeout }.map(\.device)
            .filter { kind == nil || $0.kind == kind }
    }

    /// Runs a step that may need something plugged in or switched on.
    ///
    /// In a terminal the error says so and the bridge stops. An app keeps it
    /// waiting instead, so nobody has to enter their password again.
    func whenReady<T>(_ step: () throws -> T) throws -> T {
        while true {
            do {
                let result = try step()
                state.sync { waiting = nil }
                return result
            } catch let error as BridgeError {
                guard feed != nil, let code = error.waitingFor else { throw error }
                state.sync {
                    if waiting?.code != code { Log.write(error.message) }
                    waiting = BridgeStatus.Problem(code, error.message)
                    report()
                }
                Thread.sleep(forTimeInterval: retryDelay)
            }
        }
    }

    /// On `state`.
    func status() -> BridgeStatus {
        let up = tunnel?.isUp ?? false, link = up ? tunnel : nil, now = clock()
        let isBridgingGap = !up && standIn.isActive
        return BridgeStatus(up: up, waiting: waiting != nil, isBridgingGap: isBridgingGap, isRepeating: standIn.isActive,
                            rtt: link?.roundTrip, loss: link?.meter.loss(now: now), speed: link?.meter.speed(now: now),
                            peer: link?.peer.map { "\($0.ip)" }, devices: present(),
                            players: up || isBridgingGap ? loadedPlayers() : [],
                            preparation: preparation(),
                            problems: waiting.map { [$0] } ?? (up ? problems() + loadProblems() : []))
    }

    /// Players that have a track. On `state`.
    func loadedPlayers() -> [BridgeStatus.Player] { players.current(now: clock()) }

    /// Learns from what the decks tell rekordbox. On `state`.
    func watchDeck(_ frame: Bytes) {
        loads.fromDeck(frame, now: clock())
        players.fromDeck(frame, now: clock())
    }

    /// Learns from what rekordbox tells the decks. On `state`.
    func watchRekordbox(_ frame: Bytes) {
        loads.fromRekordbox(frame, now: clock())
        players.fromRekordbox(frame)
    }

    private func loadFailure() -> LoadWatch.Failure? {
        loads.roundTrip = Double(tunnel?.roundTrip ?? 0) / 1000
        return loads.failure(now: clock())
    }

    /// Why a track isn't loading. On `state`.
    func loadProblems() -> [BridgeStatus.Problem] {
        guard let failure = loadFailure() else { return [] }
        let name = failure.name
        switch failure.reason {
        case .missingDrive:
            return [.init(.missingDrive, "a track didn't load: the drive \(name) isn't connected to the rekordbox computer",
                          name: name)]
        case .missingFile:
            return [.init(.missingFile, "a track didn't load: rekordbox can't find \(name). It was moved or deleted",
                          name: name)]
        case .blocked:
            return [.init(.blocked, "a track isn't loading: rekordbox can't open \(name). If its computer asks for "
                + "permission, allow it", name: name)]
        }
    }

    /// Tells the app, if there is one, how things stand. On `state`.
    func report() { feed?.send(.status(status())) }

    /// Covers for the other side while the link is down. On `state`.
    func bridgeGap() {
        guard !stopping, let tunnel else { return }
        for frame in standIn.due(now: clock(), silence: tunnel.silence, limit: longestGap) {
            writePort(frame)
            coveredWith(frame)
        }
        if standIn.isActive { loads.linkDropped() }
    }

    func loop() throws {
        guard let tunnel else { return }
        nextReport = clock() + 30
        let timer = DispatchSource.makeTimerSource(queue: state) // The loop is too slow for this when it's quiet.
        timer.schedule(deadline: .now(), repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.bridgeGap() }
        timer.resume()
        defer { timer.cancel() }
        while true {
            let isDone = try state.sync {
                if !stopping { try tick(tunnel) }
                return stopping
            }
            if isDone { return }
            guard let (data, sender) = tunnel.socket.receive() else { continue }
            state.sync {
                if let frame = tunnel.handle(data, from: sender) { fromTunnel(frame) }
            }
        }
    }

    /// Says in the log how Tailscale reaches the other computer.
    private func watchRoute() {
        Thread.detachNewThread { [weak self] in
            var known: Route?
            while let self, !self.isStopping {
                if let ip = self.state.sync(execute: { self.tunnel?.isUp == true ? self.tunnel?.peer?.ip : nil }),
                   let route = Tailscale.current()?.route(to: "\(ip)"), route != known {
                    known = route
                    Log.write(route == .direct ? "Tailscale connects the two computers directly"
                        : "Tailscale relays the traffic, so tracks may load more slowly")
                }
                Thread.sleep(forTimeInterval: 15) // It often starts relayed, then finds a direct way.
            }
        }
    }

    /// Whatever is due now. On `state`.
    private func tick(_ tunnel: Tunnel) throws {
        let now = clock()
        if let failure {
            throw BridgeError("The network adapter stopped working: \(failure.localizedDescription)")
        }
        if tunnel.isCaller, now >= nextHello {
            tunnel.hello()
            nextHello = now + 1
        }
        if tunnel.isUp != wasUp {
            wasUp.toggle()
            let peer = tunnel.peer.map { "\($0.ip)" } ?? ""
            if wasUp {
                Log.write("Connected to \(peer)" + (lostAt.map { " again after \(Int((now - $0).rounded())) s" } ?? ""))
            } else {
                lostAt = now - tunnel.silence
                Log.write("Lost the connection; retrying"
                    + (standIn.isActive ? ". Meanwhile, devices here still see the ones at the other end" : ""))
            }
            if wasUp, !hasConnected {
                hasConnected = true
                connected()
                if feed == nil { watchRoute() } // The app looks for itself.
            }
        }
        if wasUp { whileUp(now: now) }
        if now >= nextStatus {
            nextStatus = now + 1
            report()
            let failure = loadFailure()
            if failure != reportedFailure, wasUp { loadProblems().forEach { Log.write("WARNING: \($0.text)") } }
            reportedFailure = failure
            for player in players.current(now: now) where player.isPlaying && reportedTracks[player.number] != player.name {
                reportedTracks[player.number] = player.name
                Log.write("Player \(player.number) plays \(player.name)")
            }
        }
        if now >= nextReport {
            nextReport = now + 30
            guard wasUp else { return }
            Log.write((tunnel.roundTrip.map { "Round trip \($0) ms, " } ?? "")
                + (tunnel.meter.loss(now: now).map { String(format: "lost %.1f%%, ", $0 * 100) } ?? "")
                + "up to \(tunnel.meter.topSpeed(now: now) / 1000) KB/s, "
                + "sent \(tunnel.sent / 1000) KB, received \(tunnel.received / 1000) KB")
            if let extra = extraReport() { Log.write(extra) }
            for problem in problems() { Log.write("WARNING: \(problem.text)") }
        }
    }
}

/// The computer that runs rekordbox.
public final class RekordboxSide: BridgeSide {
    /// On `state`.
    var addressProblem: BridgeStatus.Problem?
    private var adapter: VirtualAdapter? { port as? VirtualAdapter }

    public override init() { super.init() }

    override func start() throws {
        let ip = try whenReady(Tailscale.ownAddress)
        tunnel = try Tunnel(bind: Endpoint(ip: ip, port: Tunnel.port))
        port = try MacVirtualAdapter()
        Log.write("Ready. Waiting for the decks side to connect to \(ip)")
    }

    override func cleanUp() { adapter?.close() }

    override func fromPort(_ frame: Bytes) {
        // Multicast and IPv6 never reach the decks, so don't upload them.
        guard [EtherType.ipv4, EtherType.arp].contains(frame.etherType), let destination = frame.destination,
              destination == .broadcast || !destination.isMulticast else { return }
        if let answer = standIn.answer(frame) { return writePort(answer) }
        let frame = ProLink.fillInMAC(frame)
        announce(frame, .rekordbox) { name, _ in "\(name) on this computer has joined the decks" }
        watchRekordbox(frame)
        tunnel?.send(frame)
    }

    override func fromTunnel(_ frame: Bytes) {
        standIn.heard(frame, now: clock())
        announceDeck(frame)
        watchDeck(frame)
        writePort(frame)
    }

    override func coveredWith(_ frame: Bytes) {
        announceDeck(frame)
        players.fromDeck(frame, now: clock())
    }

    private func announceDeck(_ frame: Bytes) { announce(frame, .deck) { "Found \($0) at \($1)" } }

    override func connected() {
        guard let adapter else { return }
        adapter.connect { [weak self] frame in self?.state.sync { self?.tunnel?.send(frame) } }
        startReader()
        Thread.detachNewThread { [weak self] in self?.watchAddress(of: adapter.name) }
    }

    /// Keeps track of our address, and of anything wrong with it.
    private func watchAddress(of interface: String) {
        let started = clock()
        var current: IPv4?
        while !isStopping {
            Thread.sleep(forTimeInterval: current == nil ? 2 : 30)
            let addresses = LocalAddress.all()
            let mine = addresses.first { $0.interface == interface && !$0.ip.description.hasPrefix("169.254.") }
            if let mine, mine.ip != current { Log.write("This computer is \(mine.ip) on the deck network") }
            current = mine?.ip
            let problem = Self.problem(with: mine, among: addresses, waited: clock() - started)
            state.sync { addressProblem = problem }
        }
    }

    static func problem(with mine: LocalAddress?, among addresses: [LocalAddress],
                        waited: TimeInterval) -> BridgeStatus.Problem? {
        if let clash = mine?.clash(in: addresses) {
            return .init(.clash, "\(clash.interface) here uses the same address range (\(clash.ip)/\(clash.prefix)), so "
                + "rekordbox may not reach the decks. Unplug the router from the decks' switch and restart the decks "
                + "side with --dhcp")
        }
        guard mine == nil, waited > 20 else { return nil }
        return .init(.noAddress, "no address from the deck network. If the decks' switch has no router, restart the "
            + "decks side with --dhcp")
    }

    override func problems() -> [BridgeStatus.Problem] {
        if let addressProblem { return [addressProblem] }
        if present(.deck).isEmpty {
            return [.init(.noDecks, "no decks found yet. Check that they're on and connected to the other computer")]
        }
        if present(.rekordbox).isEmpty {
            return [.init(.noRekordbox, "rekordbox hasn't joined. Open it in EXPORT mode, or restart it")]
        }
        return []
    }
}

/// The Mac wired to the decks.
public final class DecksSide: BridgeSide {
    public enum DHCPMode: String {
        /// Hand out addresses to the decks, or only if no router does.
        case on, auto
    }

    private let peerName: String, interface: String?, recordPath: String?
    private let mode: DHCPMode?
    private let probe = UInt32.random(in: 1 ... .max)
    private let routerFound = NSCondition()
    private var hasRouter = false // Under `routerFound`.
    // On `state`.
    var filter = DeckFilter()
    var dhcp: DHCPServer?
    private var recorder: Recorder?
    let readAhead: ReadAhead?
    /// For tests, which have no router.
    var routerAnswers: () -> Bool = { false }
    var routerCheckInterval: TimeInterval = 30

    public init(to peer: String, interface: String? = nil, dhcp: DHCPMode? = nil, record: String? = nil,
                readAhead: Bool = false) {
        peerName = peer
        self.interface = interface
        mode = dhcp
        recordPath = record
        self.readAhead = readAhead ? ReadAhead() : nil
        super.init()
        self.readAhead?.store = TrackStore()
        self.readAhead?.toDeck = { [weak self] frame in
            guard let self else { return }
            self.loads.fromRekordbox(frame, now: self.clock()) // It may be our own answer, which nothing else has seen.
            self.writePort(frame)
        }
        self.readAhead?.toRekordbox = { [weak self] frame in
            if UDPPacket(frame)?.sourcePort == ReadAhead.ownPort { self?.recorder?.add(frame) } // The rest already is.
            self?.tunnel?.send(frame)
        }
        routerAnswers = { [weak self] in self?.probeForRouter() ?? true }
    }

    override func start() throws {
        let ip = try whenReady(Tailscale.ownAddress), peer = try Tailscale.resolve(peerName)
        let device = try whenReady {
            try EthernetPort.forDecks(requested: interface, patience: feed == nil ? 10 : 1)
        }
        Log.write("Using \(device.name) (\(device.id)) for the decks")
        filter = DeckFilter(hostMACs: LocalAddress.hostMACs())
        tunnel = try Tunnel(bind: Endpoint(ip: ip, port: 0), peer: Endpoint(ip: peer, port: Tunnel.port))
        if let recordPath {
            recorder = try Recorder(path: recordPath)
            Log.write("Recording deck traffic to \(recordPath)")
        }
        if readAhead != nil { Log.write("Fetching tracks ahead of the decks (experimental)") }
        port = try BPFPort(device.id)
        startReader()
        try checkDHCP()
        Log.write("Connecting to \(peer)")
    }

    /// Looks for a DHCP server on the wire, so there is exactly one.
    func checkDHCP() throws {
        Log.write("Checking the deck network")
        if (0 ..< 4).contains(where: { _ in routerAnswers() }) {
            if mode == .on {
                throw BridgeError("A router is already handing out addresses on the deck network. Run without --dhcp.")
            }
            Log.write("A router hands out addresses on the deck network")
        } else if mode != nil {
            state.sync { dhcp = DHCPServer() }
            Thread.detachNewThread { [weak self] in self?.makeWayForRouter() }
            Log.write("Handing out 10.77.83.0/24 addresses. Turn the decks off and on so they pick one up")
        } else {
            Log.write("WARNING: nothing hands out addresses on the deck network. If the switch has no router, stop and "
                + "rerun with --dhcp")
        }
    }

    private func probeForRouter() -> Bool {
        let query = DHCP.query(.stable("prolink-bridge-probe"), transaction: probe, kind: DHCP.discover)
        state.sync { writePort(query) }
        let deadline = Date().addingTimeInterval(1.5)
        routerFound.lock()
        defer { routerFound.unlock() }
        while !hasRouter, routerFound.wait(until: deadline) {}
        return hasRouter
    }

    /// Stops handing out addresses if a router gets plugged in later.
    private func makeWayForRouter() {
        while !routerAnswers() {
            Thread.sleep(forTimeInterval: routerCheckInterval)
            if isStopping { return }
        }
        state.sync { dhcp = nil }
        Log.write("A router was connected to the deck network, so it hands out the addresses now. Turn the decks off "
            + "and on")
    }

    override func fromPort(_ frame: Bytes) {
        recorder?.add(frame)
        if let udp = UDPPacket(frame), DHCP.isReply(udp), DHCP.transaction(udp) == probe {
            routerFound.lock()
            hasRouter = true
            routerFound.broadcast()
            routerFound.unlock()
            return
        }
        if let dhcp, let source = frame.source, !filter.hostMACs.contains(source), let reply = dhcp.answer(frame) {
            writePort(reply)
            return
        }
        guard let frame = filter.fromWire(frame) else { return }
        if let answer = standIn.answer(frame) { return writePort(answer) }
        announce(frame, .deck) { "Found \($0) at \($1)" }
        watchDeck(frame)
        if let readAhead { readAhead.fromDeck(frame, now: clock()) } else { tunnel?.send(frame) }
    }

    override func fromTunnel(_ frame: Bytes) {
        recorder?.add(frame)
        guard filter.allowsFromTunnel(frame) else { return }
        if let dhcp, DHCP.isQuery(UDPPacket(frame)) {
            if let reply = dhcp.answer(frame) { tunnel?.send(reply) }
            return
        }
        standIn.heard(frame, now: clock())
        announceRekordbox(frame)
        watchRekordbox(frame)
        if let readAhead { readAhead.fromRekordbox(frame, now: clock()) } else { writePort(frame) }
    }

    override func coveredWith(_ frame: Bytes) { announceRekordbox(frame) }

    private func announceRekordbox(_ frame: Bytes) {
        announce(frame, .rekordbox) { "\($0) is on the deck network at \($1)" }
    }

    /// Not while the tunnel is down, when requests would run out of retries.
    override func whileUp(now: TimeInterval) {
        guard let readAhead, (tunnel?.silence ?? 0) < StandIn.patience else { return }
        readAhead.keep(players.current(now: now).filter(\.isFromRekordbox).map(\.track))
        readAhead.tick(now: now)
    }

    override func preparation() -> BridgeStatus.Preparation? { readAhead?.preparation }

    override func handle(_ command: BridgeCommand) {
        guard let readAhead else { return }
        switch command {
        case .prepare(let paths):
            readAhead.prepare(paths)
            Log.write(paths.isEmpty ? "Stopped preparing tracks" : "Preparing \(paths.count) tracks")
        case .removePrepared:
            readAhead.prepare([])
            readAhead.store?.removeAll()
            Log.write("Removed the prepared tracks from this Mac")
        }
    }

    /// As long as it takes, if there is a track that can play from here.
    override var longestGap: TimeInterval { loadedPlayers().contains { $0.fetched ?? 0 > 0 } ? 900 : super.longestGap }

    override func loadedPlayers() -> [BridgeStatus.Player] {
        super.loadedPlayers().map { player in
            var player = player
            player.fetched = player.isFromRekordbox ? readAhead?.progress(of: player.track) : nil
            return player
        }
    }

    override func extraReport() -> String? { readAhead?.report() }

    override func problems() -> [BridgeStatus.Problem] {
        if let theirs = tunnel?.peerVersion, theirs != Tunnel.version {
            return [.init(.version, "the other computer runs version \(theirs) of the bridge, but this one runs version "
                + "\(Tunnel.version). Install this one there and restart it")]
        }
        let decks = present(.deck)
        var found: [BridgeStatus.Problem] = decks.compactMap { deck in
            guard dhcp != nil, let ip = IPv4(deck.ip), !DHCPServer.network.contains(ip) else { return nil }
            return .init(.oldAddress, "\(deck.name) still has its old address (\(deck.ip)), so rekordbox can't see it. "
                + "Leave this running and turn it off and on", name: deck.name)
        }
        if decks.isEmpty { found.append(.init(.noDecks, "no decks found. Check the cable and that they're on")) }
        if found.isEmpty, present(.rekordbox).isEmpty {
            found.append(.init(.noRekordbox, "rekordbox hasn't joined. On the other computer, open it in EXPORT mode, "
                + "or restart it"))
        }
        return found
    }
}
