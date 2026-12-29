import Foundation

/// Notices when a track can't be loaded, and which drive, file or folder is
/// to blame. The deck itself doesn't say.
///
/// To load a track, a deck asks rekordbox for each folder on the way to it,
/// then for the file. This follows along on either side of the bridge. Use it
/// on a side's `state` queue.
struct LoadWatch {
    struct Failure: Equatable {
        enum Reason {
            case missingDrive, missingFile
            /// It answered with another error, or took too long. macOS does that
            /// while it asks whether rekordbox may open a folder.
            case blocked
        }

        let reason: Reason
        let name: String
        /// The address of the rekordbox that was asked.
        let server: IPv4
    }

    /// How long rekordbox can take over a lookup before we say that something is wrong.
    static let patience: TimeInterval = 2.5
    /// A file found within this still loads. In our recording of an XDJ-XZ, a deck
    /// asked 4 times, up to 2.1 s after the first. It used an answer that took
    /// 4.4 s, but not one that took 7.5 s, so it seems to give up at about 4.5 s.
    /// That includes the time on the way, so this leaves some for the answer.
    static let deckPatience: TimeInterval = 4
    /// How long a request and its answer spend on the way, which isn't rekordbox's fault.
    var roundTrip: TimeInterval = 0
    /// How long to keep reporting a failure, unless the player's next track is found before that.
    static let memory: TimeInterval = 60

    /// Each player asks from its own port, even if they're in the same device.
    private struct Player: Hashable {
        let deck: IPv4
        let port: UInt16
        /// Whether this is really the bridge, which looks for tracks before a deck opens them, if it ever does. That
        /// only shows what the folders are called: when a deck opens a track, it asks rekordbox for the file itself.
        var isBridge: Bool { port == ReadAhead.ownPort }
    }

    private struct Problem {
        let failure: Failure
        let since: TimeInterval
        /// What an answer led to, if one came, but late.
        var answer: Place?
    }

    private struct Lookup {
        let path: String
        let server: IPv4
        let since: TimeInterval
        /// Whether the link dropped meanwhile, so it says nothing if the answer is late or never comes.
        var isExcused = false
    }

    /// Computers use the same handles for different files.
    private struct Place: Hashable {
        let server: IPv4
        let handle: Bytes
    }

    private var waiting: [NFS.Caller: Lookup] = [:]
    /// Paths of folders and files, by the handle that rekordbox gave them.
    private var paths: [Place: String] = [:]
    /// Files and folders that a player found but hasn't read yet, and when it asked for them.
    private var found: [Player: [Place: TimeInterval]] = [:]
    private var last: [Player: Problem] = [:]

    mutating func fromDeck(_ frame: Bytes, now: TimeInterval) {
        guard let udp = UDPPacket(frame), let transaction = udp.payload.uint32(at: 0),
              let server = IPv4(frame.bytes(at: 30, count: 4)) else { return }
        let player = Player(deck: udp.source, port: udp.sourcePort)
        let caller = NFS.Caller(server: server, deck: udp.source, port: udp.sourcePort, transaction: transaction)
        guard let call = NFS.Call(udp.payload) else {
            waiting[caller] = nil // The number is in use for something else now.
            return
        }
        switch call.kind {
        case .mount: // rekordbox may have restarted, so its handles may mean something else now.
            waiting = waiting.filter { $0.value.server != server }
            paths = paths.filter { $0.key.server != server }
            found = found.mapValues { $0.filter { $0.key.server != server } }
            last = last.filter { $0.value.failure.server != server }
        case .lookup(let sent, let name, _):
            let parent = given(Place(server: server, handle: sent))
            if last[player]?.answer == parent { last[player] = nil } // It was just in time.
            let path = (paths[parent] ?? "") + "/" + Self.readable(name)
            if let known = waiting[caller], known.path == path, !known.isExcused { return } // Asking again.
            waiting[caller] = Lookup(path: path, server: server, since: now)
        case .read(let sent, _, _, _):
            waiting[caller] = nil
            let place = given(Place(server: server, handle: sent))
            if let asked = found[player]?.removeValue(forKey: place) { hasLoaded(player, asked: asked) }
        }
    }

    /// The handle that rekordbox gave, for one that a deck sent. Some players are
    /// said to change the end of it, but rekordbox only seems to use the first 8 bytes.
    private func given(_ place: Place) -> Place {
        if paths[place] != nil { return place }
        let similar = paths.keys.filter { $0.server == place.server && $0.handle.prefix(12) == place.handle.prefix(12) }
        return similar.count == 1 ? similar[0] : place
    }

    mutating func fromRekordbox(_ frame: Bytes, now: TimeInterval) {
        guard let udp = UDPPacket(frame), udp.sourcePort == NFS.port, let transaction = udp.payload.uint32(at: 0),
              let deck = IPv4(frame.bytes(at: 30, count: 4)),
              case let caller = NFS.Caller(server: udp.source, deck: deck, port: udp.destinationPort, transaction: transaction),
              let lookup = waiting[caller] else { return }
        let player = Player(deck: deck, port: udp.destinationPort), status = NFS.status(udp.payload)
        if status == 0 {
            // Anything else that worked is the answer to another request.
            guard let reply = NFS.LookupReply(udp.payload) else { return }
            if paths.count > 5000 { (paths, found) = ([:], [:]) } // Decks start from the top for every track.
            let place = Place(server: lookup.server, handle: reply.handle)
            paths[place] = lookup.path
            guard !player.isBridge else { return waiting[caller] = nil }
            found[player, default: [:]][place] = lookup.since
            if reply.isFile, now - lookup.since < max(Self.patience + roundTrip, Self.deckPatience) {
                // Nothing else can go wrong. With read-ahead, only the decks' side sees it being read.
                hasLoaded(player, asked: lookup.since)
            } else if isSlow(lookup, now) { // The deck may have given up by now. If it hasn't, it carries on.
                last[player] = Problem(failure: Self.blocked(lookup), since: now, answer: place)
                stopWaiting(player, before: lookup.since)
            }
        } else if player.isBridge {
            // If a deck wants it too, it hears that from rekordbox as well.
        } else if status == NFS.notFound {
            let parts = lookup.path.split(separator: "/")
            let isDrive = parts.count == 2 && parts[0] == "Volumes"
            let failure = Failure(reason: isDrive ? .missingDrive : .missingFile, name: Self.name(lookup), server: lookup.server)
            last[player] = Problem(failure: failure, since: now)
        } else {
            last[player] = Problem(failure: Self.blocked(lookup), since: now)
        }
        if status != 0 { stopWaiting(player, before: lookup.since) }
        waiting[caller] = nil
    }

    /// Answers that got lost with the link say nothing about the files. Some may only be late.
    mutating func linkDropped(to isGone: (IPv4) -> Bool = { _ in true }) {
        for (caller, lookup) in waiting where isGone(lookup.server) { waiting[caller]?.isExcused = true }
    }

    /// Why a track isn't loading, if one isn't. The latest, if there's more than one.
    mutating func failure(now: TimeInterval) -> Failure? {
        waiting = waiting.filter { now - $0.value.since < Self.memory }
        last = last.filter { now - $0.value.since < Self.memory }
        let slow = waiting.filter { $0.key.port != ReadAhead.ownPort && isSlow($0.value, now) }.values
            .map { Problem(failure: Self.blocked($0), since: $0.since + Self.patience + roundTrip) }
        return (slow + last.values).max { $0.since < $1.since }?.failure
    }

    private func isSlow(_ lookup: Lookup, _ now: TimeInterval) -> Bool {
        !lookup.isExcused && now - lookup.since >= Self.patience + roundTrip
    }

    /// The player found its track, or reads one that it had just looked up.
    /// Reading an older track says nothing.
    private mutating func hasLoaded(_ player: Player, asked: TimeInterval) {
        stopWaiting(player, before: asked)
        last[player] = nil
    }

    /// A player looks up one thing at a time. So once it got an answer about a track, it has given
    /// up on what it asked before that.
    private mutating func stopWaiting(_ player: Player, before asked: TimeInterval) {
        waiting = waiting.filter { $0.value.since >= asked || $0.key.deck != player.deck || $0.key.port != player.port }
    }

    private static func name(_ lookup: Lookup) -> String {
        lookup.path.split(separator: "/").last.map(String.init) ?? lookup.path
    }

    private static func blocked(_ lookup: Lookup) -> Failure { Failure(reason: .blocked, name: name(lookup), server: lookup.server) }

    /// Safe to show: names come from the network.
    private static func readable(_ name: String) -> String {
        name.withoutControlCharacters.replacingOccurrences(of: "/", with: ":")
    }
}
