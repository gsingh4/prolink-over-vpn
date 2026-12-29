import Foundation

/// Which end of the bridge a computer is.
public enum Role: String, Codable, CaseIterable, Sendable {
    case decks, rekordbox
}

/// Everything that can hold up the link. The app has its own words for each.
public enum ProblemCode: String, Codable, CaseIterable {
    case noCable = "no_cable"
    case manyPorts = "many_ports"
    case noTailscale = "no_tailscale"
    case version
    case oldAddress = "old_address"
    case noDecks = "no_decks"
    case noRekordbox = "no_rekordbox"
    case noAddress = "no_address"
    case clash
    case missingDrive = "missing_drive"
    case missingFile = "missing_file"
    case blocked
}

public struct BridgeStatus: Codable, Equatable {
    public struct Device: Codable, Hashable {
        public enum Kind: String, Codable { case deck, rekordbox }
        public let name: String
        public let ip: String
        public let kind: Kind

        public init(name: String, ip: String, kind: Kind) {
            self.name = name
            self.ip = ip
            self.kind = kind
        }
    }

    public struct Problem: Codable, Equatable {
        public let code: ProblemCode
        /// Advice for someone using the terminal.
        public let text: String
        /// The device, drive, file or folder that has it, if any.
        public let name: String
        /// The Tailscale address of the rekordbox computer to fix it on, if it's known to be that one.
        public let computer: String?

        public init(_ code: ProblemCode, _ text: String = "", name: String = "", computer: String? = nil) {
            self.code = code
            self.text = text
            self.name = name
            self.computer = computer
        }
    }

    /// A player with a track loaded.
    public struct Player: Codable, Hashable {
        public let number: Int
        /// The track's number in its library.
        public let track: UInt32
        public let isFromRekordbox: Bool
        /// Nil if it isn't known, such as for tracks on a USB stick.
        public let title: String?
        public let artist: String?
        public let bpm: Double?
        public let isPlaying: Bool
        /// Whether the mixer says it can be heard. Not every mixer does.
        public let isOnAir: Bool
        /// The device number of whatever has the track. Each has its own library.
        public let source: Int
        /// How much of it has been fetched ahead, from 0 to 1. Nil without read-ahead.
        public var fetched: Double?

        public init(number: Int, track: UInt32, isFromRekordbox: Bool = true, title: String?, artist: String? = nil,
                    bpm: Double? = nil, isPlaying: Bool = false, isOnAir: Bool = false, source: Int = 0,
                    fetched: Double? = nil) {
            self.number = number
            self.track = track
            self.isFromRekordbox = isFromRekordbox
            self.title = title
            self.artist = artist
            self.bpm = bpm
            self.isPlaying = isPlaying
            self.isOnAir = isOnAir
            self.source = source
            self.fetched = fetched
        }

        /// The artist and title.
        public var name: String {
            guard let title, !title.isEmpty else { return isFromRekordbox ? "Unknown track" : "Track not from rekordbox" }
            return [artist, title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " – ")
        }
    }

    /// How far along a playlist is that is being fetched to disk.
    public struct Preparation: Codable, Equatable {
        public let total: Int
        public let ready: Int
        /// Paths of tracks that rekordbox can't find or open.
        public let missing: [String]
        /// Whether a deck has to load a track before this can start.
        public let isWaiting: Bool
        /// Whether the rest may be on a computer that isn't connected.
        public let isDisconnected: Bool
        /// Whether it stopped because the disk is full.
        public let isFull: Bool
        /// Whether it stopped because it can't write to the disk.
        public let hasDiskError: Bool

        public init(total: Int, ready: Int, missing: [String] = [], isWaiting: Bool = false, isDisconnected: Bool = false,
                    isFull: Bool = false, hasDiskError: Bool = false) {
            self.total = total
            self.ready = ready
            self.missing = missing
            self.isWaiting = isWaiting
            self.isDisconnected = isDisconnected
            self.isFull = isFull
            self.hasDiskError = hasDiskError
        }

        public var isDone: Bool { ready + missing.count >= total }
    }

    /// The way to one other computer.
    public struct Link: Codable, Equatable {
        /// The other computer's Tailscale address. Empty on the rekordbox side until the decks side calls.
        public let ip: String
        public let up: Bool
        /// Whether it just dropped, and the bridge covers for the other computer.
        public let isBridgingGap: Bool
        /// Whether what we show of its devices is only a repeat of what they last said. This starts a few
        /// seconds before the link counts as down.
        public let isRepeating: Bool
        /// Whether rekordbox has joined from there. Only the decks side can tell.
        public let hasRekordbox: Bool
        /// Round trip in milliseconds.
        public let rtt: Int?
        /// The share of frames lost on the way here lately, from 0 to 1.
        public let loss: Double?
        /// Bytes per second at the moment.
        public let speed: Int?

        public init(ip: String, up: Bool, isBridgingGap: Bool = false, isRepeating: Bool = false, hasRekordbox: Bool = true,
                    rtt: Int? = nil, loss: Double? = nil, speed: Int? = nil) {
            self.ip = ip
            self.up = up
            self.isBridgingGap = isBridgingGap
            self.isRepeating = isRepeating
            self.hasRekordbox = hasRekordbox
            self.rtt = rtt
            self.loss = loss
            self.speed = speed
        }
    }

    /// One for each computer at the other end, connected or not. Empty until the bridge has started.
    public var links: [Link]
    /// Whether the bridge can't start until its problem is fixed.
    public var waiting: Bool
    public var devices: [Device]
    public var players: [Player]
    public var preparation: Preparation?
    /// Most important first.
    public var problems: [Problem]

    /// Whether this computer is connected to another. One is enough.
    public var up: Bool { links.contains(where: \.up) }
    /// Whether the bridge covers for a computer that just dropped out. Others may still be connected.
    public var isBridgingGap: Bool { links.contains(where: \.isBridgingGap) }
    /// Whether some of what we show is only a repeat of what a computer last said.
    public var isRepeating: Bool { links.contains(where: \.isRepeating) }

    public init(links: [Link] = [], waiting: Bool = false, devices: [Device] = [], players: [Player] = [],
                preparation: Preparation? = nil, problems: [Problem] = []) {
        self.links = links
        self.waiting = waiting
        self.devices = devices
        self.players = players
        self.preparation = preparation
        self.problems = problems
    }
}

/// What the bridge tells the app, one per line of JSON.
public enum BridgeMessage: Codable, Equatable {
    case status(BridgeStatus)
    case log(time: String, text: String)
    case error(String)

    public init?(line: Data) {
        guard let message = try? JSONDecoder().decode(Self.self, from: line) else { return nil }
        self = message
    }

    public var line: Data { ((try? JSONEncoder().encode(self)) ?? Data()) + [0x0A] }
}

/// What the app asks of a running bridge, one per line of JSON.
public enum BridgeCommand: Codable, Equatable {
    /// Fetch these files from the rekordbox computer to disk. None means stop.
    case prepare([String])
    case removePrepared

    /// The bridge drops a longer line, so check before sending what may not fit.
    public static let longestLine = 16 << 20

    public init?(line: Data) {
        guard let command = try? JSONDecoder().decode(Self.self, from: line) else { return nil }
        self = command
    }

    public var line: Data { ((try? JSONEncoder().encode(self)) ?? Data()) + [0x0A] }
}

/// Something the user can fix.
public struct BridgeError: LocalizedError, Equatable {
    public let message: String
    /// Set if the bridge can wait for this, such as a cable to be plugged in.
    public let waitingFor: ProblemCode?

    public init(_ message: String, waitingFor: ProblemCode? = nil) {
        self.message = message
        self.waitingFor = waitingFor
    }

    public var errorDescription: String? { message }
}
