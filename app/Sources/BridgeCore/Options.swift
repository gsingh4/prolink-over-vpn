/// What the prolink-bridge command was asked to do.
public struct Options: Equatable {
    public enum Action: Equatable {
        case help
        case rehearse
        case rekordbox
        case decks(to: String, interface: String?, dhcp: DecksSide.DHCPMode?, record: String?, readAhead: Bool)
    }

    public var action: Action
    public var statusSocket: String?

    public static let usage = """
    Use rekordbox on a remote computer with your decks, over Tailscale.

    usage: prolink-bridge rekordbox
           prolink-bridge decks --to NAME [--interface enN] [--dhcp [on|auto]] [--record FILE]
                                [--read-ahead]
           prolink-bridge rehearse

    rekordbox         run on the computer with rekordbox
    decks             run on the Mac wired to the decks
      --to NAME       Tailscale name or 100.x.y.z address of the rekordbox computer
      --interface enN Ethernet port the decks are on (default: the connected one)
      --dhcp          give the decks addresses; use when their switch is not
                      connected to a router (auto: only if no router does it)
      --record FILE   save the traffic to a file, for troubleshooting
                      (without the answers that --read-ahead gives itself)
      --read-ahead    experimental: fetch tracks before the decks ask for them
    rehearse          try the bridge on this Mac with a simulated CDJ
    """

    public init(_ arguments: [String]) throws {
        var rest = arguments[...], values: [String: String] = [:]
        let command = rest.popFirst()
        let allowed: Set<String> = command == "decks"
            ? ["--to", "--interface", "--dhcp", "--record", "--read-ahead", "--status-socket"] : ["--status-socket"]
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
            action = .rekordbox
        case "decks":
            guard let peer = values["--to"] else { throw BridgeError("decks needs --to NAME.") }
            let mode = values["--dhcp"].map(DecksSide.DHCPMode.init)
            if case .some(nil) = mode { throw BridgeError("--dhcp can be on or auto.") }
            action = .decks(to: peer, interface: values["--interface"], dhcp: mode ?? nil, record: values["--record"],
                            readAhead: values["--read-ahead"] != nil)
        default:
            throw BridgeError("Say which side this is: rekordbox or decks. Try --help.")
        }
    }
}
