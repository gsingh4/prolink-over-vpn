import Foundation

/// One end of the bridge: a reader thread for the network adapter, plus a loop
/// for the tunnel.
///
/// Make one, `run` it on a thread of its own, and `stop` it from another. It
/// gets everything it needs from its `Surroundings`, in the right order.
///
/// Mutable state belongs to the `state` queue. Threads do their blocking
/// outside it and enter it to handle what they got. Methods marked "On
/// `state`" must be called there.
public class BridgeSide {
    static let deviceTimeout: TimeInterval = 10

    /// The way to one other computer. The decks side can have several.
    final class Link {
        let tunnel: Tunnel
        var standIn = StandIn()
        fileprivate var wasUp = false
        fileprivate var lostAt: TimeInterval?
        fileprivate var nextHello: TimeInterval = 0

        init(_ tunnel: Tunnel) { self.tunnel = tunnel }

        /// The other computer's address, or empty if it hasn't called yet.
        var ip: String { tunnel.peer.map { "\($0.ip)" } ?? "" }
        /// Whether the other computer said something just now.
        var isTalking: Bool { tunnel.silence < StandIn.patience }
        fileprivate var isBridgingGap: Bool { !tunnel.isUp && standIn.isActive }
    }

    struct SeenDevice {
        let device: BridgeStatus.Device
        let seen: TimeInterval
    }

    let state = DispatchQueue(label: "prolink-bridge.state")
    let surroundings: Surroundings
    /// To the app that started this, if one did.
    let feed: StatusFeed?
    var clock: () -> TimeInterval { surroundings.clock }
    // Set once, by `start`.
    private(set) var port: FramePort?
    private(set) var links: [Link] = []
    private(set) var devices: [MAC: SeenDevice] = [:]
    /// On `state`, like everything in it.
    let conversation: Conversation
    private var reportedFailure: LoadWatch.Failure?
    private var reportedTracks: [Int: String] = [:]
    /// What is holding up the start.
    private(set) var waiting: BridgeStatus.Problem?
    private var failure: Error?
    fileprivate var stopping = false
    private var hasConnected = false
    private var nextStatus: TimeInterval = 0, nextReport: TimeInterval = 0

    init(_ conversation: Conversation = Conversation(), feed: StatusFeed?, in surroundings: Surroundings) {
        self.conversation = conversation
        self.feed = feed
        self.surroundings = surroundings
        feed?.onCommand = { [weak self] command in self?.state.async { self?.handle(command) } }
        conversation.clock = surroundings.clock
        conversation.isReachable = { [weak self] in self?.isReachable($0) ?? false }
        conversation.computers = { [weak self] in max(self?.links.count ?? 1, 1) }
    }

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
    func start() throws {} // Gets `links` and `port`, and starts reading when it's time to.
    func cleanUp() {} // More than once does no harm.
    func fromPort(_ frame: Bytes) {} // On `state`.
    func fromTunnel(_ frame: Bytes, _ link: Link) {} // On `state`.
    /// Whether a rekordbox has joined at the other end of a link. On `state`.
    func hasRekordbox(_ link: Link) -> Bool { true }
    func handle(_ command: BridgeCommand) {} // On `state`, from the app.
    func preparation() -> BridgeStatus.Preparation? { nil } // On `state`.
    /// Counts a message we repeated as heard, so the status shows what devices here see. On `state`.
    func coveredWith(_ frame: Bytes) {}
    func connected() {} // On `state`, the first time the tunnel comes up.
    func whileUp() {} // On `state`, at least twice a second while the tunnel is up.
    /// How long to cover for the other side when the link drops. On `state`.
    var longestGap: TimeInterval { 60 }
    func extraReport() -> String? { nil } // On `state`, for the log every 30 seconds.
    /// What is stopping this from working, most important first. On `state`.
    func problems() -> [BridgeStatus.Problem] { [] }

    /// Uses what `start` found.
    final func use(_ port: FramePort, _ tunnels: [Tunnel]) {
        state.sync { (self.port, links) = (port, tunnels.map(Link.init)) }
    }

    final func startReader() {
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
            if isStopping { throw CancellationError() }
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
                Thread.sleep(forTimeInterval: surroundings.retryDelay)
            }
        }
    }

    /// On `state`.
    func status() -> BridgeStatus {
        let now = clock()
        var status = BridgeStatus(links: links.map { link in
            let tunnel = link.tunnel, up = tunnel.isUp
            return .init(ip: link.ip, up: up, isBridgingGap: link.isBridgingGap, isRepeating: link.standIn.isActive,
                         hasRekordbox: hasRekordbox(link), rtt: up ? tunnel.roundTrip : nil,
                         loss: up ? tunnel.meter.loss(now: now) : nil, speed: up ? tunnel.meter.speed(now: now) : nil)
        }, waiting: waiting != nil, devices: present(), preparation: preparation())
        if status.up || status.isBridgingGap { status.players = conversation.players }
        status.problems = waiting.map { [$0] } ?? (status.up ? problems() + loadProblems() : [])
        return status
    }

    private func loadFailure() -> LoadWatch.Failure? {
        let trips = links.filter(\.tunnel.isUp).compactMap(\.tunnel.roundTrip)
        return conversation.failure(roundTrip: Double(trips.max() ?? 0) / 1000)
    }

    /// Why a track isn't loading. On `state`.
    func loadProblems() -> [BridgeStatus.Problem] {
        guard let failure = loadFailure() else { return [] }
        let name = failure.name, computer = computer(of: failure.server)
        switch failure.reason {
        case .missingDrive:
            return [.init(.missingDrive, "a track didn't load: the drive \(name) isn't connected to the rekordbox computer",
                          name: name, computer: computer)]
        case .missingFile:
            return [.init(.missingFile, "a track didn't load: rekordbox can't find \(name). It was moved or deleted",
                          name: name, computer: computer)]
        case .blocked:
            return [.init(.blocked, "a track isn't loading: rekordbox can't open \(name). If its computer asks for "
                + "permission, allow it", name: name, computer: computer)]
        }
    }

    private func warn(_ problem: BridgeStatus.Problem) {
        Log.write("WARNING: " + (links.count > 1 ? problem.computer.map { "\($0): " } ?? "" : "") + problem.text)
    }

    /// Tells the app, if there is one, how things stand. On `state`.
    func report() { feed?.send(.status(status())) }

    /// Covers for the other side while the link is down. On `state`.
    func bridgeGap() {
        guard !stopping else { return }
        for link in links {
            for frame in link.standIn.due(now: clock(), silence: link.tunnel.silence, limit: longestGap) {
                writePort(frame)
                coveredWith(frame)
            }
        }
        if links.contains(where: \.standIn.isActive) { conversation.linkDropped() }
    }

    /// Whether the rekordbox with this address can answer now. On `state`.
    func isReachable(_ server: IPv4) -> Bool { links.contains(where: \.isTalking) }

    /// The Tailscale address of the computer whose rekordbox has this address, if it's known. On `state`.
    func computer(of server: IPv4) -> String? { nil }

    /// The answer to an ARP request, if a link is down and its devices can't. On `state`.
    func standInAnswer(_ frame: Bytes) -> Bytes? { links.lazy.compactMap { $0.standIn.answer(frame) }.first }

    /// Handles whatever comes from one of the other computers.
    private func receive(_ link: Link) {
        guard let (data, sender) = link.tunnel.socket.receive() else { return }
        state.sync {
            if !stopping, let frame = link.tunnel.handle(data, from: sender) { fromTunnel(frame, link) }
        }
    }

    func loop() throws {
        guard let first = links.first else { return }
        nextReport = clock() + 30
        let timer = DispatchSource.makeTimerSource(queue: state) // The loop is too slow for this when it's quiet.
        timer.schedule(deadline: .now(), repeating: 0.1)
        timer.setEventHandler { [weak self] in self?.bridgeGap() }
        timer.resume()
        defer { timer.cancel() }
        for link in links.dropFirst() {
            Thread.detachNewThread { [weak self] in
                while let self, !self.isStopping { self.receive(link) }
            }
        }
        while true {
            let isDone = try state.sync {
                if !stopping { try tick() }
                return stopping
            }
            if isDone { return }
            receive(first)
        }
    }

    /// Says in the log how Tailscale reaches the other computers.
    private func watchRoute() {
        Thread.detachNewThread { [weak self] in
            var known: [IPv4: Route] = [:]
            while let self, !self.isStopping {
                let (count, peers) = self.state.sync {
                    (self.links.count, self.links.map(\.tunnel).filter(\.isUp).compactMap { $0.peer?.ip })
                }
                let tailscale = peers.isEmpty ? nil : self.surroundings.tailscale()
                for ip in peers {
                    guard let route = tailscale?.route(to: "\(ip)"), route != known[ip] else { continue }
                    known[ip] = route
                    Log.write((count > 1 ? "\(ip): " : "") + (route == .direct ? "Tailscale connects the two computers directly"
                        : "Tailscale relays the traffic, so tracks may load more slowly"))
                }
                Thread.sleep(forTimeInterval: 15) // It often starts relayed, then finds a direct way.
            }
        }
    }

    /// Whatever is due now. On `state`.
    private func tick() throws {
        let now = clock()
        if let failure {
            throw BridgeError("The network adapter stopped working: \(failure.localizedDescription)")
        }
        for link in links { check(link, now: now) }
        let isUp = links.contains(where: \.wasUp)
        if isUp { whileUp() }
        if now >= nextStatus {
            nextStatus = now + 1
            report()
            let failure = loadFailure()
            if failure != reportedFailure, isUp { loadProblems().forEach(warn) }
            reportedFailure = failure
            for player in conversation.players where player.isPlaying && reportedTracks[player.number] != player.name {
                reportedTracks[player.number] = player.name
                Log.write("Player \(player.number) plays \(player.name)")
            }
        }
        if now >= nextReport {
            nextReport = now + 30
            guard isUp else { return }
            for link in links where link.wasUp {
                let tunnel = link.tunnel, peer = links.count > 1 ? "\(link.ip): " : ""
                Log.write(peer + (tunnel.roundTrip.map { "Round trip \($0) ms, " } ?? "")
                    + (tunnel.meter.loss(now: now).map { String(format: "lost %.1f%%, ", $0 * 100) } ?? "")
                    + "up to \(tunnel.meter.topSpeed(now: now) / 1000) KB/s, "
                    + "sent \(tunnel.sent / 1000) KB, received \(tunnel.received / 1000) KB")
            }
            if let extra = extraReport() { Log.write(extra) }
            problems().forEach(warn)
        }
    }

    /// Keeps a tunnel going, and notes when it comes up or goes down.
    private func check(_ link: Link, now: TimeInterval) {
        let tunnel = link.tunnel
        if tunnel.isCaller, now >= link.nextHello {
            tunnel.hello()
            link.nextHello = now + 1
        }
        guard tunnel.isUp != link.wasUp else { return }
        link.wasUp.toggle()
        guard link.wasUp else {
            link.lostAt = now - tunnel.silence
            return Log.write("Lost the connection" + (links.count > 1 ? " to \(link.ip)" : "") + "; retrying"
                + (link.standIn.isActive ? ". Meanwhile, devices here still see the ones at the other end" : ""))
        }
        Log.write("Connected to \(link.ip)" + (link.lostAt.map { " again after \(Int((now - $0).rounded())) s" } ?? ""))
        guard !hasConnected else { return }
        hasConnected = true
        connected()
        if feed == nil { watchRoute() } // The app looks for itself.
    }
}

/// The computer that runs rekordbox.
public final class RekordboxSide: BridgeSide {
    /// On `state`.
    var addressProblem: BridgeStatus.Problem?
    private var adapter: VirtualAdapter? { port as? VirtualAdapter }

    public convenience init(feed: StatusFeed? = nil) { self.init(feed: feed, in: Surroundings()) }

    init(feed: StatusFeed? = nil, in surroundings: Surroundings) {
        super.init(feed: feed, in: surroundings)
        conversation.toDeck = { [weak self] in self?.links.first?.tunnel.send($0) }
        conversation.toRekordbox = { [weak self] in self?.writePort($0) }
    }

    override func start() throws {
        let ip = try whenReady(surroundings.ownAddress), tunnel = try surroundings.listen(ip)
        use(try surroundings.makeAdapter(), [tunnel])
        Log.write("Ready. Waiting for the decks side to connect to \(ip)")
    }

    override func cleanUp() { state.sync { adapter }?.close() }

    override func fromPort(_ frame: Bytes) {
        // Multicast and IPv6 never reach the decks, so don't upload them.
        guard [EtherType.ipv4, EtherType.arp].contains(frame.etherType), let destination = frame.destination,
              destination == .broadcast || !destination.isMulticast else { return }
        if let answer = standInAnswer(frame) { return writePort(answer) }
        let frame = ProLink.fillInMAC(frame)
        announce(frame, .rekordbox) { name, _ in "\(name) on this computer has joined the decks" }
        conversation.fromRekordbox(frame)
    }

    override func fromTunnel(_ frame: Bytes, _ link: Link) {
        link.standIn.heard(frame, now: clock())
        if ProLink.isRekordbox(frame) { return writePort(frame) } // On another computer, for the same decks.
        announceDeck(frame)
        conversation.fromDeck(frame)
    }

    override func coveredWith(_ frame: Bytes) {
        if ProLink.isRekordbox(frame) { return }
        announceDeck(frame)
        conversation.repeated(fromDeck: frame)
    }

    private func announceDeck(_ frame: Bytes) { announce(frame, .deck) { "Found \($0) at \($1)" } }

    override func connected() {
        guard let adapter else { return }
        adapter.connect { [weak self] frame in self?.state.sync { self?.links.first?.tunnel.send(frame) } }
        startReader()
        Thread.detachNewThread { [weak self] in self?.watchAddress(of: adapter.name) }
    }

    /// Keeps track of our address, and of anything wrong with it.
    private func watchAddress(of interface: String) {
        let started = clock()
        var current: IPv4?
        while !isStopping {
            Thread.sleep(forTimeInterval: current == nil ? 2 : 30)
            let addresses = surroundings.addresses()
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

    private let peerNames: [String], interface: String?, recordPath: String?
    private let mode: DHCPMode?
    private let probe = UInt32.random(in: 1 ... .max)
    private let routerSearch = NSCondition()
    private var hasRouter = false, isSearchOver = false // Under `routerSearch`.
    // On `state`.
    private var filter = DeckFilter()
    private(set) var dhcp: DHCPServer?
    private var recorder: Recorder?
    /// Which link leads to each remote device.
    private var owners: [MAC: Owner] = [:]
    private var servers: [IPv4: Link] = [:]
    private var refused: Set<MAC> = []

    private struct Owner {
        let link: Link
        let seen: TimeInterval
    }

    public convenience init(_ options: DecksOptions, feed: StatusFeed? = nil) {
        self.init(options, feed: feed, in: Surroundings())
    }

    init(_ options: DecksOptions, feed: StatusFeed? = nil, in surroundings: Surroundings) {
        peerNames = [options.to] + (options.also.map { [$0] } ?? [])
        interface = options.interface
        mode = options.dhcp
        recordPath = options.record
        let readAhead = options.readAhead ? ReadAhead() : nil
        readAhead?.store = surroundings.trackStore()
        super.init(Conversation(readAhead: readAhead), feed: feed, in: surroundings)
        conversation.toDeck = { [weak self] in self?.writePort($0) }
        conversation.toRekordbox = { [weak self] frame in
            if UDPPacket(frame)?.sourcePort == ReadAhead.ownPort { self?.recorder?.add(frame) } // The rest already is.
            self?.send(frame)
        }
        // Its network card's address comes from its name, which can change, or be another computer's next time.
        conversation.computer = { [weak self] mac in
            (self?.owners[mac]?.link.tunnel.peer?.ip).map { "\($0)" } ?? "\(mac)"
        }
    }

    override func start() throws {
        let ip = try whenReady(surroundings.ownAddress), peers = try findPeers()
        let device = try whenReady {
            try surroundings.findDecksPort(interface, feed == nil ? 10 : 1)
        }
        Log.write("Using \(device.name) (\(device.id)) for the decks")
        filter = DeckFilter(hostMACs: surroundings.hostMACs())
        let tunnels = try peers.map { try surroundings.call($0, ip) }
        if let recordPath {
            recorder = try Recorder(path: recordPath)
            Log.write("Recording deck traffic to \(recordPath)")
        }
        if ProcessInfo.processInfo.environment["PROLINK_PROTOTYPE_DATABASE"] != nil {
            state.sync { conversation.database = PrototypeDatabaseAhead() }
            Log.write("PROTOTYPE: answering the decks' database questions from here")
        }
        if conversation.readAhead != nil { Log.write("Fetching tracks ahead of the decks (experimental)") }
        use(try surroundings.openDecksPort(device.id), tunnels)
        startReader()
        try checkDHCP()
        Log.write("Connecting to \(peers.map(\.description).joined(separator: " and "))")
    }

    override func cleanUp() {
        routerSearch.withLock {
            isSearchOver = true
            routerSearch.broadcast()
        }
    }

    private func findPeers() throws -> [IPv4] {
        let peers = try peerNames.map(surroundings.findComputer)
        guard Set(peers.map(\.value)).count == peers.count else {
            throw BridgeError("--to and --also are the same computer.")
        }
        return peers
    }

    /// Looks for a DHCP server on the wire, so there is exactly one.
    private func checkDHCP() throws {
        Log.write("Checking the deck network")
        if try (0 ..< 4).contains(where: { _ in try routerAnswers(within: surroundings.routerPatience) }) {
            if mode == .on {
                throw BridgeError("A router is already handing out addresses on the deck network. Run without --dhcp.")
            }
            Log.write("A router hands out addresses on the deck network")
        } else if mode != nil {
            try state.sync {
                if stopping { throw CancellationError() }
                dhcp = DHCPServer()
            }
            Thread.detachNewThread { [weak self] in self?.makeWayForRouter() }
            Log.write("Handing out 10.77.83.0/24 addresses. Turn the decks off and on so they pick one up")
        } else {
            Log.write("WARNING: nothing hands out addresses on the deck network. If the switch has no router, stop and "
                + "rerun with --dhcp")
        }
    }

    /// Asks for a router. Throws if this side stops, also while it waits for the answer.
    private func routerAnswers(within patience: TimeInterval) throws -> Bool {
        let query = DHCP.query(.stable("prolink-bridge-probe"), transaction: probe, kind: DHCP.discover)
        try state.sync {
            if stopping { throw CancellationError() }
            writePort(query)
        }
        let deadline = Date().addingTimeInterval(patience)
        return try routerSearch.withLock {
            while !hasRouter, !isSearchOver, routerSearch.wait(until: deadline) {}
            if isSearchOver { throw CancellationError() }
            return hasRouter
        }
    }

    /// Stops handing out addresses if a router gets plugged in later.
    private func makeWayForRouter() {
        do {
            while try !routerAnswers(within: surroundings.routerCheckInterval) {}
        } catch { return } // This side stopped.
        state.sync { dhcp = nil }
        Log.write("A router was connected to the deck network, so it hands out the addresses now. Turn the decks off "
            + "and on")
    }

    override func fromPort(_ frame: Bytes) {
        recorder?.add(frame)
        if let udp = UDPPacket(frame), DHCP.isReply(udp), DHCP.transaction(udp) == probe {
            routerSearch.withLock {
                hasRouter = true
                routerSearch.broadcast()
            }
            return
        }
        if let dhcp, let source = frame.source, !filter.hostMACs.contains(source), let reply = dhcp.answer(frame) {
            writePort(reply)
            return
        }
        guard let frame = filter.fromWire(frame) else { return }
        if let answer = standInAnswer(frame) { return writePort(answer) }
        announce(frame, .deck) { "Found \($0) at \($1)" }
        conversation.fromDeck(frame)
    }

    /// To the computer it's for, or to all of them.
    private func send(_ frame: Bytes) {
        let owner = frame.destination.flatMap { owners[$0]?.link }
        for link in links where owner == nil || owner === link { link.tunnel.send(frame) }
    }

    override func fromTunnel(_ frame: Bytes, _ link: Link) {
        recorder?.add(frame)
        guard let source = frame.source else { return }
        let now = clock()
        if let owner = owners[source], owner.link !== link {
            if owner.link.isBridgingGap { // It only dropped out, so keep its place, also just after it's back.
                owners[source] = Owner(link: owner.link, seen: now)
            } else if now - owner.seen > Self.deviceTimeout {
                owners[source] = nil
                refused.remove(source)
            }
        }
        if let owner = owners[source], owner.link !== link {
            if refused.insert(source).inserted {
                Log.write("WARNING: both rekordbox computers have the same name, so only one can be used. Rename one in "
                    + "System Settings > General > Sharing and restart its bridge")
            }
            return
        }
        // Neither can take over the address that the other's rekordbox is using.
        if frame.etherType == EtherType.arp, let claimed = IPv4(frame.bytes(at: 28, count: 4)),
           let user = servers[claimed], user !== link, user.isTalking { return }
        // Each rekordbox has to see the other, or both would take the same number.
        if links.count > 1, filter.allowsBetweenRemotes(frame) {
            let owner = frame.destination.flatMap { owners[$0]?.link }
            for other in links where other !== link && (owner == nil || owner === other) { other.tunnel.send(frame) }
        }
        let isAllowed = filter.allowsFromTunnel(frame)
        if filter.isRemote(source) { owners[source] = Owner(link: link, seen: now) }
        guard isAllowed else { return }
        if let dhcp, DHCP.isQuery(UDPPacket(frame)) {
            if let reply = dhcp.answer(frame) { link.tunnel.send(reply) }
            return
        }
        link.standIn.heard(frame, now: clock())
        if ProLink.name(frame) != nil, let udp = UDPPacket(frame) { servers[udp.source] = link }
        announceRekordbox(frame)
        conversation.fromRekordbox(frame)
    }

    override func coveredWith(_ frame: Bytes) { announceRekordbox(frame) }

    private func announceRekordbox(_ frame: Bytes) {
        announce(frame, .rekordbox) { "\($0) is on the deck network at \($1)" }
    }

    /// Not while the tunnel is down, when requests would run out of retries.
    override func whileUp() {
        if links.contains(where: \.isTalking) { conversation.tick() }
    }

    override func preparation() -> BridgeStatus.Preparation? { conversation.readAhead?.preparation }

    override func handle(_ command: BridgeCommand) {
        guard let readAhead = conversation.readAhead else { return }
        switch command {
        case .prepare(let paths):
            readAhead.prepare(paths)
            Log.write(paths.isEmpty ? "Stopped preparing tracks" : "Preparing \(paths.count) tracks")
        case .removePrepared:
            readAhead.prepare([])
            readAhead.store?.removeAll()
            Log.write("Removed the saved tracks from this Mac")
        }
    }

    /// As long as it takes, if there is a track that can play from here.
    override var longestGap: TimeInterval { conversation.players.contains { $0.fetched ?? 0 > 0 } ? 900 : super.longestGap }

    override func extraReport() -> String? { [conversation.readAhead?.report(), conversation.database?.report()].compactMap { $0 }.joined(separator: ". ").nilIfEmpty }

    override func isReachable(_ server: IPv4) -> Bool {
        // Until rekordbox says where it is, it could be on any of them.
        servers[server]?.isTalking ?? (super.isReachable(server) && links.allSatisfy(\.isTalking))
    }

    override func computer(of server: IPv4) -> String? { servers[server]?.ip }

    override func hasRekordbox(_ link: Link) -> Bool {
        let now = clock()
        return devices.contains { mac, seen in
            seen.device.kind == .rekordbox && now - seen.seen <= Self.deviceTimeout && owners[mac]?.link === link
        }
    }

    override func problems() -> [BridgeStatus.Problem] {
        if let (link, theirs) = links.lazy.compactMap({ link in link.tunnel.peerVersion.map { (link, $0) } }).first(where: { $1 != Tunnel.version }) {
            return [.init(.version, "the other computer runs version \(theirs) of the bridge, but this one runs version "
                + "\(Tunnel.version). Install this one there and restart it", computer: link.ip)]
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

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }
