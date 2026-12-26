/// Lets the remote computer talk to Pro DJ Link gear and nothing else.
///
/// Devices on the wire count as decks once they send a Pro DJ Link packet.
/// This keeps the rest of the LAN private, and stops Tailscale from finding a
/// "shortcut" to its peer through its own tunnel.
struct DeckFilter {
    let hostMACs: Set<MAC>
    private var decks: Set<MAC> = []
    private var deckAddresses: Set<IPv4> = []
    private var remotes: Set<MAC> = []

    init(hostMACs: Set<MAC> = []) { self.hostMACs = hostMACs }

    /// The frame to send to the remote computer, or nil.
    mutating func fromWire(_ frame: Bytes) -> Bytes? {
        guard Self.isAllowed(frame.etherType), let destination = frame.destination, let source = frame.source,
              !hostMACs.contains(source) else { return nil }
        let udp = UDPPacket(frame)
        if let udp, ProLink.ports.contains(udp.destinationPort), udp.payload.starts(with: ProLink.magic),
           !remotes.contains(source) {
            decks.insert(source)
            deckAddresses.insert(udp.source)
        }
        guard destination == .broadcast || remotes.contains(destination) else { return nil }
        if let udp, DHCP.isReply(udp) {
            guard let client = DHCP.client(udp), remotes.contains(client) else { return nil }
            return DHCP.strippingRoutes(frame)
        }
        return decks.contains(source) ? frame : nil
    }

    /// Whether to put this frame from the remote computer on the wire.
    mutating func allowsFromTunnel(_ frame: Bytes) -> Bool {
        guard Self.isAllowed(frame.etherType), let destination = frame.destination, let source = frame.source,
              !source.isMulticast, !hostMACs.contains(source), !decks.contains(source) else { return false }
        remotes.insert(source)
        guard destination == .broadcast else { return decks.contains(destination) }
        if frame.etherType == EtherType.arp { return true }
        guard let udp = UDPPacket(frame) else { return false }
        return DHCP.isQuery(udp) || ProLink.ports.contains(udp.destinationPort)
    }

    func isRemote(_ mac: MAC) -> Bool { remotes.contains(mac) }

    /// Whether one remote computer may send this to another: only what they
    /// need to notice each other and agree on their numbers, never files.
    func allowsBetweenRemotes(_ frame: Bytes) -> Bool {
        guard let destination = frame.destination, let source = frame.source, !source.isMulticast, !hostMACs.contains(source),
              !decks.contains(source), destination == .broadcast || remotes.contains(destination) else { return false }
        if frame.etherType == EtherType.arp { // Not to take over a deck's address there.
            return IPv4(frame.bytes(at: 28, count: 4)).map { !deckAddresses.contains($0) } ?? false
        }
        guard let udp = UDPPacket(frame) else { return false }
        return ProLink.ports.contains(udp.destinationPort) && udp.payload.starts(with: ProLink.magic)
    }

    private static func isAllowed(_ type: UInt16) -> Bool { type == EtherType.ipv4 || type == EtherType.arp }
}
