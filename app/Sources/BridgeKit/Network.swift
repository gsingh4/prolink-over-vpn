import Foundation

/// Another computer on Tailscale that could run the other end.
public struct Peer: Equatable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let ip: String
    public let online: Bool

    public init(id: String, name: String, ip: String, online: Bool) {
        self.id = id
        self.name = name
        self.ip = ip
        self.online = online
    }
}

public struct Tailscale: Equatable {
    /// False while Tailscale is off, signed out or still starting. It may then
    /// list no computers, or only what it remembers.
    public let isRunning: Bool
    /// Computers that could run the bridge, online ones first.
    public let peers: [Peer]

    static let programs = ["/Applications/Tailscale.app/Contents/MacOS/Tailscale",
                           "/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale"]

    /// Nil if Tailscale isn't installed or doesn't answer.
    public static func current() -> Tailscale? {
        for program in programs where FileManager.default.isExecutableFile(atPath: program) {
            if let data = try? Command.output(program, ["status", "--json"],
                                              environment: ["TAILSCALE_BE_CLI": "1"]),
               let status = parse(data) { return status }
        }
        return nil
    }

    static func parse(_ data: Data) -> Tailscale? {
        struct Status: Decodable {
            struct Node: Decodable {
                let DNSName: String?
                let HostName: String?
                let OS: String?
                let Online: Bool?
                let TailscaleIPs: [String]?
            }
            let BackendState: String?
            let Peer: [String: Node]?
        }
        guard let status = try? JSONDecoder().decode(Status.self, from: data) else { return nil }
        let peers = (status.Peer ?? [:]).values.compactMap { node -> Peer? in
            guard ["macOS", "windows"].contains(node.OS ?? ""),
                  let ip = node.TailscaleIPs?.first(where: { !$0.contains(":") }) else { return nil }
            let id = node.DNSName.flatMap { $0.isEmpty ? nil : $0 } ?? node.HostName ?? ip
            return Peer(id: id, name: id.split(separator: ".").first.map(String.init) ?? id,
                        ip: ip, online: node.Online ?? false)
        }
        .sorted { ($0.online ? 0 : 1, $0.name, $0.id) < ($1.online ? 0 : 1, $1.name, $1.id) }
        return Tailscale(isRunning: status.BackendState == "Running", peers: peers)
    }
}

public struct EthernetPort: Equatable, Identifiable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }

    /// Wired ports, by the same rule as prolink_bridge.py.
    public static func all() -> [EthernetPort] {
        guard let data = try? Command.output("/usr/sbin/networksetup", ["-listallhardwareports"]) else { return [] }
        return parse(String(decoding: data, as: UTF8.self))
    }

    static func parse(_ text: String) -> [EthernetPort] {
        var ports: [EthernetPort] = [], name: String?
        for line in text.split(separator: "\n") {
            if line.hasPrefix("Hardware Port: ") {
                name = String(line.dropFirst(15))
            } else if line.hasPrefix("Device: "), let label = name {
                let excluded = label.range(of: #"wi-?fi|thunderbolt \d|bridge"#,
                                           options: [.regularExpression, .caseInsensitive]) != nil
                if !excluded { ports.append(EthernetPort(id: String(line.dropFirst(8)), name: label)) }
                name = nil
            }
        }
        return ports
    }
}
