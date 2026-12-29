import Foundation

enum EtherType {
    static let arp: UInt16 = 0x0806, ipv4: UInt16 = 0x0800
}

/// Accessors for a whole Ethernet frame.
extension Array where Element == UInt8 {
    var destination: MAC? { MAC(bytes(at: 0, count: 6)) }
    var source: MAC? { MAC(bytes(at: 6, count: 6)) }
    var etherType: UInt16 { uint16(at: 12) ?? 0 }
    /// Nil unless it's an IPv4 packet.
    var sourceIP: IPv4? { etherType == EtherType.ipv4 ? IPv4(bytes(at: 26, count: 4)) : nil }
    var destinationIP: IPv4? { etherType == EtherType.ipv4 ? IPv4(bytes(at: 30, count: 4)) : nil }
}

/// An unfragmented UDP packet inside an Ethernet frame.
struct UDPPacket {
    let source: IPv4
    let sourcePort: UInt16
    let destination: IPv4
    let destinationPort: UInt16
    let payload: Bytes
    /// Where the payload starts in the frame.
    let payloadOffset: Int

    init?(_ frame: Bytes) {
        guard frame.etherType == EtherType.ipv4, frame.count >= 42, frame[23] == 17,
              let fragment = frame.uint16(at: 20), fragment & 0x3FFF == 0 else { return nil }
        let start = 14 + Int(frame[14] & 0x0F) * 4
        guard let sourcePort = frame.uint16(at: start), let destinationPort = frame.uint16(at: start + 2),
              let length = frame.uint16(at: start + 4), frame.count >= start + 8,
              let source = frame.sourceIP, let destination = frame.destinationIP else { return nil }
        self.source = source
        self.sourcePort = sourcePort
        self.destination = destination
        self.destinationPort = destinationPort
        payloadOffset = start + 8
        payload = Bytes(frame[payloadOffset ..< min(start + max(Int(length), 8), frame.count)])
    }

    static func checksum(_ data: Bytes) -> UInt16 {
        var total = stride(from: 0, to: data.count, by: 2).reduce(UInt32(0)) { $0 + UInt32(data.uint16(at: $1) ?? 0) }
        while total >> 16 != 0 { total = (total & 0xFFFF) + (total >> 16) }
        return ~UInt16(total)
    }

    static func build(from sourceMAC: MAC, _ source: IPv4, _ sourcePort: UInt16,
                      to destinationMAC: MAC, _ destination: IPv4, _ destinationPort: UInt16,
                      _ payload: Bytes) -> Bytes {
        var ip: Bytes = [0x45, 0] + Bytes(UInt16(28 + payload.count)) + [0, 0, 0, 0, 64, 17, 0, 0]
        ip += source.bytes + destination.bytes
        ip.overwrite(at: 10, with: Bytes(checksum(ip)))
        // A zero UDP checksum means "not computed", which IPv4 allows.
        let udp = Bytes(sourcePort) + Bytes(destinationPort) + Bytes(UInt16(8 + payload.count)) + [0, 0]
        return destinationMAC.bytes + sourceMAC.bytes + Bytes(EtherType.ipv4) + ip + udp + payload
    }
}

enum ProLink {
    static let ports: Set<UInt16> = [50000, 50001, 50002]
    static let magic = Bytes("Qspt1WmJOL".utf8)

    /// Name of the device if this is a Pro DJ Link keep-alive. Devices only
    /// send these once they have finished joining the network.
    static func name(_ frame: Bytes) -> String? {
        guard let udp = UDPPacket(frame), udp.destinationPort == 50000,
              udp.payload.starts(with: magic + [0x06]) else { return nil }
        let field = udp.payload.dropFirst(0x0C).prefix(0x14).prefix { $0 != 0 }
        let name = String(field.map { $0 < 0x80 ? Character(UnicodeScalar($0)) : "\u{FFFD}" })
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "unnamed device" : name
    }

    /// The device number in a keep-alive.
    static func number(_ frame: Bytes) -> Int? {
        name(frame) == nil ? nil : UDPPacket(frame).flatMap { $0.payload.count > 0x24 ? Int($0.payload[0x24]) : nil }
    }

    /// Whether this is a keep-alive from rekordbox.
    static func isRekordbox(_ frame: Bytes) -> Bool { name(frame)?.lowercased().hasPrefix("rekordbox") == true }

    /// Where messages hold the sender's MAC address, by message type.
    private static let macOffsets: [UInt8: Int] = [0x00: 0x26, 0x02: 0x28, 0x06: 0x26]

    /// Adds the MAC address that rekordbox for Mac leaves out.
    ///
    /// It looks the address up in the hardware registry, which doesn't list
    /// virtual adapters, and then announces itself as 00:00:00:00:00:00.
    static func fillInMAC(_ frame: Bytes) -> Bytes {
        guard let udp = UDPPacket(frame), udp.destinationPort == 50000, udp.payload.count >= 11,
              udp.payload.starts(with: magic), let offset = macOffsets[udp.payload[10]],
              udp.payload.bytes(at: offset, count: 6) == Bytes(repeating: 0, count: 6),
              let source = frame.source else { return frame }
        var out = frame
        out.overwrite(at: udp.payloadOffset + offset, with: source.bytes)
        out.overwrite(at: udp.payloadOffset - 2, with: [0, 0]) // The old UDP checksum no longer applies.
        return out
    }
}
