import XCTest
@testable import BridgeCore

extension Surroundings {
    /// A computer where everything is ready at once and nothing is real, except tunnels on this Mac.
    ///
    /// - Parameter tunnels: One for each other computer. By default, one that never answers.
    static func fake(_ port: FakePort = FakePort(), tunnels: [Tunnel]? = nil,
                     clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) -> Surroundings {
        var surroundings = Surroundings(), left = tunnels
        func next(_ peer: Endpoint?) throws -> Tunnel {
            try left?.removeFirst() ?? Tunnel(bind: loopback, peer: peer)
        }
        surroundings.clock = clock
        surroundings.ownAddress = { loopback.ip }
        surroundings.findComputer = { try XCTUnwrap(IPv4($0)) }
        surroundings.listen = { _ in try next(nil) }
        surroundings.call = { other, _ in try next(Endpoint(ip: other, port: 9)) }
        surroundings.tailscale = { nil }
        surroundings.findDecksPort = { _, _ in EthernetPort(id: "en7", name: "Fake") }
        surroundings.openDecksPort = { _ in port }
        surroundings.makeAdapter = { port }
        surroundings.hostMACs = { [Sample.host] }
        surroundings.addresses = { [] }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        surroundings.trackStore = { TrackStore(folder: folder) } // Not there, and so empty.
        surroundings.retryDelay = 0.01
        surroundings.routerPatience = 0
        surroundings.routerCheckInterval = 0.01
        return surroundings
    }
}

extension DecksSide {
    /// - Parameter computers: How many run rekordbox.
    convenience init(dhcp: DHCPMode? = nil, readAhead: Bool = false, computers: Int = 1, feed: StatusFeed? = nil,
                     in surroundings: Surroundings = .fake()) {
        self.init(DecksOptions(to: "127.0.0.1", also: computers > 1 ? "127.0.0.2" : nil, interface: nil, dhcp: dhcp,
                               record: nil, readAhead: readAhead), feed: feed, in: surroundings)
    }
}

extension BridgeSide {
    /// Starts it without its loop, for a test that decides itself when things happen. Ends it after the test.
    ///
    /// The decks side reads its port from then on, so give it frames through the port or the hooks, not both.
    func started(in test: XCTestCase) throws -> Self {
        test.addTeardownBlock { self.end() }
        try start()
        return self
    }

    /// Stops it, and the thread that reads its port.
    func end() {
        stop()
        (port as? FakePort)?.fail()
    }

    var tunnel: Tunnel { links[0].tunnel }
    func fromTunnel(_ frame: Bytes) { fromTunnel(frame, links[0]) }

    func runInBackground() { Thread.detachNewThread { try? self.run() } }
}

/// Both ends of the bridge, running, with only what is around them faked.
final class RunningBridge {
    let decks: DecksSide, remotes: [RekordboxSide]
    let atDecks = FakePort(), atRekordbox: [FakePort]

    /// - Parameter computers: How many run rekordbox.
    init(dhcp: DecksSide.DHCPMode? = nil, readAhead: Bool = false, computers: Int = 1,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) throws {
        let far = try (0 ..< computers).map { _ in try Tunnel(bind: loopback) }
        let near = try far.map { try Tunnel(bind: loopback, peer: $0.socket.local) }
        let ports = far.map { _ in FakePort() }
        atRekordbox = ports
        remotes = zip(ports, far).map { RekordboxSide(in: .fake($0, tunnels: [$1])) }
        decks = DecksSide(dhcp: dhcp, readAhead: readAhead, computers: computers, in: .fake(atDecks, tunnels: near, clock: clock))
        sides.forEach { $0.runInBackground() }
        waitUntil { self.sides.allSatisfy { side in side.state.sync { !side.links.isEmpty && side.links.allSatisfy(\.tunnel.isUp) } } }
    }

    private var sides: [BridgeSide] { remotes + [decks] }

    func stop() { sides.forEach { $0.end() } }
}

/// The app's end of a side's connection to it.
final class FakeApp {
    let feed: StatusFeed
    private let descriptor: Int32
    private let lock = NSLock()
    private var received: [BridgeStatus] = []

    var statuses: [BridgeStatus] { lock.withLock { received } }

    init() throws {
        var ends: [Int32] = [0, 0]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &ends) == 0 else { throw POSIXError(.EMFILE) }
        feed = StatusFeed(connection: ends[0])
        descriptor = ends[1]
        feed.whenAppCloses {} // Reads commands until then.
        Thread.detachNewThread { [weak self, descriptor] in
            let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var pending = Data()
            while case let data = file.availableData, !data.isEmpty {
                pending += data
                while let end = pending.firstIndex(of: 0x0A) {
                    let message = BridgeMessage(line: Data(pending[..<end]))
                    pending = Data(pending[(end + 1)...])
                    guard case .status(let status)? = message else { continue }
                    self?.lock.withLock { self?.received.append(status) }
                }
            }
        }
    }

    func send(_ command: BridgeCommand) {
        let line = Bytes(command.line)
        XCTAssertEqual(write(descriptor, line, line.count), line.count)
    }

    func close() { shutdown(descriptor, SHUT_RDWR) }
}
