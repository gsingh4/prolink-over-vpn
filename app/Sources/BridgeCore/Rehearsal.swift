import Foundation

/// Tries the bridge on one Mac with a simulated CDJ. Needs root.
///
/// Uses the real macOS virtual adapters and address assignment; only the decks
/// and the Tailscale hop are simulated. Everything it creates is removed.
public final class Rehearsal {
    private static let wire = "feth7350", wireFar = "feth7351"

    private let lock = NSLock()
    /// Why a side stopped, if one did. Under `lock`.
    private var failure: Error?

    public init() {}

    public func cleanUp() {
        MacVirtualAdapter.remove()
        for name in [Self.wire, Self.wireFar] { try? Command.ifconfig(name, "destroy") }
    }

    /// Whether everything passed.
    public func run() throws -> Bool {
        defer { cleanUp() }
        cleanUp()
        Tunnel.tailnet = IPv4Network(IPv4("127.0.0.0")!, prefix: 8)
        for name in [Self.wire, Self.wireFar] { try Command.ifconfig(name, "create") }
        try Command.ifconfig(Self.wire, "peer", Self.wireFar)
        for name in [Self.wire, Self.wireFar] { try Command.ifconfig(name, "up") }

        let here = IPv4("127.0.0.1")!, loopback = Endpoint(ip: here, port: 0)
        let far = try Tunnel(bind: loopback), near = try Tunnel(bind: loopback, peer: far.socket.local)
        var surroundings = Surroundings()
        surroundings.ownAddress = { here }
        surroundings.findComputer = { _ in here }
        surroundings.listen = { _ in far }
        surroundings.call = { _, _ in near }
        surroundings.findDecksPort = { _, _ in EthernetPort(id: Self.wire, name: "a simulated deck network") }
        surroundings.hostMACs = { [] } // Both ends are on this Mac, so its rekordbox has to count as another computer's.
        let options = DecksOptions(to: "", also: nil, interface: nil, dhcp: .on, record: nil, readAhead: false)
        let remote = RekordboxSide(in: surroundings), decks = DecksSide(options, in: surroundings)
        let cdj = SimulatedCDJ(try BPFPort(Self.wireFar))
        for side in [decks, remote] {
            Thread.detachNewThread { [self] in
                do { try side.run() } catch { lock.withLock { failure = failure ?? error } }
            }
        }
        defer {
            decks.stop()
            remote.stop()
        }

        let mine = try wait(40) { // The decks side first looks for a router.
            LocalAddress.all().first { $0.interface == MacVirtualAdapter.outer && DHCPServer.network.contains($0.ip) }
        }
        guard check("virtual adapter got an address from the bridge", mine != nil), let mine else { return false }

        let big = (0 ..< 1400).map { _ in UInt8.random(in: 0 ... 255) }
        let socket = try UDPSocket(bind: Endpoint(ip: mine.ip, port: 0), timeout: 5)
        socket.send(big, to: Endpoint(ip: SimulatedCDJ.ip, port: 50002))
        var passed = true
        let asker = try wait(5) { cdj.sender(of: big) }
        passed = check("this Mac can send to the simulated CDJ", asker != nil)
        if let asker {
            cdj.send(big, to: asker, mine.ip, port: socket.local.port)
            passed = check("the simulated CDJ can send back", socket.receive()?.data == big,
                           hint: "The macOS firewall may be blocking it.") && passed
        }
        print("\nNow open rekordbox (restart it if it was already open). Waiting up to 3 minutes...")
        let joined = try wait(180) { cdj.names.isEmpty ? nil : cdj.names.sorted().joined(separator: ", ") }
        return check("rekordbox joined the simulated deck network" + (joined.map { " (\($0))" } ?? ""), joined != nil,
                     hint: "It never finished joining.") && passed
    }

    private func check(_ label: String, _ passed: Bool, hint: String = "") -> Bool {
        print("\(passed ? "PASS" : "FAIL")  \(label)" + (passed || hint.isEmpty ? "" : "\n      \(hint)"))
        return passed
    }

    private func wait<T>(_ seconds: TimeInterval, _ result: () -> T?) throws -> T? {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if let failure = lock.withLock({ failure }) { throw failure }
            if let result = result() { return result }
            Thread.sleep(forTimeInterval: 0.25)
        }
        return nil
    }
}

/// Announces itself, answers ARP, and remembers what it was sent.
private final class SimulatedCDJ {
    static let mac = MAC([0xC8, 0x3D, 0xFC, 0x0A, 0x0B, 0x0C])!, ip = IPv4("10.77.83.5")!

    private let port: BPFPort
    private let lock = NSLock()
    private var received: [(MAC, Bytes)] = []
    private var heard: Set<String> = []

    var names: Set<String> { lock.withLock { heard } }
    func sender(of payload: Bytes) -> MAC? { lock.withLock { received.first { $0.1 == payload }?.0 } }

    init(_ port: BPFPort) {
        self.port = port
        Thread.detachNewThread {
            while true {
                try? port.write(Self.keepAlive)
                Thread.sleep(forTimeInterval: 1.5)
            }
        }
        Thread.detachNewThread { [self] in
            while let frames = try? port.read() { frames.forEach(handle) }
        }
    }

    func send(_ payload: Bytes, to mac: MAC, _ ip: IPv4, port destination: UInt16) {
        try? port.write(UDPPacket.build(from: Self.mac, Self.ip, 50002, to: mac, ip, destination, payload))
    }

    private static let keepAlive: Bytes = {
        let payload = ProLink.magic + [0x06, 0x00] + Bytes("CDJ-SIMULATED".utf8).padded(to: 20)
            + [1, 2, 0, 0x36, 3, 1] + mac.bytes + ip.bytes + [1, 0, 0, 0, 1, 0]
        return UDPPacket.build(from: mac, ip, 50000, to: .broadcast, DHCPServer.network.broadcast, 50000, payload)
    }()

    private func handle(_ frame: Bytes) {
        if frame.etherType == EtherType.arp {
            guard frame.bytes(at: 38, count: 4) == Self.ip.bytes, frame.uint16(at: 20) == 1,
                  let asker = frame.bytes(at: 22, count: 10) else { return }
            try? port.write(frame[6 ..< 12] + Self.mac.bytes + frame[12 ..< 20] + [0, 2] + Self.mac.bytes
                + Self.ip.bytes + asker)
        } else if let name = ProLink.name(frame) {
            lock.withLock { _ = heard.insert(name) }
        } else if frame.destination == Self.mac, let udp = UDPPacket(frame), let source = frame.source {
            lock.withLock { received.append((source, udp.payload)) }
        }
    }
}
