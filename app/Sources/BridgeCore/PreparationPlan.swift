import Foundation

/// A list of tracks to have on disk, and which one to get next from which computer.
///
/// Tell it what happened to the track under way, and ask it for the next step.
/// It knows nothing about how tracks are found, fetched or saved. `File` is
/// whatever tells the caller which file it found; this only hands it back.
struct PreparationPlan<File> {
    enum Step {
        /// Nothing to do for now, or at all.
        case wait
        /// Look for this track on this computer.
        case find(path: String, server: IPv4)
        /// It was found, so fetch it and save it.
        case save(File)
        /// Its computer has been gone for too long, so stop with it. It stays on the list.
        case letGo(File?)
    }

    private struct Item {
        let path: String
        /// Computers that don't have it.
        var tried: Set<IPv4> = []
    }

    /// How long to wait for one computer before carrying on with another.
    static var patience: TimeInterval { 30 }

    /// When the list was given. Tracks saved since then belong to it.
    private(set) var started = Date()
    /// The file of the track under way, once it's found.
    private(set) var file: File?
    private var total = 0, ready = 0
    private var missing: [String] = []
    private var pending: [Item] = []
    /// The one under way, and who was asked for it.
    private var current: Int?, server: IPv4?
    private var unreachableSince: TimeInterval?
    /// Why it stopped.
    private var failure: TrackStore.Failure?
    /// When a computer last left us without an answer. Outlives the list.
    private var unanswered: [IPv4: TimeInterval] = [:]

    /// Replaces an earlier list. An empty one ends it.
    mutating func start(_ paths: [String]) {
        let known = unanswered
        self = Self()
        (total, pending, unanswered) = (paths.count, paths.map { Item(path: $0) }, known)
    }

    /// Whether there is anything left to do.
    var hasWork: Bool { failure == nil && !pending.isEmpty }

    /// What to do now. `reachable` are the computers that can be asked, and
    /// `isAllHere` is whether only the disk has to finish with `file`.
    mutating func next(reachable: Set<IPv4>, isAllHere: Bool, now: TimeInterval) -> Step {
        guard hasWork else { return .wait }
        guard let server else {
            guard let (index, server) = choose(from: reachable, now: now) else { return .wait }
            (current, self.server, unreachableSince) = (index, server, nil)
            return .find(path: pending[index].path, server: server)
        }
        guard reachable.contains(server) || isAllHere else {
            let since = unreachableSince ?? now
            unreachableSince = since
            // A short dropout isn't worth starting this track again for.
            guard now - since >= Self.patience, choose(from: reachable, now: now) != nil else { return .wait }
            defer { startAgain() }
            return .letGo(file)
        }
        unreachableSince = nil
        return file.map { .save($0) } ?? .wait // Or it's still being looked for.
    }

    /// The first track that a computer can be asked for. Those that didn't
    /// answer lately come last, so that they don't hold up the others.
    private func choose(from open: Set<IPv4>, now: TimeInterval) -> (index: Int, server: IPv4)? {
        let quick = open.filter { now - (unanswered[$0] ?? -.infinity) >= Self.patience }
        for servers in quick.count < open.count ? [quick, open] : [open] where !servers.isEmpty {
            for (index, item) in pending.enumerated() {
                if let server = servers.first(where: { !item.tried.contains($0) }) { return (index, server) }
            }
        }
        return nil
    }

    // MARK: - What happened

    mutating func found(_ file: File) { self.file = file }

    /// This computer doesn't have it, or can't read it. Any of the others may,
    /// including one that can't be asked yet, so it takes how many there are.
    mutating func notFound(on server: IPv4, of computers: Int) {
        if let current {
            pending[current].tried.insert(server)
            if pending[current].tried.count >= computers { return finish(isMissing: true) }
        }
        startAgain()
    }

    /// No computer can have it.
    mutating func notFoundAnywhere() { finish(isMissing: true) }

    /// That says nothing about the track, but others may do better, so they go first.
    mutating func gotNoAnswer(from server: IPv4, now: TimeInterval) {
        unanswered[server] = now
        guard let current else { return }
        pending.append(pending.remove(at: current))
        startAgain()
    }

    /// Call for any answer, whether or not it was about this list.
    mutating func gotAnswer(from server: IPv4) { unanswered[server] = nil }

    mutating func saved() { finish(isMissing: false) }

    /// Looks for the track under way again, such as when its file was lost.
    mutating func startAgain() { (current, server, file) = (nil, nil, nil) }

    /// This computer's files may have changed. A track from another is still fine.
    mutating func restarted(_ server: IPv4) { if self.server == server { startAgain() } }

    /// The disk is full or failed, so nothing more happens until there is another list.
    mutating func stop(_ failure: TrackStore.Failure) {
        startAgain()
        self.failure = failure
    }

    private mutating func finish(isMissing: Bool) {
        guard let current else { return }
        let item = pending.remove(at: current)
        if isMissing { missing.append(item.path) } else { ready += 1 }
        startAgain()
    }

    // MARK: - Status

    /// Nil without a list. `known` are the computers that a deck has shown us how to ask.
    func status(known: Set<IPv4>, reachable: Set<IPv4>) -> BridgeStatus.Preparation? {
        guard total > 0 else { return nil }
        let isStuck = current == nil && !pending.isEmpty && !pending.contains { !reachable.isSubset(of: $0.tried) }
        let isDisconnected = isStuck && pending.contains { !known.isSubset(of: $0.tried) }
        return .init(total: total, ready: ready, missing: missing, isWaiting: known.isEmpty || (isStuck && !isDisconnected),
                     isDisconnected: isDisconnected, isFull: failure == .noRoom, hasDiskError: failure == .diskError)
    }
}
