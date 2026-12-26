import Foundation

/// Something that carries whole Ethernet frames.
protocol FramePort: AnyObject {
    /// Blocks until there are some.
    func read() throws -> [Bytes]
    func write(_ frame: Bytes) throws
}

/// The adapter that rekordbox sees.
protocol VirtualAdapter: FramePort {
    var name: String { get }
    /// Starts getting it an address, through the tunnel.
    func connect(send: @escaping (Bytes) -> Void)
    func close()
}

/// Reads and writes raw Ethernet frames on a macOS interface.
final class BPFPort: FramePort {
    // From <net/bpf.h>, whose macros Swift can't import.
    private static let setBufferLength: UInt = 0xC004_4266, setInterface: UInt = 0x8020_426C
    private static let immediate: UInt = 0x8004_4270, headerComplete: UInt = 0x8004_4275
    private static let seeSent: UInt = 0x8004_4277, promiscuous: UInt = 0x2000_4269

    private let descriptor: Int32
    private let size: Int

    init(_ interface: String) throws {
        descriptor = try Self.openDevice()
        var length: UInt32 = 1 << 18, on: UInt32 = 1, off: UInt32 = 0, request = ifreq()
        withUnsafeMutableBytes(of: &request.ifr_name) { $0.copyBytes(from: interface.utf8.prefix(15)) }
        guard ioctl(descriptor, Self.setBufferLength, &length) == 0,
              ioctl(descriptor, Self.setInterface, &request) == 0,
              ioctl(descriptor, Self.immediate, &on) == 0,
              ioctl(descriptor, Self.headerComplete, &on) == 0, // Keep our source MACs.
              ioctl(descriptor, Self.seeSent, &off) == 0, // Don't read our own writes.
              ioctl(descriptor, Self.promiscuous) == 0 else {
            let reason = String(cString: strerror(errno))
            Darwin.close(descriptor)
            throw BridgeError("Can't capture packets on \(interface): \(reason)")
        }
        size = Int(length)
    }

    deinit { Darwin.close(descriptor) }

    private static func openDevice() throws -> Int32 {
        for index in 0 ..< 256 {
            let descriptor = open("/dev/bpf\(index)", O_RDWR | O_CLOEXEC)
            if descriptor >= 0 { return descriptor }
            guard errno == EBUSY else {
                throw BridgeError("Can't open /dev/bpf\(index): \(String(cString: strerror(errno)))")
            }
        }
        throw BridgeError("All packet capture devices are in use.")
    }

    func read() throws -> [Bytes] {
        var buffer = Bytes(repeating: 0, count: size)
        while true {
            let count = Darwin.read(descriptor, &buffer, size)
            if count >= 0 { return Self.split(Bytes(buffer[..<count])) }
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    func write(_ frame: Bytes) throws {
        guard Darwin.write(descriptor, frame, frame.count) == frame.count else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Splits a read buffer into the frames it holds. Each has a header with
    /// a timestamp, captured and original lengths, and the header's length.
    static func split(_ data: Bytes) -> [Bytes] {
        var frames: [Bytes] = [], offset = 0
        while offset + 18 <= data.count {
            let (captured, original, header) = data.withUnsafeBytes {
                (Int($0.loadUnaligned(fromByteOffset: offset + 8, as: UInt32.self)),
                 Int($0.loadUnaligned(fromByteOffset: offset + 12, as: UInt32.self)),
                 Int($0.loadUnaligned(fromByteOffset: offset + 16, as: UInt16.self)))
            }
            guard header >= 18, let frame = data.bytes(at: offset + header, count: captured) else { break }
            if captured == original { frames.append(frame) }
            offset += (header + captured + 3) & ~3
        }
        return frames
    }
}

/// A pair of linked "fake Ethernet" interfaces built into macOS.
///
/// rekordbox uses the first; the bridge reads and writes the second.
/// rekordbox corrupts interface names longer than 7 characters, then thinks
/// the network is down and never finishes joining.
final class MacVirtualAdapter: VirtualAdapter {
    static let outer = "feth73", inner = "feth74"

    let name = MacVirtualAdapter.outer
    private let port: BPFPort
    private let dhcp: DHCPClient

    init() throws {
        let mac = MAC.stable("prolink-bridge-nic " + Self.hostName())
        Self.remove() // Clear leftovers from a crash.
        do {
            try Command.ifconfig(Self.outer, "create")
            try Command.ifconfig(Self.inner, "create")
            try Command.ifconfig(Self.outer, "lladdr", mac.description)
            try Command.ifconfig(Self.outer, "peer", Self.inner)
            try Command.ifconfig(Self.inner, "up")
            try Command.ifconfig(Self.outer, "up")
            port = try BPFPort(Self.inner)
        } catch {
            Self.remove()
            throw error
        }
        dhcp = DHCPClient(mac: mac)
    }

    static func remove() {
        for interface in [outer, inner] { try? Command.ifconfig(interface, "destroy") }
    }

    private static func hostName() -> String {
        var system = utsname()
        uname(&system)
        return withUnsafeBytes(of: &system.nodename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }

    func read() throws -> [Bytes] { try port.read() }
    func write(_ frame: Bytes) throws { if !dhcp.handle(frame) { try port.write(frame) } }
    func close() { Self.remove() }

    func connect(send: @escaping (Bytes) -> Void) {
        Thread.detachNewThread { [self] in
            var current: DHCPClient.Lease?
            while true {
                guard let lease = dhcp.acquire(send: send) else {
                    Thread.sleep(forTimeInterval: 3)
                    continue
                }
                if lease.address != current?.address || lease.netmask != current?.netmask {
                    do {
                        try Command.ifconfig(name, "inet", lease.address.description,
                                             "netmask", lease.netmask.description)
                    } catch {
                        Log.write("WARNING: \(error.localizedDescription)")
                        Thread.sleep(forTimeInterval: 3)
                        continue
                    }
                    current = lease
                }
                Thread.sleep(forTimeInterval: max(60, Double(lease.seconds) / 2))
            }
        }
    }
}

/// Saves frames to a file that tcpdump and Wireshark can read.
final class Recorder {
    private let file: FileHandle

    init(path: String) throws {
        guard FileManager.default.createFile(atPath: path, contents: nil),
              let file = FileHandle(forWritingAtPath: path) else {
            throw BridgeError("Can't write to \(path).")
        }
        self.file = file
        try file.write(contentsOf: Self.native([0xA1B2_C3D4, 4 << 16 | 2, 0, 0, 65535, 1]))
    }

    func add(_ frame: Bytes, at time: Date = Date()) {
        let seconds = time.timeIntervalSince1970
        let header = Self.native([UInt32(seconds), UInt32(seconds.truncatingRemainder(dividingBy: 1) * 1_000_000),
                                  UInt32(frame.count), UInt32(frame.count)])
        try? file.write(contentsOf: header + frame)
    }

    private static func native(_ words: [UInt32]) -> Data { words.withUnsafeBytes { Data($0) } }
}
