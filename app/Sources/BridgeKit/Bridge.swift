import Combine
import Foundation

/// What the bridge needs to know to start.
public struct BridgeSettings: Equatable {
    public var role: Role
    public var peerIP: String?
    /// The Ethernet port the decks are on, or nil for whichever is connected.
    public var port: String?

    public init(role: Role, peerIP: String? = nil, port: String? = nil) {
        self.role = role
        self.peerIP = peerIP
        self.port = port
    }

    public func arguments(socket: String) -> [String] {
        var arguments = [role.rawValue]
        if role == .decks {
            arguments += ["--to", peerIP ?? "", "--dhcp", "auto"]
            if let port { arguments += ["--interface", port] }
        }
        return arguments + ["--status-socket", socket]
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

    private let launch: Launcher
    private let timeout: TimeInterval
    private var socket: StatusSocket?
    private var lastError: String?
    private var nextLine = 0
    private var hasReported = false

    /// `timeout` is how long the bridge has to report in once it has been launched.
    /// `phase` is only for showing sample states.
    public init(timeout: TimeInterval = 15, phase: Phase = .off, launch: @escaping Launcher) {
        self.phase = phase
        self.timeout = timeout
        self.launch = launch
    }

    public func connect(_ settings: BridgeSettings) {
        guard !phase.isActive else { return }
        let socket: StatusSocket
        do { socket = try StatusSocket() } catch {
            phase = .failed("Can't open a connection to the bridge: \(error.localizedDescription)")
            return
        }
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
        launch(settings.arguments(socket: socket.path)) { [weak self, weak socket] result in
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
        case .log(let time, let text):
            log.append(LogLine(id: nextLine, time: time, text: text))
            nextLine += 1
            if log.count > 500 { log.removeFirst(log.count - 500) }
        case .error(let text):
            lastError = text
        }
    }
}

/// Runs prolink_bridge.py as root, after macOS asks for the user's password.
public struct AdminLauncher {
    let script: URL

    public init(script: URL) { self.script = script }

    // Arguments arrive separately and are quoted by AppleScript, so nothing in
    // them can be read as shell syntax by the root shell.
    static let source = """
    on run arguments
        set command to ""
        repeat with argument in arguments
            set command to command & quoted form of (argument as text) & " "
        end repeat
        do shell script command & "</dev/null >/dev/null 2>&1 &" with prompt "ProLink Bridge needs your password to set up the network link." with administrator privileges
    end run
    """

    public func callAsFunction(_ arguments: [String], done: @escaping (LaunchResult) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Self.run(script: script, arguments: arguments)
            DispatchQueue.main.async { done(result) }
        }
    }

    private static func run(script: URL, arguments: [String]) -> LaunchResult {
        guard (try? Command.output("/usr/bin/xcode-select", ["-p"])) != nil else {
            return .failed("Install Apple's command line tools first: run xcode-select --install in Terminal.")
        }
        do {
            _ = try Command.output("/usr/bin/osascript",
                                   ["-e", source, "/usr/bin/python3", "-I", script.path] + arguments)
            return .started
        } catch let error as Command.Failure {
            return error.message.contains("-128") ? .cancelled : .failed(error.message)
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}

public enum Command {
    public struct Failure: Error { public let message: String }

    public static func output(_ program: String, _ arguments: [String],
                              environment: [String: String] = [:]) throws -> Data {
        let process = Process(), out = Pipe(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: program)
        process.arguments = arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        process.standardOutput = out
        process.standardError = errors
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        let message = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure(message: String(decoding: message, as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return data
    }
}
