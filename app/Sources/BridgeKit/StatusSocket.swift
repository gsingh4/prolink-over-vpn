import Foundation

/// Listens for the bridge, which runs as root and reports back over a socket.
/// Closing the socket is what tells the bridge to stop.
public final class StatusSocket {
    public let path: String
    private let listener: Int32
    private let lock = NSLock()
    private var client: Int32 = -1
    private var closed = false

    public init(directory: String = NSTemporaryDirectory()) throws {
        path = (directory as NSString).appendingPathComponent("prolink-\(UInt32.random(in: 0 ... .max)).sock")
        listener = socket(AF_UNIX, SOCK_STREAM, 0)
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard path.utf8.count < capacity else { throw POSIXError(.ENAMETOOLONG) }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(listener, 1) == 0 else {
            Darwin.close(listener)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Waits for the bridge until closed. Calls back on the main queue.
    public func start(onMessage: @escaping (BridgeMessage) -> Void, onClose: @escaping () -> Void) {
        Thread.detachNewThread { [self] in
            if waitForBridge() { readLines { message in DispatchQueue.main.async { onMessage(message) } } }
            close()
            DispatchQueue.main.async { onClose() }
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if client >= 0 { shutdown(client, SHUT_RDWR) }
        guard !closed else { return }
        closed = true
        unlink(path)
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
