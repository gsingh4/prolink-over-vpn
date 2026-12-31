import BridgeCore
import Foundation

/// A playlist that rekordbox exported as an M3U8 file.
public struct Playlist: Equatable {
    public struct Track: Equatable {
        /// Where it is on the rekordbox computer.
        public let path: String
        public let name: String

        public init(path: String, name: String) {
            self.path = path
            self.name = name
        }
    }

    public let name: String
    public let tracks: [Track]

    public init(name: String, tracks: [Track]) {
        self.name = name
        self.tracks = tracks
    }

    public init(contentsOf url: URL) throws {
        let data = try Data(contentsOf: url)
        guard data.count < 10 << 20, let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw BridgeError("This isn't a playlist.")
        }
        self.init(name: url.deletingPathExtension().lastPathComponent, tracks: try Self.tracks(in: text))
        guard command.line.count <= BridgeCommand.longestLine else { // It can take more room there than in the file.
            throw BridgeError("This playlist is too long. Split it into smaller ones in rekordbox.")
        }
    }

    /// Asks the bridge to prepare it.
    public var command: BridgeCommand { .prepare(tracks.map(\.path)) }

    static func tracks(in text: String) throws -> [Track] {
        var tracks: [Track] = [], seen: Set<String> = [], title: String?
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces.union(["\u{FEFF}"]))
            if line.hasPrefix("#EXTINF:") {
                title = line.firstIndex(of: ",").map { String(line[line.index(after: $0)...]).trimmingCharacters(in: .whitespaces) }
            } else if !line.isEmpty, !line.hasPrefix("#") {
                let path = rekordboxPath(line.hasPrefix("file://") ? URL(string: line)?.path ?? line : line)
                // Those from elsewhere stay in the list, so that they show up as not found.
                if seen.insert(path).inserted {
                    let file = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
                    tracks.append(Track(path: path, name: title.flatMap { $0.isEmpty ? nil : $0 } ?? file))
                }
                title = nil
            }
        }
        if tracks.isEmpty { throw BridgeError("There are no tracks in this playlist.") }
        guard tracks.contains(where: { $0.path.hasPrefix("/") }) else { throw BridgeError("Export a playlist with absolute file paths from rekordbox.") }
        return tracks
    }
}

/// The words for how preparing a playlist is going.
public struct PreparationSummary: Equatable {
    public let title: String
    public let detail: String
    /// From 0 to 1, while it's under way.
    public let progress: Double?

    /// `status` is nil if no bridge is running.
    public init(_ playlist: Playlist, readsAhead: Bool, status: BridgeStatus?) {
        let count = playlist.tracks.count
        func tracks(_ number: Int) -> String { number == 1 ? "1 track" : "\(number) tracks" }
        guard let status, readsAhead else {
            (title, progress) = ("\(playlist.name), \(tracks(count))", nil)
            detail = !readsAhead ? "Turn on Load tracks ahead in General, then connect." : "Connect to start."
            return
        }
        let state = status.preparation ?? .init(total: count, ready: 0)
        title = "\(state.ready) of \(tracks(count)) ready"
        if state.isDone {
            progress = nil
            detail = state.missing.isEmpty ? "They load from this computer now." : "rekordbox couldn't open the rest."
        } else if state.isFull {
            (detail, progress) = ("There isn't room for more. Free up some space, then choose the playlist again.", nil)
        } else if state.hasDiskError {
            (detail, progress) = ("This computer couldn't save the tracks. Choose the playlist again to retry.", nil)
        } else if !status.up || state.isDisconnected {
            (detail, progress) = ("Waiting for the other computer.", nil)
        } else if state.isWaiting {
            (detail, progress) = (status.links.count > 1
                ? "Load a track from each rekordbox computer on a deck, so both can be searched."
                : "Load any track from rekordbox on a deck to start.", nil)
        } else {
            detail = "Stay connected. Tracks on the decks go first."
            progress = Double(state.ready + state.missing.count) / Double(max(state.total, 1))
        }
    }
}
