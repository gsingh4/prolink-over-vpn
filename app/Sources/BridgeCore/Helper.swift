import Foundation

/// Lets the app start the bridge without a password.
///
/// The user's password installs a copy of this program that belongs to root.
/// launchd runs it for each connection to a socket that only that user can
/// open. The app then uses the connection as its status socket.
public struct Helper {
    public enum State {
        case missing, outdated, ready
    }

    public static let label = "com.gsingh4.prolink-bridge.helper"
    static let longestRequest = 4096

    var program = URL(fileURLWithPath: "/Library/PrivilegedHelperTools/\(label)")
    var job = URL(fileURLWithPath: "/Library/LaunchDaemons/\(label).plist")
    public var socket = "/var/run/\(label).sock"

    public init() {}

    /// Whether it's installed for `user`, and the same as `current`.
    public func state(current: URL, user: uid_t = getuid()) -> State {
        let files = FileManager.default
        guard files.fileExists(atPath: program.path), let installed = NSDictionary(contentsOf: job) else { return .missing }
        let isCurrent = files.contentsEqual(atPath: program.path, andPath: current.path)
        return isCurrent && installed.isEqual(to: settings(for: user)) ? .ready : .outdated
    }

    func settings(for user: uid_t) -> [String: Any] {
        [
            "Label": Self.label,
            "ProgramArguments": [program.path, "serve", "--user", "\(user)"],
            "ProcessType": "Interactive", // Audio traffic, so never slowed down.
            "Sockets": ["Listener": ["SockPathName": socket, "SockPathOwner": Int(user), "SockPathMode": 0o600] as [String: Any]],
            "inetdCompatibility": ["Wait": false],
        ]
    }

    /// Needs root.
    public func install(from source: URL, user: uid_t) throws {
        stop()
        try place(Data(contentsOf: source), at: program, mode: 0o755)
        try place(PropertyListSerialization.data(fromPropertyList: settings(for: user), format: .xml, options: 0), at: job, mode: 0o644)
        for attempt in 1 ... 10 { // The old one can take a moment to stop.
            do {
                try Command.output("/bin/launchctl", ["bootstrap", "system", job.path])
                return
            } catch {
                guard attempt < 10 else { throw error }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    /// Needs root.
    public func remove() throws {
        stop()
        for file in [job, program] where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        unlink(socket)
    }

    private func stop() { _ = try? Command.output("/bin/launchctl", ["bootout", "system/\(Self.label)"]) }

    /// Replaces a file in one step, and gives it to whoever runs this.
    func place(_ data: Data, at url: URL, mode: Int) throws {
        let files = FileManager.default, folder = url.deletingLastPathComponent()
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        let new = folder.appendingPathComponent(".\(url.lastPathComponent).new")
        try? files.removeItem(at: new)
        guard files.createFile(atPath: new.path, contents: data, attributes: [.posixPermissions: mode]),
              chmod(new.path, mode_t(mode)) == 0, chown(new.path, geteuid(), getegid()) == 0,
              rename(new.path, url.path) == 0 else {
            throw BridgeError("Can't write \(url.path): \(String(cString: strerror(errno)))")
        }
    }

    // MARK: - Serving

    /// Takes over the connection that launchd passed as standard input.
    /// Returns it with what the app asked for.
    public static func accept(from user: uid_t) throws -> (connection: Int32, arguments: [String]) {
        let connection = fcntl(STDIN_FILENO, F_DUPFD_CLOEXEC, 3)
        let null = open("/dev/null", O_RDWR) // Anything printed would end up in the connection.
        for standard in [STDIN_FILENO, STDOUT_FILENO, STDERR_FILENO] { dup2(null, standard) }
        var peer = uid_t.max, group = gid_t.max
        guard connection >= 0, getpeereid(connection, &peer, &group) == 0, peer == user else {
            throw BridgeError("This isn't the user who set up the helper.")
        }
        return (connection, try request(from: connection))
    }

    /// The first line, which is a list of arguments in JSON.
    static func request(from connection: Int32) throws -> [String] {
        _ = fcntl(connection, F_SETFL, fcntl(connection, F_GETFL) & ~O_NONBLOCK)
        var patience = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        var line = Data(), byte: UInt8 = 0
        while line.count < longestRequest, read(connection, &byte, 1) == 1, byte != 0x0A { line.append(byte) }
        guard byte == 0x0A, let arguments = try? JSONDecoder().decode([String].self, from: line) else {
            throw BridgeError("The helper didn't understand the app.")
        }
        patience = timeval() // From here on, silence is fine.
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        return arguments
    }
}
