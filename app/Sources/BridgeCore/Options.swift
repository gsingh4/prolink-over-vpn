/// What `prolink-bridge decks` can be told.
public struct DecksOptions: Equatable {
    public let to: String
    public let also: String?
    public let interface: String?
    public let dhcp: DecksSide.DHCPMode?
    public let record: String?
    public let readAhead: Bool

    /// Has no defaults, so that a new option doesn't compile until `helperMayStart` deals with it.
    public init(to: String, also: String?, interface: String?, dhcp: DecksSide.DHCPMode?, record: String?, readAhead: Bool) {
        self.to = to
        self.also = also
        self.interface = interface
        self.dhcp = dhcp
        self.record = record
        self.readAhead = readAhead
    }

    /// The command line that asks for these.
    public var arguments: [String] {
        var arguments = ["decks", "--to", to]
        if let dhcp { arguments += ["--dhcp", dhcp.rawValue] }
        if let also { arguments += ["--also", also] }
        if let interface { arguments += ["--interface", interface] }
        if let record { arguments += ["--record", record] }
        if readAhead { arguments.append("--read-ahead") }
        return arguments
    }

    /// Whether the helper may start this. It runs as root, so not with a path,
    /// which `record` is. Only what is passed on here is allowed.
    var helperMayStart: Bool {
        self == DecksOptions(to: to, also: also, interface: interface, dhcp: dhcp, record: nil, readAhead: readAhead)
    }
}

/// What the prolink-bridge command was asked to do.
public struct Options: Equatable {
    public enum Action: Equatable {
        case help
        case rehearse
        case rekordbox
        case decks(DecksOptions)
        /// For the app; see Helper.
        case serve(user: UInt32, app: String), answer, installHelper(user: UInt32, app: String), removeHelper
    }

    public var action: Action
    public var statusSocket: String?
    public private(set) var allowedPeer: IPv4?

    public static let usage = """
    Use rekordbox on a remote computer with your decks, over Tailscale.

    usage: prolink-bridge rekordbox [--from-computer IP]
           prolink-bridge decks --to NAME [--also NAME] [--interface enN] [--dhcp [on|auto]]
                                [--record FILE] [--read-ahead]
           prolink-bridge rehearse
           prolink-bridge remove-helper

    rekordbox         run on the computer with rekordbox
    decks             run on the Mac wired to the decks
      --to NAME       Tailscale name or 100.x.y.z address of the rekordbox computer
      --also NAME     experimental: a second rekordbox computer
      --interface enN Ethernet port the decks are on (default: the connected one)
      --dhcp          give the decks addresses; use when their switch is not
                      connected to a router (auto: only if no router does it)
      --record FILE   save the traffic to a file, for troubleshooting
                      (without the answers that --read-ahead gives itself)
      --read-ahead    experimental: fetch tracks before the decks ask for them
    rehearse          try the bridge on this Mac with a simulated CDJ
    remove-helper     remove what lets the app connect without a password
    """

    /// What the app may ask of the helper. That runs as root, so it doesn't
    /// take paths, or anything but a bridge.
    public init(request: [String]) throws {
        try self.init(request)
        switch action {
        case .rekordbox where statusSocket == nil: break
        case .decks(let decks) where statusSocket == nil && decks.helperMayStart: break
        default: throw BridgeError("The helper only starts the bridge.")
        }
    }

    public init(_ arguments: [String]) throws {
        var rest = arguments[...], values: [String: String] = [:]
        let command = rest.popFirst()
        let allowed: Set<String> = command == "decks"
            ? ["--to", "--also", "--interface", "--dhcp", "--record", "--read-ahead", "--status-socket"]
            : command == "rekordbox" ? ["--from-computer", "--status-socket"]
            : ["serve", "install-helper"].contains(command) ? ["--user", "--app"] : ["--status-socket"]
        while let option = rest.popFirst() {
            if option == "--help" || option == "-h" {
                action = .help
                return
            }
            guard allowed.contains(option) else { throw BridgeError("Unknown option \(option). Try --help.") }
            if option == "--read-ahead" { // Takes no value.
                values[option] = ""
            } else if let value = rest.first, !value.hasPrefix("--") {
                values[option] = value
                rest.removeFirst()
            } else if option == "--dhcp" {
                values[option] = "on"
            } else {
                throw BridgeError("\(option) needs a value.")
            }
        }
        statusSocket = values["--status-socket"]
        switch command {
        case "help", "--help", "-h":
            action = .help
        case "rehearse":
            action = .rehearse
        case "rekordbox":
            if let text = values["--from-computer"] {
                guard let ip = IPv4(text), Tunnel.tailnet.contains(ip) else {
                    throw BridgeError("--from-computer needs a Tailscale IPv4 address.")
                }
                allowedPeer = ip
            }
            action = .rekordbox
        case "decks":
            guard let peer = values["--to"] else { throw BridgeError("decks needs --to NAME.") }
            let mode = values["--dhcp"].map(DecksSide.DHCPMode.init)
            if case .some(nil) = mode { throw BridgeError("--dhcp can be on or auto.") }
            action = .decks(DecksOptions(to: peer, also: values["--also"], interface: values["--interface"], dhcp: mode ?? nil,
                                         record: values["--record"], readAhead: values["--read-ahead"] != nil))
        case "serve", "install-helper":
            guard let user = values["--user"].flatMap(UInt32.init) else { throw BridgeError("--user needs a user ID.") }
            guard let app = values["--app"] else { throw BridgeError("--app needs a code signing requirement.") }
            action = command == "serve" ? .serve(user: user, app: app) : .installHelper(user: user, app: app)
        case "answer":
            action = .answer
        case "remove-helper":
            action = .removeHelper
        default:
            throw BridgeError("Say which side this is: rekordbox or decks. Try --help.")
        }
    }
}
