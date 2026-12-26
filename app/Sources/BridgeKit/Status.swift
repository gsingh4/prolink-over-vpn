import Foundation

/// Which end of the bridge this Mac is.
public enum Role: String, CaseIterable, Sendable {
    case decks, rekordbox
}

/// One line of JSON from prolink_bridge.py.
public enum BridgeMessage: Equatable {
    case status(BridgeStatus)
    case log(time: String, text: String)
    case error(String)

    public init?(line: Data) {
        struct Envelope: Decodable {
            let type: String
            let time: String?
            let text: String?
        }
        let decoder = JSONDecoder()
        guard let envelope = try? decoder.decode(Envelope.self, from: line) else { return nil }
        switch envelope.type {
        case "status":
            guard let status = try? decoder.decode(BridgeStatus.self, from: line) else { return nil }
            self = .status(status)
        case "log":
            self = .log(time: envelope.time ?? "", text: envelope.text ?? "")
        case "error":
            self = .error(envelope.text ?? "")
        default:
            return nil
        }
    }
}

public struct BridgeStatus: Decodable, Equatable {
    public struct Device: Decodable, Equatable, Hashable {
        public enum Kind: String, Decodable { case deck, rekordbox }
        public let name: String
        public let ip: String
        public let kind: Kind

        public init(name: String, ip: String, kind: Kind) {
            self.name = name
            self.ip = ip
            self.kind = kind
        }
    }

    public struct Problem: Decodable, Equatable {
        public let code: String
        public let text: String
        public let device: String

        public init(code: String, text: String = "", device: String = "") {
            self.code = code
            self.text = text
            self.device = device
        }
    }

    public var up: Bool
    public var waiting: Bool
    public var rtt: Int?
    public var devices: [Device]
    public var problems: [Problem]

    public init(up: Bool, waiting: Bool = false, rtt: Int? = nil,
                devices: [Device] = [], problems: [Problem] = []) {
        self.up = up
        self.waiting = waiting
        self.rtt = rtt
        self.devices = devices
        self.problems = problems
    }
}

/// What the app is doing, from the user's point of view.
public enum Phase: Equatable {
    case needsSetup
    case off
    case starting
    case running(BridgeStatus)
    case failed(String)

    /// Whether there is a bridge to disconnect.
    public var isActive: Bool {
        switch self {
        case .starting, .running: return true
        case .needsSetup, .off, .failed: return false
        }
    }
}

/// How a status should feel. Views turn this into a glyph and a colour.
public enum Tone: CaseIterable {
    /// Nothing is running.
    case idle
    /// Under way, or waiting for an ordinary next step.
    case working
    /// Everything is linked.
    case ready
    /// Something is wrong and needs the user.
    case attention
}

/// The words for a phase: what is happening, then what to do about it.
public struct Summary: Equatable {
    public let tone: Tone
    public let title: String
    public let detail: String

    public init(_ tone: Tone, _ title: String, _ detail: String) {
        self.tone = tone
        self.title = title
        self.detail = detail
    }

    public init(phase: Phase, role: Role?, peer: String?) {
        let other = peer ?? "the other computer"
        let role = role ?? .decks
        switch phase {
        case .needsSetup:
            self.init(.idle, "Not set up yet", "Choose what this Mac does in Settings.")
        case .off:
            self.init(.idle, "Not connected", role == .decks
                ? "Connect to use rekordbox on \(other)."
                : "Connect to use this Mac's rekordbox on your decks.")
        case .starting:
            self.init(.working, "Starting…", "macOS asks for your password first.")
        case .failed(let message):
            self.init(.attention, "Couldn't connect", message)
        case .running(let status):
            if let problem = status.problems.first {
                self.init(problem: problem, role: role, other: other)
            } else if !status.up {
                self.init(.working, role == .decks ? "Looking for \(other)…" : "Waiting for the decks…",
                          "Connect ProLink Bridge on the other computer too.")
            } else {
                self.init(.ready, "Linked", role == .decks
                    ? "\(Self.decks(in: status)) can play from \(other)."
                    : "Click LINK in rekordbox to play on \(Self.decks(in: status)).")
            }
        }
    }

    private init(problem: BridgeStatus.Problem, role: Role, other: String) {
        switch (problem.code, role) {
        case ("no_cable", _):
            self.init(.working, "Plug in the decks", "Connect this Mac to the decks with an Ethernet cable.")
        case ("many_ports", _):
            self.init(.attention, "Choose an Ethernet port", "More than one cable is connected. Pick the decks' port in Settings, then reconnect.")
        case ("no_tailscale", _):
            self.init(.attention, "Tailscale is off", "Open Tailscale and sign in.")
        case ("version", _):
            self.init(.attention, "Update the other computer", "Install this version of ProLink Bridge on \(other), then reconnect.")
        case ("old_address", _):
            self.init(.attention, "Restart \(problem.device)", "Turn it off and on while ProLink Bridge stays connected.")
        case ("no_decks", .decks):
            self.init(.working, "Turn on your decks", "If they're on, check the Ethernet cable.")
        case ("no_decks", .rekordbox):
            self.init(.working, "No decks yet", "Turn on the decks at the other end.")
        case ("no_rekordbox", .decks):
            self.init(.working, "Open rekordbox", "Use EXPORT mode on \(other). If it's open, restart it.")
        case ("no_rekordbox", .rekordbox):
            self.init(.working, "Open rekordbox", "Use EXPORT mode. If it's open, restart it.")
        case ("clash", _):
            self.init(.attention, "Networks overlap", "Unplug the router from the decks' switch, then reconnect on that Mac.")
        case ("no_address", _):
            self.init(.attention, "Can't join the decks", "Disconnect and reconnect on the Mac by the decks.")
        default:
            self.init(.attention, "Needs attention", problem.text.capitalizedFirst)
        }
    }

    private static func decks(in status: BridgeStatus) -> String {
        let names = status.devices.filter { $0.kind == .deck }.map(\.name)
        return names.isEmpty ? "Your decks" : ListFormatter.localizedString(byJoining: names)
    }
}

extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}
