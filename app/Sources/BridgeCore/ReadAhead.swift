import Foundation

/// Fetches tracks ahead of the decks, and answers their reads from memory.
///
/// A deck reads a track 8 KB at a time over NFS and waits for each piece, so
/// every piece costs a round trip to the other computer. This sits on the Mac
/// by the decks, asks for the pieces it will need next, and answers in place
/// of rekordbox. rekordbox needs no changes: it sees more reads from the deck.
///
/// It also gets a head start. A deck learns where a track is over a second
/// before it opens it, and spends that time on other questions. Meanwhile, this
/// finds the track, one folder at a time as a deck would, and starts fetching.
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
    /// How long to answer lookups of folders from memory. rekordbox answers the
    /// one for the file itself, because that shows if it has been replaced.
    static let freshness: TimeInterval = 10
    /// How long to remember what a deck asked rekordbox for.
    static let readPatience: TimeInterval = 30

    var toDeck: (Bytes) -> Void = { _ in }
    var toRekordbox: (Bytes) -> Void = { _ in }
    var capacity = 512 << 20
    /// Where prepared tracks go, if anywhere.
    var store: TrackStore?
    private(set) var cachedBytes = 0
    /// Reads from decks, and how many of those were answered from here.
    private(set) var reads = 0, answered = 0
    /// Our own requests: the most at once, how many had to be repeated, and
    /// the times a track was left to rekordbox because it didn't answer.
    private(set) var mostAtOnce = 0, repeated = 0, abandoned = 0
    /// Tracks found before a deck asked for them.
    private(set) var headStarts = 0
    private var reportedReads = 0
    var requestCount: Int { requests.count }

    private var files: [FileID: File] = [:]
    /// What we asked rekordbox for, by transaction.
    private var requests: [UInt32: Request] = [:]
    /// Reads from decks that wait for one of our requests.
    private var held: [Read] = []
    /// Reads and lookups from decks that rekordbox will answer.
    private var forwarded: [NFS.Caller: Forwarded] = [:]
    private var fragments = FragmentBuffer()
    private var database = DatabaseStreams()
    /// Where paths start, once a deck has shown us. Each deck has to, because
    /// our requests go out in its name, with its credentials.
    private var roots: [Pair: Root] = [:]
    /// The latest paths that rekordbox gave each deck.
    private var told: [Pair: Told] = [:]
    /// The way to each folder and file that a deck has found.
    private var ways: [FileID: [String]] = [:]
    /// Files of the tracks we know of, by the track's number in its library.
    private var tracks: [PlayerWatch.TrackID: TrackFile] = [:]
    /// Files of the tracks that are loaded on a player.
    private var loaded: Set<FileID> = []
    /// Tracks we're finding, by the transaction of the lookup under way.
    private var searches: [UInt32: Search] = [:]
    /// The paths we've looked for lately.
    private var searched: [Location.Key: TimeInterval] = [:]
    /// The folders that our own lookups found.
    private var found: [Place: Found] = [:]
    /// Tracks to have on disk before they're needed.
    private var plan: Plan?
    private var transaction = UInt32.random(in: 0 ... .max)
    private var packetID = UInt16.random(in: 0 ... .max)
    private var paces: [IPv4: Pace] = [:]
    /// Whether a rekordbox can answer now. Requests to the others wait.
    var isReachable: (IPv4) -> Bool = { _ in true }
    /// How many rekordbox computers there are, whether or not we've seen them yet.
    var computers: () -> Int = { 1 }
    /// What to call the computer with this network card. It has to stay the same
    /// for as long as prepared tracks are kept.
    var computer: (MAC) -> String = { "\($0)" }
    /// When a rekordbox last left a lookup for the plan unanswered.
    private var unanswered: [IPv4: TimeInterval] = [:]
    /// How long the plan waits for one computer before it carries on with another.
    static let planPatience: TimeInterval = 30

    /// Each computer has its own connection.
    private struct Pace {
        /// How many requests to have under way. Grows until replies slow down.
        var limit = 4.0
        var fastest: TimeInterval = .infinity
    }

    // MARK: - Frames in

    func fromDeck(_ frame: Bytes, now: TimeInterval) {
        guard let udp = UDPPacket(frame), let call = NFS.Call(udp.payload), let route = Route(frame, udp) else {
            return toRekordbox(frame)
        }
        let caller = NFS.Caller(server: route.serverIP, deck: route.deckIP, port: udp.sourcePort, transaction: call.transaction)
        switch call.kind {
        case .mount: // rekordbox may have restarted, and could reuse the same handles.
            for id in files.keys where id.server == route.serverIP { forget(id) }
            roots = roots.filter { $0.key.server != route.serverIP }
            told = told.filter { $0.key.server != route.serverIP }
            ways = ways.filter { $0.key.server != route.serverIP }
            tracks = tracks.filter { $0.value.id.server != route.serverIP }
            loaded = loaded.filter { $0.server != route.serverIP }
            searches = searches.filter { $0.value.route.serverIP != route.serverIP }
            forgetLookups(on: route.serverIP)
            restartPlan()
            toRekordbox(frame)
        case .lookup(let parent, let name, let header) where udp.destinationPort == NFS.port:
            if told[route.pair]?.isUsed == false { // A deck starts with the first folder. Later names can repeat.
                told[route.pair]?.isUsed = true
                let paths = told[route.pair]?.paths.filter { $0.names.first == name } ?? []
                if roots[route.pair] == nil, !paths.isEmpty {
                    roots[route.pair] = Root(handle: parent, header: header, route: route)
                    // The deck may be loading any of them, not only the latest.
                    for path in paths where now - path.since < Self.freshness { find(path, now: now) }
                }
            }
            let place = Place(server: route.serverIP, parent: parent, name: name)
            let way = (ways[FileID(server: route.serverIP, handle: parent)] ?? []) + [name]
            if let known = found[place], now - known.since < Self.freshness {
                if let reply = NFS.LookupReply(known.reply) {
                    deckFound(way, FileID(server: route.serverIP, handle: reply.handle), route.pair)
                }
                packetID &+= 1
                UDPPacket.fragments(from: route.server, route.serverIP, NFS.port, to: route.deck, route.deckIP, caller.port,
                                    Bytes(call.transaction) + known.reply.dropFirst(4), id: packetID).forEach(toDeck)
                return
            }
            forwarded[caller] = Forwarded(call: .lookup(place, way), since: now)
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
        for item in database.items(in: frame) where item.isPath {
            if let route = Route(reply: frame) { hear(Location(track: item.id, path: item.text, route: route, since: now), now: now) }
        }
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
            let server = request.file.server
            guard requests[id] != nil, isReachable(server) else { continue } // Or given up on, just now.
            paces[server, default: Pace()].limit = max(Self.fewestRequests, paces[server, default: Pace()].limit / 2)
            askAgain(id, request, now: now)
        }
        for (id, search) in searches where now >= search.deadline && isReachable(search.route.serverIP) {
            searches[id] = nil
            if search.attempt < 3 {
                look(search, again: id, now: now)
            } else if search.isForPlan { // Otherwise the deck has to find it.
                unanswered[search.route.serverIP] = now
                plan?.putOff() // No answer says nothing about the file, but others may do better.
            }
        }
        found = found.filter { now - $0.value.since < Self.freshness }
        searched = searched.filter { now - $0.value < Self.freshness }
        forwarded = forwarded.filter { now - $0.value.since < Self.readPatience }
        fragments.expire(now: now)
        // Half a track that was for an earlier list, and that no deck has loaded.
        for (id, file) in files where file.writer != nil && !file.isForPlan && !loaded.contains(id)
            && now - file.lastRead >= Self.interest { forget(id) }
        advancePlan(now: now)
        fetchMore(now: now)
    }

    /// How it's going, or nil if no deck has read anything since last time.
    func report() -> String? {
        guard reads != reportedReads else { return nil }
        reportedReads = reads
        return "Read-ahead answered \(answered) of \(reads) reads, holds \(cachedBytes >> 20) MB, asked for up to "
            + "\(mostAtOnce) pieces at once, repeated \(repeated), gave up \(abandoned) times, "
            + "found \(headStarts) before the decks opened them"
    }

    // MARK: - Head start

    /// rekordbox tells a deck where a track is. Decks ask a few times for each load.
    private func hear(_ location: Location, now: TimeInterval) {
        guard Self.canLookUp(location.path, location.names) else { return }
        var known = told[location.route.pair] ?? Told()
        if known.paths.last?.key != location.key { known.isUsed = false }
        known.paths.removeAll { $0.key == location.key }
        known.paths = known.paths.suffix(7) + [location]
        told[location.route.pair] = known
        find(location, now: now)
    }

    private func find(_ location: Location, now: TimeInterval) {
        guard let root = roots[location.route.pair], searched[location.key] == nil else { return }
        searched[location.key] = now
        look(Search(location: location, names: location.names[...], parent: root.handle, header: root.header), now: now)
    }

    /// A deck found a folder or file itself. It may be a track that we couldn't find.
    private func deckFound(_ way: [String], _ id: FileID, _ pair: Pair) {
        if ways.count > 5000 { ways = [:] } // Decks start from the top for every track.
        ways[id] = way
        for location in told[pair]?.paths ?? [] where location.names == way { remember(location, id) }
    }

    private func remember(_ location: Location, _ id: FileID) {
        tracks = tracks.filter { $0.value.id != id || $0.value.path == location.path } // It was another file's handle.
        tracks[location.key.track] = TrackFile(id: id, path: location.path)
    }

    private static func canLookUp(_ path: String, _ names: [String]) -> Bool {
        path.hasPrefix("/") && 1 ... 64 ~= names.count && names.allSatisfy { $0.utf16.count <= 255 && $0 != "." && $0 != ".." }
    }

    /// How much of a track is here, from 0 to 1, or nil if it isn't being fetched.
    func progress(of track: PlayerWatch.TrackID) -> Double? {
        guard let id = tracks[track]?.id, let file = files[id], !file.isBroken, let count = file.count, count > 0 else { return nil }
        if file.stored != nil { return 1 }
        return Double(file.hereCount) / Double(count)
    }

    /// Keeps fetching these tracks, and keeps what is here, even if no deck is
    /// reading them. Call it regularly for whatever is loaded on a player.
    func keep(_ onPlayers: [PlayerWatch.TrackID]) {
        loaded = Set(onPlayers.compactMap { tracks[$0]?.id })
    }

    private func look(_ search: Search, again: UInt32? = nil, now: TimeInterval) {
        guard let name = search.names.first else { return }
        if again == nil { self.transaction &+= 1 }
        let transaction = again ?? self.transaction, route = search.route
        var search = search
        search.deadline = now + 0.5 * Double(1 << search.attempt)
        search.attempt += 1
        searches[transaction] = search
        toRekordbox(UDPPacket.build(from: route.deck, route.deckIP, Self.ownPort, to: route.server, route.serverIP, NFS.port,
                                    NFS.lookupCall(transaction, header: search.header, search.parent, name)))
    }

    private func carryOn(_ search: Search, _ payload: Bytes, now: TimeInterval) {
        // If it can't be found, the deck will hear that from rekordbox itself.
        guard let name = search.names.first, let reply = NFS.LookupReply(payload) else {
            if search.isForPlan { notFound(on: search.route.serverIP) }
            return
        }
        let server = search.route.serverIP
        var next = search
        (next.names, next.parent, next.attempt) = (search.names.dropFirst(), reply.handle, 0)
        if !next.names.isEmpty {
            found[Place(server: server, parent: search.parent, name: name)] = Found(reply: payload, since: now)
            return look(next, now: now)
        }

        let id = FileID(server: server, handle: reply.handle)
        if let known = files[id]?.identity, known != reply.identity {
            forget(id)
            forgetLookups(on: server) // Another name may still stand for what this was.
        }
        let file = files[id] ?? File()
        files[id] = file
        file.place = Place(server: server, parent: search.parent, name: name)
        if !search.isForPlan { remember(search.location, id) }
        let key = TrackStore.Key(computer: computer(search.route.server), path: search.location.path, reply.identity)
        if file.stored == nil, let stored = store?.track(key) {
            (file.identity, file.attributes) = (reply.identity, reply.attributes)
            use(stored, for: id, file)
        }
        if search.isForPlan { return prepare(id, file, key, search, reply, now: now) }
        if file.stored != nil {
            headStarts += 1
            return
        }
        guard now - file.lastRead > 1 else { return } // Not if it's playing.
        retry(file, size: reply.identity.size)
        guard !file.isBroken else { return }
        file.isOpen = false
        (file.identity, file.attributes, file.route) = (reply.identity, reply.attributes, search.route)
        (file.header, file.cursor, file.lastRead) = (NFS.readHeader(search.header), 0, now)
        file.first = File.opening(size: reply.identity.size)
        headStarts += 1
        fetchMore(now: now)
    }

    // MARK: - Preparing

    /// Fetches these files to disk, one after another, whenever nothing more
    /// urgent needs the link. Replaces an earlier list.
    func prepare(_ paths: [String]) {
        setAside()
        plan = paths.isEmpty ? nil : Plan(paths)
    }

    var preparation: BridgeStatus.Preparation? {
        guard let plan else { return nil }
        let isStuck = !plan.isBusy && !plan.pending.isEmpty && !plan.pending.contains { !places(for: $0).isEmpty }
        let isDisconnected = isStuck && plan.pending.contains { item in servers.contains { !item.tried.contains($0) } }
        return .init(total: plan.total, ready: plan.ready, missing: plan.missing,
                     isWaiting: roots.isEmpty || (isStuck && !isDisconnected), isDisconnected: isDisconnected,
                     isFull: plan.failure == .noRoom, hasDiskError: plan.failure == .diskError)
    }

    /// Computers that a deck has shown us how to ask.
    private var servers: Set<IPv4> { Set(roots.keys.map(\.server)) }

    /// Those that can be asked for this track now.
    private func places(for item: Plan.Item) -> Set<IPv4> { servers.filter { !item.tried.contains($0) && isReachable($0) } }

    /// Any of the computers may have it, including one that we can't ask yet.
    private func notFound(on server: IPv4) {
        if let tried = plan?.notFound(on: server), tried >= computers() { plan?.finish(isMissing: true) } else { plan?.startAgain() }
    }

    /// Stops with the current track, but keeps it in the plan.
    private func setAside() {
        if let id = plan?.file, let file = files[id] { file.isForPlan = false }
        restartPlan()
    }

    /// Looks for the current track again.
    private func restartPlan() {
        searches = searches.filter { !$0.value.isForPlan }
        plan?.startAgain()
    }

    /// Takes the next step, if the last one is done.
    private func advancePlan(now: TimeInterval) {
        guard let plan, plan.failure == nil else { return }
        guard let current = plan.server else {
            // A deck has to load something from a computer first, to show us how to ask it.
            guard let (index, server) = nextStep(plan, now: now),
                  let root = roots.first(where: { $0.key.server == server })?.value else { return }
            let location = Location(track: 0, path: plan.pending[index].path, route: root.route, since: now)
            plan.begin(index, on: server)
            guard Self.canLookUp(location.path, location.names) else { return plan.finish(isMissing: true) }
            return look(Search(location: location, names: location.names[...], parent: root.handle, header: root.header,
                               isForPlan: true), now: now)
        }
        let planned = plan.file.flatMap { files[$0] }
        // Once all of it is here, only the disk has to finish.
        guard isReachable(current) || planned?.isForPlan == true && planned?.hereCount == planned?.count else {
            let since = plan.unreachableSince ?? now
            plan.unreachableSince = since
            // A short dropout isn't worth starting this track again for.
            if now - since >= Self.planPatience, nextStep(plan, now: now) != nil { setAside() }
            return
        }
        plan.unreachableSince = nil
        guard let id = plan.file, let key = plan.key else { return } // Still looking for it.
        if files[id]?.isBroken == true { return notFound(on: id.server) }
        // Pushed out by a track that a deck needs, or changed since.
        guard let file = files[id], file.isForPlan, let writer = file.writer else { return plan.startAgain() }
        // What a deck had already fetched. A bit at a time, because decks are waiting for answers too.
        for (block, data) in file.blocks.prefix(256) {
            do { try writer.write(data, block: block) } catch { return stopPlan(error, file) }
            file.blocks[block] = nil
            cachedBytes -= data.count
        }
        guard writer.isComplete else { return }
        switch writer.finish() {
        case .saving:
            return
        case .done:
            guard let stored = store?.track(key) else { fallthrough }
            use(stored, for: id, file)
            plan.finish(isMissing: false)
        case .failed:
            stopPlan(TrackStore.Failure.diskError, file)
        }
    }

    /// The first track that a computer can be asked for. Those that didn't
    /// answer lately come last, so that they don't hold up the others.
    private func nextStep(_ plan: Plan, now: TimeInterval) -> (index: Int, server: IPv4)? {
        let open = servers.filter(isReachable)
        let quick = open.filter { now - (unanswered[$0] ?? -.infinity) >= Self.planPatience }
        for servers in quick.count < open.count ? [quick, open] : [open] where !servers.isEmpty {
            for (index, item) in plan.pending.enumerated() {
                if let server = servers.first(where: { !item.tried.contains($0) }) { return (index, server) }
            }
        }
        return nil
    }

    private func stopPlan(_ error: Error, _ file: File) {
        file.isForPlan = false
        plan?.startAgain()
        plan?.failure = error as? TrackStore.Failure ?? .diskError
    }

    private func prepare(_ id: FileID, _ file: File, _ key: TrackStore.Key, _ search: Search, _ reply: NFS.LookupReply,
                         now: TimeInterval) {
        if file.stored != nil { plan?.finish(isMissing: false); return }
        guard reply.identity.size > 0 else { return notFound(on: id.server) }
        // It may only have been too big for memory, or have failed a while ago.
        file.isBroken = false
        if file.writer?.key != key || file.writer?.isUsable != true {
            file.stopWriting()
            do { file.writer = try store?.writer(key, keeping: plan?.started ?? Date()) } catch { return stopPlan(error, file) }
        }
        (file.identity, file.attributes) = (reply.identity, reply.attributes)
        if file.route == nil { (file.route, file.header) = (search.route, NFS.readHeader(search.header)) }
        file.isForPlan = true
        file.planned = now
        plan?.file = id
        plan?.key = key
        fetchMore(now: now)
    }

    /// Reads a track from disk from now on.
    private func use(_ stored: TrackStore.Track, for id: FileID, _ file: File) {
        file.stored = stored
        (file.isForPlan, file.isBroken) = (false, false)
        answerHeld()
        let waiting = held.filter { $0.file == id }
        drop(id)
        waiting.forEach { toRekordbox($0.frame) }
    }

    // MARK: - Reads

    private func serve(_ read: Read, header: Bytes, now: TimeInterval) {
        reads += 1
        let file = files[read.file] ?? File()
        files[read.file] = file
        file.isOpen = true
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
            for block in blocks(of: read, size: size) where !file.has(block) && !file.requested.contains(block) {
                ask(read.file, block, now: now) // Ahead of the limit: the deck needs it at once.
            }
        }
        fetchMore(now: now)
    }

    private func forward(_ read: Read, now: TimeInterval) {
        forwarded[read.caller] = Forwarded(call: .read(read), since: now, file: files[read.file])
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
        if let stored = file.stored {
            guard let bytes = stored.read(read.offset, end - read.offset) else {
                file.stored = nil // The disk failed, so fetch it after all.
                return false
            }
            data = bytes
        } else {
            data.reserveCapacity(end - read.offset)
            for block in blocks(of: read, size: identity.size) {
                guard let bytes = file.blocks[block] ?? file.writer?.read(block) else {
                    if file.has(block) { file.stopWriting() } // The disk failed, so fetch it after all.
                    return false
                }
                let start = block * Self.blockSize
                data += bytes[max(read.offset - start, 0) ..< min(end - start, bytes.count)]
            }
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
        var underWay: [IPv4: Int] = [:]
        for request in requests.values { underWay[request.file.server, default: 0] += 1 }
        while true {
            let next = files.compactMap { id, file -> (id: FileID, block: Int, lead: Int)? in
                guard Double(underWay[id.server] ?? 0) < paces[id.server, default: Pace()].limit, isReachable(id.server) else { return nil }
                let isWanted = now - file.lastRead < Self.interest || loaded.contains(id)
                guard isWanted || file.isForPlan, file.route != nil, let block = file.nextMissing() else { return nil }
                if !isWanted { return (id, block, .max) } // Only if nothing else needs the link.
                // What a deck is waiting for is asked for elsewhere, so opening a track can go first.
                return (id, block, !file.first.isEmpty ? 0 : block >= file.cursor ? block - file.cursor : .max - 1)
            }.min { $0.lead < $1.lead }
            guard let next else { return }
            ask(next.id, next.block, now: now)
            underWay[next.id.server, default: 0] += 1
        }
    }

    /// Repeats keep their transaction, so that a late reply still counts.
    private func ask(_ id: FileID, _ block: Int, again: UInt32? = nil, attempt: Int = 0, now: TimeInterval) {
        guard let file = files[id], let route = file.route else { return }
        if again == nil { self.transaction &+= 1 } else { repeated += 1 }
        let transaction = again ?? self.transaction
        file.requested.insert(block)
        let isEarly = requests[transaction]?.isEarly ?? !file.isOpen
        requests[transaction] = Request(file: id, block: block, isEarly: isEarly, attempt: attempt, sent: now,
                                        deadline: now + 0.5 * Double(1 << attempt))
        mostAtOnce = max(mostAtOnce, requests.count)
        toRekordbox(UDPPacket.build(
            from: route.deck, route.deckIP, Self.ownPort, to: route.server, route.serverIP, NFS.port,
            NFS.readCall(transaction, header: file.header, id.handle, offset: block * Self.blockSize, count: Self.blockSize)))
    }

    private func askAgain(_ transaction: UInt32, _ request: Request, now: TimeInterval) {
        guard request.attempt < 5 else { return giveUp(on: request) }
        requests[transaction] = request // Whether it was early still counts.
        ask(request.file, request.block, again: transaction, attempt: request.attempt + 1, now: now)
    }

    /// Handles a reply to one of our requests.
    private func receive(_ datagram: Datagram, now: TimeInterval) {
        guard let transaction = datagram.payload.uint32(at: 0) else { return }
        if let search = searches[transaction], search.route.serverIP == datagram.source {
            searches[transaction] = nil
            unanswered[datagram.source] = nil
            return carryOn(search, datagram.payload, now: now)
        }
        guard let request = requests[transaction], request.file.server == datagram.source else { return } // Or a second reply.
        requests[transaction] = nil
        adjust(paceOf: request.file.server, to: now - request.sent, isFirstTry: request.attempt == 0)
        guard let reply = NFS.ReadReply(datagram.payload) else { return giveUp(on: request) }
        guard store(reply, in: request.file, at: request.block * Self.blockSize) else {
            return askAgain(transaction, request, now: now)
        }
        answerHeld()
        fetchMore(now: now)
    }

    /// Asks for more at once while replies stay quick. Slower ones mean a queue
    /// is building up somewhere, which would also hold up everything else.
    private func adjust(paceOf server: IPv4, to delay: TimeInterval, isFirstTry: Bool) {
        guard isFirstTry else { return }
        var pace = paces[server] ?? Pace()
        pace.fastest = min(pace.fastest, delay)
        pace.limit = delay < pace.fastest * 2 + 0.01 ? min(pace.limit + 1 / pace.limit, Self.mostRequests)
            : max(pace.limit - 1 / pace.limit, Self.fewestRequests)
        paces[server] = pace
    }

    /// Learns from rekordbox's own replies to a deck.
    private func learn(from datagram: Datagram, now: TimeInterval) {
        guard let transaction = datagram.payload.uint32(at: 0) else { return }
        let caller = NFS.Caller(server: datagram.source, deck: datagram.destination, port: datagram.destinationPort,
                                transaction: transaction)
        let asked = forwarded.removeValue(forKey: caller), call = asked?.call
        if case .read(let read) = call {
            held.removeAll { $0.caller == read.caller }
            // A reply can come after the file was forgotten and its handle given to another one.
            guard let file = asked?.file, file === files[read.file], let reply = NFS.ReadReply(datagram.payload) else { return }
            store(reply, in: read.file, at: read.offset)
            answerHeld()
            return fetchMore(now: now)
        }
        guard let found = NFS.LookupReply(datagram.payload) else { return }
        let id = FileID(server: datagram.source, handle: found.handle)
        if case .lookup(let place, let way) = call {
            deckFound(way, id, Pair(server: datagram.source, deck: datagram.destination))
            forgetReplaced(by: id, at: place)
        }
        // However late, and whether or not the call was noticed: the deck goes by it, so this has to as well.
        guard let file = files[id] else { return }
        // Without an identity yet, the reply that brings one could still be about an earlier file.
        if file.identity == found.identity {
            retry(file, size: found.identity.size)
        } else {
            if file.identity != nil { forgetLookups(on: id.server) }
            forget(id)
        }
    }

    // MARK: - Storage

    /// Returns whether that's all there was to do: false if the piece isn't whole.
    @discardableResult
    private func store(_ reply: NFS.ReadReply, in id: FileID, at offset: Int) -> Bool {
        guard let file = files[id] else { return true }
        if let known = file.identity, known != reply.identity { // It's a different file now.
            let route = file.route, header = file.header, cursor = file.cursor, lastRead = file.lastRead
            let isOpen = file.isOpen
            forget(id)
            forgetLookups(on: id.server)
            let fresh = File()
            (fresh.route, fresh.header, fresh.cursor, fresh.lastRead, fresh.isOpen) = (route, header, cursor, lastRead, isOpen)
            files[id] = fresh
            return true
        }
        file.identity = reply.identity
        file.attributes = reply.attributes
        if isTooBig(file, reply.identity.size) { // Leave it to rekordbox before any more reads wait for it here.
            leave(id)
            return true
        }
        let block = offset / Self.blockSize, expected = min(Self.blockSize, reply.identity.size - block * Self.blockSize)
        guard offset % Self.blockSize == 0, reply.data.count == expected else { return false }
        file.requested.remove(block)
        if file.has(block) { return true }
        if file.isForPlan, let writer = file.writer { // Straight to disk, so that it can't push out what decks need.
            do {
                try writer.write(reply.data, block: block)
                return true
            } catch { stopPlan(error, file) }
        }
        file.blocks[block] = reply.data
        cachedBytes += expected
        makeRoom(keeping: id)
        return true
    }

    private func makeRoom(keeping current: FileID) {
        while cachedBytes > capacity {
            // Loaded tracks stay, or they'd be fetched again, in place of each other.
            let others = files.filter { $0.key != current && !$0.value.blocks.isEmpty && !loaded.contains($0.key) }
            guard let oldest = others.min(by: { $0.value.lastUsed < $1.value.lastUsed }) else { return leave(current) }
            forget(oldest.key)
        }
    }

    /// Gives up on a file that rekordbox doesn't let us read.
    private func giveUp(on request: Request) {
        let id = request.file
        abandoned += 1
        if let file = files[id], file.isForPlan {
            file.isForPlan = false
            notFound(on: id.server)
        }
        // The deck's own reads may still work, even if it has opened the track since we asked.
        guard !request.isEarly, files[id]?.isOpen == true else { return forget(id) }
        leave(id)
    }

    /// Whether it doesn't fit in memory, and isn't on disk or on its way there.
    private func isTooBig(_ file: File, _ size: Int) -> Bool { size > capacity && file.stored == nil && file.writer == nil }

    /// Call when a deck loads it again. It only stays with rekordbox if it's too big.
    private func retry(_ file: File, size: Int) { file.isBroken = isTooBig(file, size) }

    /// Leaves a file to rekordbox, until it's loaded again.
    private func leave(_ id: FileID) {
        files[id]?.isBroken = true
        let waiting = held.filter { $0.file == id }
        drop(id)
        waiting.forEach { toRekordbox($0.frame) }
    }

    private func forgetLookups(on server: IPv4) {
        searched = searched.filter { $0.key.track.server != server }
        found = found.filter { $0.key.server != server }
    }

    /// There is another file with this name now. The old one would only hold up the new one, unless a deck still has it.
    private func forgetReplaced(by id: FileID, at place: Place) {
        for (old, file) in files where old != id && file.place == place && !file.isOpen { forget(old) }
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
        if let writer = file.writer, writer.isComplete { _ = writer.finish() } // It's all here, so it's worth keeping.
        file.stopWriting()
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
        /// Blocks in memory. Others may be on disk already.
        var blocks: [Int: Bytes] = [:]
        var writer: TrackStore.Writer?
        var requested: Set<Int> = []
        /// Blocks to fetch before any others.
        var first: [Int] = []
        /// The block that a deck last read from.
        var cursor = 0
        var lastRead = -TimeInterval.infinity
        /// Whether a deck has read from it since we last found it.
        var isOpen = false
        /// Where the head start found it.
        var place: Place?
        /// Whether to leave it to rekordbox.
        var isBroken = false
        /// Whether to fetch it even if no deck has asked for it.
        var isForPlan = false
        var planned = -TimeInterval.infinity
        var lastUsed: TimeInterval { max(lastRead, planned) }
        /// The whole track, if it's on disk.
        var stored: TrackStore.Track?

        func has(_ block: Int) -> Bool { blocks[block] != nil || writer?.has(block) == true }
        var hereCount: Int { blocks.count + (writer?.count ?? 0) }

        /// Gives up what is only on disk.
        func stopWriting() { (writer, ahead, behind) = (nil, 0 ..< 0, 0 ..< 0) }

        /// How many blocks it has, once we know its size.
        var count: Int? { identity.map { ($0.size + ReadAhead.blockSize - 1) / ReadAhead.blockSize } }

        /// What decks read when they open a track: the start, then for an MP3
        /// also the end and the middle.
        static func opening(size: Int) -> [Int] {
            let last = (size - 1) / ReadAhead.blockSize, middle = size / 2 / ReadAhead.blockSize
            return (Array(0 ... 7) + [last] + Array(middle ... middle + 7)).filter { $0 <= last }
        }

        /// The first block to fetch after the cursor, or before it if the rest is here.
        func nextMissing() -> Int? {
            guard let count, count > 0, !isBroken, stored == nil else { return nil }
            let start = min(cursor, count)
            guard hereCount + requested.count < count else { return nil }
            first.removeAll { has($0) || requested.contains($0) }
            if let block = first.first { return block }
            return missing(in: start ..< count, &ahead) ?? missing(in: 0 ..< start, &behind)
        }

        /// Stretches that are all here, so that a big track isn't searched from the start each time.
        private var ahead = 0 ..< 0, behind = 0 ..< 0

        private func missing(in range: Range<Int>, _ known: inout Range<Int>) -> Int? {
            var block = known.contains(range.lowerBound) ? known.upperBound : range.lowerBound
            while block < range.upperBound, has(block) { block += 1 }
            known = range.lowerBound ..< max(block, range.lowerBound)
            return block >= range.upperBound ? nil : (block ..< range.upperBound).first { !has($0) && !requested.contains($0) }
        }
    }

    private struct Pair: Hashable {
        let server: IPv4, deck: IPv4
    }

    private struct Told {
        /// The latest is last.
        var paths: [Location] = []
        /// Whether the deck has looked something up since.
        var isUsed = false
    }

    private struct Root {
        let handle: Bytes, header: Bytes
        let route: Route
    }

    /// A list of tracks to prepare, and how far along it is.
    private final class Plan {
        struct Item {
            let path: String
            /// Computers that don't have it.
            var tried: Set<IPv4> = []
        }

        let total: Int
        let started = Date()
        private(set) var pending: [Item]
        private(set) var ready = 0
        private(set) var missing: [String] = []
        /// The one under way, and who was asked for it.
        private var current: Int?
        private(set) var server: IPv4?
        var unreachableSince: TimeInterval?
        /// Why it stopped.
        var failure: TrackStore.Failure?
        var file: FileID?, key: TrackStore.Key?
        var isBusy: Bool { current != nil }

        init(_ paths: [String]) { (total, pending) = (paths.count, paths.map { Item(path: $0) }) }

        func begin(_ index: Int, on server: IPv4) { (current, self.server, unreachableSince) = (index, server, nil) }

        func finish(isMissing: Bool) {
            guard let current else { return }
            let item = pending.remove(at: current)
            if isMissing { missing.append(item.path) } else { ready += 1 }
            startAgain()
        }

        /// Returns how many computers don't have it. Follow it with `finish` or `startAgain`.
        func notFound(on server: IPv4) -> Int {
            guard let current else { return 0 }
            pending[current].tried.insert(server)
            return pending[current].tried.count
        }

        /// Forgets how far the current one got.
        func startAgain() { (current, server, file, key) = (nil, nil, nil, nil) }

        /// Tries the others first.
        func putOff() {
            guard let current else { return }
            pending.append(pending.remove(at: current))
            startAgain()
        }
    }

    /// Where a track's file is, as rekordbox tells the decks.
    private struct Location {
        struct Key: Hashable {
            let track: PlayerWatch.TrackID, path: String
        }

        let key: Key
        let names: [String]
        let route: Route
        let since: TimeInterval
        var path: String { key.path }

        init(track: UInt32, path: String, route: Route, since: TimeInterval) {
            (key, self.route, self.since) = (Key(track: .init(server: route.serverIP, number: track), path: path), route, since)
            names = path.split(separator: "/").map(String.init)
        }
    }

    private struct TrackFile {
        let id: FileID, path: String
    }

    private struct Search {
        let location: Location
        /// What is left to look up, one inside the other.
        var names: ArraySlice<String>
        var parent: Bytes
        let header: Bytes
        var route: Route { location.route }
        /// Whether it's for the list to prepare, and not for a deck.
        var isForPlan = false
        var attempt = 0
        var deadline: TimeInterval = 0
    }

    private struct Place: Hashable {
        let server: IPv4
        let parent: Bytes
        /// Not a String, which treats different ways to write an accent as equal.
        let name: [UInt16]

        init(server: IPv4, parent: Bytes, name: String) {
            (self.server, self.parent, self.name) = (server, parent, Array(name.utf16))
        }
    }

    private struct Found {
        let reply: Bytes
        let since: TimeInterval
    }

    private struct Forwarded {
        enum Call {
            case read(Read)
            /// What the deck looks up, and the way to it.
            case lookup(Place, [String])
        }

        let call: Call
        let since: TimeInterval
        /// What a read's handle stood for when the deck asked.
        var file: File?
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
        /// Whether it's from before a deck opened the track.
        let isEarly: Bool
        let attempt: Int
        let sent: TimeInterval
        let deadline: TimeInterval
    }

    private struct Route {
        let deck: MAC, deckIP: IPv4, server: MAC, serverIP: IPv4
        var pair: Pair { Pair(server: serverIP, deck: deckIP) }

        init?(_ frame: Bytes, _ udp: UDPPacket) {
            guard let deck = frame.source, let server = frame.destination,
                  let serverIP = IPv4(frame.bytes(at: 30, count: 4)) else { return nil }
            (self.deck, deckIP, self.server, self.serverIP) = (deck, udp.source, server, serverIP)
        }

        /// From a frame that goes the other way.
        init?(reply frame: Bytes) {
            guard let deck = frame.destination, let server = frame.source, let serverIP = IPv4(frame.bytes(at: 26, count: 4)),
                  let deckIP = IPv4(frame.bytes(at: 30, count: 4)) else { return nil }
            (self.deck, self.deckIP, self.server, self.serverIP) = (deck, deckIP, server, serverIP)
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

    /// Tells calls apart. A deck may use the same transaction for two computers.
    struct Caller: Hashable {
        let server: IPv4
        let deck: IPv4
        let port: UInt16
        let transaction: UInt32
    }

    struct Call {
        enum Kind {
            case mount
            /// `header` is everything between the transaction and the handle.
            case lookup(parent: Bytes, name: String, header: Bytes)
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
                guard let start = Self.arguments(payload), let header = payload.bytes(at: 4, count: start - 4),
                      let parent = payload.bytes(at: start, count: handleSize),
                      let length = payload.uint32(at: start + handleSize), length <= 1024, // 255 characters, twice over.
                      let name = payload.bytes(at: start + handleSize + 4, count: Int(length)) else { return nil }
                // Not standard, but what decks and rekordbox use.
                kind = .lookup(parent: parent, name: String(decoding: stride(from: 0, to: name.count - 1, by: 2).map {
                    UInt16(name[$0]) | UInt16(name[$0 + 1]) << 8
                }, as: UTF16.self), header: header)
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

    static func lookupCall(_ transaction: UInt32, header: Bytes, _ parent: Bytes, _ name: String) -> Bytes {
        let name = name.utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] }
        let start = Bytes(transaction) + header + parent + Bytes(UInt32(name.count))
        return (start + name).padded(to: start.count + (name.count + 3) & ~3)
    }

    /// The header for a read, from the one for a lookup.
    static func readHeader(_ header: Bytes) -> Bytes {
        var header = header
        header.overwrite(at: 16, with: Bytes(UInt32(6)))
        return header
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
        let attributes: Bytes
        /// Rather than a folder.
        let isFile: Bool

        init?(_ payload: Bytes) {
            guard let start = results(payload), let handle = payload.bytes(at: start, count: handleSize),
                  let attributes = payload.bytes(at: start + handleSize, count: attributesSize),
                  let identity = Identity(attributes),
                  payload.count == start + handleSize + attributesSize else { return nil } // Longer ones answer something else.
            (self.handle, self.identity, self.attributes) = (handle, identity, attributes)
            isFile = attributes.uint32(at: 0) == 1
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
