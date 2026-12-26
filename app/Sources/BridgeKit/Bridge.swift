import BridgeCore
import Combine
import Foundation

/// What the bridge needs to know to start.
public struct BridgeSettings: Equatable {
    public var role: Role
    public var peerIP: String?
    /// A second rekordbox computer.
    public var otherIP: String?
    /// The Ethernet port the decks are on, or nil for whichever is connected.
    public var port: String?
    /// Whether to fetch tracks before the decks ask for them.
    public var readsAhead: Bool

    public init(role: Role, peerIP: String? = nil, otherIP: String? = nil, port: String? = nil, readsAhead: Bool = false) {
        self.role = role
        self.peerIP = peerIP
        self.otherIP = otherIP
        self.port = port
        self.readsAhead = readsAhead
    }

    /// `socket` is where the bridge reports back, unless the helper starts it.
    public func arguments(socket: String? = nil) -> [String] {
        var arguments = [role.rawValue]
        if role == .decks {
            arguments += ["--to", peerIP ?? "", "--dhcp", "auto"]
            if let otherIP { arguments += ["--also", otherIP] }
            if let port { arguments += ["--interface", port] }
            if readsAhead { arguments.append("--read-ahead") }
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

/// Starts and stops the bridge, and follows what it reports.
public final class Bridge: ObservableObject {
    public typealias Launcher = (_ arguments: [String], _ done: @escaping (LaunchResult) -> Void) -> Void

    @Published public private(set) var phase: Phase = .off
    @Published public private(set) var log: [LogLine] = []
    /// Called with every status, even if nothing changed.
    public var onStatus: (BridgeStatus) -> Void = { _ in }

    /// Whether macOS asks for a password for this connection.
    public private(set) var asksPassword = true
    private let launch: Launcher
    private let helper: () -> String?
    private let timeout: TimeInterval
    private var socket: StatusSocket?
    private var lastError: String?
    private var nextLine = 0
    private var hasReported = false

    /// `timeout` is how long the bridge has to report in once it has been launched.
    /// `helper` gives the helper's socket if it's ready, which saves launching.
    /// `phase` is only for showing sample states.
    public init(timeout: TimeInterval = 15, phase: Phase = .off, helper: @escaping () -> String? = { nil },
                launch: @escaping Launcher) {
        self.phase = phase
        self.timeout = timeout
        self.launch = launch
        self.helper = helper
    }

    public func connect(_ settings: BridgeSettings) {
        guard !phase.isActive else { return }
        let served = helper().flatMap { try? StatusSocket(helper: $0, arguments: settings.arguments()) }
        let socket: StatusSocket
        if let served {
            socket = served
        } else {
            do { socket = try StatusSocket() } catch {
                phase = .failed("Can't open a connection to the bridge: \(error.localizedDescription)")
                return
            }
        }
        asksPassword = served == nil
        self.socket = socket
        lastError = nil
        hasReported = false
        phase = .starting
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

    public func send(_ command: BridgeCommand) { socket?.send(command) }

    public func disconnect() {
        guard phase.isActive else { return }
        end(.off)
    }

    private func end(_ phase: Phase) {
        let ending = socket
        socket = nil
        ending?.close()
        self.phase = phase
    }

    private func receive(_ message: BridgeMessage) {
        hasReported = true
        switch message {
        case .status(let status):
            if phase != .running(status) { phase = .running(status) }
            onStatus(status)
        case .log(let time, let text):
            log.append(LogLine(id: nextLine, time: time, text: text))
            nextLine += 1
            if log.count > 500 { log.removeFirst(log.count - 500) }
        case .error(let text):
            lastError = text
        }
    }
}

/// Runs the bridge as root, after macOS asks for the user's password.
public struct AdminLauncher {
    public let program: URL

    public init(program: URL) { self.program = program }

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
        run(Self.bridge, arguments, done: done)
    }

    /// Installs or removes the helper, and waits until that's done.
    public func setHelper(installed: Bool, done: @escaping (LaunchResult) -> Void) {
        run(Self.helper, installed ? ["install-helper", "--user", "\(getuid())"] : ["remove-helper"], done: done)
    }

    private func run(_ source: String, _ arguments: [String], done: @escaping (LaunchResult) -> Void) {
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
