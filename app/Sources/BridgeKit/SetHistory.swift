import BridgeCore
import Foundation

/// Remembers which tracks were played, so a set can become a tracklist.
public final class SetHistory: ObservableObject {
    public struct Entry: Codable, Equatable, Identifiable {
        public let id: UUID
        public let started: Date
        /// When it was last heard.
        public internal(set) var ended: Date
        public internal(set) var name: String

        public init(id: UUID = UUID(), started: Date, ended: Date, name: String) {
            self.id = id
            self.started = started
            self.ended = ended
            self.name = name
        }
    }

    /// Tracks without a long pause between them, in the order they were started.
    public struct DJSet: Equatable, Identifiable {
        public let entries: [Entry]
        public var id: UUID { entries[0].id }
        public var started: Date { entries[0].started }

        /// Start times count from the first track, as mix sites expect.
        public func offset(_ entry: Entry) -> String {
            let seconds = Int(entry.started.timeIntervalSince(started))
            let (hours, minutes) = (seconds / 3600, seconds / 60 % 60)
            return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds % 60)
                : String(format: "%02d:%02d", minutes, seconds % 60)
        }

        public var tracklist: String { entries.map { "\(offset($0)) \($0.name)\n" }.joined() }
    }

    /// How long a track has to be heard to count, so cueing one up doesn't.
    static let enough: TimeInterval = 30
    /// A longer pause starts a new set.
    static let pause: TimeInterval = 3600
    static let mostEntries = 5000
    /// How long a player can be missing while connected, such as just after a dropout.
    private static let grace: TimeInterval = 10

    @Published public private(set) var entries: [Entry] = []
    /// What's wrong with the history, if anything.
    @Published public private(set) var problem: String?

    private struct Playing {
        let track: UInt32
        let isFromRekordbox: Bool
        let source: Int
        var started: Date?
        var heard: TimeInterval = 0
        var last: Date?
        var missing: TimeInterval = 0
        var entry: UUID?
    }

    private var file: URL?
    /// What to say even when saving works.
    private var notice: String?
    private var playing: [Int: Playing] = [:]
    /// The computers they were heard with. Two can share the decks.
    private var computers: Set<String?> = []
    private var lastUpdate: Date?
    private var lastSave = Date.distantPast
    private var isDirty = false
    /// When the mixer last said that something can be heard. If it never does, playing has to do.
    private var lastOnAir: Date?

    /// `file` is where to keep it, or nil to forget it afterwards.
    public init(file: URL?, entries: [Entry] = []) {
        self.file = file
        self.entries = entries
        guard let file, FileManager.default.fileExists(atPath: file.path) else { return }
        do {
            self.entries = try JSONDecoder().decode([Entry].self, from: Data(contentsOf: file))
        } catch { // Don't write over something that might still be of use.
            let spare = Self.spare(file)
            do {
                try FileManager.default.moveItem(at: file, to: spare)
                notice = "The old history can't be read, so this is a new one. The old one is still there, as \(spare.lastPathComponent)."
                problem = notice
            } catch {
                self.file = nil
                problem = "The old history can't be read or moved, so new tracks won't be kept: \(error.localizedDescription)"
            }
        }
    }

    private static func spare(_ file: URL) -> URL {
        let first = file.appendingPathExtension("unreadable")
        let others = (2...).lazy.map { first.appendingPathExtension("\($0)") }
        return FileManager.default.fileExists(atPath: first.path)
            ? others.first { !FileManager.default.fileExists(atPath: $0.path) }! : first
    }

    /// Newest first.
    public var sets: [DJSet] {
        var sets: [[Entry]] = [], end = Date.distantPast
        for entry in entries.sorted(by: { $0.started < $1.started }) {
            if entry.started.timeIntervalSince(end) > Self.pause { sets.append([]) }
            sets[sets.count - 1].append(entry)
            end = max(end, entry.ended)
        }
        return sets.reversed().map(DJSet.init)
    }

    /// Call when connecting. The mixer may be another one, but a track that's
    /// still playing is the same.
    public func start() { lastOnAir = nil }

    /// Call with every status, which arrives once a second.
    public func update(_ status: BridgeStatus, role: Role?, at now: Date = Date()) {
        // Time that nobody was watching, such as a dropout, doesn't count.
        let passed = lastUpdate.map { min(max(now.timeIntervalSince($0), 0), 2) } ?? 0
        lastUpdate = now
        // Without a connection there are no players to see, but they may well play on. During a
        // dropout, only the computer with the decks still sees them. The other one repeats what it
        // knew, and starts that before the link counts as down.
        let seesPlayers = role == .rekordbox ? status.up && !status.isRepeating : status.up || status.isBridgingGap
        if seesPlayers {
            // Another computer has its own library, decks and mixer, even if the numbers are the same.
            let present = Set(status.links.isEmpty ? [status.peer] : status.links.map(\.ip))
            if status.up, present != computers {
                if !computers.isSubset(of: present) { (playing, lastOnAir) = ([:], nil) }
                computers = present
            }
            update(status.players, passed, now)
        }
        if isDirty, now.timeIntervalSince(lastSave) >= 30 { save(at: now) }
    }

    private func update(_ players: [BridgeStatus.Player], _ passed: TimeInterval, _ now: Date) {
        if players.contains(where: \.isOnAir) { lastOnAir = now }
        let knowsOnAir = lastOnAir.map { now.timeIntervalSince($0) <= Self.pause } ?? false
        for number in playing.keys where !players.contains(where: { $0.number == number }) { playing[number]!.missing += passed }
        playing = playing.filter { $0.value.missing <= Self.grace }
        for player in players {
            let new = Playing(track: player.track, isFromRekordbox: player.isFromRekordbox, source: player.source)
            var state = playing[player.number] ?? new
            if (state.track, state.isFromRekordbox, state.source) != (new.track, new.isFromRekordbox, new.source) { state = new }
            state.missing = 0
            if player.isPlaying, player.isOnAir || !knowsOnAir {
                if let last = state.last, now.timeIntervalSince(last) > Self.pause { state = new } // That was another set.
                state.last = now
                if state.started == nil { state.started = now } else { state.heard += passed }
                hear(player, &state, now)
            }
            playing[player.number] = state
        }
    }

    private func hear(_ player: BridgeStatus.Player, _ state: inout Playing, _ now: Date) {
        if let index = state.entry.flatMap({ id in entries.lastIndex { $0.id == id } }) {
            entries[index].ended = now
            if player.title != nil { entries[index].name = player.name }
            isDirty = true
        } else if state.entry == nil, state.heard >= Self.enough, let started = state.started {
            let entry = Entry(started: started, ended: now, name: player.name)
            state.entry = entry.id
            entries.append(entry)
            if entries.count > Self.mostEntries { entries.removeFirst(entries.count - Self.mostEntries) }
            save(at: now)
        }
    }

    public func remove(_ set: DJSet) {
        let gone = Set(set.entries.map(\.id))
        entries.removeAll { gone.contains($0.id) }
        save()
    }

    /// Call before quitting.
    public func save() { save(at: Date()) }

    private func save(at now: Date) {
        (isDirty, lastSave) = (false, now)
        guard let file else { return }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(entries).write(to: file, options: .atomic)
            if problem != notice { problem = notice }
        } catch {
            isDirty = true // Tries again in a while.
            problem = "The history can't be saved: \(error.localizedDescription)"
        }
    }
}
