import Foundation
import SystemConfiguration

public enum Route: Equatable, Hashable {
    case direct
    /// Through another computer, when no direct connection is possible.
    case relayed
}

/// Another computer on Tailscale that could run the other end.
public struct Peer: Equatable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let ip: String
    public let online: Bool
    /// Stable Tailscale identity for authorizing a remote start.
    public let nodeID: String?
    /// How Tailscale reaches it, or nil if it hasn't lately.
    public let route: Route?

    public init(id: String, name: String, ip: String, online: Bool, route: Route? = nil,
                nodeID: String? = nil) {
        self.id = id
        self.name = name
        self.ip = ip
        self.online = online
        self.nodeID = nodeID
        self.route = route
    }
}

public struct Tailscale: Equatable {
    /// False while Tailscale is off, signed out or still starting. It may then
    /// list no computers, or only what it remembers.
    public let isRunning: Bool
    /// Computers that could run the bridge, online ones first.
    public let peers: [Peer]
    public var localIP: String? = nil

    static let programs = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                           "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]

    public static func isAddress(_ ip: String) -> Bool {
        guard let address = IPv4(ip) else { return false }
        return Tunnel.tailnet.contains(address)
    }

    /// Nil if Tailscale isn't installed or doesn't answer.
    public static func current() -> Tailscale? {
        // Under sudo, ask as the user: the Mac app only answers its own.
        let user = ProcessInfo.processInfo.environment["SUDO_USER"]
        let prefix = user.map { ["/usr/bin/sudo", "-u", $0] } ?? []
        for program in programs where FileManager.default.isExecutableFile(atPath: program) {
            let command = prefix + ["/usr/bin/env", "TAILSCALE_BE_CLI=1", program, "status", "--json"]
            if let data = try? Command.output(command[0], Array(command.dropFirst())),
               let status = parse(data) { return status }
        }
        return nil
    }

    static func parse(_ data: Data) -> Tailscale? {
        struct Status: Decodable {
            struct Node: Decodable {
                let ID: String?
                let DNSName: String?
                let HostName: String?
                let OS: String?
                let Online: Bool?
                let TailscaleIPs: [String]?
                let Active: Bool?
                let CurAddr: String?
            }
            let BackendState: String?
            let TailscaleIPs: [String]?
            let Peer: [String: Node]?
        }
        guard let status = try? JSONDecoder().decode(Status.self, from: data) else { return nil }
        let peers = (status.Peer ?? [:]).values.compactMap { node -> Peer? in
            guard ["macOS", "windows"].contains(node.OS ?? ""),
                  let ip = node.TailscaleIPs?.first(where: { !$0.contains(":") }) else { return nil }
            let id = node.DNSName.flatMap { $0.isEmpty ? nil : $0 } ?? node.HostName ?? ip
            let nodeID = node.ID?.isEmpty == false ? node.ID : nil
            return Peer(id: id, name: id.split(separator: ".").first.map(String.init) ?? id,
                        ip: ip, online: node.Online ?? false,
                        route: node.Active == true ? (node.CurAddr ?? "").isEmpty ? .relayed : .direct : nil,
                        nodeID: nodeID)
        }
        .sorted { ($0.online ? 0 : 1, $0.name, $0.id) < ($1.online ? 0 : 1, $1.name, $1.id) }
        let local = status.TailscaleIPs?.first { ip in
            guard let address = IPv4(ip) else { return false }
            return Tunnel.tailnet.contains(address)
        }
        return Tailscale(isRunning: status.BackendState == "Running", peers: peers, localIP: local)
    }

    /// How Tailscale reaches the computer with this address.
    public func route(to ip: String) -> Route? { peers.first { $0.ip == ip }?.route }

    /// How Tailscale reaches these computers now. Leaves out those it hasn't reached lately.
    public static func routes(to ips: [String]) -> [String: Route] {
        let tailscale = current()
        return Dictionary(ips.map { ($0, tailscale?.route(to: $0)) }) { $1 }.compactMapValues { $0 }
    }

    /// The computer whose full or short name matches.
    static func find(_ wanted: String, in peers: [Peer]) throws -> Peer {
        func plain(_ name: String) -> String { name.lowercased().trimmingCharacters(in: ["."]) }
        let matches = peers.filter { [plain($0.id), plain($0.name)].contains(plain(wanted)) }
        if matches.count == 1 { return matches[0] }
        let online = peers.filter(\.online).map { "  \(plain($0.id))" }
        throw BridgeError("\(matches.isEmpty ? "No computer is" : "More than one computer is") called \"\(wanted)\" "
            + "on Tailscale. Online computers:\n" + (online.isEmpty ? "  none" : online.joined(separator: "\n")))
    }

    /// The Tailscale address for a name or address given by the user.
    static func resolve(_ wanted: String) throws -> IPv4 {
        var address = IPv4(wanted)
        if address == nil {
            guard let tailscale = current() else {
                throw BridgeError("Can't ask Tailscale for the other computer. Pass its 100.x.y.z address to --to instead.")
            }
            let peer = try find(wanted, in: tailscale.peers)
            if !peer.online { Log.write("\(peer.name) is offline on Tailscale; waiting for it") }
            address = IPv4(peer.ip)
        }
        guard let address, Tunnel.tailnet.contains(address) else {
            throw BridgeError("\(wanted) is not a Tailscale address.")
        }
        return address
    }

    static func ownAddress() throws -> IPv4 {
        // Connecting a UDP socket sends nothing; it only picks the local address
        // that would be used to reach Tailscale's own service address.
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(descriptor) }
        var address = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let connected = Endpoint(ip: IPv4("100.100.100.100")!, port: 53).withAddress { connect(descriptor, $0, $1) }
        withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(descriptor, $0, &length) }
        }
        guard connected == 0, Tunnel.tailnet.contains(Endpoint(address).ip) else {
            throw BridgeError("Tailscale isn't connected. Open it, sign in, and try again.", waitingFor: .noTailscale)
        }
        return Endpoint(address).ip
    }
}

public struct EthernetPort: Equatable, Identifiable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// Wired ports, leaving out Wi-Fi and Thunderbolt.
    public static func all() -> [EthernetPort] {
        let interfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface] ?? []
        return interfaces.compactMap { interface in
            guard SCNetworkInterfaceGetInterfaceType(interface) == kSCNetworkInterfaceTypeEthernet,
                  let id = SCNetworkInterfaceGetBSDName(interface) as String? else { return nil }
            let port = EthernetPort(id: id, name: SCNetworkInterfaceGetLocalizedDisplayName(interface) as String? ?? id)
            return port.isThunderbolt ? nil : port
        }
    }

    var isThunderbolt: Bool {
        name.range(of: #"thunderbolt \d"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Whether a cable is connected to something that's switched on.
    var isActive: Bool {
        let store = SCDynamicStoreCreate(nil, "prolink-bridge" as CFString, nil, nil)
        let link = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(id)/Link" as CFString) as? [String: Any]
        return link?["Active"] as? Bool ?? false
    }

    /// The port the decks are on, waiting a little for one to come up.
    static func forDecks(requested: String?, patience: TimeInterval) throws -> EthernetPort {
        let ports = all(), candidates = ports.filter { requested == nil || $0.id == requested }
        if let requested, candidates.isEmpty {
            let listing = ports.map { "\($0.id) (\($0.name))" }.joined(separator: ", ")
            throw BridgeError("\(requested) is not a wired Ethernet port. Wired ports: "
                + (listing.isEmpty ? "none" : listing), waitingFor: .noCable)
        }
        for port in candidates { try? Command.ifconfig(port.id, "up") }
        let deadline = Date().addingTimeInterval(patience)
        while true {
            if let port = try choose(from: candidates.filter(\.isActive)) { return port }
            guard Date() < deadline else {
                throw BridgeError("No Ethernet cable detected. Connect this Mac to the decks' switch with a USB "
                    + "Ethernet adapter.", waitingFor: .noCable)
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }

    static func choose(from active: [EthernetPort]) throws -> EthernetPort? {
        guard active.count > 1 else { return active.first }
        throw BridgeError("More than one Ethernet port is connected: \(active.map(\.id).joined(separator: ", ")). "
            + "Pick one with --interface.", waitingFor: .manyPorts)
    }
}

/// An IPv4 address on this computer.
struct LocalAddress: Equatable {
    let interface: String
    let ip: IPv4
    let prefix: Int

    var network: IPv4Network { IPv4Network(ip, prefix: prefix) }

    /// Another address here whose network overlaps this one, so that traffic
    /// for the decks could go the wrong way.
    func clash(in addresses: [LocalAddress]) -> LocalAddress? {
        addresses.first { $0.interface != interface && $0.network.overlaps(network) }
    }

    static func all() -> [LocalAddress] {
        interfaces { entry in
            guard let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_INET),
                  let mask = entry.ifa_netmask else { return nil }
            func value(_ pointer: UnsafeMutablePointer<sockaddr>) -> UInt32 {
                pointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            }
            return LocalAddress(interface: String(cString: entry.ifa_name), ip: IPv4(value(address)),
                                prefix: value(mask).nonzeroBitCount)
        }
    }

    static func hostMACs() -> Set<MAC> {
        Set(interfaces { entry in
            guard let address = entry.ifa_addr, address.pointee.sa_family == sa_family_t(AF_LINK) else { return nil }
            let header = address.withMemoryRebound(to: sockaddr_dl.self, capacity: 1) { $0.pointee }
            guard header.sdl_alen == 6, let start = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) else { return nil }
            let raw = UnsafeRawPointer(address) + start + Int(header.sdl_nlen)
            return MAC(Bytes(UnsafeRawBufferPointer(start: raw, count: 6)))
        })
    }

    private static func interfaces<T>(_ read: (ifaddrs) -> T?) -> [T] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { $0.flatMap { read($0.pointee) } }
    }
}
