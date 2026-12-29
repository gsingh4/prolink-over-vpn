import BridgeCore
import Foundation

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

    /// Not connected, above a list of computers to connect to.
    public static let chooseComputer = Summary(.idle, "Not connected", "Choose a computer to connect.")

    /// `settings` are those of the connection, or for the next one.
    public init(phase: Phase, settings: BridgeSettings?, asksPassword: Bool = true) {
        let names = settings?.names ?? [:], role = settings?.role ?? .decks
        let other = names.isEmpty ? "the other computer" : ListFormatter.localizedString(byJoining: names.values.sorted())
        switch phase {
        case .needsSetup:
            self.init(.idle, "Not set up yet", "Choose what this Mac does in Settings.")
        case .off:
            self.init(.idle, "Not connected", role == .decks
                ? "Connect to use rekordbox on \(other)."
                : "Connect to use this Mac's rekordbox on your decks.")
        case .starting:
            self.init(.working, "Starting…", asksPassword ? "macOS asks for your password first." : "This takes a few seconds.")
        case .failed(let message):
            self.init(.attention, "Couldn't connect", message)
        case .running(let status):
            if let problem = status.problems.first {
                self.init(problem: problem, role: role, other: problem.computer.flatMap { names[$0] } ?? other)
            } else if let gone = Self.names(of: status.links.filter(\.isBridgingGap), names),
                      let here = Self.names(of: status.links.filter { $0.up && $0.hasRekordbox }, names) {
                self.init(.attention, "\(gone) dropped out", "Reconnecting. \(Self.decks(in: status)) can still play from \(here).")
            } else if let gone = Self.names(of: status.links.filter(\.isBridgingGap), names) {
                self.init(.attention, "Connection dropped", status.players.contains { $0.fetched == 1 }
                    ? "Reconnecting to \(gone). Fully loaded tracks should keep playing."
                    : "Reconnecting to \(gone).")
            } else if !status.up {
                self.init(.working, role == .decks ? "Looking for \(other)…" : "Waiting for the decks…",
                          "Connect ProLink Bridge on the other computer too.")
            } else {
                let here = Self.names(of: status.links.filter { $0.up && $0.hasRekordbox }, names) ?? other
                let missing = Self.names(of: status.links.filter { !$0.up }, names).map { " Waiting for \($0)." }
                    ?? Self.names(of: status.links.filter { !$0.hasRekordbox }, names).map { " Open rekordbox on \($0)." } ?? ""
                self.init(.ready, "Linked", role == .decks
                    ? "\(Self.decks(in: status)) can play from \(here).\(missing)"
                    : "Click LINK in rekordbox to play on \(Self.decks(in: status)).")
            }
        }
    }

    private init(problem: BridgeStatus.Problem, role: Role, other: String) {
        let library = role == .decks ? other : "this Mac" // The computer with the tracks.
        switch (problem.code, role) {
        case (.noCable, _):
            self.init(.working, "Plug in the decks", "Connect this Mac to the decks with an Ethernet cable.")
        case (.manyPorts, _):
            self.init(.attention, "Choose an Ethernet port", "More than one cable is connected. Pick the decks' port in Settings, then reconnect.")
        case (.noTailscale, _):
            self.init(.attention, "Tailscale is off", "Open Tailscale and sign in.")
        case (.version, _):
            self.init(.attention, "Update the other computer", "Install this version of ProLink Bridge on \(other), then reconnect.")
        case (.oldAddress, _):
            self.init(.attention, "Restart \(problem.name)", "Turn it off and on while ProLink Bridge stays connected.")
        case (.noDecks, .decks):
            self.init(.working, "Turn on your decks", "If they're on, check the Ethernet cable.")
        case (.noDecks, .rekordbox):
            self.init(.working, "No decks yet", "Turn on the decks at the other end.")
        case (.noRekordbox, .decks):
            self.init(.working, "Open rekordbox", "Use EXPORT mode on \(other). If it's open, restart it.")
        case (.noRekordbox, .rekordbox):
            self.init(.working, "Open rekordbox", "Use EXPORT mode. If it's open, restart it.")
        case (.clash, _):
            self.init(.attention, "Networks overlap", "Unplug the router from the decks' switch, then reconnect on that Mac.")
        case (.noAddress, _):
            self.init(.attention, "Can't join the decks", "Disconnect and reconnect on the Mac by the decks.")
        case (.missingDrive, _):
            self.init(.attention, "Connect \(problem.name)", "This drive has the track. Connect it to \(library), then load the track again.")
        case (.missingFile, _):
            self.init(.attention, "Track not found", "“\(problem.name)” has been moved or deleted on \(library). Relocate it in rekordbox.")
        case (.blocked, _):
            self.init(.attention, "Can't open \(problem.name)", "If \(library) asks for permission, allow it. Then load the track again.")
        }
    }

    private static func names(of links: [BridgeStatus.Link], _ names: [String: String]) -> String? {
        links.isEmpty ? nil : ListFormatter.localizedString(byJoining: links.map { names[$0.ip] ?? "the other computer" })
    }

    private static func decks(in status: BridgeStatus) -> String {
        let names = status.devices.filter { $0.kind == .deck }.map(\.name)
        return names.isEmpty ? "Your decks" : ListFormatter.localizedString(byJoining: names)
    }
}

extension BridgeStatus.Player {
    /// How much of the track has been fetched, or nil if it isn't fetched ahead.
    public var fetchedText: String? {
        fetched.map { $0 >= 1 ? "Fully loaded" : $0 > 0 ? "\(Int($0 * 100))% here" : "0% here" }
    }
}
