import BridgeCore
import Combine
import Foundation

/// What the bridge needs to know to start.
public struct BridgeSettings: Equatable {
    public var role: Role
    public var peerIP: String?
    /// A second rekordbox computer.
    public var otherIP: String?
    /// What the rekordbox computers are called, by address. Only for showing.
    public var names: [String: String]
    /// The Ethernet port the decks are on, or nil for whichever is connected.
    public var port: String?
    /// Restrict the library to this decks computer, including after reconnects.
    public var allowedPeerIP: String?
    /// Whether to fetch tracks before the decks ask for them.
    public var readsAhead: Bool

    public init(role: Role, peerIP: String? = nil, otherIP: String? = nil, names: [String: String] = [:], port: String? = nil,
                readsAhead: Bool = false, allowedPeerIP: String? = nil) {
        self.allowedPeerIP = allowedPeerIP
        self.role = role
        self.peerIP = peerIP
        self.otherIP = otherIP
        self.names = names
        self.port = port
        self.readsAhead = readsAhead
    }

    /// `socket` is where the bridge reports back, unless the helper starts it.
    public func arguments(socket: String? = nil) -> [String] {
        var arguments = [role.rawValue]
        if role == .rekordbox, let allowedPeerIP { arguments += ["--from-computer", allowedPeerIP] }
        if role == .decks {
            arguments = DecksOptions(to: peerIP ?? "", also: otherIP, interface: port, dhcp: .auto, record: nil,
                                     readAhead: readsAhead).arguments
        }
        return arguments + (socket.map { ["--status-socket", $0] } ?? [])
    }
}

public enum LaunchResult: Equatable {
    case started
    case cancelled
    case failed(String)
}

public struct LogLine: Equatable, Identifiable {
    public let id: Int
    public let time: String
    public let text: String
}

/// Starts and stops the bridge, and follows what it reports. Has whatever
/// belongs to one connection, and drops it when that ends for any reason.
public final class Bridge: ObservableObject {
    public typealias Launcher = (_ arguments: [String], _ done: @escaping (LaunchResult) -> Void) -> Void

    @Published public private(set) var phase: Phase = .off
    /// What this connection was started with, or nil without one.
    @Published public private(set) var settings: BridgeSettings?
    /// How Tailscale reaches the other computers, by address, while they're linked.
    @Published public private(set) var routes: [String: Route] = [:]
    /// The playlist to have ready before a set. Outlasts a connection: each new one gets it.
    @Published public private(set) var playlist: Playlist?
    @Published public private(set) var log: [LogLine] = []
    /// Called with every status, even if nothing changed.
    public var onStatus: (BridgeStatus) -> Void = { _ in }

    /// Whether macOS asks for a password for this connection.
    @Published public private(set) var asksPassword = true
    private let launch: Launcher
    private let helper: () -> NSXPCConnection?
    private let findRoutes: ([String]) -> [String: Route]
    private let timeout: TimeInterval, helperTimeout: TimeInterval
    /// Counts the times the user connected.
    private var attempt = 0
    private var socket: StatusSocket?
    /// What we're waiting for, if we asked the helper.
    private var helperAnswer: HelperAnswer?
    private var lastError: String?
    private var nextLine = 0
    private var hasReported = false
    private var hasSentPlaylist = false
    private var linkedIPs: [String] = []
    /// Counts the times those changed, even back to the same ones.
    private var linkChanges = 0
    private var routeTimer: Timer?

    /// `timeout` is how long the bridge has to report in once it has been launched.
    /// `helper` gives a connection to the helper if it's ready, which saves launching.
    /// If that doesn't answer within `helperTimeout`, the bridge is launched after all.
    /// `findRoutes` looks up how Tailscale reaches some addresses. It can take a while.
    /// `phase` and `routes` are only for showing sample states.
    public init(timeout: TimeInterval = 15, phase: Phase = .off, routes: [String: Route] = [:],
                helper: @escaping () -> NSXPCConnection? = { nil }, helperTimeout: TimeInterval = 5,
                findRoutes: @escaping ([String]) -> [String: Route] = { _ in [:] }, launch: @escaping Launcher) {
        self.phase = phase
        self.routes = routes
        self.findRoutes = findRoutes
        self.timeout = timeout
        self.helperTimeout = helperTimeout
        self.launch = launch
        self.helper = helper
    }

    public func connect(_ settings: BridgeSettings, requireHelper: Bool = false) {
        guard !phase.isActive else { return }
        attempt += 1
        lastError = nil
        hasReported = false
        hasSentPlaylist = false
        self.settings = settings
        let connection = helper(), attempt = attempt, helperTimeout = helperTimeout
        asksPassword = connection == nil
        phase = .starting
        guard let connection else {
            if requireHelper { return end(.failed("Enable Connect without a password on this Mac.")) }
            return start(settings)
        }
        let answer = HelperAnswer()
        helperAnswer = answer
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in // The app has to keep working meanwhile.
            let served = try? StatusSocket(helper: connection, arguments: settings.arguments(), patience: helperTimeout,
                                           answer: answer)
            DispatchQueue.main.async {
                guard let self, self.attempt == attempt, self.phase == .starting else {
                    served?.close() // The user cancelled, so the bridge has to stop.
                    return
                }
                if requireHelper && served == nil {
                    return self.end(.failed("The helper didn't answer. Check Connect without a password."))
                }
                self.asksPassword = served == nil
                self.start(settings, served)
            }
        }
    }

    /// `served` leads to a bridge that the helper has started. Without it, this launches one.
    private func start(_ settings: BridgeSettings, _ served: StatusSocket? = nil) {
        let socket: StatusSocket
        do { socket = try served ?? StatusSocket() } catch {
            return end(.failed("Can't open a connection to the bridge: \(error.localizedDescription)"))
        }
        self.socket = socket
        socket.start(onMessage: { [weak self, weak socket] message in
            guard let self, let socket, self.socket === socket else { return }
            self.receive(message)
        }, onClose: { [weak self, weak socket] in
            guard let self, let socket, self.socket === socket else { return }
            self.end(.failed(self.lastError ?? "The bridge stopped. See Activity in Settings for details."))
        })
        let start: Launcher = served == nil ? launch : { $1(.started) }
        start(settings.arguments(socket: socket.path)) { [weak self, weak socket] result in
            guard let self, let socket, self.socket === socket else { return }
            switch result {
            case .started:
                DispatchQueue.main.asyncAfter(deadline: .now() + self.timeout) { [weak self, weak socket] in
                    guard let self, let socket, self.socket === socket, !self.hasReported else { return }
                    self.end(.failed("The bridge didn't start. Try again."))
                }
            case .cancelled: self.end(.off)
            case .failed(let message): self.end(.failed(message))
            }
        }
    }

    /// Shows why it can't even try to connect.
    public func fail(_ message: String) { if !phase.isActive { phase = .failed(message) } }

    /// Has the bridge fetch these tracks to this Mac, now or once there is one. Nil means stop.
    public func prepare(_ playlist: Playlist?) {
        self.playlist = playlist
        hasSentPlaylist = false
        if playlist == nil { send(.prepare([])) } else if case .running = phase { sendPlaylist() }
    }

    public func removePreparedTracks() {
        playlist = nil
        send(.removePrepared)
    }

    private func sendPlaylist() {
        guard let playlist, !hasSentPlaylist else { return }
        hasSentPlaylist = true
        send(playlist.command)
    }

    func send(_ command: BridgeCommand) { socket?.send(command) }

    public func disconnect() {
        guard phase.isActive else { return }
        end(.off)
    }

    private func end(_ phase: Phase) {
        let ending = socket
        socket = nil
        ending?.close()
        helperAnswer?.cancel() // If it's still waiting. A bridge that starts later finds the connection closed.
        helperAnswer = nil
        settings = nil
        follow([])
        self.phase = phase
    }

    /// Keeps up with the routes to these computers.
    private func follow(_ ips: [String]) {
        guard ips != linkedIPs else { return }
        linkedIPs = ips
        linkChanges += 1
        routes = routes.filter { ips.contains($0.key) }
        routeTimer?.invalidate()
        guard !ips.isEmpty else { return }
        updateRoutes()
        routeTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in self?.updateRoutes() }
    }

    /// Asks here, because Tailscale may not answer the bridge, which runs as root.
    private func updateRoutes() {
        let ips = linkedIPs, linkChanges = linkChanges, findRoutes = findRoutes
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let routes = findRoutes(ips)
            DispatchQueue.main.async {
                guard let self, linkChanges == self.linkChanges, routes != self.routes else { return } // Or it answers too late.
                self.routes = routes
            }
        }
    }

    private func receive(_ message: BridgeMessage) {
        hasReported = true
        switch message {
        case .status(let status):
            if phase != .running(status) { phase = .running(status) }
            follow(status.links.filter(\.up).map(\.ip))
            onStatus(status)
            sendPlaylist()
        case .log(let time, let text):
            log.append(LogLine(id: nextLine, time: time, text: text))
            nextLine += 1
            if log.count > 500 { log.removeFirst(log.count - 500) }
        case .error(let text):
            lastError = text
        }
    }
}

/// Installs and removes what starts the bridge without a password.
public protocol HelperInstaller {
    var helperState: Helper.State { get }
    func installHelper(done: @escaping (LaunchResult) -> Void)
    func removeHelper(done: @escaping (LaunchResult) -> Void)
}

/// Runs the bridge as root, after macOS asks for the user's password.
public struct AdminLauncher: HelperInstaller {
    public let program: URL
    /// How the helper recognizes this app, or why it can't.
    private let identity: Result<(app: String, tool: String), Error>

    public init(program: URL) {
        self.program = program
        identity = Result { try CodeIdentity.current(tool: program) }
    }

    /// The bridge outlives this script, and reports back over its socket.
    static let bridge = source(suffix: "</dev/null >/dev/null 2>&1 &", prompt: "ProLink Bridge needs your password to set up the network link.")
    static let helper = source(suffix: "</dev/null", prompt: "ProLink Bridge needs your password to change how it connects.")

    // Arguments arrive separately and are quoted by AppleScript, so nothing in
    // them can be read as shell syntax by the root shell.
    private static func source(suffix: String, prompt: String) -> String { """
    on run arguments
        set command to ""
        repeat with argument in arguments
            set command to command & quoted form of (argument as text) & " "
        end repeat
        do shell script command & "\(suffix)" with prompt "\(prompt)" with administrator privileges
    end run
    """
    }

    public func callAsFunction(_ arguments: [String], done: @escaping (LaunchResult) -> Void) {
        run(Self.bridge, program, arguments, done: done)
    }

    public var helperState: Helper.State { Helper().state(current: program, app: (try? identity.get().app) ?? "") }

    /// Nil if the helper isn't ready.
    public func connectToHelper() -> NSXPCConnection? {
        helperState == .ready ? NSXPCConnection(machServiceName: Helper.label, options: .privileged) : nil
    }

    /// Installs the helper so that it only listens to this app, and waits until that's done.
    public func installHelper(done: @escaping (LaunchResult) -> Void) {
        do {
            let identity = try identity.get()
            run(Self.helper, URL(fileURLWithPath: "/bin/sh"),
                ["-c", Self.checked(in: "/private/var/root"), "sh", program.path, identity.tool,
                 "install-helper", "--user", "\(getuid())", "--app", identity.app], done: done)
        } catch { done(.failed(error.localizedDescription)) }
    }

    /// Has the helper remove itself, which works even if this app has changed.
    public func removeHelper(done: @escaping (LaunchResult) -> Void) {
        run(Self.helper, Helper().installed, ["remove-helper"], done: done)
    }

    /// Runs a program ($1) only if it meets a requirement ($2). Anything the user
    /// runs could replace the app's files while the password is typed, so this
    /// checks and runs a copy in a folder that only root can open.
    static func checked(in folder: String) -> String { """
    set -e
    folder=$(/usr/bin/mktemp -d "\(folder)/prolink.XXXXXXXX")
    trap '/bin/rm -rf "$folder"' EXIT
    /bin/cp "$1" "$folder/prolink-bridge"
    /usr/bin/codesign --verify --strict -R="$2" "$folder/prolink-bridge"
    shift 2
    "$folder/prolink-bridge" "$@"
    """
    }

    private func run(_ source: String, _ program: URL, _ arguments: [String], done: @escaping (LaunchResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.run(source, program, arguments)
            DispatchQueue.main.async { done(result) }
        }
    }

    private static func run(_ source: String, _ program: URL, _ arguments: [String]) -> LaunchResult {
        do {
            try Command.output("/usr/bin/osascript", ["-e", source, program.path] + arguments)
            return .started
        } catch let error as Command.Failure {
            return error.message.contains("-128") ? .cancelled : .failed(error.message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
