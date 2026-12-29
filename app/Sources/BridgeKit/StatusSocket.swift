import BridgeCore
import Foundation

/// What the helper said when asked to start a bridge, or that nobody wants to know
/// anymore. Only the first counts, so once it's cancelled, the bridge gets no request.
final class HelperAnswer {
    private let lock = NSLock(), arrived = DispatchSemaphore(value: 0)
    private var hasStarted: Bool?

    /// Returns whether this was the first.
    @discardableResult func give(_ hasStarted: Bool) -> Bool {
        let isFirst = lock.withLock { () -> Bool in
            guard self.hasStarted == nil else { return false }
            self.hasStarted = hasStarted
            return true
        }
        if isFirst { arrived.signal() }
        return isFirst
    }

    @discardableResult func cancel() -> Bool { give(false) }

    /// Whether the bridge has started. No answer in time is a no.
    func wait(_ patience: TimeInterval) -> Bool {
        if arrived.wait(timeout: .now() + patience) == .timedOut { cancel() }
        return lock.withLock { hasStarted == true }
    }
}

/// Listens for the bridge, which runs as root and reports back over a socket.
/// Closing the socket is what tells the bridge to stop.
public final class StatusSocket {
    public let path: String
    private let listener: Int32
    private let lock = NSLock()
    private var client: Int32 = -1
    private var closed = false
    private let commands = DispatchQueue(label: "prolink-commands")

    public init(directory: String = NSTemporaryDirectory()) throws {
        path = (directory as NSString).appendingPathComponent("prolink-\(UInt32.random(in: 0 ... .max)).sock")
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        guard UnixSocket.withAddress(path, { bind(listener, $0, $1) }) == 0, listen(listener, 1) == 0 else {
            Darwin.close(listener)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Has the helper start a bridge, which reports back over a connection made here.
    /// If this throws, that connection is closed, so a bridge that did start stops again.
    /// Not for the main thread: it waits up to `patience` for the helper, or until `answer` is cancelled.
    init(helper: NSXPCConnection, arguments: [String], patience: TimeInterval = 5, answer: HelperAnswer = HelperAnswer()) throws {
        (path, listener) = ("", -1)
        let request = try JSONEncoder().encode(arguments) + [0x0A]
        var ends: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw POSIXError(.EMFILE) }
        for end in ends { _ = fcntl(end, F_SETFD, FD_CLOEXEC) }
        let theirs = FileHandle(fileDescriptor: ends[1], closeOnDealloc: true)
        Self.prepare(ends[0])

        helper.remoteObjectInterface = NSXPCInterface(with: HelperRequests.self)
        helper.resume()
        defer { helper.invalidate() }
        let proxy = helper.remoteObjectProxyWithErrorHandler { _ in answer.give(false) } as? HelperRequests
        proxy?.start(theirs) { answer.give($0) }
        let hasStarted = answer.wait(patience)
        try? theirs.close()
        guard hasStarted,
              request.withUnsafeBytes({ write(ends[0], $0.baseAddress, $0.count) }) == request.count else {
            Darwin.close(ends[0])
            throw POSIXError(.ECONNREFUSED)
        }
        client = ends[0]
    }

    deinit { if client >= 0 { Darwin.close(client) } } // If it never got to `start`.

    private static func prepare(_ connection: Int32) {
        var on: Int32 = 1, patience = timeval(tv_sec: 0, tv_usec: 100_000)
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
    }

    /// Waits for the bridge until closed. Calls back on the main queue.
    public func start(onMessage: @escaping (BridgeMessage) -> Void, onClose: @escaping () -> Void) {
        Thread.detachNewThread { [self] in
            if listener < 0 || waitForBridge() { readLines { message in DispatchQueue.main.async { onMessage(message) } } }
            close()
            DispatchQueue.main.async { onClose() }
        }
    }

    /// Asks the bridge for something, if it's there. Keeps at it while the
    /// bridge is busy: half a command would spoil the next one, too.
    public func send(_ command: BridgeCommand) {
        commands.async { [self] in
            let line = [UInt8](command.line)
            var start = 0
            while start < line.count {
                let (count, error) = lock.withLock { () -> (Int, Int32) in // Let go in between, so it can be closed.
                    guard client >= 0, !closed else { return (-1, EPIPE) }
                    let count = line[start...].withUnsafeBytes { write(client, $0.baseAddress, $0.count) }
                    return (count, errno)
                }
                if count < 0, error == EINTR || error == EAGAIN {
                    usleep(20000) // Or `close` would never get the lock.
                    continue
                }
                guard count > 0 else { return } // The bridge has gone. The app sends it all again to the next one.
                start += count
            }
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if client >= 0 { shutdown(client, SHUT_RDWR) }
        guard !closed else { return }
        closed = true
        if !path.isEmpty { unlink(path) }
    }

    private var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    private func waitForBridge() -> Bool {
        defer { Darwin.close(listener) }
        while !isClosed {
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 200) > 0 else { continue }
            let accepted = accept(listener, nil, nil)
            Self.prepare(accepted)
            lock.lock()
            client = accepted
            lock.unlock()
            return accepted >= 0
        }
        return false
    }

    private func readLines(_ handle: (BridgeMessage) -> Void) {
        var pending = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !isClosed {
            let count = read(client, &buffer, buffer.count)
            guard count > 0 else { break }
            pending.append(contentsOf: buffer[..<count])
            while let end = pending.firstIndex(of: 0x0A) {
                if let message = BridgeMessage(line: Data(pending[pending.startIndex ..< end])) { handle(message) }
                pending = Data(pending[(end + 1)...])
            }
        }
        lock.lock()
        Darwin.close(client)
        client = -1
        lock.unlock()
    }
}
