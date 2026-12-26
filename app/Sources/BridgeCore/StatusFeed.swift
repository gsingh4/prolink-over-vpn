import Foundation

/// Reports to the app that started the bridge.
///
/// The bridge stops when the app closes the connection, so it can't be left
/// running unseen, and the app doesn't need admin rights to stop it.
public final class StatusFeed {
    private let descriptor: Int32
    private let lock = NSLock()

    public init(path: String) throws {
        descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        guard let connected = UnixSocket.withAddress(path, { connect(descriptor, $0, $1) }), connected == 0 else {
            close(descriptor)
            throw BridgeError("Can't reach the app at \(path).")
        }
    }

    /// For a connection that the app opened.
    public init(connection: Int32) {
        descriptor = connection
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close(descriptor) }

    /// What to do with commands from the app. Called on another thread.
    public var onCommand: (BridgeCommand) -> Void {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }

    private var handler: (BridgeCommand) -> Void = { _ in }
    private static let longestCommand = 16 << 20

    /// Runs `stop` on another thread once the app has gone.
    public func whenAppCloses(_ stop: @escaping () -> Void) {
        Thread.detachNewThread { [self] in
            var buffer = Bytes(repeating: 0, count: 65536), pending = Data()
            while true {
                let count = read(descriptor, &buffer, buffer.count)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { break }
                let new = buffer[..<count]
                pending.append(contentsOf: new)
                if new.contains(0x0A) {
                    var lines = pending.split(separator: 0x0A, omittingEmptySubsequences: false)
                    pending = Data(lines.removeLast())
                    lines.compactMap { BridgeCommand(line: Data($0)) }.forEach(onCommand)
                }
                if pending.count > Self.longestCommand { pending = Data() }
            }
            stop()
        }
    }

    public func send(_ message: BridgeMessage) {
        let line = Bytes(message.line)
        lock.lock()
        defer { lock.unlock() }
        var start = 0
        while start < line.count {
            let count = line[start...].withUnsafeBytes { write(descriptor, $0.baseAddress, $0.count) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return } // The app has gone; whenAppCloses deals with it.
            start += count
        }
    }
}

public enum UnixSocket {
    /// Nil if the path is too long for a socket.
    public static func withAddress<T>(_ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
    }
}

public enum Log {
    /// Where lines go: the terminal, and the app if there is one.
    public static var output: (_ time: String, _ text: String) -> Void = { _, _ in }

    static func write(_ text: String) {
        var now = time(nil), parts = tm()
        localtime_r(&now, &parts)
        output(String(format: "%02d:%02d:%02d", parts.tm_hour, parts.tm_min, parts.tm_sec), text)
    }
}
