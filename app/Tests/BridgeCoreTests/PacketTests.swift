import XCTest
@testable import BridgeCore

/// Builds the packets that decks, rekordbox and routers send.
enum Sample {
    static let deck = MAC([0xC8, 0x3D, 0xFC, 1, 2, 3])!
    static let remote = MAC([2, 0, 0, 0, 0, 1])!
    static let router = MAC([0xAA, 0xBB, 0xCC, 0, 0, 1])!
    static let laptop = MAC([0xAA, 0xBB, 0xCC, 0, 0, 2])!
    static let host = MAC([2, 0, 0, 0, 0, 2])!

    static func announcement(_ mac: MAC, _ name: String = "CDJ-3000", ip: String = "10.77.83.50") -> Bytes {
        let payload = ProLink.magic + [6, 0] + Bytes(name.utf8).padded(to: 20) + [1, 3, 0, 0x36, 1, 1]
            + mac.bytes + IPv4(ip)!.bytes + [1, 0, 0, 0, 1, 0]
        return prolink(payload, from: mac, ip: ip)
    }

    static func prolink(_ payload: Bytes, from mac: MAC, ip: String = "10.77.83.183") -> Bytes {
        UDPPacket.build(from: mac, IPv4(ip)!, 50000, to: .broadcast, IPv4("10.77.83.255")!, 50000, payload)
    }

    static func unicast(_ source: MAC, _ destination: MAC, size: Int = 100) -> Bytes {
        UDPPacket.build(from: source, IPv4("10.0.0.1")!, 2049, to: destination, IPv4("10.0.0.2")!, 2049,
                        (0 ..< size).map { UInt8(truncatingIfNeeded: $0) })
    }

    static func arp(_ source: MAC) -> Bytes {
        MAC.broadcast.bytes + source.bytes + [8, 6] + Bytes(repeating: 0, count: 28)
    }

    static func dhcpReply(to mac: MAC, _ options: Bytes) -> Bytes {
        let payload = (([2, 1, 6] as Bytes).padded(to: 28) + mac.bytes).padded(to: 236) + DHCP.cookie + options + [255]
        return UDPPacket.build(from: router, IPv4("192.168.1.1")!, 67, to: .broadcast, .broadcast, 68, payload)
    }

    static func dhcpRequest(_ mac: MAC, _ kind: UInt8, wanted: String? = nil, server: String? = nil) -> Bytes {
        var extra: Bytes = []
        if let wanted { extra += [50, 4] + IPv4(wanted)!.bytes }
        if let server { extra += [54, 4] + IPv4(server)!.bytes }
        return DHCP.query(mac, transaction: 0x1234, kind: kind, extra: extra)
    }

    static func options(_ frame: Bytes?) -> [UInt8: Bytes] {
        frame.flatMap(UDPPacket.init).map { DHCP.options($0.payload) } ?? [:]
    }

    static func hex(_ text: String) -> Bytes {
        let digits = Array(text)
        return stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0 ... $0 + 1]), radix: 16)! }
    }
}

final class PacketTests: XCTestCase {
    func testBuiltPacketParsesAndHasValidChecksum() throws {
        let frame = Sample.announcement(Sample.deck)
        XCTAssertEqual(UDPPacket.checksum(Bytes(frame[14 ..< 34])), 0)
        let udp = try XCTUnwrap(UDPPacket(frame))
        XCTAssertEqual(udp.source.description, "10.77.83.50")
        XCTAssertEqual([udp.sourcePort, udp.destinationPort], [50000, 50000])
        XCTAssertEqual(udp.destination.description, "10.77.83.255")
        XCTAssertEqual(ProLink.name(frame), "CDJ-3000")
        XCTAssertNil(ProLink.name(Sample.unicast(Sample.deck, Sample.remote)))
    }

    /// What rekordbox for Mac really sent while joining, from a recording.
    func testMissingMACIsFilledIn() {
        let recorded = [
            ("5173707431576d4a4f4c000072656b6f7264626f7800000000000000000000000103002c0104000000000000", 0x26),
            ("5173707431576d4a4f4c020072656b6f7264626f78000000000000000000000001030032"
                + "0a4d53b700000000000011010401", 0x28),
        ]
        for (text, offset) in recorded {
            let before = Sample.hex(text), frame = Sample.prolink(before, from: Sample.remote)
            var expected = before
            expected.replaceSubrange(offset ..< offset + 6, with: Sample.remote.bytes)
            XCTAssertEqual(UDPPacket(ProLink.fillInMAC(frame))?.payload, expected)
            XCTAssertNil(ProLink.name(frame), "it hasn't joined yet")
        }
    }

    func testOtherTrafficIsNotRewritten() {
        for frame in [Sample.announcement(Sample.deck), Sample.unicast(Sample.remote, Sample.deck), Sample.arp(Sample.remote)] {
            XCTAssertEqual(ProLink.fillInMAC(frame), frame)
        }
    }

    func testAdapterNameFitsRekordbox() {
        XCTAssertLessThanOrEqual(MacVirtualAdapter.outer.count, 7)
    }

    func testBPFBufferIsSplitIntoFrames() {
        let frames = [61, 1514, 60].map { Bytes(repeating: UInt8($0 % 251), count: $0) }
        var data: Bytes = []
        for frame in frames {
            let length = withUnsafeBytes(of: UInt32(frame.count)) { Bytes($0) }
            data += Bytes(repeating: 0, count: 8) + length + length + [18, 0] + frame
            data = data.padded(to: (data.count + 3) & ~3)
        }
        XCTAssertEqual(BPFPort.split(data), frames)
        for size in 0 ..< data.count { _ = BPFPort.split(Bytes(data[..<size])) }
    }

    func testRecordingHasHeaderThenFrames() throws {
        let path = NSTemporaryDirectory() + "prolink-test.pcap", frame = Sample.announcement(Sample.deck)
        defer { try? FileManager.default.removeItem(atPath: path) }
        try Recorder(path: path).add(frame)
        let data = Bytes(try Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(data.prefix(8), [0xD4, 0xC3, 0xB2, 0xA1, 2, 0, 4, 0])
        XCTAssertEqual(Bytes(data.dropFirst(24 + 16)), frame)
    }

    /// Reading past the end of an array would take the bridge down.
    func testMalformedFramesNeverCrash() {
        let real = [Sample.announcement(Sample.deck), Sample.unicast(Sample.deck, Sample.remote),
                    Sample.arp(Sample.remote), Sample.dhcpRequest(Sample.remote, DHCP.request, wanted: "10.77.83.30"),
                    Sample.dhcpReply(to: Sample.remote, [53, 1, 5, 3, 4, 1, 1, 1, 1, 1, 4, 255, 255, 255, 0])]
        var random = SystemRandomNumberGenerator(), filter = DeckFilter()
        let server = DHCPServer(), client = DHCPClient(mac: Sample.remote)
        func feed(_ frame: Bytes) {
            _ = ProLink.name(frame)
            _ = ProLink.fillInMAC(frame)
            _ = DHCP.strippingRoutes(frame)
            _ = filter.fromWire(frame)
            _ = filter.allowsFromTunnel(frame)
            _ = server.answer(frame)
            _ = client.handle(frame)
        }
        for frame in real {
            for size in 0 ... frame.count { feed(Bytes(frame[..<size])) }
            for _ in 0 ..< 3000 {
                var broken = Bytes(frame.prefix(Int.random(in: 0 ... frame.count, using: &random)))
                for _ in 0 ..< 4 where !broken.isEmpty {
                    broken[Int.random(in: 0 ..< broken.count, using: &random)] = UInt8.random(in: 0 ... 255, using: &random)
                }
                feed(broken)
            }
        }
    }
}

/// The Python bridge's answers for the same packets, saved when it was
/// replaced on the Mac.
final class GoldenTests: XCTestCase {
    struct Case: Decodable {
        let frame: String
        let payload: String?
        let name: String?
        let filled: String?
        let stripped: String?
        let answer: String?
        let fromWire: String?
        let fromTunnel: Bool
    }

    func testMatchesPython() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "golden", withExtension: "json"))
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: url))
        XCTAssertGreaterThan(cases.count, 100)
        var wire = DeckFilter(hostMACs: [Sample.host]), tunnel = wire
        let server = DHCPServer()
        for (index, expected) in cases.enumerated() {
            let frame = Sample.hex(expected.frame), udp = UDPPacket(frame)
            XCTAssertEqual(udp?.payload, expected.payload.map(Sample.hex), "case \(index)")
            XCTAssertEqual(ProLink.name(frame), expected.name, "case \(index)")
            XCTAssertEqual(ProLink.fillInMAC(frame), expected.filled.map(Sample.hex) ?? frame, "case \(index)")
            XCTAssertEqual(DHCP.isReply(udp) ? DHCP.strippingRoutes(frame) : nil, expected.stripped.map(Sample.hex), "case \(index)")
            XCTAssertEqual(server.answer(frame), expected.answer.map(Sample.hex), "case \(index)")
            // Both see everything, so each learns who the decks and remotes are.
            _ = tunnel.fromWire(frame)
            XCTAssertEqual(tunnel.allowsFromTunnel(frame), expected.fromTunnel, "case \(index)")
            _ = wire.allowsFromTunnel(frame)
            XCTAssertEqual(wire.fromWire(frame), expected.fromWire.map(Sample.hex), "case \(index)")
        }
    }
}
