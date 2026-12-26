import CryptoKit
import Foundation

/// Keeps prepared tracks on disk, so a set doesn't depend on the link.
final class TrackStore {
    /// What tells one version of a file from another. rekordbox numbers files
    /// anew each time it starts, so its handles and numbers are no use here.
    struct Key: Equatable {
        let size: Int
        fileprivate let name: String

        init(path: String, _ identity: NFS.Identity) {
            size = identity.size
            // Accents can be written in two ways, and a playlist and a deck may differ.
            let text = "\(path.precomposedStringWithCanonicalMapping)\n\(size)\n\(identity.modified)"
            name = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// A track that is all there.
    final class Track {
        private let descriptor: Int32

        fileprivate init?(_ url: URL, size: Int) {
            descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
            var info = stat()
            guard descriptor >= 0 else { return nil }
            guard fstat(descriptor, &info) == 0, info.st_size == size else {
                close(descriptor)
                return nil
            }
        }

        deinit { if descriptor >= 0 { close(descriptor) } }

        /// Nil if the disk fails, or was unplugged.
        func read(_ offset: Int, _ count: Int) -> Bytes? {
            var data = Bytes(repeating: 0, count: count)
            return pread(descriptor, &data, count, off_t(offset)) == count ? data : nil
        }
    }

    /// Writes a track from start to end. It only counts once it's finished.
    final class Writer {
        fileprivate let key: Key
        private let url: URL, target: URL, descriptor: Int32
        private(set) var written = 0

        fileprivate init?(_ key: Key, in folder: URL) {
            self.key = key
            url = folder.appendingPathComponent(key.name + ".part")
            target = folder.appendingPathComponent(key.name + TrackStore.suffix)
            unlink(url.path)
            descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            if descriptor < 0 { return nil }
        }

        deinit {
            if descriptor >= 0 { close(descriptor) }
            unlink(url.path) // Unless it's finished, when it has another name.
        }

        func write(_ data: Bytes) -> Bool {
            guard Darwin.write(descriptor, data, data.count) == data.count else { return false }
            written += data.count
            return true
        }

        func finish() -> Bool { written == key.size && rename(url.path, target.path) == 0 }
    }

    /// Only root can open this folder, so other apps can't swap a track.
    static let folder = URL(fileURLWithPath: "/var/root/Library/Caches/com.gsingh4.prolink-bridge/Tracks")
    fileprivate static let suffix = ".track"

    private let folder: URL
    var capacity = 20 << 30
    /// Disk space to leave for everything else.
    var reserve = 5 << 30

    init(folder: URL = TrackStore.folder) { self.folder = folder }

    func track(_ key: Key) -> Track? {
        let url = folder.appendingPathComponent(key.name + Self.suffix)
        guard let track = Track(url, size: key.size) else { return nil }
        utimes(url.path, nil) // So that the oldest can go first.
        return track
    }

    /// Nil if there's no room. Older tracks make way, but not those used since `start`.
    func writer(_ key: Key, keeping start: Date) -> Writer? {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard makeRoom(for: key.size, keeping: start) else { return nil }
        let space = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        let free = max(Int(space?.volumeAvailableCapacityForImportantUsage ?? 0), space?.volumeAvailableCapacity ?? 0)
        guard free >= key.size + reserve else { return nil }
        return Writer(key, in: folder)
    }

    func removeAll() { try? FileManager.default.removeItem(at: folder) }

    private func makeRoom(for size: Int, keeping start: Date) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        // Left over from a bridge that was cut off. Only one is written at a time.
        for file in files where file.pathExtension == "part" { try? FileManager.default.removeItem(at: file) }
        var tracks = files.compactMap { url -> (url: URL, size: Int, used: Date)? in
            guard url.lastPathComponent.hasSuffix(Self.suffix),
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.used > $1.used }
        var total = tracks.reduce(0) { $0 + $1.size }
        while total + size > capacity, let oldest = tracks.popLast(), oldest.used < start {
            try? FileManager.default.removeItem(at: oldest.url)
            total -= oldest.size
        }
        return total + size <= capacity
    }
}
