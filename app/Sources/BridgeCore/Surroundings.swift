import Foundation

/// What a side of the bridge finds on the computer it runs on.
///
/// A side decides when to use each of these, and in what order. The rehearsal
/// and the tests replace some of them, then run a side like `prolink-bridge` does.
struct Surroundings {
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    // Tailscale.
    var ownAddress: () throws -> IPv4 = Tailscale.ownAddress
    /// The address for a name or address given by the user.
    var findComputer: (String) throws -> IPv4 = Tailscale.resolve
    /// Waits for calls to this address.
    var listen: (_ here: IPv4) throws -> Tunnel = { try Tunnel(bind: Endpoint(ip: $0, port: Tunnel.port)) }
    /// Calls the other computer.
    var call: (_ other: IPv4, _ here: IPv4) throws -> Tunnel = { other, here in
        try Tunnel(bind: Endpoint(ip: here, port: 0), peer: Endpoint(ip: other, port: Tunnel.port))
    }
    var tailscale: () -> Tailscale? = Tailscale.current

    // Network adapters.
    var findDecksPort: (_ requested: String?, _ patience: TimeInterval) throws -> EthernetPort = EthernetPort.forDecks
    var openDecksPort: (_ id: String) throws -> FramePort = { try BPFPort($0) }
    var makeAdapter: () throws -> VirtualAdapter = { try MacVirtualAdapter() }
    var hostMACs: () -> Set<MAC> = LocalAddress.hostMACs
    var addresses: () -> [LocalAddress] = LocalAddress.all

    /// Where prepared tracks are kept.
    var trackStore: () -> TrackStore = { TrackStore() }

    /// How long to wait before trying again when something isn't ready.
    var retryDelay: TimeInterval = 2
    /// How long a router gets to answer each time we ask for one.
    var routerPatience: TimeInterval = 1.5
    /// How often to look for a router while we hand out addresses.
    var routerCheckInterval: TimeInterval = 30
}
