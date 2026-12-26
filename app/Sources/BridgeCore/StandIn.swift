import Foundation

/// Speaks for the devices at the other end while the link is down.
///
/// Decks and rekordbox drop each other after a few quiet seconds, which stops a
/// track even if all of it is here. So for a short dropout, this repeats the
/// last regular messages from the other end, and answers for its addresses.
/// Use it on a side's `state` queue.
struct StandIn {
    /// How long the tunnel is quiet before we step in. It normally carries
    /// something every 0.1 s, and never less than once a second.
    static let patience: TimeInterval = 1.5

    /// Messages that devices repeat all the time, by port and type: that
    /// they're there, rekordbox's status, and a player's status. Beats, on
    /// port 50001, aren't repeated: each one says that a beat is right now.
    private static let regular: Set<[UInt8]> = [[0, 0x06], [2, 0x29], [2, 0x0A]]

    private struct Key: Hashable {
        let source: MAC, destination: MAC
        let port: UInt16
        let kind: UInt8
        /// One deck can hold several players.
        let device: UInt8
    }

    private struct Message {
        var frame: Bytes
        let address: IPv4
        var heard: TimeInterval
        var interval: TimeInterval
        var sent: TimeInterval
    }

    private static let mostMessages = 100

    private var messages: [Key: Message] = [:]
    /// Whom we're covering for.
    private var addresses: [IPv4: MAC] = [:]
    private(set) var isActive = false

    /// Remembers what comes out of the tunnel.
    mutating func heard(_ frame: Bytes, now: TimeInterval) {
        guard let udp = UDPPacket(frame), let source = frame.source, let destination = frame.destination,
              udp.payload.starts(with: ProLink.magic), udp.payload.count > 0x24, ProLink.ports.contains(udp.destinationPort),
              Self.regular.contains([UInt8(udp.destinationPort - 50000), udp.payload[10]]) else { return }
        let key = Key(source: source, destination: destination, port: udp.destinationPort, kind: udp.payload[10],
                      device: udp.payload[udp.destinationPort == 50000 ? 0x24 : 0x21])
        if messages[key] == nil, messages.count >= Self.mostMessages {
            messages = messages.filter { now - $0.value.heard < BridgeSide.deviceTimeout }
            guard messages.count < Self.mostMessages else { return }
        }
        // A burst after a dropout says nothing about how often it's sent.
        let gap = messages[key].map { now - $0.heard }.flatMap { 0.05 ... 3 ~= $0 ? $0 : nil }
        let normal: TimeInterval = udp.destinationPort == 50000 ? 2 : 0.2
        messages[key] = Message(frame: frame, address: udp.source, heard: now, interval: min(gap ?? normal, normal), sent: now)
    }

    /// The messages to repeat now. Call it often.
    mutating func due(now: TimeInterval, silence: TimeInterval, limit: TimeInterval) -> [Bytes] {
        (isActive, addresses) = (false, [:])
        guard Self.patience ... limit ~= silence else { return [] }
        var due: [Bytes] = []
        for (key, message) in messages {
            // Whoever had already left before the dropout stays gone.
            guard now - message.heard < silence + max(3 * message.interval, 1) else { continue }
            isActive = true
            addresses[message.address] = key.source
            guard now - message.sent >= message.interval - 0.01 else { continue }
            messages[key]?.sent = now
            due.append(message.frame)
        }
        return due
    }

    /// The answer to a device that asks who has one of the addresses at the other end.
    func answer(_ frame: Bytes) -> Bytes? {
        guard isActive, frame.etherType == EtherType.arp, frame.uint16(at: 20) == 1,
              let sender = frame.bytes(at: 22, count: 10), let wanted = frame.bytes(at: 38, count: 4),
              let ip = IPv4(wanted), let mac = addresses[ip] else { return nil }
        let reply = Bytes(sender.prefix(6)) + mac.bytes + Bytes(EtherType.arp) + [0, 1, 8, 0, 6, 4, 0, 2]
            + mac.bytes + wanted + sender
        return reply.padded(to: 60)
    }
}
