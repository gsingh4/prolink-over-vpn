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
    private static let mostEntries = 5000

    @Published public private(set) var entries: [Entry] = []

    private struct Playing {
        let track: UInt32
        let isFromRekordbox: Bool
        let source: Int
        var started: Date?
        var heard: TimeInterval = 0
        var entry: UUID?
    }

    private let file: URL?
    private var playing: [Int: Playing] = [:]
    private var lastUpdate: Date?
    private var lastSave = Date.distantPast
    private var isDirty = false
    /// Whether the mixer says what can be heard. If not, playing has to do.
    private var knowsOnAir = false

    /// `file` is where to keep it, or nil to forget it afterwards.
    public init(file: URL?, entries: [Entry] = []) {
        self.file = file
        self.entries = entries
        if let file, let data = try? Data(contentsOf: file) {
            if let saved = try? JSONDecoder().decode([Entry].self, from: data) {
                self.entries = saved
            } else { // Don't write over something that might still be of use.
                try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable"))
            }
        }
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

    /// Call with every status, which arrives once a second.
    /// During a dropout, the rekordbox computer only knows what the decks did before it.
    public func update(_ status: BridgeStatus, role: Role?, at now: Date = Date()) {
        if status.isBridgingGap, role == .rekordbox { return }
        update(status.players, at: now)
    }

    public func update(_ players: [BridgeStatus.Player], at now: Date = Date()) {
        // Time that nobody was watching, such as a dropout, doesn't count.
        let passed = lastUpdate.map { min(max(now.timeIntervalSince($0), 0), 2) } ?? 0
        lastUpdate = now
        if players.contains(where: \.isOnAir) { knowsOnAir = true }
        playing = playing.filter { number, _ in players.contains { $0.number == number } }
        for player in players {
            var state = playing[player.number] ?? Playing(track: player.track, isFromRekordbox: player.isFromRekordbox, source: player.source)
            if state.track != player.track || state.isFromRekordbox != player.isFromRekordbox || state.source != player.source {
                state = Playing(track: player.track, isFromRekordbox: player.isFromRekordbox, source: player.source)
            }
            if player.isPlaying, player.isOnAir || !knowsOnAir {
                if state.started == nil { state.started = now } else { state.heard += passed }
                hear(player, &state, now)
            }
            playing[player.number] = state
        }
        if isDirty, now.timeIntervalSince(lastSave) >= 30 { save(at: now) }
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
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: file, options: .atomic)
    }
}
