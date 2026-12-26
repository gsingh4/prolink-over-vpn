import CryptoKit
import Foundation

enum DHCP {
    static let discover: UInt8 = 1, offer: UInt8 = 2, request: UInt8 = 3, ack: UInt8 = 5, nak: UInt8 = 6
    static let cookie: Bytes = [0x63, 0x82, 0x53, 0x63]
    /// Router, DNS, domain, static routes, search list, WPAD. If the rekordbox
    /// computer took these from the deck network, its internet traffic
    /// (including Tailscale itself) would be routed back into this tunnel.
    static let strippedOptions: Set<UInt8> = [3, 6, 15, 33, 119, 121, 249, 252]

    static let serverPort: UInt16 = 67, clientPort: UInt16 = 68

    static func isReply(_ udp: UDPPacket?) -> Bool { matches(udp, from: serverPort, to: clientPort) }
    static func isQuery(_ udp: UDPPacket?) -> Bool { matches(udp, from: clientPort, to: serverPort) }

    private static func matches(_ udp: UDPPacket?, from source: UInt16, to destination: UInt16) -> Bool {
        guard let udp else { return false }
        return udp.sourcePort == source && udp.destinationPort == destination
            && udp.payload.bytes(at: 236, count: 4) == cookie
    }

    static func transaction(_ udp: UDPPacket) -> UInt32? { udp.payload.uint32(at: 4) }
    static func client(_ udp: UDPPacket) -> MAC? { MAC(udp.payload.bytes(at: 28, count: 6)) }

    /// Where each option is in a payload, including its code and length bytes.
    static func optionRanges(_ payload: Bytes) -> [(code: UInt8, range: Range<Int>)] {
        var found: [(UInt8, Range<Int>)] = [], index = 240
        while index < payload.count, payload[index] != 255 {
            if payload[index] == 0 {
                index += 1
                continue
            }
            guard index + 1 < payload.count else { break }
            let end = index + 2 + Int(payload[index + 1])
            found.append((payload[index], index ..< min(end, payload.count)))
            index = end
        }
        return found
    }

    static func options(_ payload: Bytes) -> [UInt8: Bytes] {
        Dictionary(optionRanges(payload).map { ($0.code, Bytes(payload[$0.range].dropFirst(2))) }) { $1 }
    }

    /// Blanks out routing and DNS options in a reply.
    static func strippingRoutes(_ frame: Bytes) -> Bytes {
        guard let udp = UDPPacket(frame) else { return frame }
        var out = frame
        for (code, range) in optionRanges(udp.payload) where strippedOptions.contains(code) {
            out.overwrite(at: udp.payloadOffset + range.lowerBound, with: Bytes(repeating: 0, count: range.count))
        }
        out.overwrite(at: udp.payloadOffset - 2, with: [0, 0])
        return out
    }

    static func query(_ mac: MAC, transaction: UInt32, kind: UInt8, extra: Bytes = []) -> Bytes {
        var payload: Bytes = [1, 1, 6, 0] + Bytes(transaction) + [0, 0, 0x80, 0]
        payload = (payload.padded(to: 28) + mac.bytes).padded(to: 236) + cookie
        payload += [53, 1, kind] + extra + [255]
        return UDPPacket.build(from: mac, .zero, clientPort, to: .broadcast, .broadcast, serverPort,
                               payload.padded(to: 300))
    }
}

/// Gets an address for the Mac's virtual adapter.
///
/// macOS only does this for ports listed in System Settings, and "fake
/// Ethernet" interfaces never are. `acquire` blocks its own thread while
/// `handle` is called from another.
final class DHCPClient {
    struct Lease: Equatable {
        let address: IPv4
        let netmask: IPv4
        let seconds: UInt32
    }

    private let mac: MAC
    private let condition = NSCondition()
    private var transaction: UInt32?
    private var replies: [Bytes] = []
    var patience: TimeInterval = 3

    init(mac: MAC) { self.mac = mac }

    /// Whether this frame was a DHCP reply for us, and so is dealt with.
    func handle(_ frame: Bytes) -> Bool {
        guard let udp = UDPPacket(frame), DHCP.isReply(udp), DHCP.client(udp) == mac else { return false }
        condition.lock()
        defer { condition.unlock() }
        if DHCP.transaction(udp) == transaction {
            replies.append(udp.payload)
            condition.signal()
        }
        return true
    }

    /// Nil if nobody answered.
    func acquire(send: (Bytes) -> Void) -> Lease? {
        let transaction = UInt32.random(in: 1 ... .max)
        condition.lock()
        self.transaction = transaction
        replies = []
        condition.unlock()

        let wanted: Bytes = [55, 3, 1, 28, 51] // Ask for netmask, broadcast, lease.
        send(DHCP.query(mac, transaction: transaction, kind: DHCP.discover, extra: wanted))
        guard let offer = reply(DHCP.offer), let server = offer.options[54], server.count == 4 else { return nil }
        send(DHCP.query(mac, transaction: transaction, kind: DHCP.request,
                        extra: [50, 4] + offer.address.bytes + [54, 4] + server + wanted))
        guard let ack = reply(DHCP.ack), let netmask = IPv4(ack.options[1]) else { return nil }
        return Lease(address: ack.address, netmask: netmask, seconds: ack.options[51]?.uint32(at: 0) ?? 3600)
    }

    private func reply(_ kind: UInt8) -> (address: IPv4, options: [UInt8: Bytes])? {
        let deadline = Date().addingTimeInterval(patience)
        condition.lock()
        defer { condition.unlock() }
        while true {
            while replies.isEmpty {
                guard condition.wait(until: deadline) else { return nil }
            }
            let payload = replies.removeFirst(), options = DHCP.options(payload)
            if options[53] == [kind], let address = IPv4(payload.bytes(at: 16, count: 4)) {
                return (address, options)
            }
        }
    }
}

/// Hands out addresses when the decks sit on a switch with no router.
final class DHCPServer {
    static let network = IPv4Network(IPv4("10.77.83.0")!, prefix: 24)
    static let address = IPv4("10.77.83.1")!

    private let mac = MAC.stable("prolink-bridge-dhcp")
    private var leases: [MAC: IPv4] = [:]
    private var confirmed: Set<MAC> = []

    /// Derived from the MAC, so addresses survive a restart of the bridge.
    func lease(_ mac: MAC) -> IPv4? {
        if let known = leases[mac] { return known }
        let taken = Set(leases.values)
        let first = Bytes(SHA256.hash(data: Data(mac.bytes)).prefix(4)).uint32(at: 0)!
        let free = (0 ..< 200).lazy
            .map { IPv4(Self.network.base.value + 20 + (first % 200 + $0) % 200) }
            .first { !taken.contains($0) }
        leases[mac] = free
        return free
    }

    /// The reply to a DHCP request, or nil if no reply is due.
    func answer(_ frame: Bytes) -> Bytes? {
        guard let udp = UDPPacket(frame), DHCP.isQuery(udp), let client = DHCP.client(udp) else { return nil }
        let query = udp.payload, options = DHCP.options(query), server = Self.address.bytes
        guard options[54] ?? server == server, let ip = lease(client) else { return nil }

        let kind: UInt8
        switch options[53]?.first {
        case DHCP.discover:
            kind = DHCP.offer
        case DHCP.request:
            var wanted = options[50] ?? []
            if wanted.isEmpty { wanted = query.bytes(at: 12, count: 4) ?? [] }
            kind = wanted == ip.bytes ? DHCP.ack : DHCP.nak
        default:
            return nil
        }
        if kind == DHCP.ack, confirmed.insert(client).inserted { Log.write("Gave \(ip) to \(client)") }

        var payload: Bytes = [2, query[1], query[2], 0] + query[4 ..< 8] + [0, 0, 0x80, 0, 0, 0, 0, 0]
        payload += (kind == DHCP.nak ? IPv4.zero : ip).bytes
        payload = payload.padded(to: 28) + query[28 ..< 44]
        payload = payload.padded(to: 236) + DHCP.cookie + [53, 1, kind, 54, 4] + server
        if kind != DHCP.nak {
            payload += [51, 4] + Bytes(UInt32(7 * 86400))
            payload += [1, 4] + Self.network.netmask.bytes
            payload += [28, 4] + Self.network.broadcast.bytes
        }
        return UDPPacket.build(from: mac, Self.address, DHCP.serverPort, to: .broadcast, .broadcast, DHCP.clientPort,
                               (payload + [255]).padded(to: 300))
    }
}
