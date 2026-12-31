import Foundation

struct Endpoint: Equatable, CustomStringConvertible {
    let ip: IPv4
    let port: UInt16

    var description: String { "\(ip):\(port)" }

    init(ip: IPv4, port: UInt16) {
        self.ip = ip
        self.port = port
    }

    init(_ address: sockaddr_in) {
        ip = IPv4(UInt32(bigEndian: address.sin_addr.s_addr))
        port = UInt16(bigEndian: address.sin_port)
    }

    func withAddress<T>(_ body: (UnsafePointer<sockaddr>, socklen_t) -> T) -> T {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = ip.value.bigEndian
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }
}

final class UDPSocket {
    private let descriptor: Int32
    let local: Endpoint

    init(bind endpoint: Endpoint, timeout: TimeInterval = 0.5) throws {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        var size: Int32 = 1 << 20
        setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        var wait = timeval(tv_sec: Int(timeout), tv_usec: Int32((timeout - timeout.rounded(.down)) * 1_000_000))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
        guard endpoint.withAddress({ bind(descriptor, $0, $1) }) == 0 else {
            let reason = String(cString: strerror(errno))
            close(descriptor)
            throw BridgeError("Can't listen on \(endpoint) (\(reason)). Is the bridge already running?")
        }
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(descriptor, $0, &length) }
        }
        local = Endpoint(address)
        self.descriptor = descriptor
    }

    deinit { close(descriptor) }

    /// Waits a short while for a datagram.
    func receive() -> (data: Bytes, sender: Endpoint)? {
        var buffer = Bytes(repeating: 0, count: 65536)
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(descriptor, &buffer, buffer.count, 0, $0, &length)
            }
        }
        guard count >= 0 else { return nil }
        return (Bytes(buffer[..<count]), Endpoint(address))
    }

    /// Losing a datagram is normal, so failures are ignored.
    func send(_ data: Bytes, to endpoint: Endpoint) {
        _ = endpoint.withAddress { sendto(descriptor, data, data.count, 0, $0, $1) }
    }
}

/// Ethernet frames in UDP datagrams between two Tailscale addresses.
///
/// The decks side always calls the rekordbox side: a machine shared into your
/// tailnet by someone else can answer connections but not start them.
///
/// The same format as prolink_bridge.py, which Windows uses.
final class Tunnel {
    /// Raise with every change that both computers need.
    static let version = "3"
    static let port: UInt16 = 47800
    static var tailnet = IPv4Network(IPv4("100.64.0.0")!, prefix: 10)
    static let timeout: TimeInterval = 6
    /// Keeps datagrams under Tailscale's 1280-byte MTU.
    static let chunk = 1200
    static let headerSize = 8 // Magic, type, fragment index and count, ID.
    static let magic = Bytes("PB".utf8)

    enum Kind: UInt8 {
        case hello = 1, helloReply, frame
    }

    let socket: UDPSocket
    let isCaller: Bool
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var allowedPeer: IPv4?
    private(set) var peer: Endpoint?
    private(set) var roundTrip: Int?
    private(set) var peerVersion: String?
    private(set) var sent = 0
    private(set) var received = 0
    private(set) var meter = LinkMeter()
    private var lastHeard: TimeInterval?
    /// Starts anywhere, so that the other side notices when this one starts again.
    private var sequence = UInt32.random(in: 0 ... .max)
    private var partial: [UInt32: [UInt8: Bytes]] = [:]
    private var partialOrder: [UInt32] = []

    init(bind endpoint: Endpoint, peer: Endpoint? = nil) throws {
        socket = try UDPSocket(bind: endpoint)
        self.peer = peer
        isCaller = peer != nil
    }

    var isUp: Bool { lastHeard.map { clock() - $0 < Self.timeout } ?? false }
    /// How long since the other side said anything.
    var silence: TimeInterval { lastHeard.map { clock() - $0 } ?? .infinity }
    var partialCount: Int { partial.count }
    private var milliseconds: UInt32 { UInt32(truncatingIfNeeded: Int(clock() * 1000)) }

    func send(_ kind: Kind, fragment: UInt8 = 0, number: UInt32, _ data: Bytes = []) {
        guard let peer else { return }
        socket.send(Self.magic + [kind.rawValue, fragment] + Bytes(number) + data, to: peer)
    }

    func hello() { send(.hello, number: milliseconds) }

    func send(_ frame: Bytes) {
        let count = (frame.count + Self.chunk - 1) / Self.chunk
        guard isUp, 1 ... 15 ~= count else { return }
        sequence &+= 1
        for index in 0 ..< count {
            let start = index * Self.chunk
            send(.frame, fragment: UInt8(index << 4 | count), number: sequence,
                 Bytes(frame[start ..< min(start + Self.chunk, frame.count)]))
        }
        sent += frame.count
        meter.sent(bytes: frame.count, now: clock())
    }

    /// The whole frame, if this datagram completes one.
    func handle(_ data: Bytes, from sender: Endpoint) -> Bytes? {
        guard data.starts(with: Self.magic), let number = data.uint32(at: 4),
              accepts(sender, isHello: data[2] == Kind.hello.rawValue) else { return nil }
        if !isUp { meter.forgetNumbers() }
        lastHeard = clock()
        let body = Bytes(data.dropFirst(Self.headerSize))
        switch Kind(rawValue: data[2]) {
        case .hello:
            send(.helloReply, number: number, Bytes(Self.version.utf8))
        case .helloReply:
            roundTrip = Int(milliseconds &- number)
            peerVersion = body.isEmpty ? "1 or 2" : String(decoding: body, as: UTF8.self)
        case .frame:
            guard let frame = reassemble(fragment: data[3], number: number, body), !frame.isEmpty else { return nil }
            received += frame.count
            meter.received(number, bytes: frame.count, now: clock())
            return frame
        case nil:
            break
        }
        return nil
    }

    private func accepts(_ sender: Endpoint, isHello: Bool) -> Bool {
        if let allowedPeer, sender.ip != allowedPeer { return false }
        if let peer, isCaller || isUp { return sender == peer }
        guard isHello, Self.tailnet.contains(sender.ip) else { return false }
        peer = sender
        partial = [:]
        partialOrder = []
        return true
    }

    private func reassemble(fragment: UInt8, number: UInt32, _ body: Bytes) -> Bytes? {
        let index = fragment >> 4, count = fragment & 0x0F
        if count == 1 { return body }
        if partial[number] == nil { partialOrder.append(number) }
        partial[number, default: [:]][index] = body
        if let parts = partial[number], parts.count == Int(count) {
            partial[number] = nil
            partialOrder.removeAll { $0 == number }
            return Bytes(parts.sorted { $0.key < $1.key }.flatMap(\.value))
        }
        while partial.count > 64 { partial[partialOrder.removeFirst()] = nil } // Frames that lost a fragment.
        return nil
    }
}
