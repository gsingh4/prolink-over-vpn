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
    }

    /// Lookups normally take one round trip. Decks give up after about 4.5 s.
    static let patience: TimeInterval = 2.5
    /// How long to keep reporting a failure, unless a track loads before that.
    static let memory: TimeInterval = 60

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
    /// Paths of folders and files, by handle.
    private var paths: [Place: String] = [:]
    /// Files and folders that were found, but not used yet.
    private var found: Set<Place> = []
    private var last: (failure: Failure, since: TimeInterval)?

    mutating func fromDeck(_ frame: Bytes, now: TimeInterval) {
        guard let udp = UDPPacket(frame), let call = NFS.Call(udp.payload), let server = IPv4(frame.bytes(at: 30, count: 4)) else { return }
        switch call.kind {
        case .mount: // rekordbox may have restarted, so its handles may mean something else now.
            waiting = waiting.filter { $0.value.server != server }
            paths = paths.filter { $0.key.server != server }
            found = found.filter { $0.server != server }
        case .lookup(let parent, let name, _):
            let parent = Place(server: server, handle: parent)
            carryOn(with: parent)
            let caller = NFS.Caller(server: server, deck: udp.source, port: udp.sourcePort, transaction: call.transaction)
            if let known = waiting[caller], !known.isExcused { return } // Asking again.
            waiting[caller] = Lookup(path: (paths[parent] ?? "") + "/" + Self.readable(name), server: server, since: now)
        case .read(let handle, _, _, _):
            carryOn(with: Place(server: server, handle: handle))
        }
    }

    mutating func fromRekordbox(_ frame: Bytes, now: TimeInterval) {
        guard let udp = UDPPacket(frame), udp.sourcePort == NFS.port, let transaction = udp.payload.uint32(at: 0),
              let deck = IPv4(frame.bytes(at: 30, count: 4)),
              let lookup = waiting.removeValue(forKey: NFS.Caller(server: udp.source, deck: deck,
                                                                  port: udp.destinationPort, transaction: transaction)) else { return }
        if let reply = NFS.LookupReply(udp.payload) {
            if paths.count > 5000 { (paths, found) = ([:], []) } // Decks start from the top for every track.
            let place = Place(server: lookup.server, handle: reply.handle)
            paths[place] = lookup.path
            found.insert(place)
            // The deck may have given up by now. If it hasn't, it carries on.
            if now - lookup.since >= Self.patience, !lookup.isExcused { last = (Self.blocked(lookup), now) }
        } else if NFS.status(udp.payload) == NFS.notFound {
            let parts = lookup.path.split(separator: "/")
            let isDrive = parts.count == 2 && parts[0] == "Volumes"
            last = (Failure(reason: isDrive ? .missingDrive : .missingFile, name: Self.name(lookup)), now)
        } else {
            last = (Self.blocked(lookup), now)
        }
    }

    /// Answers that got lost with the link say nothing about the files. Some may only be late.
    mutating func linkDropped(to isGone: (IPv4) -> Bool = { _ in true }) {
        for (caller, lookup) in waiting where isGone(lookup.server) { waiting[caller]?.isExcused = true }
    }

    /// Why a track isn't loading, if one isn't.
    mutating func failure(now: TimeInterval) -> Failure? {
        waiting = waiting.filter { now - $0.value.since < Self.memory }
        if let slow = waiting.values.filter({ !$0.isExcused && now - $0.since >= Self.patience }).max(by: { $0.since < $1.since }) {
            return Self.blocked(slow)
        }
        return last.flatMap { now - $0.since < Self.memory ? $0.failure : nil }
    }

    /// The deck used something that it had just looked up, so that load is
    /// still going. Its other player reading an older track says nothing.
    private mutating func carryOn(with place: Place) {
        if found.remove(place) != nil { last = nil }
    }

    private static func name(_ lookup: Lookup) -> String {
        lookup.path.split(separator: "/").last.map(String.init) ?? lookup.path
    }

    private static func blocked(_ lookup: Lookup) -> Failure { Failure(reason: .blocked, name: name(lookup)) }

    /// Safe to show: names come from the network.
    private static func readable(_ name: String) -> String {
        name.withoutControlCharacters.replacingOccurrences(of: "/", with: ":")
    }
}
