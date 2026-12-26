import CryptoKit
import Foundation

public typealias Bytes = [UInt8]

/// Reading packets goes through these, because anything on the network can
/// send a short or malformed one, and reading past the end of an array would
/// crash the bridge.
extension Array where Element == UInt8 {
    func bytes(at offset: Int, count length: Int) -> Bytes? {
        guard offset >= 0, length >= 0, offset <= count - length else { return nil }
        return Bytes(self[offset ..< offset + length])
    }

    func uint16(at offset: Int) -> UInt16? {
        guard offset >= 0, offset <= count - 2 else { return nil }
        return UInt16(self[offset]) << 8 | UInt16(self[offset + 1])
    }

    func uint32(at offset: Int) -> UInt32? {
        guard let high = uint16(at: offset), let low = uint16(at: offset + 2) else { return nil }
        return UInt32(high) << 16 | UInt32(low)
    }

    /// Replaces bytes in place. Whatever wouldn't fit is dropped.
    mutating func overwrite(at offset: Int, with new: Bytes) {
        guard offset >= 0 else { return }
        for (index, byte) in new.enumerated() where offset + index < count { self[offset + index] = byte }
    }

    func padded(to length: Int) -> Bytes {
        self + Bytes(repeating: 0, count: Swift.max(0, length - count))
    }

    init(_ value: UInt16) { self = [UInt8(value >> 8), UInt8(value & 0xFF)] }
    init(_ value: UInt32) { self = Bytes(UInt16(value >> 16)) + Bytes(UInt16(value & 0xFFFF)) }
}

public struct MAC: Hashable, CustomStringConvertible {
    public let bytes: Bytes

    public init?(_ bytes: Bytes?) {
        guard let bytes, bytes.count == 6 else { return nil }
        self.bytes = bytes
    }

    static let broadcast = MAC(Bytes(repeating: 0xFF, count: 6))!

    /// A locally administered address that stays the same between runs.
    static func stable(_ seed: String) -> MAC {
        MAC([0x02] + SHA256.hash(data: Data(seed.utf8)).prefix(5))!
    }

    var isMulticast: Bool { bytes[0] & 1 == 1 }
    public var description: String { bytes.map { String(format: "%02x", $0) }.joined(separator: ":") }
}

public struct IPv4: Hashable, CustomStringConvertible {
    public let value: UInt32

    public init(_ value: UInt32) { self.value = value }

    public init?(_ text: String) {
        var address = in_addr()
        guard inet_pton(AF_INET, text, &address) == 1 else { return nil }
        value = UInt32(bigEndian: address.s_addr)
    }

    init?(_ bytes: Bytes?) {
        guard let bytes, bytes.count == 4, let value = bytes.uint32(at: 0) else { return nil }
        self.value = value
    }

    static let zero = IPv4(0)
    static let broadcast = IPv4(.max)

    var bytes: Bytes { Bytes(value) }
    public var description: String { bytes.map(String.init).joined(separator: ".") }
}

public struct IPv4Network: Equatable {
    let base: IPv4
    let prefix: Int

    init(_ address: IPv4, prefix: Int) {
        self.prefix = prefix
        base = IPv4(address.value & Self.mask(prefix))
    }

    static func mask(_ prefix: Int) -> UInt32 { prefix <= 0 ? 0 : UInt32.max << UInt32(32 - min(prefix, 32)) }

    var netmask: IPv4 { IPv4(Self.mask(prefix)) }
    var broadcast: IPv4 { IPv4(base.value | ~Self.mask(prefix)) }

    func contains(_ address: IPv4) -> Bool { address.value & Self.mask(prefix) == base.value }
    func overlaps(_ other: IPv4Network) -> Bool { contains(other.base) || other.contains(base) }
}
