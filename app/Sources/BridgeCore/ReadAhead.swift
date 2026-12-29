import Foundation

/// Fetches tracks ahead of the decks, and answers their reads from memory.
///
/// A deck reads a track 8 KB at a time over NFS and waits for each piece, so
/// every piece costs a round trip to the other computer. This sits on the Mac
/// by the decks, asks for the pieces it will need next, and answers in place
/// of rekordbox. rekordbox needs no changes: it sees more reads from the deck.
///
/// Every frame between the decks and rekordbox goes through `fromDeck` or
/// `fromRekordbox`, and comes out of `toRekordbox` or `toDeck`. Whatever isn't
/// about reading a track goes straight through.
///
/// A deck learns what a handle stands for from a lookup's reply. Those pass here
/// too, so what's in memory is always the track that the deck looked up, even if
/// rekordbox restarts and gives the same handle to another one.
///
/// Not thread-safe; use it on a side's `state` queue.
final class ReadAhead {
    static let blockSize = 8192 // The most NFS version 2 can read at once.
    /// Where rekordbox sends what we asked for. Decks use ports above 32768.
    static let ownPort: UInt16 = 20490
    static let mostRequests = 16.0, fewestRequests = 2.0
    /// How long a track is still fetched after a deck last read it.
    static let interest: TimeInterval = 10
    /// How long to watch for rekordbox's reply to a deck's read.
    static let readPatience: TimeInterval = 30

    var toDeck: (Bytes) -> Void = { _ in }
    var toRekordbox: (Bytes) -> Void = { _ in }
    var capacity = 512 << 20
    private(set) var cachedBytes = 0
    /// Reads from decks, and how many of those were answered from here.
    private(set) var reads = 0, answered = 0
    /// Our own requests: the most at once, how many had to be repeated, and
    /// the times a track was left to rekordbox because it didn't answer.
    private(set) var mostAtOnce = 0, repeated = 0, abandoned = 0
    private var reportedReads = 0
    var requestCount: Int { requests.count }

    private var files: [FileID: File] = [:]
    /// What we asked rekordbox for, by transaction.
    private var requests: [UInt32: Request] = [:]
    /// Reads from decks that wait for one of our requests.
    private var held: [Read] = []
    /// Reads from decks that rekordbox will answer.
    private var forwarded: [NFS.Caller: Forwarded] = [:]
    private var fragments = FragmentBuffer()
    private var transaction = UInt32.random(in: 0 ... .max)
    private var packetID = UInt16.random(in: 0 ... .max)
    /// How many requests to have under way. Grows until replies slow down.
    private var limit = 4.0
    private var fastest: TimeInterval = .infinity

    // MARK: - Frames in

    func fromDeck(_ frame: Bytes, now: TimeInterval) {
        guard let udp = UDPPacket(frame), let call = NFS.Call(udp.payload), let route = Route(frame, udp) else {
            return toRekordbox(frame)
        }
        let caller = NFS.Caller(deck: route.deckIP, port: udp.sourcePort, transaction: call.transaction)
        switch call.kind {
        case .mount: // rekordbox may have restarted, and could reuse the same handles.
            for id in files.keys where id.server == route.serverIP { forget(id) }
            toRekordbox(frame)
        case .read(let handle, let offset, let count, let header) where udp.destinationPort == NFS.port:
            let read = Read(caller: caller, route: route, file: FileID(server: route.serverIP, handle: handle),
                            offset: offset, count: count, frame: frame)
            serve(read, header: header, now: now)
        case .lookup, .read:
            toRekordbox(frame)
        }
    }

    func fromRekordbox(_ frame: Bytes, now: TimeInterval) {
        let result = fragments.add(frame, now: now, isOurs: { $0 == NFS.port && $1 == Self.ownPort })
        result.pass.forEach(toDeck)
        guard let datagram = result.complete, datagram.sourcePort == NFS.port else { return }
        if datagram.destinationPort == Self.ownPort {
            receive(datagram, now: now)
        } else {
            learn(from: datagram, now: now)
        }
    }

    /// Call often, such as whenever a datagram arrives and twice a second.
    func tick(now: TimeInterval) {
        for (id, request) in requests where now >= request.deadline {
            guard requests[id] != nil else { continue } // Given up on, just now.
            limit = max(Self.fewestRequests, limit / 2)
            askAgain(id, request, now: now)
        }
        forwarded = forwarded.filter { now - $0.value.since < Self.readPatience }
        fragments.expire(now: now)
        fetchMore(now: now)
    }

    /// How it's going, or nil if no deck has read anything since last time.
    func report() -> String? {
        guard reads != reportedReads else { return nil }
        reportedReads = reads
        return "Read-ahead answered \(answered) of \(reads) reads, holds \(cachedBytes >> 20) MB, asked for up to "
            + "\(mostAtOnce) pieces at once, repeated \(repeated), gave up \(abandoned) times"
    }

    // MARK: - Reads

    private func serve(_ read: Read, header: Bytes, now: TimeInterval) {
        reads += 1
        let file = files[read.file] ?? File()
        files[read.file] = file
        file.route = read.route
        file.header = header
        file.cursor = read.offset / Self.blockSize
        file.lastRead = now
        guard let size = file.identity?.size, !file.isBroken, read.offset < size, read.count > 0 else {
            // The first reply says how big the file is. Then we can take over.
            return forward(read, now: now)
        }
        if held.contains(where: { $0.caller == read.caller }) {
            return forward(read, now: now) // It got tired of waiting, so let rekordbox answer it directly too.
        }
        if !answer(read) {
            held.append(read)
            for block in blocks(of: read, size: size) where file.blocks[block] == nil && !file.requested.contains(block) {
                ask(read.file, block, now: now) // Ahead of the limit: the deck needs it at once.
            }
        }
        fetchMore(now: now)
    }

    private func forward(_ read: Read, now: TimeInterval) {
        forwarded[read.caller] = Forwarded(read: read, since: now, file: files[read.file])
        toRekordbox(read.frame)
    }

    private func blocks(of read: Read, size: Int) -> ClosedRange<Int> {
        read.offset / Self.blockSize ... (min(read.offset + read.count, size) - 1) / Self.blockSize
    }

    /// Answers a read if all of it is here.
    private func answer(_ read: Read) -> Bool {
        guard let file = files[read.file], let identity = file.identity, read.offset < identity.size else { return false }
        let end = min(read.offset + read.count, identity.size)
        var data: Bytes = []
        data.reserveCapacity(end - read.offset)
        for block in blocks(of: read, size: identity.size) {
            guard let bytes = file.blocks[block] else { return false }
            let start = block * Self.blockSize
            data += bytes[max(read.offset - start, 0) ..< min(end - start, bytes.count)]
        }
        packetID &+= 1
        let reply = NFS.readReply(read.caller.transaction, attributes: file.attributes, data)
        UDPPacket.fragments(from: read.route.server, read.route.serverIP, NFS.port, to: read.route.deck,
                            read.route.deckIP, read.caller.port, reply, id: packetID).forEach(toDeck)
        answered += 1
        return true
    }

    private func answerHeld() {
        held.removeAll { files[$0.file] == nil || answer($0) }
    }

    // MARK: - Fetching

    /// Fetches what comes next, for the track with the least in hand first.
    private func fetchMore(now: TimeInterval) {
        while Double(requests.count) < limit {
            let next = files.compactMap { id, file -> (id: FileID, block: Int, lead: Int)? in
                guard now - file.lastRead < Self.interest, let block = file.nextMissing() else { return nil }
                return (id, block, block >= file.cursor ? block - file.cursor : .max)
            }.min { $0.lead < $1.lead }
            guard let next else { return }
            ask(next.id, next.block, now: now)
        }
    }

    /// Repeats keep their transaction, so that a late reply still counts.
    private func ask(_ id: FileID, _ block: Int, again: UInt32? = nil, attempt: Int = 0, now: TimeInterval) {
        guard let file = files[id], let route = file.route else { return }
        if again == nil { self.transaction &+= 1 } else { repeated += 1 }
        let transaction = again ?? self.transaction
        file.requested.insert(block)
        requests[transaction] = Request(file: id, block: block, attempt: attempt, sent: now,
                                        deadline: now + 0.5 * Double(1 << attempt))
        mostAtOnce = max(mostAtOnce, requests.count)
        toRekordbox(UDPPacket.build(
            from: route.deck, route.deckIP, Self.ownPort, to: route.server, route.serverIP, NFS.port,
            NFS.readCall(transaction, header: file.header, id.handle, offset: block * Self.blockSize, count: Self.blockSize)))
    }

    private func askAgain(_ transaction: UInt32, _ request: Request, now: TimeInterval) {
        guard request.attempt < 5 else { return giveUp(on: request.file) }
        ask(request.file, request.block, again: transaction, attempt: request.attempt + 1, now: now)
    }

    /// Handles a reply to one of our requests.
    private func receive(_ datagram: Datagram, now: TimeInterval) {
        guard let transaction = datagram.payload.uint32(at: 0),
              let request = requests.removeValue(forKey: transaction) else { return } // A second reply.
        adjust(to: now - request.sent, isFirstTry: request.attempt == 0)
        guard let reply = NFS.ReadReply(datagram.payload) else { return giveUp(on: request.file) }
        guard store(reply, in: request.file, at: request.block * Self.blockSize) else {
            return askAgain(transaction, request, now: now)
        }
        answerHeld()
        fetchMore(now: now)
    }

    /// Asks for more at once while replies stay quick. Slower ones mean a queue
    /// is building up somewhere, which would also hold up everything else.
    private func adjust(to delay: TimeInterval, isFirstTry: Bool) {
        guard isFirstTry else { return }
        fastest = min(fastest, delay)
        limit = delay < fastest * 2 + 0.01 ? min(limit + 1 / limit, Self.mostRequests)
            : max(limit - 1 / limit, Self.fewestRequests)
    }

    /// Learns from rekordbox's own replies to a deck.
    private func learn(from datagram: Datagram, now: TimeInterval) {
        guard let transaction = datagram.payload.uint32(at: 0) else { return }
        let caller = NFS.Caller(deck: datagram.destination, port: datagram.destinationPort, transaction: transaction)
        if let call = forwarded.removeValue(forKey: caller) {
            let read = call.read
            held.removeAll { $0.caller == read.caller }
            // A reply can come after the file was forgotten and its handle given to another one.
            guard let file = call.file, file === files[read.file], let reply = NFS.ReadReply(datagram.payload) else { return }
            store(reply, in: read.file, at: read.offset)
            answerHeld()
            fetchMore(now: now)
        } else if let found = NFS.LookupReply(datagram.payload) {
            // However late, and whether or not the call was noticed: the deck goes by it, so this has to as well.
            let id = FileID(server: datagram.source, handle: found.handle)
            guard let file = files[id] else { return }
            // Without an identity yet, the reply that brings one could still be about an earlier file.
            guard file.identity == found.identity else { return forget(id) }
            file.isBroken = found.identity.size > capacity // It's being loaded again, so try again.
        }
    }

    // MARK: - Storage

    /// Returns whether that's all there was to do: false if the piece isn't whole.
    @discardableResult
    private func store(_ reply: NFS.ReadReply, in id: FileID, at offset: Int) -> Bool {
        guard let file = files[id] else { return true }
        if let known = file.identity, known != reply.identity { // It's a different file now.
            let route = file.route, header = file.header, cursor = file.cursor, lastRead = file.lastRead
            forget(id)
            let fresh = File()
            (fresh.route, fresh.header, fresh.cursor, fresh.lastRead) = (route, header, cursor, lastRead)
            files[id] = fresh
            return true
        }
        file.identity = reply.identity
        file.attributes = reply.attributes
        guard reply.identity.size <= capacity else { // Leave it to rekordbox before any read waits for it here.
            file.isBroken = true
            return true
        }
        let block = offset / Self.blockSize, expected = min(Self.blockSize, reply.identity.size - block * Self.blockSize)
        guard offset % Self.blockSize == 0, reply.data.count == expected else { return false }
        file.requested.remove(block)
        if file.blocks.updateValue(reply.data, forKey: block) == nil { cachedBytes += expected }
        makeRoom(keeping: id)
        return true
    }

    private func makeRoom(keeping current: FileID) {
        while cachedBytes > capacity {
            let others = files.filter { $0.key != current && !$0.value.blocks.isEmpty }
            guard let oldest = others.min(by: { $0.value.lastRead < $1.value.lastRead }) else { return }
            forget(oldest.key)
        }
    }

    /// Leaves a file to rekordbox from now on.
    private func giveUp(on id: FileID) {
        abandoned += 1
        files[id]?.isBroken = true
        let waiting = held.filter { $0.file == id }
        drop(id)
        waiting.forEach { toRekordbox($0.frame) }
    }

    private func forget(_ id: FileID) {
        let waiting = held.filter { $0.file == id }
        drop(id)
        files[id] = nil
        waiting.forEach { toRekordbox($0.frame) }
    }

    private func drop(_ id: FileID) {
        guard let file = files[id] else { return }
        cachedBytes -= file.blocks.values.reduce(0) { $0 + $1.count }
        file.blocks = [:]
        file.requested = []
        requests = requests.filter { $0.value.file != id }
        held.removeAll { $0.file == id }
    }

    // MARK: - Types

    struct FileID: Hashable {
        let server: IPv4
        let handle: Bytes
    }

    private final class File {
        var identity: NFS.Identity?
        var attributes: Bytes = []
        var route: Route?
        /// The deck's own credentials, for our requests.
        var header: Bytes = []
        var blocks: [Int: Bytes] = [:]
        var requested: Set<Int> = []
        /// The block that a deck last read from.
        var cursor = 0
        var lastRead: TimeInterval = 0
        /// Whether to leave it to rekordbox.
        var isBroken = false

        /// The first block to fetch after the cursor, or before it if the rest is here.
        func nextMissing() -> Int? {
            guard let size = identity?.size, size > 0, !isBroken else { return nil }
            let count = (size + ReadAhead.blockSize - 1) / ReadAhead.blockSize, start = min(cursor, count)
            guard blocks.count + requested.count < count else { return nil }
            func isMissing(_ block: Int) -> Bool { blocks[block] == nil && !requested.contains(block) }
            return (start ..< count).first(where: isMissing) ?? (0 ..< start).first(where: isMissing)
        }
    }

    private struct Forwarded {
        let read: Read
        let since: TimeInterval
        /// What the handle stood for when the deck asked.
        let file: File?
    }

    private struct Read {
        let caller: NFS.Caller
        let route: Route
        let file: FileID
        let offset: Int
        let count: Int
        let frame: Bytes
    }

    private struct Request {
        let file: FileID
        let block: Int
        let attempt: Int
        let sent: TimeInterval
        let deadline: TimeInterval
    }

    private struct Route {
        let deck: MAC, deckIP: IPv4, server: MAC, serverIP: IPv4

        init?(_ frame: Bytes, _ udp: UDPPacket) {
            guard let deck = frame.source, let server = frame.destination,
                  let serverIP = IPv4(frame.bytes(at: 30, count: 4)) else { return nil }
            (self.deck, deckIP, self.server, self.serverIP) = (deck, udp.source, server, serverIP)
        }
    }
}

/// The parts of Sun RPC and NFS version 2 (RFC 1094) that decks use.
enum NFS {
    static let port: UInt16 = 2049
    static let notFound: UInt32 = 2
    private static let attributesSize = 68, handleSize = 32

    /// What tells one file from another that got the same handle.
    struct Identity: Equatable {
        let size: Int
        let number: UInt32
        let modified: Bytes

        init?(_ attributes: Bytes) {
            guard let size = attributes.uint32(at: 20), let number = attributes.uint32(at: 40),
                  let modified = attributes.bytes(at: 52, count: 8) else { return nil }
            (self.size, self.number, self.modified) = (Int(size), number, modified)
        }
    }

    /// Tells a deck's calls apart.
    struct Caller: Hashable {
        let deck: IPv4
        let port: UInt16
        let transaction: UInt32
    }

    struct Call {
        enum Kind {
            case mount
            case lookup(parent: Bytes, name: String)
            /// `header` is everything between the transaction and the handle.
            case read(handle: Bytes, offset: Int, count: Int, header: Bytes)
        }

        let transaction: UInt32
        let kind: Kind

        init?(_ payload: Bytes) {
            guard let transaction = payload.uint32(at: 0), payload.uint32(at: 4) == 0, payload.uint32(at: 8) == 2,
                  let program = payload.uint32(at: 12), let version = payload.uint32(at: 16),
                  let procedure = payload.uint32(at: 20) else { return nil }
            self.transaction = transaction
            switch (program, version, procedure) {
            case (100_005, _, 1):
                kind = .mount
            case (100_003, 2, 4):
                guard let start = Self.arguments(payload), let parent = payload.bytes(at: start, count: handleSize),
                      let length = payload.uint32(at: start + handleSize), length <= 1024, // 255 characters, twice over.
                      let name = payload.bytes(at: start + handleSize + 4, count: Int(length)) else { return nil }
                // Not standard, but what decks and rekordbox use.
                kind = .lookup(parent: parent, name: String(decoding: stride(from: 0, to: name.count - 1, by: 2).map {
                    UInt16(name[$0]) | UInt16(name[$0 + 1]) << 8
                }, as: UTF16.self))
            case (100_003, 2, 6):
                guard let start = Self.arguments(payload), let header = payload.bytes(at: 4, count: start - 4),
                      let handle = payload.bytes(at: start, count: handleSize),
                      let offset = payload.uint32(at: start + handleSize),
                      let count = payload.uint32(at: start + handleSize + 4), count <= ReadAhead.blockSize else { return nil }
                kind = .read(handle: handle, offset: Int(offset), count: Int(count), header: header)
            default:
                return nil
            }
        }

        /// Where the arguments start: after the credentials and the verifier.
        private static func arguments(_ payload: Bytes) -> Int? {
            var start = 24
            for _ in 0 ..< 2 {
                guard let length = payload.uint32(at: start + 4), length <= 400 else { return nil }
                start += 8 + (Int(length) + 3) & ~3
            }
            return start
        }
    }

    static func readCall(_ transaction: UInt32, header: Bytes, _ handle: Bytes, offset: Int, count: Int) -> Bytes {
        Bytes(transaction) + header + handle + Bytes(UInt32(offset)) + Bytes(UInt32(count)) + [0, 0, 0, 0]
    }

    static func readReply(_ transaction: UInt32, attributes: Bytes, _ data: Bytes) -> Bytes {
        let start = Bytes(transaction) + [0, 0, 0, 1] + Bytes(repeating: 0, count: 20) + attributes
        return (start + Bytes(UInt32(data.count)) + data).padded(to: start.count + 4 + (data.count + 3) & ~3)
    }

    /// Zero if rekordbox did what a call asked, or what went wrong.
    static func status(_ payload: Bytes) -> UInt32? { answer(payload).flatMap { payload.uint32(at: $0) } }

    /// Where the results of a call that worked start.
    private static func results(_ payload: Bytes) -> Int? {
        answer(payload).flatMap { payload.uint32(at: $0) == 0 ? $0 + 4 : nil }
    }

    private static func answer(_ payload: Bytes) -> Int? {
        guard payload.uint32(at: 4) == 1, payload.uint32(at: 8) == 0,
              let verifier = payload.uint32(at: 16), verifier <= 400 else { return nil }
        let start = 20 + (Int(verifier) + 3) & ~3
        return payload.uint32(at: start) == 0 ? start + 4 : nil
    }

    struct ReadReply {
        let identity: Identity
        let attributes: Bytes
        let data: Bytes

        init?(_ payload: Bytes) {
            guard let start = results(payload), let attributes = payload.bytes(at: start, count: attributesSize),
                  let identity = Identity(attributes), let count = payload.uint32(at: start + attributesSize),
                  let data = payload.bytes(at: start + attributesSize + 4, count: Int(count)) else { return nil }
            (self.identity, self.attributes, self.data) = (identity, attributes, data)
        }
    }

    struct LookupReply {
        let handle: Bytes
        let identity: Identity
        /// Rather than a folder.
        let isFile: Bool

        init?(_ payload: Bytes) {
            guard let start = results(payload), let handle = payload.bytes(at: start, count: handleSize),
                  let attributes = payload.bytes(at: start + handleSize, count: attributesSize),
                  let identity = Identity(attributes),
                  payload.count == start + handleSize + attributesSize else { return nil } // Longer ones answer something else.
            (self.handle, self.identity, isFile) = (handle, identity, attributes.uint32(at: 0) == 1)
        }
    }
}

struct Datagram {
    let source: IPv4, destination: IPv4
    let sourcePort: UInt16, destinationPort: UInt16
    let payload: Bytes
}

/// Puts UDP packets back together. An 8 KB read arrives as six frames, and
/// only the first says which port it's for.
struct FragmentBuffer {
    private struct Key: Hashable {
        let source: IPv4, destination: IPv4, id: UInt16
    }

    private struct Entry {
        let since: TimeInterval
        var parts: [Int: Bytes] = [:]
        var total: Int?
        /// Nil until the first fragment is here.
        var isOurs: Bool?
        var waiting: [Bytes] = []
    }

    private var entries: [Key: Entry] = [:]
    var count: Int { entries.count }

    /// Returns the frames that aren't ours, and the packet that this completes.
    mutating func add(_ frame: Bytes, now: TimeInterval,
                      isOurs: (_ from: UInt16, _ to: UInt16) -> Bool) -> (pass: [Bytes], complete: Datagram?) {
        guard frame.etherType == EtherType.ipv4, frame.count > 34, frame[23] == 17, // The last part can be tiny.
              let word = frame.uint16(at: 20), let length = frame.uint16(at: 16), let id = frame.uint16(at: 18),
              let source = IPv4(frame.bytes(at: 26, count: 4)),
              let destination = IPv4(frame.bytes(at: 30, count: 4)) else { return ([frame], nil) }
        let start = 14 + Int(frame[14] & 0x0F) * 4, end = min(14 + Int(length), frame.count)
        guard start < end else { return ([frame], nil) }
        let body = Bytes(frame[start ..< end]), offset = Int(word & 0x1FFF) * 8, hasMore = word & 0x2000 != 0

        let key = Key(source: source, destination: destination, id: id)
        var entry = offset == 0 && !hasMore ? Entry(since: now) : entries[key] ?? Entry(since: now)
        entry.parts[offset] = body
        if !hasMore { entry.total = offset + body.count }
        if offset == 0 {
            guard let from = body.uint16(at: 0), let to = body.uint16(at: 2) else { return ([frame], nil) }
            entry.isOurs = isOurs(from, to)
        }
        entry.waiting.append(frame)
        var pass: [Bytes] = []
        if let isOurs = entry.isOurs {
            if !isOurs { pass = entry.waiting }
            entry.waiting = []
        }
        guard entry.total == entry.parts.values.reduce(0, { $0 + $1.count }) else {
            entries[key] = entry
            return (pass, nil)
        }
        entries[key] = nil
        var whole: Bytes = []
        for (offset, part) in entry.parts.sorted(by: { $0.key < $1.key }) {
            guard offset == whole.count else { return (pass, nil) }
            whole += part
        }
        guard 8 ... 0xFFFF ~= whole.count, let from = whole.uint16(at: 0), let to = whole.uint16(at: 2) else { return (pass, nil) }
        // Parts of two packets with the same ID could fit together. Nobody asks for that data again once it's kept,
        // so a checksum has to show that they belong together. It's 0 if the sender left it out.
        guard entry.parts.count == 1
                || whole.uint16(at: 6) != 0 && UDPPacket.checksum(whole, source, destination) == 0 else { return (pass, nil) }
        return (pass, Datagram(source: source, destination: destination, sourcePort: from, destinationPort: to,
                               payload: Bytes(whole.dropFirst(8))))
    }

    mutating func expire(now: TimeInterval) {
        if entries.contains(where: { now - $0.value.since > 2 }) { entries = entries.filter { now - $0.value.since <= 2 } }
    }
}

extension UDPPacket {
    /// Over a whole UDP packet. If that already has its checksum, this is 0 when it's right.
    static func checksum(_ packet: Bytes, _ source: IPv4, _ destination: IPv4) -> UInt16 {
        checksum((source.bytes + destination.bytes + [0, 17] + Bytes(UInt16(packet.count)) + packet)
            .padded(to: 12 + (packet.count + 1) & ~1))
    }

    /// Like `build`, for a packet that may not fit in one frame. It has a real
    /// checksum, so that a deck notices if it mixes up two packets' fragments.
    static func fragments(from sourceMAC: MAC, _ source: IPv4, _ sourcePort: UInt16,
                          to destinationMAC: MAC, _ destination: IPv4, _ destinationPort: UInt16,
                          _ payload: Bytes, id: UInt16) -> [Bytes] {
        let length = Bytes(UInt16(8 + payload.count))
        var packet = Bytes(sourcePort) + Bytes(destinationPort) + length + [0, 0] + payload
        let sum = checksum(packet, source, destination)
        packet.overwrite(at: 6, with: Bytes(sum == 0 ? 0xFFFF : sum))
        let most = 1480
        return stride(from: 0, to: packet.count, by: most).map { offset in
            let body = packet[offset ..< min(offset + most, packet.count)]
            let word = UInt16(offset / 8) | (offset + most < packet.count ? 0x2000 : 0)
            var ip: Bytes = [0x45, 0] + Bytes(UInt16(20 + body.count)) + Bytes(id) + Bytes(word) + [64, 17, 0, 0]
            ip += source.bytes + destination.bytes
            ip.overwrite(at: 10, with: Bytes(checksum(ip)))
            return destinationMAC.bytes + sourceMAC.bytes + Bytes(EtherType.ipv4) + ip + body
        }
    }
}
