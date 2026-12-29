import CryptoKit
import Foundation

/// Keeps prepared tracks on disk, so a set doesn't depend on the link.
final class TrackStore {
    /// What tells one version of a file from another. rekordbox numbers files
    /// anew each time it starts, so its handles and numbers are no use here.
    /// Another computer can have other audio with the same path, size and date.
    struct Key: Equatable {
        let size: Int
        fileprivate let name: String

        init(computer: String, path: String, _ identity: NFS.Identity) {
            size = identity.size
            // Accents can be written in two ways, and a playlist and a deck may differ.
            let text = "\(computer)\n\(path.precomposedStringWithCanonicalMapping)\n\(size)\n\(identity.modified)"
            name = SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    /// A track that is all there.
    final class Track {
        private let descriptor: Int32

        fileprivate init?(_ url: URL, size: Int) {
            descriptor = open(url.path, O_RDONLY | O_NOFOLLOW)
            var info = stat()
            // After this, `deinit` runs even if it's nil, so that's what closes the file.
            guard descriptor >= 0, fstat(descriptor, &info) == 0, info.st_size == size else { return nil }
        }

        deinit { if descriptor >= 0 { close(descriptor) } }

        /// Nil if the disk fails, or was unplugged.
        func read(_ offset: Int, _ count: Int) -> Bytes? { TrackStore.read(descriptor, offset, count) }
    }

    enum Failure: Error, Equatable {
        case noRoom, diskError
    }

    /// Writes a track as its blocks arrive, in any order. It only counts once
    /// it's finished, but what is there can be read before that.
    final class Writer {
        enum Step: Equatable {
            /// Still going to the disk itself. Ask again later.
            case saving
            case done, failed
        }

        let key: Key
        private let url: URL, target: URL, descriptor: Int32, queue: DispatchQueue?
        private var here: [Bool]
        private(set) var count = 0
        /// Shared with the store, so that removing all tracks can't miss one that is being saved.
        private let lock: NSLock
        private var isSaving = false, saved: Bool? // Under `lock`.

        fileprivate init(_ key: Key, in folder: URL, queue: DispatchQueue?, lock: NSLock) throws {
            self.key = key
            self.lock = lock
            self.queue = queue
            here = Array(repeating: false, count: (key.size + ReadAhead.blockSize - 1) / ReadAhead.blockSize)
            url = folder.appendingPathComponent("\(key.name)-\(UInt32.random(in: 0 ... .max)).\(TrackStore.unfinished)")
            target = folder.appendingPathComponent(key.name + TrackStore.suffix)
            descriptor = open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            if descriptor < 0 { throw TrackStore.failure() }
        }

        deinit {
            guard descriptor >= 0 else { return }
            close(descriptor)
            unlink(url.path) // Unless it's finished, when it has another name.
        }

        func has(_ block: Int) -> Bool { here.indices.contains(block) && here[block] }

        func write(_ data: Bytes, block: Int) throws {
            guard here.indices.contains(block), !here[block] else { return }
            var start = 0
            while start < data.count {
                let count = data[start...].withUnsafeBytes {
                    pwrite(descriptor, $0.baseAddress, $0.count, off_t(block * ReadAhead.blockSize + start))
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw TrackStore.failure() }
                start += count
            }
            here[block] = true
            count += 1
        }

        /// Nil if it isn't there, or the disk fails.
        func read(_ block: Int) -> Bytes? {
            guard has(block) else { return nil }
            let start = block * ReadAhead.blockSize
            return TrackStore.read(descriptor, start, min(ReadAhead.blockSize, key.size - start))
        }

        var isComplete: Bool { count == here.count }

        /// False if saving failed, or the tracks were removed meanwhile.
        var isUsable: Bool { lock.withLock { saved != false && access((saved == true ? target : url).path, F_OK) == 0 } }

        /// Call until it's no longer saving. The data has to be on the disk
        /// before the name, or a power cut could leave a track with gaps. That
        /// can take a while, and decks are waiting, so it's done elsewhere.
        /// Once this was called, the track is kept even if the writer isn't.
        func finish() -> Step {
            let start = lock.withLock { () -> Bool in
                defer { isSaving = true }
                return !isSaving
            }
            if start {
                let save = { [self] in
                    let result = fsync(descriptor) == 0
                    lock.withLock { saved = result && rename(url.path, target.path) == 0 }
                }
                if let queue { queue.async(execute: save) } else { save() }
            }
            guard let saved = lock.withLock({ saved }) else { return .saving }
            return saved ? .done : .failed
        }
    }

    private static func failure() -> Failure { [ENOSPC, EDQUOT].contains(errno) ? .noRoom : .diskError }

    private static func read(_ descriptor: Int32, _ offset: Int, _ count: Int) -> Bytes? {
        var data = Bytes(repeating: 0, count: count), start = 0
        while start < count {
            let got = data[start...].withUnsafeMutableBytes { pread(descriptor, $0.baseAddress, $0.count, off_t(offset + start)) }
            if got < 0 && errno == EINTR { continue }
            guard got > 0 else { return nil }
            start += got
        }
        return data
    }

    /// Only root can open this folder, so other apps can't swap a track.
    static let folder = URL(fileURLWithPath: "/var/root/Library/Caches/com.gsingh4.prolink-bridge/Tracks")
    private static let suffix = ".track", unfinished = "part"

    let folder: URL
    var capacity = 20 << 30
    /// Disk space to leave for everything else.
    var reserve = 5 << 30
    /// Where to wait for the disk. Nil to do it at once, for tests.
    var queue: DispatchQueue? = DispatchQueue(label: "prolink-bridge.tracks")
    /// Bytes free on a folder's disk, or nil if it doesn't say.
    var freeSpace: (URL) -> Int? = { folder in
        let keys: Set<URLResourceKey> = [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]
        guard let space = try? folder.resourceValues(forKeys: keys) else { return nil }
        return [space.volumeAvailableCapacityForImportantUsage.map { Int($0) }, space.volumeAvailableCapacity]
            .compactMap { $0 }.max()
    }
    private var hasCleanedUp = false
    private let lock = NSLock()

    init(folder: URL = TrackStore.folder) { self.folder = folder }

    func track(_ key: Key) -> Track? {
        let url = folder.appendingPathComponent(key.name + Self.suffix)
        guard let track = Track(url, size: key.size) else { return nil }
        utimes(url.path, nil) // So that the oldest can go first.
        return track
    }

    /// Older tracks make way, but not those used since `start`.
    func writer(_ key: Key, keeping start: Date) throws -> Writer {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        guard FileManager.default.fileExists(atPath: folder.path) else { throw Failure.diskError }
        guard makeRoom(for: key.size, keeping: start) else { throw Failure.noRoom }
        guard let free = freeSpace(folder) else { throw Failure.diskError }
        guard free >= key.size + reserve else { throw Failure.noRoom }
        return try Writer(key, in: folder, queue: queue, lock: lock)
    }

    func removeAll() { lock.withLock { try? FileManager.default.removeItem(at: folder) } }

    private func makeRoom(for size: Int, keeping start: Date) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        if !hasCleanedUp { // Left over from a bridge that was cut off.
            for file in files where file.pathExtension == Self.unfinished { try? FileManager.default.removeItem(at: file) }
            hasCleanedUp = true
        }
        var tracks = files.compactMap { url -> (url: URL, size: Int, used: Date)? in
            guard url.lastPathComponent.hasSuffix(Self.suffix),
                  let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { return nil }
            return (url, values.fileSize ?? 0, values.contentModificationDate ?? .distantPast)
        }.sorted { $0.used > $1.used }
        var total = tracks.reduce(0) { $0 + $1.size }
        while total + size > capacity, let oldest = tracks.popLast(), oldest.used < start {
            if (try? FileManager.default.removeItem(at: oldest.url)) != nil { total -= oldest.size }
        }
        return total + size <= capacity
    }
}
