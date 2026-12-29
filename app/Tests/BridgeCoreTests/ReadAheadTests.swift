import XCTest
@testable import BridgeCore

/// A deck, the link and rekordbox, on a pretend clock.
///
/// The deck behaves as in the recording: one read at a time on each port, a
/// short pause after each reply, and the same request again after 0.3 s.
final class LinkSimulation {
    struct Track {
        let handle: Bytes
        var attributes: Bytes
        var content: Bytes
    }

    struct Step {
        let handle: Bytes, offset: Int, count: Int
        /// The deck's pause before it asks.
        var pause: TimeInterval = 0.007
        /// Looks this up in `handle`, instead of reading.
        var name: String?
    }

    static let server = (mac: Sample.remote, ip: IPv4("10.77.83.183")!)
    static let deck = (mac: Sample.deck, ip: IPv4("10.77.83.129")!)
    /// Another one, which uses the ports from 41000 on.
    static let secondDeck = (mac: Sample.router, ip: IPv4("10.77.83.130")!)
    static func deck(_ port: UInt16) -> (mac: MAC, ip: IPv4) { port < 41000 ? deck : secondDeck }
    /// As the XDJ-XZ sent it: version 2, NFS, read, with its credentials.
    static let header = Sample.hex("0000000000000002000186a30000000200000006"
        + "000000010000001448c350c800000000000000000000000000000000" + "0000000000000000")

    static let lookupHeader: Bytes = Bytes(header.prefix(19)) + [4] + Bytes(header.dropFirst(20))

    /// The same, but with this deck's own stamp in the credentials.
    static func stamped(_ header: Bytes, for deck: IPv4) -> Bytes {
        var header = header
        header[28] = deck.bytes[3]
        return header
    }

    let readAhead: ReadAhead?
    var tracks: [Bytes: Track] = [:]
    /// What each folder holds.
    var folders: [Bytes: [String: Bytes]] = [:]
    private(set) var lookupsAtServer = 0
    var oneWay = 0.018, upload = 1_250_000.0 // Bytes per second.
    var loss = 0.0
    var isFailing = false
    /// Names that rekordbox never answers for, as while macOS asks for permission.
    var silent: Set<String> = []
    /// Cuts replies to our own requests for this part of the track in half, this many times.
    var short: (offset: Int, times: Int)?
    private(set) var shortReplies = 0
    /// Called with the data that answered a step.
    var onReply: (Step, NFS.ReadReply) -> Void = { _, _ in }
    private(set) var now: TimeInterval = 0
    private(set) var readsAtServer = 0, mostAtOnce = 0
    private(set) var finished: [UInt16: TimeInterval] = [:]
    private var events: [(time: TimeInterval, order: Int, run: () -> Void)] = []
    private var order = 0, uploadFree: TimeInterval = 0, transaction: UInt32 = 0, packetID: UInt16 = 0
    private var buffer = FragmentBuffer()
    private var waiting: [UInt32: (step: Step, port: UInt16, rest: ArraySlice<Step>)] = [:]
    private var random = SeededRandom(state: 1)

    init(readAhead: ReadAhead?) {
        self.readAhead = readAhead
        readAhead?.toDeck = { [unowned self] in deckReceives($0) }
        readAhead?.toRekordbox = { [unowned self] in sendToServer($0) }
    }

    func after(_ delay: TimeInterval, _ run: @escaping () -> Void) {
        order += 1
        let event = (time: now + delay, order: order, run: run)
        let index = events.lastIndex { $0.time > event.time || ($0.time == event.time && $0.order > event.order) }
        events.insert(event, at: index.map { $0 + 1 } ?? 0) // Soonest last.
    }

    func read(_ steps: [Step], port: UInt16) { next(steps[...], port: port) }

    /// Runs until the deck has everything it asked for.
    func run(limit: TimeInterval = 3600) {
        if readAhead != nil { tick() }
        while let event = events.popLast(), event.time < limit {
            now = event.time
            event.run()
            if waiting.isEmpty, pending == 0 { return }
        }
        if !waiting.isEmpty || pending > 0 { XCTFail("the deck never got its data") }
    }

    private var pending = 0

    /// Tracks that are loaded on a player.
    var loaded: [UInt32] = []

    private func tick() {
        readAhead?.keep(loaded)
        readAhead?.tick(now: now)
        after(0.1) { [unowned self] in tick() }
    }

    private func next(_ steps: ArraySlice<Step>, port: UInt16) {
        guard let step = steps.first else {
            finished[port] = now
            return
        }
        pending += 1
        after(step.pause) { [unowned self] in
            pending -= 1
            transaction += 1
            waiting[transaction] = (step, port, steps.dropFirst())
            ask(transaction, tries: 0)
        }
    }

    private func ask(_ transaction: UInt32, tries: Int) {
        guard let (step, port, _) = waiting[transaction] else { return }
        let deck = Self.deck(port), header = Self.stamped(step.name == nil ? Self.header : Self.lookupHeader, for: deck.ip)
        let call = step.name.map { NFS.lookupCall(transaction, header: header, step.handle, $0) }
            ?? NFS.readCall(transaction, header: header, step.handle, offset: step.offset, count: step.count)
        let frame = UDPPacket.build(from: deck.mac, deck.ip, port, to: Self.server.mac, Self.server.ip, NFS.port, call)
        if let readAhead { readAhead.fromDeck(frame, now: now) } else { sendToServer(frame) }
        after(0.3 * Double(1 << min(tries, 4))) { [unowned self] in ask(transaction, tries: tries + 1) }
    }

    private func isLost() -> Bool { loss > 0 && Double.random(in: 0 ..< 1, using: &random) < loss }

    private func sendToServer(_ frame: Bytes) {
        mostAtOnce = max(mostAtOnce, readAhead?.requestCount ?? 1)
        if isLost() { return }
        after(oneWay) { [unowned self] in serve(frame) }
    }

    private func serve(_ frame: Bytes) {
        guard let udp = UDPPacket(frame), let call = NFS.Call(udp.payload) else { return XCTFail("not a call") }
        XCTAssertEqual(udp.payload[4 + 28], udp.source.bytes[3], "a deck's credentials went with another's request")
        var reply = Bytes(call.transaction) + [0, 0, 0, 1] + Bytes(repeating: 0, count: 16)
        switch call.kind {
        case .read(let handle, let offset, let count, _):
            readsAtServer += 1
            // rekordbox answers a read at the very end with an error, too.
            if !isFailing, let track = tracks[handle], offset < track.content.count {
                let end = min(offset + count, track.content.count)
                var data = Bytes(track.content[offset ..< end])
                if udp.sourcePort == ReadAhead.ownPort, let short, short.offset == offset, shortReplies < short.times {
                    shortReplies += 1
                    data.removeLast(data.count / 2)
                }
                reply = NFS.readReply(call.transaction, attributes: track.attributes, data)
            } else {
                reply += [0, 0, 0, 5]
            }
        case .lookup(let parent, let name, _):
            lookupsAtServer += 1
            if silent.contains(name) { return }
            if let handle = folders[parent]?[name] {
                reply += [0, 0, 0, 0] + handle + (tracks[handle]?.attributes ?? Bytes(repeating: 0, count: 68))
            } else {
                reply += [0, 0, 0, 2]
            }
        case .mount:
            return XCTFail("not expected")
        }
        packetID &+= 1
        sendToDeck(UDPPacket.fragments(from: Self.server.mac, Self.server.ip, NFS.port, to: frame.source!,
                                       udp.source, udp.sourcePort, reply, id: packetID))
    }

    /// rekordbox tells the deck that uses this port where a track is.
    func tellPath(_ path: String, track: UInt32 = 5, port: UInt16 = 40000) {
        let data = DatabaseSample.item(1, DatabaseStreams.Item.path, track, path), deck = Self.deck(port)
        var frame = DatabaseSample.segment(data, at: databaseSequence[deck.ip, default: 0])
        frame.overwrite(at: 0, with: deck.mac.bytes)
        frame.overwrite(at: 30, with: deck.ip.bytes)
        sendToDeck([frame])
        databaseSequence[deck.ip, default: 0] += UInt32(data.count)
    }

    private var databaseSequence: [IPv4: UInt32] = [:]

    private func sendToDeck(_ frames: [Bytes]) {
        for fragment in frames {
            uploadFree = max(uploadFree, now) + Double(fragment.count + 80) / upload // With the tunnel's headers.
            if isLost() { continue }
            after(uploadFree - now + oneWay) { [unowned self] in
                if let readAhead { readAhead.fromRekordbox(fragment, now: now) } else { deckReceives(fragment) }
            }
        }
    }

    private func deckReceives(_ frame: Bytes) {
        guard let datagram = buffer.add(frame, now: now, isOurs: { _, _ in false }).complete else { return }
        XCTAssertNotEqual(datagram.destinationPort, ReadAhead.ownPort, "the deck saw a reply that wasn't for it")
        guard let transaction = datagram.payload.uint32(at: 0),
              let (step, port, rest) = waiting[transaction] else { return }
        XCTAssertEqual(datagram.destinationPort, port)
        XCTAssertEqual(datagram.destination, Self.deck(port).ip)
        XCTAssertEqual(frame.destination, Self.deck(port).mac)
        if step.name == nil, let reply = NFS.ReadReply(datagram.payload) {
            onReply(step, reply)
        } else if let name = step.name {
            let found = NFS.LookupReply(datagram.payload)
            XCTAssertEqual(found?.handle, folders[step.handle]?[name])
            if let track = found.flatMap({ tracks[$0.handle] }) { XCTAssertEqual(found?.attributes, track.attributes) }
        } else if step.offset < tracks[step.handle]!.content.count {
            return // An error that will pass; ask again.
        }
        waiting[transaction] = nil
        next(rest, port: port)
    }
}

extension ReadAhead {
    func progress(of track: UInt32) -> Double? { progress(of: .init(server: LinkSimulation.server.ip, number: track)) }
    func keep(_ loaded: [UInt32]) { keep(loaded.map { .init(server: LinkSimulation.server.ip, number: $0) }) }
}

struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ state >> 32
    }
}

final class ReadAheadTests: XCTestCase {
    private typealias Step = LinkSimulation.Step

    /// Neighbouring blocks differ, and so do tracks with another salt.
    private func track(_ number: UInt8, size: Int, modified: UInt32 = 1, salt: Int = 0) -> LinkSimulation.Track {
        let words = [1, 0x81A4, 1, 501, 20, UInt32(size), 4096, 0, 1, 2, UInt32(number), 0, 0, modified, 0, 0, 0]
        return .init(handle: Bytes(repeating: 0, count: 28) + [0, 0, 0, number], attributes: words.flatMap { Bytes($0) },
                     content: (salt ..< salt + size).map { UInt8(truncatingIfNeeded: $0 + ($0 >> 8) * 31 + ($0 >> 13) * 37) })
    }

    private func wholeTrack(_ track: LinkSimulation.Track) -> [Step] {
        stride(from: 0, to: track.content.count, by: 8192).map { Step(handle: track.handle, offset: $0, count: 8192) }
    }

    private func simulation(_ tracks: [LinkSimulation.Track], readAhead: ReadAhead? = ReadAhead()) -> LinkSimulation {
        let simulation = LinkSimulation(readAhead: readAhead)
        for track in tracks { simulation.tracks[track.handle] = track }
        simulation.onReply = { [unowned simulation] step, reply in
            let content = simulation.tracks[step.handle]!.content
            XCTAssertEqual(reply.data, Bytes(content[step.offset ..< min(step.offset + step.count, content.count)]))
            XCTAssertEqual(reply.attributes, simulation.tracks[step.handle]!.attributes)
        }
        return simulation
    }

    func testLoadsFasterWithoutExtraTraffic() {
        let song = track(1, size: 2_000_003)
        let before = simulation([song], readAhead: nil), after = simulation([song])
        for each in [before, after] {
            each.read(wholeTrack(song), port: 40000)
            each.run()
        }
        XCTAssertLessThan(after.finished[40000]!, before.finished[40000]! / 3)
        XCTAssertEqual(after.readsAtServer, before.readsAtServer)
        XCTAssertLessThanOrEqual(after.mostAtOnce, Int(ReadAhead.mostRequests))
    }

    func testReadsThatStraddleBlocksAndJump() {
        let song = track(1, size: 1_000_003), readAhead = ReadAhead(), session = simulation([song], readAhead: readAhead)
        var random = SeededRandom(state: 7)
        let steps = [0, 8928, 999_000, 1_000_003, 500_001, 9000].map { Step(handle: song.handle, offset: $0, count: 8192) }
            + (0 ..< 300).map { _ in
                Step(handle: song.handle, offset: .random(in: 0 ..< 1_000_003, using: &random),
                     count: .random(in: 1 ... 8192, using: &random))
            }
        session.read(steps, port: 40000)
        session.run()
        XCTAssertGreaterThan(readAhead.answered, 290)
        XCTAssertLessThanOrEqual(session.readsAtServer, 125) // The track has 123 blocks.
    }

    /// That reply isn't a whole block, so it isn't kept. It still says how big the track is.
    func testALoadCanStartInTheMiddleOfABlock() {
        let song = track(1, size: 1_000_003), session = simulation([song])
        session.read([5000, 13_192, 21_384, 999_999].map { Step(handle: song.handle, offset: $0, count: 8192) }, port: 40000)
        session.run()
        XCTAssertEqual(session.readAhead?.answered, 3) // All but the first.
    }

    func testSurvivesLoss() {
        let song = track(1, size: 1_000_000), session = simulation([song])
        session.loss = 0.03
        session.read(wholeTrack(song), port: 40000)
        session.run()
        XCTAssertNotNil(session.finished[40000])
    }

    func testBacksOffOnSlowUpload() {
        let song = track(1, size: 1_000_000), session = simulation([song])
        session.upload = 100_000
        session.read(wholeTrack(song), port: 40000)
        session.run()
        XCTAssertLessThan(session.finished[40000]!, 1_000_000 / 100_000 * 1.25)
        XCTAssertLessThan(session.readsAtServer, 150)
    }

    func testTwoDecksAtOnce() {
        let songs = [track(1, size: 800_000), track(2, size: 800_000, salt: 9)], session = simulation(songs)
        for (index, song) in songs.enumerated() { session.read(wholeTrack(song), port: UInt16(40000 + index)) }
        session.run()
        XCTAssertEqual(session.finished.count, 2)
    }

    func testKeepsPlayingWhatItHasWhenTheLinkDrops() {
        let song = track(1, size: 800_000), session = simulation([song])
        session.read(wholeTrack(song), port: 40000)
        session.run()
        session.loss = 1
        session.read(wholeTrack(song), port: 40001)
        session.run()
        XCTAssertNotNil(session.finished[40001])
    }

    /// The wrong audio would be worse than slow audio.
    func testNeverServesAnotherTracksDataAfterRestart() {
        let old = track(1, size: 400_000), new = track(1, size: 400_000, modified: 2, salt: 77)
        for call in [mountCall(), nil] {
            let readAhead = ReadAhead(), session = simulation([old], readAhead: readAhead)
            session.read(wholeTrack(old), port: 40000)
            session.run()
            session.tracks[new.handle] = new // rekordbox restarted, and gave another track the same handle.
            var passed: [Bytes] = []
            let send = readAhead.toRekordbox
            readAhead.toRekordbox = { passed.append($0) }
            let frame = call ?? lookupCall(transaction: 5)
            readAhead.fromDeck(frame, now: session.now)
            XCTAssertEqual(passed, [frame])
            readAhead.toRekordbox = send
            if call == nil {
                let toDeck = readAhead.toDeck
                readAhead.toDeck = { _ in }
                readAhead.fromRekordbox(lookupReply(new, transaction: 5), now: session.now)
                readAhead.toDeck = toDeck
            }
            XCTAssertEqual(readAhead.cachedBytes, 0)
            session.read(wholeTrack(new), port: 40001)
            session.run()
        }
    }

    /// Replies can overtake each other. One to a read from before must not fill the new track's cache.
    func testALateReplyDoesNotEndUpInTheNextTrack() {
        let old = track(1, size: 400_000), new = track(1, size: 400_000, modified: 2, salt: 77)
        enum Change: CaseIterable { case mount, lookup, lookupBeforeAnyReply }
        for change in Change.allCases {
            let readAhead = ReadAhead()
            var buffer = FragmentBuffer(), answers: [UInt32: Bytes] = [:]
            readAhead.toDeck = {
                guard let datagram = buffer.add($0, now: 0, isOurs: { _, _ in false }).complete,
                      let transaction = datagram.payload.uint32(at: 0) else { return }
                answers[transaction] = NFS.ReadReply(datagram.payload)?.data
            }
            let late = change == .lookup ? 3 : 0
            if change == .lookup { // Then the old track is known, and only a repeated read goes to rekordbox.
                readAhead.fromDeck(readCall(9, old, block: 0), now: 0)
                readReply(9, old, block: 0).forEach { readAhead.fromRekordbox($0, now: 0.1) }
                readAhead.fromDeck(readCall(10, old, block: late), now: 0.1)
            }
            readAhead.fromDeck(readCall(10, old, block: late), now: 0.2)
            if change == .mount {
                readAhead.fromDeck(mountCall(), now: 0.3)
            } else {
                readAhead.fromRekordbox(lookupReply(new, transaction: 5), now: 0.3)
            }
            readAhead.fromDeck(readCall(11, new, block: late), now: 0.4)
            readReply(10, old, block: late).forEach { readAhead.fromRekordbox($0, now: 0.5) }
            readAhead.fromDeck(readCall(12, new, block: late), now: 0.6)
            XCTAssertNil(answers[12], "\(change): answered from the old track")

            readReply(11, new, block: late).forEach { readAhead.fromRekordbox($0, now: 0.7) }
            readAhead.fromDeck(readCall(13, new, block: late), now: 0.8)
            XCTAssertEqual(answers[13], Bytes(new.content[late * 8192 ..< (late + 1) * 8192]), "\(change)")
        }
    }

    /// A deck only learns a handle from a lookup, so one that reads without looking
    /// up again still wants the track it loaded, whatever rekordbox now calls that.
    func testAHandleStillMeansTheTrackTheDeckLookedUp() {
        let old = track(1, size: 400_000), new = track(1, size: 400_000, modified: 2, salt: 77)
        let session = simulation([old])
        session.read(wholeTrack(old), port: 40000)
        session.run()
        session.tracks[new.handle] = new
        session.onReply = { step, reply in
            XCTAssertEqual(reply.data, Bytes(old.content[step.offset ..< min(step.offset + step.count, old.content.count)]))
        }
        session.read(wholeTrack(old), port: 40000)
        session.run()
    }

    /// macOS can hold up a lookup until someone answers a question on its screen. The
    /// deck goes by the reply whenever it comes, even if its call wasn't noticed here.
    func testNoticesEveryLookupReply() {
        let old = track(1, size: 400_000), new = track(1, size: 400_000, modified: 2, salt: 77)
        for delay in [nil, 120, 3600] as [TimeInterval?] {
            let readAhead = ReadAhead(), session = simulation([old], readAhead: readAhead)
            session.read(wholeTrack(old), port: 40000)
            session.run()
            let send = readAhead.toRekordbox, toDeck = readAhead.toDeck
            (readAhead.toRekordbox, readAhead.toDeck) = ({ _ in }, { _ in })
            if let delay {
                readAhead.fromDeck(lookupCall(transaction: 5), now: session.now)
                readAhead.tick(now: session.now + delay)
            }
            readAhead.fromRekordbox(lookupReply(new, transaction: 5), now: session.now + (delay ?? 0))
            (readAhead.toRekordbox, readAhead.toDeck) = (send, toDeck)
            session.tracks[new.handle] = new
            session.read(wholeTrack(new), port: 40001) // Checks that it gets the new one's data.
            session.run()
        }
    }

    /// Options go after the addresses, so those stay where they are.
    func testUnderstandsLongerIPHeaders() {
        let song = track(1, size: 100_000), readAhead = ReadAhead(), session = simulation([song], readAhead: readAhead)
        session.read(wholeTrack(song), port: 40000)
        session.run()
        var frame = UDPPacket.build(from: Sample.deck, LinkSimulation.deck.ip, 40000, to: Sample.remote, LinkSimulation.server.ip,
                                    NFS.port, NFS.readCall(5, header: LinkSimulation.header, song.handle, offset: 0, count: 8192))
        frame.insert(contentsOf: [1, 1, 1, 0], at: 34)
        frame[14] = 0x46
        frame.overwrite(at: 16, with: Bytes(UInt16(frame.count - 14)))
        var buffer = FragmentBuffer(), reply: Datagram?
        readAhead.toRekordbox = { _ in XCTFail("not recognised as the same server's track") }
        readAhead.toDeck = { reply = buffer.add($0, now: 0, isOurs: { _, _ in false }).complete ?? reply }
        readAhead.fromDeck(frame, now: session.now)
        XCTAssertEqual(reply?.source, LinkSimulation.server.ip)
        XCTAssertEqual(reply?.destination, LinkSimulation.deck.ip)
        XCTAssertEqual(reply.flatMap { NFS.ReadReply($0.payload) }?.data, Bytes(song.content[..<8192]))
    }

    func testLoadingATrackAgainGivesItAnotherChance() {
        let song = track(1, size: 400_000), readAhead = ReadAhead(), session = simulation([song], readAhead: readAhead)
        session.after(0.1) { session.isFailing = true }
        session.after(0.6) { session.isFailing = false }
        session.read(wholeTrack(song), port: 40000)
        session.run()
        XCTAssertEqual(readAhead.abandoned, 1)
        let answered = readAhead.answered
        let send = readAhead.toRekordbox, toDeck = readAhead.toDeck
        (readAhead.toRekordbox, readAhead.toDeck) = ({ _ in }, { _ in })
        readAhead.fromDeck(lookupCall(transaction: 5), now: session.now)
        readAhead.fromRekordbox(lookupReply(song, transaction: 5), now: session.now)
        (readAhead.toRekordbox, readAhead.toDeck) = (send, toDeck)
        session.read(wholeTrack(song), port: 40001)
        session.run()
        XCTAssertGreaterThan(readAhead.answered - answered, wholeTrack(song).count - 10)
    }

    func testLeavesATrackThatIsTooBigToRekordbox() {
        let huge = track(1, size: 900_000), readAhead = ReadAhead(), session = simulation([huge], readAhead: readAhead)
        readAhead.capacity = 700_000
        for (port, transaction) in [(UInt16(40000), UInt32(5)), (40001, 6)] {
            session.read(wholeTrack(huge), port: port)
            session.run()
            XCTAssertEqual(readAhead.answered, 0) // So no read ever waits here for a piece that gets dropped.
            XCTAssertEqual(readAhead.cachedBytes, 0)
            let send = readAhead.toRekordbox, toDeck = readAhead.toDeck
            (readAhead.toRekordbox, readAhead.toDeck) = ({ _ in }, { _ in })
            readAhead.fromDeck(lookupCall(transaction: transaction), now: session.now)
            readAhead.fromRekordbox(lookupReply(huge, transaction: transaction), now: session.now)
            (readAhead.toRekordbox, readAhead.toDeck) = (send, toDeck)
        }
        XCTAssertEqual(session.readsAtServer, 2 * wholeTrack(huge).count)
    }

    /// Asking for the same piece without end would take up the link while a track plays.
    func testLeavesATrackToRekordboxIfAPieceStaysShort() {
        let song = track(1, size: 400_000), readAhead = ReadAhead(), session = simulation([song], readAhead: readAhead)
        session.short = (offset: 5 * 8192, times: .max)
        session.read((0 ..< 200).map { _ in Step(handle: song.handle, offset: 0, count: 8192, pause: 0.1) }, port: 40000)
        session.run()
        XCTAssertLessThanOrEqual(session.shortReplies, 6)
        XCTAssertEqual(readAhead.abandoned, 1)
        session.read(wholeTrack(song), port: 40001) // Checks that the deck still gets all of it.
        session.run()
    }

    func testAsksAgainForAShortPiece() {
        let song = track(1, size: 400_003), readAhead = ReadAhead(), session = simulation([song], readAhead: readAhead)
        session.short = (offset: 5 * 8192, times: 2)
        session.read(wholeTrack(song), port: 40000)
        session.run()
        XCTAssertEqual(session.shortReplies, 2)
        XCTAssertEqual(readAhead.abandoned, 0)
        XCTAssertEqual(readAhead.cachedBytes, 400_003) // The last piece is short too, but that's all there is.
    }

    func testOnlyAnswersReadsSentToTheFileServer() {
        let song = track(1, size: 100_000), readAhead = ReadAhead(), session = simulation([song], readAhead: readAhead)
        session.read(wholeTrack(song), port: 40000)
        session.run()
        var passed: [Bytes] = []
        readAhead.toRekordbox = { passed.append($0) }
        readAhead.toDeck = { _ in XCTFail("answered another service's traffic") }
        let frame = UDPPacket.build(from: Sample.deck, LinkSimulation.deck.ip, 40000, to: Sample.remote, LinkSimulation.server.ip,
                                    2050, NFS.readCall(5, header: LinkSimulation.header, song.handle, offset: 0, count: 8192))
        readAhead.fromDeck(frame, now: session.now)
        XCTAssertEqual(passed, [frame])
    }

    func testLookingUpTheSameTrackAgainKeepsIt() {
        let song = track(1, size: 400_000), readAhead = ReadAhead(), session = simulation([song], readAhead: readAhead)
        session.read(wholeTrack(song), port: 40000)
        session.run()
        readAhead.toRekordbox = { _ in }
        readAhead.toDeck = { _ in }
        readAhead.fromDeck(lookupCall(transaction: 5), now: session.now)
        readAhead.fromRekordbox(lookupReply(song, transaction: 5), now: session.now)
        XCTAssertEqual(readAhead.cachedBytes, 400_000)
    }

    func testStaysInsideItsMemory() {
        let songs = (1 ... 4).map { track($0, size: 300_000) }, readAhead = ReadAhead()
        readAhead.capacity = 700_000
        let session = simulation(songs, readAhead: readAhead)
        for (index, song) in songs.enumerated() {
            session.read(wholeTrack(song), port: UInt16(40000 + index))
            session.run()
            XCTAssertLessThanOrEqual(readAhead.cachedBytes, readAhead.capacity)
        }
        let huge = track(9, size: 900_000)
        session.tracks[huge.handle] = huge
        session.read(wholeTrack(huge), port: 41000)
        session.run() // Too big to keep, so rekordbox answers.
        XCTAssertLessThanOrEqual(readAhead.cachedBytes, readAhead.capacity)
    }

    func testLeavesRekordboxsErrorsToTheDeck() {
        let song = track(1, size: 400_000), readAhead = ReadAhead(), session = simulation([song], readAhead: readAhead)
        session.after(0.1) { session.isFailing = true }
        session.after(0.6) { session.isFailing = false }
        session.read(wholeTrack(song), port: 40000)
        session.run()
        XCTAssertNotNil(session.finished[40000])
    }

    private static let folder = Bytes(repeating: 0, count: 31) + [200]

    /// The deck's own pauses in `load`, and one answer from rekordbox, which can wait behind a few others.
    private static let quick = 1.2 + 8 * 0.007 + 0.1

    /// Two songs in /Music. The first load shows where paths start.
    private func library(_ songs: [LinkSimulation.Track], _ readAhead: ReadAhead) -> LinkSimulation {
        let session = simulation(songs, readAhead: readAhead)
        session.folders = [NFSSample.root: ["Music": Self.folder],
                           Self.folder: Dictionary(uniqueKeysWithValues: songs.enumerated().map { ("Söng \($0)", $1.handle) })]
        load(songs[0], 0, session, port: 40000)
        return session
    }

    private func load(_ song: LinkSimulation.Track, _ number: Int, _ session: LinkSimulation, port: UInt16, wait: TimeInterval = 1.2) {
        startLoad(song, number, session, port: port, wait: wait)
        session.run()
    }

    private func startLoad(_ song: LinkSimulation.Track, _ number: Int, _ session: LinkSimulation, port: UInt16, wait: TimeInterval = 1.2) {
        session.tellPath("/Music/Söng \(number)", track: UInt32(number), port: port)
        let size = song.content.count
        session.read([Step(handle: NFSSample.root, offset: 0, count: 0, pause: wait, name: "Music"),
                      Step(handle: Self.folder, offset: 0, count: 0, name: "Söng \(number)")]
            + [0, 8192, size - 100, size / 2 + 500, 8692, 16384].map { Step(handle: song.handle, offset: $0, count: 8192) }, port: port)
    }

    func testFindsTheTrackBeforeTheDeckAsks() {
        let songs = [track(1, size: 2_000_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        let start = session.now, lookups = session.lookupsAtServer, answered = readAhead.answered
        load(songs[1], 1, session, port: 40001)
        XCTAssertEqual(readAhead.headStarts, 2)
        XCTAssertEqual(session.lookupsAtServer - lookups, 3) // Ours, and the deck's for the file.
        XCTAssertEqual(readAhead.answered - answered, 6)
        XCTAssertLessThan(session.finished[40001]! - start, Self.quick)
    }

    /// The simulation checks that each deck gets its own track, sent to its own address,
    /// and that all requests for it carry that deck's own credentials.
    func testTwoDecksLoadDifferentTracksAtOnce() {
        let songs = (1 ... 4).map { track(UInt8($0), size: 2_000_000, salt: $0 * 5) }
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        load(songs[1], 1, session, port: 41000) // The second deck shows where its paths start, too.
        let headStarts = readAhead.headStarts, answered = readAhead.answered, start = session.now
        startLoad(songs[2], 2, session, port: 40001)
        startLoad(songs[3], 3, session, port: 41001)
        session.run()
        XCTAssertEqual(readAhead.headStarts - headStarts, 2)
        XCTAssertEqual(readAhead.answered - answered, 12)
        for port in [40001, 41001] as [UInt16] {
            XCTAssertLessThan(session.finished[port]! - start, Self.quick, "port \(port)")
        }
    }

    /// The simulation checks that requests use the credentials of the deck they're for.
    func testAnotherDeckCarriesOnWithTheSameTrack() {
        let song = track(1, size: 2_000_000), readAhead = ReadAhead(), session = simulation([song], readAhead: readAhead)
        session.read([Step(handle: song.handle, offset: 0, count: 8192)], port: 40000)
        session.run()
        session.read(wholeTrack(song), port: 41000)
        session.run()
        XCTAssertNotNil(session.finished[41000])
        XCTAssertGreaterThan(readAhead.answered, 200)
    }

    func testFoldersWithTheSameName() {
        let songs = [track(1, size: 300_000), track(2, size: 300_000, salt: 5)], inner = Bytes(repeating: 0, count: 31) + [201]
        let readAhead = ReadAhead(), session = simulation(songs, readAhead: readAhead)
        session.folders = [NFSSample.root: ["Music": Self.folder], Self.folder: ["Music": inner],
                           inner: ["0": songs[0].handle, "1": songs[1].handle]]
        for (index, song) in songs.enumerated() {
            session.tellPath("/Music/Music/\(index)")
            session.read([(NFSSample.root, "Music"), (Self.folder, "Music"), (inner, "\(index)")].map {
                Step(handle: $0, offset: 0, count: 0, pause: 0.5, name: $1)
            } + wholeTrack(song), port: UInt16(40000 + index))
            session.run()
        }
        XCTAssertEqual(readAhead.headStarts, 2)
    }

    func testKnowsHowMuchOfEachTrackIsHere() {
        let songs = [track(1, size: 500_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead) // The first load counts, too.
        XCTAssertNotNil(readAhead.progress(of: 0))
        XCTAssertNil(readAhead.progress(of: 1))
        session.upload = 100_000 // So it takes longer than a deck's silence would allow.
        session.loaded = [0, 1]
        load(songs[1], 1, session, port: 40001)
        let early = readAhead.progress(of: 1)!
        XCTAssertGreaterThan(early, 0)
        XCTAssertLessThan(early, 0.5)
        // The deck stops reading, but has the track loaded.
        session.read([Step(handle: songs[1].handle, offset: 0, count: 8192, pause: 30)], port: 40002)
        session.run()
        XCTAssertEqual(readAhead.progress(of: 0), 1)
        XCTAssertEqual(readAhead.progress(of: 1), 1)
        readAhead.toRekordbox = { _ in }
        readAhead.fromDeck(mountCall(), now: session.now)
        XCTAssertNil(readAhead.progress(of: 1))
    }

    /// For 15 minutes, with only the parts that are here.
    func testTrackPlaysOnThroughADropout() throws {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let cable = FakePort(), peer = Endpoint(ip: loopback.ip, port: 9), tunnel = try Tunnel(bind: loopback, peer: peer)
        var now: TimeInterval = 0
        tunnel.clock = { now }
        let side = try DecksSide(readAhead: true, in: .fake(cable, tunnels: [tunnel], clock: { now })).started(in: self)
        let readAhead = side.conversation.readAhead!
        let toDeck = readAhead.toDeck, toRekordbox = readAhead.toRekordbox
        let session = library(songs, readAhead)
        session.upload = 60_000
        load(songs[1], 1, session, port: 40001)
        (readAhead.toDeck, readAhead.toRekordbox) = (toDeck, toRekordbox)

        now = session.now
        side.state.sync {
            _ = tunnel.handle(Tunnel.magic + [Tunnel.Kind.helloReply.rawValue, 0, 0, 0, 0, 0], from: peer)
            side.fromTunnel(Sample.announcement(Sample.remote, "rekordbox", ip: "10.77.83.183"))
            for second in 1 ... 920 {
                now += 1
                side.fromPort(DatabaseSample.status(1, track: 1))
                side.whileUp()
                side.bridgeGap()
                XCTAssertEqual(side.links[0].standIn.isActive, 2 ... 900 ~= second, "after \(second) s")
                guard second == 600 else { continue }
                XCTAssertTrue(0.01 ..< 1 ~= side.status().players.first?.fetched ?? 0)
                let call = NFS.readCall(77, header: LinkSimulation.header, songs[1].handle, offset: 0, count: 8192)
                side.fromPort(UDPPacket.build(from: Sample.deck, NFSSample.deckIP, 40001, to: Sample.remote, NFSSample.serverIP, NFS.port, call))
            }
        }
        var buffer = FragmentBuffer()
        let replies = cable.written.compactMap { buffer.add($0, now: 0, isOurs: { _, _ in false }).complete }
            .filter { $0.destinationPort == 40001 }.compactMap { NFS.ReadReply($0.payload)?.data }
        XCTAssertEqual(replies, [Bytes(songs[1].content[..<8192])])
    }

    // MARK: - Preparing

    private func newStore() -> TrackStore {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let store = TrackStore(folder: folder)
        store.reserve = 0
        store.queue = nil
        return store
    }

    private func album(_ count: Int, size: Int, from first: Int = 1) -> [LinkSimulation.Track] {
        (0 ..< count).map { index in track(UInt8(first + index), size: size, salt: index) }
    }

    /// Lets time pass with nothing on the decks.
    private func idle(_ session: LinkSimulation, _ time: TimeInterval) {
        session.read([Step(handle: NFSSample.root, offset: 0, count: 0, pause: time, name: "Music")], port: 50000)
        session.run()
    }

    private func newConnection(_ readAhead: ReadAhead, _ session: LinkSimulation) {
        let send = readAhead.toRekordbox
        readAhead.toRekordbox = { _ in }
        readAhead.fromDeck(mountCall(), now: session.now)
        readAhead.toRekordbox = send
    }

    func testPreparesAPlaylistForALaterConnection() {
        let songs = album(4, size: 700_003), store = newStore()
        let readAhead = ReadAhead()
        readAhead.store = store
        readAhead.prepare(["/Music/Söng 1", "/Music/Gone", "C:/Music/Söng 1", "/Music/../Music/Söng 1", "/Music/So\u{308}ng 2"])
        XCTAssertEqual(readAhead.preparation, .init(total: 5, ready: 0, isWaiting: true))
        let session = library(songs, readAhead)
        session.folders[Self.folder]!["So\u{308}ng 2"] = songs[2].handle
        session.folders[Self.folder]![".."] = NFSSample.root
        idle(session, 20)
        XCTAssertEqual(readAhead.preparation, .init(total: 5, ready: 2, missing: ["/Music/Gone", "C:/Music/Söng 1", "/Music/../Music/Söng 1"]))
        XCTAssertLessThanOrEqual(readAhead.cachedBytes, 700_003) // Only the first load is still in memory.

        // rekordbox restarted, and numbers its files differently.
        let renamed = album(4, size: 700_003, from: 11)
        let later = ReadAhead()
        later.store = store
        let next = library(renamed, later)
        idle(next, 5) // For the rest of the first track.
        let reads = next.readsAtServer
        for number in [1, 2] { load(renamed[number], number, next, port: UInt16(40001 + number)) }
        XCTAssertEqual(next.readsAtServer, reads)
        XCTAssertEqual(later.progress(of: 1), 1)
        next.loss = 1
        next.read(wholeTrack(renamed[2]), port: 40010)
        next.run()
        XCTAssertNotNil(next.finished[40010])
    }

    func testAChangedFileIsFetchedAgain() {
        let store = newStore(), songs = [track(1, size: 100_000), track(2, size: 300_000, salt: 1)]
        for modified in [UInt32(1), 2] {
            let readAhead = ReadAhead()
            readAhead.store = store
            let song = track(2, size: 300_000, modified: modified, salt: Int(modified))
            let session = library([songs[0], song], readAhead), reads = session.readsAtServer
            readAhead.prepare(["/Music/Söng 1"])
            idle(session, 10)
            XCTAssertEqual(readAhead.preparation?.ready, 1)
            XCTAssertGreaterThan(session.readsAtServer, reads)
            load(song, 1, session, port: 40005) // Checks the content.
        }
    }

    func testDecksGoFirstWhilePreparing() {
        func time(preparing: Bool) -> TimeInterval {
            let songs = [track(1, size: 100_000), track(2, size: 900_000, salt: 1), track(3, size: 5_000_000, salt: 2)]
            let readAhead = ReadAhead(), session = library(songs, readAhead)
            readAhead.store = newStore()
            session.upload = 400_000
            if preparing { readAhead.prepare(["/Music/Söng 2"]) }
            idle(session, 2)
            let start = session.now
            session.read(wholeTrack(songs[1]), port: 40001)
            session.run()
            return session.finished[40001]! - start
        }
        XCTAssertLessThan(time(preparing: true), time(preparing: false) * 1.35)
    }

    func testPreparingSurvivesLossAndARestart() {
        let songs = album(3, size: 500_000), readAhead = ReadAhead()
        readAhead.store = newStore()
        let session = library(songs, readAhead)
        session.loss = 0.05
        readAhead.prepare(["/Music/Söng 1", "/Music/Söng 2"])
        idle(session, 0.4)
        newConnection(readAhead, session)
        load(songs[0], 0, session, port: 40001)
        idle(session, 60)
        XCTAssertEqual(readAhead.preparation, .init(total: 2, ready: 2))
    }

    /// The copy doesn't go through memory, so it can be bigger, and what decks fetched stays.
    func testPreparesATrackThatIsBiggerThanMemory() {
        let songs = [track(1, size: 100_000), track(2, size: 700_000, salt: 1), track(3, size: 5_000_000, salt: 2)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = newStore()
        readAhead.capacity = 710_000 // Just enough for the one on the deck.
        session.loaded = [1]
        load(songs[1], 1, session, port: 40001)
        idle(session, 10)
        XCTAssertEqual(readAhead.progress(of: 1), 1)
        readAhead.prepare(["/Music/Söng 2"])
        for _ in 0 ..< 20 {
            idle(session, 1)
            XCTAssertEqual(readAhead.progress(of: 1), 1)
            XCTAssertLessThanOrEqual(readAhead.cachedBytes, readAhead.capacity)
        }
        XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 1))
        let reads = session.readsAtServer
        for song in songs[1...] { session.read(wholeTrack(song), port: 40002) }
        session.run()
        XCTAssertEqual(session.readsAtServer, reads)
    }

    /// Whatever is here plays, whether it's in memory or on disk, and whatever happens to the list.
    func testADeckCanPlayATrackThatIsBeingPrepared() {
        let songs = [track(1, size: 100_000), track(2, size: 3_000_000, salt: 1), track(3, size: 3_000_000, salt: 2)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = newStore()
        session.upload = 400_000
        readAhead.prepare(["/Music/Söng 1", "/Music/Söng 2"])
        idle(session, 4)
        load(songs[1], 1, session, port: 40001)
        session.loaded = [1]
        let early = readAhead.progress(of: 1)!
        XCTAssertTrue(0.2 ..< 1 ~= early)
        readAhead.prepare(["/Music/Söng 2"])
        idle(session, ReadAhead.interest + 1)
        XCTAssertEqual(readAhead.progress(of: 1), 1)
        readAhead.prepare(["/Music/Söng 1"]) // Part of it is on disk, and the rest in memory.
        session.read(wholeTrack(songs[1]), port: 40002)
        session.run()
        idle(session, 5)
        XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 1))
        let reads = session.readsAtServer
        session.read(wholeTrack(songs[1]), port: 40003)
        session.run()
        XCTAssertEqual(session.readsAtServer, reads)
    }

    func testLeavesNothingBehindFromAnEarlierList() throws {
        let songs = album(2, size: 3_000_000), readAhead = ReadAhead(), session = library(songs, readAhead)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data([1]).write(to: folder.appendingPathComponent("old.part")) // From a bridge that was cut off.
        readAhead.store = TrackStore(folder: folder)
        readAhead.store!.reserve = 0
        session.upload = 400_000
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 2)
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(files.count, 1)
        XCTAssertNotEqual(files, ["old.part"])
        readAhead.prepare([])
        idle(session, ReadAhead.interest + 1)
        let left = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        XCTAssertEqual(left.filter { !$0.hasSuffix(".played") }, []) // The first load is kept, but nothing from the list.
    }

    func testAnUnansweredLookupDoesNotHoldUpTheOthers() {
        let songs = album(4, size: 100_000), readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = newStore()
        session.silent = ["Söng 1"]
        readAhead.prepare(["/Music/Söng 1", "/Music/Söng 2", "/Music/Söng 3"])
        idle(session, 20)
        XCTAssertEqual(readAhead.preparation, .init(total: 3, ready: 2))
        session.silent = []
        idle(session, 20)
        XCTAssertEqual(readAhead.preparation, .init(total: 3, ready: 3))
    }

    func testChoosingThePlaylistAgainRetriesWhatFailed() {
        let songs = album(2, size: 100_000), readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = newStore()
        session.isFailing = true
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 5)
        XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 0, missing: ["/Music/Söng 1"]))
        session.isFailing = false
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 5)
        XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 1))
    }

    func testPreparingAsksAgainForAShortPiece() {
        for (times, ready) in [(2, 2), (6, 1)] {
            let songs = [track(1, size: 50_000), track(2, size: 200_000, salt: 1), track(3, size: 50_000, salt: 2)]
            let readAhead = ReadAhead(), session = library(songs, readAhead)
            readAhead.store = newStore()
            session.short = (offset: 20 * 8192, times: times) // Only the first has that many.
            readAhead.prepare(["/Music/Söng 1", "/Music/Söng 2"])
            idle(session, 5)
            XCTAssertEqual(session.shortReplies, times)
            XCTAssertEqual(readAhead.preparation, .init(total: 2, ready: ready, missing: ready == 2 ? [] : ["/Music/Söng 1"]))
            session.short = nil
            load(songs[1], 1, session, port: 40001) // Checks the content.
        }
    }

    func testDiskErrorIsNotAFullDisk() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        try Data().write(to: file) // Where the folder should go.
        defer { try? FileManager.default.removeItem(at: file) }
        let songs = album(2, size: 100_000), readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = TrackStore(folder: file.appendingPathComponent("Tracks"))
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 5)
        XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 0, hasDiskError: true))
        load(songs[1], 1, session, port: 40001) // Decks don't notice.
    }

    func testDamagedTrackDoesNotCount() throws {
        let store = newStore(), song = track(1, size: 20_000)
        let identity = NFS.ReadReply(NFS.readReply(1, attributes: song.attributes, Bytes(song.content[..<8192])))!.identity
        let key = TrackStore.Key(computer: "A", path: "/A", identity)
        func openFiles() -> Int { (0 ..< 1024).filter { fcntl($0, F_GETFD) >= 0 }.count }
        do {
            let writer = try store.writer(key, keeping: Date())
            for block in [2, 0, 1] { // In any order, and only complete with all of them.
                XCTAssertFalse(writer.isComplete)
                try writer.write(Bytes(song.content[(block * 8192)...].prefix(8192)), block: block)
                XCTAssertEqual(writer.read(block)?.count, block == 2 ? 20_000 - 16384 : 8192)
            }
            XCTAssertTrue(writer.isComplete)
            XCTAssertEqual(writer.finish(), .done)
        }
        XCTAssertEqual(store.track(key)?.read(0, 20_000), song.content)
        let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: store.folder, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(truncate(url.path, 19_999), 0)
        let before = openFiles()
        for _ in 0 ..< 5 { XCTAssertNil(store.track(key)) }
        XCTAssertEqual(openFiles(), before)
    }

    /// In the bridge, waiting for the disk happens on another queue.
    func testSavingDoesNotHoldUpTheDecks() throws {
        let store = newStore(), queue = DispatchQueue(label: "disk"), song = track(1, size: 100)
        store.queue = queue
        let identity = NFS.ReadReply(NFS.readReply(1, attributes: song.attributes, song.content))!.identity
        let writer = try store.writer(TrackStore.Key(computer: "A", path: "/A", identity), keeping: Date())
        try writer.write(song.content, block: 0)
        queue.suspend()
        XCTAssertEqual(writer.finish(), .saving)
        XCTAssertEqual(writer.finish(), .saving)
        XCTAssertNil(store.track(writer.key))
        queue.resume()
        queue.sync {}
        XCTAssertEqual(writer.finish(), .done)
        XCTAssertNotNil(store.track(writer.key))
    }

    /// Only the disk had to finish, so choosing the list again doesn't fetch it again.
    func testKeepsATrackThatIsBeingSavedWhenTheListChanges() {
        for isNewConnection in [false, true] {
            let songs = album(2, size: 300_000), readAhead = ReadAhead(), session = library(songs, readAhead)
            let store = newStore(), queue = DispatchQueue(label: "disk")
            readAhead.store = store
            store.queue = queue
            queue.suspend()
            readAhead.prepare(["/Music/Söng 1"])
            idle(session, 5)
            XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 0))
            if isNewConnection { newConnection(readAhead, session) }
            readAhead.prepare([])
            idle(session, ReadAhead.interest + 1)
            queue.resume()
            queue.sync {}
            load(songs[0], 0, session, port: 40001) // For the way to the files.
            idle(session, 5)
            let reads = session.readsAtServer
            readAhead.prepare(["/Music/Söng 1"])
            idle(session, 5)
            XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 1))
            XCTAssertEqual(session.readsAtServer, reads)
        }
    }

    /// The last piece can arrive just before the list changes, when saving hasn't even begun.
    func testKeepsATrackThatIsAllHereWhenTheListChanges() throws {
        let disk = DispatchQueue(label: "disk") // As in the bridge.
        for (isNewConnection, queue) in [(false, nil), (true, nil), (false, disk), (true, disk)] {
            var unsaved = 0
            for step in 0 ..< 60 {
                let songs = album(2, size: 20_000), readAhead = ReadAhead(), session = library(songs, readAhead)
                let store = newStore(), whole = Data(songs[1].content)
                (readAhead.store, store.queue) = (store, queue)
                var isAllHere = false
                session.after(Double(step) * 0.005) {
                    isAllHere = self.files(in: store, "part").contains(whole)
                    if isNewConnection { self.newConnection(readAhead, session) }
                    readAhead.prepare([])
                }
                readAhead.prepare(["/Music/Söng 1"])
                idle(session, 1)
                queue?.sync {}
                XCTAssertEqual(files(in: store, "part"), [])
                guard isAllHere else { continue }
                unsaved += 1
                XCTAssertEqual(files(in: store, "track"), [whole], "after \(step * 5) ms")
            }
            XCTAssertGreaterThan(unsaved, 0) // Or this has tested nothing.
        }
    }

    func testRemovingTracksIncludesTheOneBeingSaved() throws {
        let songs = album(2, size: 300_000), readAhead = ReadAhead(), session = library(songs, readAhead)
        let store = newStore(), queue = DispatchQueue(label: "disk")
        readAhead.store = store
        store.queue = queue
        queue.suspend()
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 5)
        readAhead.prepare([])
        store.removeAll()
        idle(session, ReadAhead.interest + 1)
        queue.resume()
        queue.sync {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder.path))
    }

    /// A track on a deck goes on loading after its list has gone, and keeps what is only on disk.
    func testALoadedTrackKeepsWhatWasPrepared() {
        let songs = [track(1, size: 100_000), track(2, size: 3_000_000, salt: 1)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = newStore()
        session.upload = 100_000
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 8)
        load(songs[1], 1, session, port: 40001)
        session.loaded = [1]
        readAhead.prepare([])
        let early = readAhead.progress(of: 1)!
        XCTAssertGreaterThan(early, 0.1)
        idle(session, ReadAhead.interest + 2)
        XCTAssertGreaterThan(readAhead.progress(of: 1)!, early)
        idle(session, 30)
        XCTAssertEqual(readAhead.progress(of: 1), 1)
    }

    func testPreparingGoesOnIfRekordboxRestartsDuringALookup() {
        let songs = album(2, size: 100_000), readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = newStore()
        session.silent = ["Söng 1"]
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 0.3)
        newConnection(readAhead, session)
        session.silent = []
        load(songs[0], 0, session, port: 40001)
        idle(session, 10)
        XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 1))
    }

    /// A playlist doesn't say what number a track has in the library.
    func testPreparingDoesNotChangeWhatTheDecksShow() {
        let songs = [track(1, size: 100_000), track(2, size: 3_000_000, salt: 1)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = newStore()
        idle(session, 5)
        XCTAssertEqual(readAhead.progress(of: 0), 1)
        session.upload = 100_000
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 5)
        XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 0))
        XCTAssertEqual(readAhead.progress(of: 0), 1)
        XCTAssertNil(readAhead.progress(of: 1))
    }

    /// Each load looks it up again, which must not leave it to rekordbox.
    func testAPreparedTrackThatIsBiggerThanMemoryLoadsAgainAndAgain() {
        let songs = album(2, size: 900_000), readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = newStore()
        readAhead.capacity = 500_000
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 10)
        let reads = session.readsAtServer
        for port in 40001 ... 40003 {
            load(songs[1], 1, session, port: UInt16(port))
            idle(session, 12) // Until lookups go to rekordbox again.
            XCTAssertEqual(readAhead.progress(of: 1), 1)
        }
        XCTAssertEqual(session.readsAtServer, reads)
    }

    func testDiskThatCannotSayHowMuchRoomItHasIsNotFull() {
        let songs = album(2, size: 100_000), readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.store = newStore()
        readAhead.store!.freeSpace = { _ in nil }
        readAhead.prepare(["/Music/Söng 1"])
        idle(session, 5)
        XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 0, hasDiskError: true))
    }

    func testStopsWhenTheDiskIsFull() {
        let songs = album(4, size: 300_000), readAhead = ReadAhead(), store = newStore()
        readAhead.store = store
        store.capacity = 700_000
        let session = library(songs, readAhead)
        readAhead.prepare(["/Music/Söng 1", "/Music/Söng 2", "/Music/Söng 3"])
        idle(session, 30)
        XCTAssertEqual(readAhead.preparation, .init(total: 3, ready: 2, isFull: true))
        Thread.sleep(forTimeInterval: 0.02) // The next list makes the older tracks give way.
        readAhead.prepare(["/Music/Söng 3"])
        idle(session, 30)
        XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 1))
        store.reserve = .max / 2
        readAhead.prepare(["/Music/Söng 0"])
        idle(session, 30)
        XCTAssertEqual(readAhead.preparation?.isFull, true)
        store.removeAll()
        load(songs[3], 3, session, port: 40001) // It was open already.
    }

    // MARK: - Saving what was loaded

    private func files(in store: TrackStore, _ kind: String) -> [Data] {
        let all = try? FileManager.default.contentsOfDirectory(at: store.folder, includingPropertiesForKeys: nil)
        return (all ?? []).filter { $0.pathExtension == kind }.compactMap { try? Data(contentsOf: $0) }
    }

    func testALoadedTrackIsHereForALaterConnection() {
        let songs = album(3, size: 3_000_003), store = newStore(), readAhead = ReadAhead()
        readAhead.store = store
        let session = library(songs, readAhead)
        load(songs[1], 1, session, port: 40001)
        session.loaded = [1]
        idle(session, 20)
        XCTAssertEqual(readAhead.saved, 2)
        XCTAssertEqual(readAhead.cachedBytes, 0) // They're read from disk from now on.
        XCTAssertEqual(readAhead.progress(of: 1), 1)
        XCTAssertEqual(files(in: store, "part"), [])
        session.read(wholeTrack(songs[1]), port: 40002) // Checks the content.
        session.run()

        // rekordbox restarted, and numbers its files differently.
        let renamed = album(3, size: 3_000_003, from: 11), later = ReadAhead()
        later.store = store
        let next = library(renamed, later)
        idle(next, 2)
        XCTAssertEqual(later.progress(of: 0), 1) // Even the first load.
        let reads = next.readsAtServer
        load(renamed[1], 1, next, port: 40001)
        next.read(wholeTrack(renamed[1]), port: 40002)
        next.run()
        XCTAssertEqual(next.readsAtServer, reads)
        XCTAssertEqual(later.progress(of: 1), 1)
        XCTAssertEqual(later.saved, 0)
    }

    func testAPartOfATrackIsNotSaved() {
        let songs = [track(1, size: 100_000), track(2, size: 3_000_000, salt: 1)], store = newStore(), readAhead = ReadAhead()
        readAhead.store = store
        let session = library(songs, readAhead)
        session.upload = 100_000
        load(songs[1], 1, session, port: 40001)
        idle(session, ReadAhead.interest + 5) // It's no longer on a deck.
        XCTAssertLessThan(readAhead.progress(of: 1)!, 1)
        XCTAssertEqual(files(in: store, "played"), [Data(songs[0].content)])
        XCTAssertEqual(files(in: store, "part"), [])
    }

    /// A changed file, or another computer's, can have the same path.
    func testASavedTrackIsNotMistakenForAnother() {
        let store = newStore()
        for (index, (computer, modified)) in [("A", UInt32(1)), ("B", 1), ("A", 2), ("B", 1)].enumerated() {
            let readAhead = ReadAhead(), salt = computer == "A" ? Int(modified) : 7
            readAhead.store = store
            readAhead.computer = { _ in computer }
            let song = track(1, size: 300_000, modified: modified, salt: salt), session = library([song], readAhead)
            idle(session, 5)
            session.read(wholeTrack(song), port: 40001) // Checks the content.
            session.run()
            XCTAssertEqual(readAhead.saved, index < 3 ? 1 : 0)
        }
    }

    /// The disk is only for next time, so decks carry on from memory.
    func testDecksDoNotNoticeIfATrackCannotBeSaved() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        try Data().write(to: file) // Where the folder should go.
        defer { try? FileManager.default.removeItem(at: file) }
        let broken = TrackStore(folder: file.appendingPathComponent("Tracks")), full = newStore()
        full.reserve = .max / 2
        for store in [broken, full] {
            var asked = 0
            store.freeSpace = { _ in asked += 1; return 1 << 40 }
            let songs = album(2, size: 300_000), readAhead = ReadAhead()
            readAhead.store = store
            let session = library(songs, readAhead)
            session.loaded = [0]
            idle(session, 10)
            XCTAssertEqual(readAhead.saved, 0)
            XCTAssertLessThanOrEqual(asked, 1) // It doesn't keep trying.
            let reads = session.readsAtServer
            session.read(wholeTrack(songs[0]), port: 40001)
            session.run()
            XCTAssertEqual(session.readsAtServer, reads)
        }
    }

    func testDecksAreAnsweredWhileATrackIsBeingSaved() {
        let songs = album(1, size: 300_000), store = newStore(), queue = DispatchQueue(label: "disk"), readAhead = ReadAhead()
        readAhead.store = store
        store.queue = queue
        queue.suspend()
        let session = library(songs, readAhead)
        session.loaded = [0]
        idle(session, 5)
        XCTAssertEqual(files(in: store, "part"), [Data(songs[0].content)])
        let reads = session.readsAtServer
        session.read(wholeTrack(songs[0]), port: 40001)
        session.run()
        store.removeAll() // It isn't saved after all, but the deck still has it.
        queue.resume()
        queue.sync {}
        idle(session, 5)
        session.read(wholeTrack(songs[0]), port: 40002)
        session.run()
        XCTAssertEqual(session.readsAtServer, reads)
        XCTAssertEqual(readAhead.saved, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder.path))
    }

    /// It counts as prepared from then on. If it's gone, being open here doesn't count.
    func testPreparesATrackThatWasLoadedBefore() {
        for isGone in [false, true] {
            let songs = album(2, size: 300_000), store = newStore(), readAhead = ReadAhead()
            readAhead.store = store
            let session = library(songs, readAhead)
            idle(session, 5)
            XCTAssertEqual(readAhead.saved, 1)
            if isGone { store.removeAll() }
            let reads = session.readsAtServer
            readAhead.prepare(["/Music/Söng 0"])
            idle(session, 15)
            XCTAssertEqual(readAhead.preparation, .init(total: 1, ready: 1))
            XCTAssertEqual(session.readsAtServer > reads, isGone)
            XCTAssertEqual(files(in: store, "track"), [Data(songs[0].content)])
            XCTAssertEqual(files(in: store, "played"), [])
        }
    }

    func testPlayedTracksMakeWayForPreparedOnes() throws {
        let store = newStore()
        var age = 100.0
        func key(_ number: UInt8, _ size: Int = 100) -> TrackStore.Key {
            let song = track(number, size: size)
            return .init(computer: "A", path: "/\(number)", NFS.ReadReply(NFS.readReply(1, attributes: song.attributes, []))!.identity)
        }
        func add(_ number: UInt8, _ kind: TrackStore.Kind, size: Int = 100, keeping start: Date = .distantPast) throws {
            let before = Set((try? FileManager.default.contentsOfDirectory(atPath: store.folder.path)) ?? [])
            let writer = try store.writer(key(number, size), as: kind, keeping: start)
            try writer.write(Bytes(repeating: number, count: size), block: 0)
            XCTAssertEqual(writer.finish(), .done)
            age -= 1 // Each is newer than the one before.
            for name in try FileManager.default.contentsOfDirectory(atPath: store.folder.path) where !before.contains(name) {
                try FileManager.default.setAttributes([.modificationDate: Date() - age],
                                                      ofItemAtPath: store.folder.appendingPathComponent(name).path)
            }
        }
        func here() -> [UInt8] { (files(in: store, "track") + files(in: store, "played")).map { $0[0] }.sorted() }

        store.capacity = 400
        try add(1, .prepared)
        for number in 2 ... 4 { try add(UInt8(number), .played) }
        try add(5, .played) // Not in place of the first, although that is older.
        XCTAssertEqual(here(), [1, 3, 4, 5])
        try add(6, .prepared)
        XCTAssertEqual(here(), [1, 4, 5, 6])
        XCTAssertThrowsError(try add(7, .played, size: 300)) { XCTAssertEqual($0 as? TrackStore.Failure, .noRoom) }
        XCTAssertEqual(here(), [1, 4, 5, 6]) // Nothing went for one that doesn't fit anyway.
        let start = Date()
        XCTAssertTrue(store.keep(key(4)))
        XCTAssertFalse(store.keep(key(2)))
        try add(7, .prepared)
        XCTAssertEqual(here(), [1, 4, 6, 7])
        XCTAssertThrowsError(try add(8, .played))
        try add(8, .prepared, keeping: Date())
        XCTAssertEqual(here(), [4, 6, 7, 8])

        try add(1, .prepared, keeping: start - 1)
        XCTAssertEqual(here(), [1, 4, 7, 8]) // The fourth was kept for the same list, although it's older.
        try add(6, .prepared, keeping: Date())

        // Played ones also go when the disk is full, but prepared ones don't.
        store.capacity = 1000
        try add(9, .played)
        store.freeSpace = { _ in 50 }
        try add(10, .prepared)
        XCTAssertEqual(here(), [1, 4, 6, 8, 10])
        XCTAssertThrowsError(try add(11, .prepared, keeping: Date()))
        XCTAssertEqual(here(), [1, 4, 6, 8, 10])
    }

    /// Requests that can't be answered would only run out of retries.
    func testAsksForNothingWhileRekordboxCannotAnswer() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        session.upload = 100_000
        load(songs[1], 1, session, port: 40001)
        session.loaded = [1]
        readAhead.isReachable = { _ in false }
        idle(session, 2) // For what is still on its way.
        let reads = session.readsAtServer
        idle(session, 5)
        XCTAssertEqual(session.readsAtServer, reads)
        XCTAssertLessThan(readAhead.progress(of: 1)!, 1)
        readAhead.isReachable = { _ in true }
        idle(session, 30)
        XCTAssertEqual(readAhead.progress(of: 1), 1)
    }

    func testStopsFetchingSoonAfterTheLastReadUnlessLoaded() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        session.upload = 60_000
        load(songs[1], 1, session, port: 40001)
        session.read([Step(handle: songs[1].handle, offset: 0, count: 8192, pause: 60)], port: 40002)
        session.run()
        XCTAssertLessThan(readAhead.progress(of: 1)!, 0.8)
    }

    func testStopsFetchingOnceATrackIsUnloaded() {
        let songs = [track(1, size: 100_000), track(2, size: 3_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        session.upload = 60_000
        session.loaded = [1]
        load(songs[1], 1, session, port: 40001)
        session.read([Step(handle: songs[1].handle, offset: 0, count: 8192, pause: 20)], port: 40002)
        session.run()
        XCTAssertGreaterThan(readAhead.progress(of: 1)!, 0.3) // More than 10 seconds' worth.
        session.loaded = []
        session.read([Step(handle: songs[1].handle, offset: 0, count: 8192, pause: 60)], port: 40003)
        session.run()
        XCTAssertLessThan(readAhead.progress(of: 1)!, 0.8)
    }

    /// Such as when someone browses on before the deck opens the track.
    func testFirstLoadGetsAHeadStartEvenIfItIsNotTheLatestPath() {
        let songs = [track(1, size: 300_000), track(2, size: 300_000, salt: 5)]
        let readAhead = ReadAhead(), session = simulation(songs, readAhead: readAhead)
        session.folders = [NFSSample.root: ["Music": Self.folder], Self.folder: ["0": songs[0].handle, "1": songs[1].handle]]
        for index in 0 ... 1 { session.tellPath("/Music/\(index)", track: UInt32(index)) }
        session.read([Step(handle: NFSSample.root, offset: 0, count: 0, pause: 0.5, name: "Music")], port: 40000)
        session.read([Step(handle: NFSSample.root, offset: 0, count: 0, pause: 1, name: "Music")], port: 40001)
        session.run()
        XCTAssertEqual(readAhead.headStarts, 2)
        XCTAssertNotNil(readAhead.progress(of: 0))
    }

    func testPathsFromBeforeARestartAreForgotten() {
        let readAhead = ReadAhead(), song = track(1, size: 100_000)
        let session = library([song], readAhead), send = readAhead.toRekordbox
        session.tellPath("/Music/Söng 0") // So that the next lookup counts as the first.
        session.read([Step(handle: Self.folder, offset: 0, count: 0, pause: 1, name: "Söng 0")], port: 40001)
        session.run()
        session.tellPath("/Music/Other")
        session.after(0.2) { [unowned session] in
            readAhead.toRekordbox = { _ in }
            readAhead.fromDeck(self.mountCall(), now: session.now)
            readAhead.toRekordbox = send
        }
        let lookups = session.lookupsAtServer
        session.read([Step(handle: NFSSample.root, offset: 0, count: 0, pause: 1, name: "Music")], port: 40002)
        session.read([Step(handle: NFSSample.root, offset: 0, count: 0, pause: 2, name: "Music")], port: 40003)
        session.run()
        XCTAssertEqual(session.lookupsAtServer - lookups, 4) // Two for the new path before the restart, then the deck's own.
        session.read([Step(handle: song.handle, offset: 0, count: 8192)], port: 40004) // It may be another track's by now.
        session.run()
        XCTAssertNil(readAhead.progress(of: 0))
    }

    func testLoadedTracksStayInMemory() {
        let songs = [track(1, size: 600_000), track(2, size: 300_000, salt: 5), track(3, size: 300_000, salt: 9)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.capacity = 1_000_000
        session.loaded = [0]
        for index in 1 ... 2 {
            load(songs[index], index, session, port: UInt16(40000 + index))
            session.read([Step(handle: songs[index].handle, offset: 0, count: 8192, pause: 8)], port: 41000)
            session.run()
            XCTAssertEqual(readAhead.progress(of: UInt32(index)), 1)
        }
        XCTAssertEqual(readAhead.progress(of: 0), 1) // Even though it was read before the others.
        XCTAssertNil(readAhead.progress(of: 1))
    }

    func testLoadedTracksDoNotPushEachOtherOut() {
        let songs = [track(1, size: 600_000), track(2, size: 600_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        readAhead.capacity = 1_000_000
        session.loaded = [0, 1]
        load(songs[1], 1, session, port: 40001)
        session.read([Step(handle: songs[1].handle, offset: 0, count: 8192, pause: 10)], port: 40002)
        session.run()
        XCTAssertLessThanOrEqual(readAhead.cachedBytes, readAhead.capacity)
        XCTAssertEqual([0, 1].compactMap { readAhead.progress(of: $0) }, [1]) // One is all here, and rekordbox has the other.
        let reads = session.readsAtServer
        session.read([Step(handle: songs[1].handle, offset: 0, count: 8192, pause: 60)], port: 40003)
        session.run()
        XCTAssertLessThanOrEqual(session.readsAtServer - reads, 1) // The deck's own.

        session.loaded = [1]
        load(songs[1], 1, session, port: 40004)
        session.read([Step(handle: songs[1].handle, offset: 0, count: 8192, pause: 10)], port: 40005)
        session.run()
        XCTAssertEqual(readAhead.progress(of: 1), 1)
    }

    func testTracksAreNotMistakenForEachOther() {
        let songs = [track(1, size: 100_000), track(2, size: 300_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        load(songs[1], 1, session, port: 40001)
        session.tellPath("/Music/Söng 1", track: 8) // The same file can be in a library twice.
        session.read([Step(handle: songs[1].handle, offset: 0, count: 8192, pause: 1)], port: 40002)
        session.run()
        XCTAssertNotNil(readAhead.progress(of: 1))
        XCTAssertNotNil(readAhead.progress(of: 8))

        let other = track(2, size: 400_000, modified: 7, salt: 50) // It gets the other track's handle.
        session.tracks[other.handle] = other
        session.folders[Self.folder]?["Söng 3"] = other.handle
        load(other, 3, session, port: 40003)
        XCTAssertNotNil(readAhead.progress(of: 3))
        XCTAssertNil(readAhead.progress(of: 1))
        XCTAssertNil(readAhead.progress(of: 8))
    }

    func testHeadStartSurvivesLossAndAnImpatientDeck() {
        for wait in [0.0, 0.05, 1.2] {
            let songs = [track(1, size: 300_000), track(2, size: 300_000, salt: 5)]
            let session = library(songs, ReadAhead())
            session.loss = 0.1
            load(songs[1], 1, session, port: 40001, wait: wait)
            XCTAssertNotNil(session.finished[40001])
        }
    }

    func testMissingFileIsLeftToRekordbox() {
        let songs = [track(1, size: 300_000)], readAhead = ReadAhead(), session = library(songs, readAhead)
        session.tellPath("/Music/Gone")
        session.read([Step(handle: Self.folder, offset: 0, count: 0, pause: 1, name: "Gone")], port: 40001)
        let lookups = session.lookupsAtServer
        session.run()
        XCTAssertNotNil(session.finished[40001]) // The deck heard that it's missing.
        XCTAssertEqual(session.lookupsAtServer - lookups, 3)
        XCTAssertEqual(readAhead.headStarts, 1) // The first load.
    }

    func testLookupsAreNotAnsweredFromOldMemory() {
        let songs = [track(1, size: 300_000), track(2, size: 300_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        load(songs[1], 1, session, port: 40001)
        let lookups = session.lookupsAtServer
        let again = [Step(handle: Self.folder, offset: 0, count: 0, pause: ReadAhead.freshness, name: "Söng 1")]
        session.read(again, port: 40002)
        session.run()
        XCTAssertEqual(session.lookupsAtServer - lookups, 1)

        load(songs[1], 1, session, port: 40003)
        XCTAssertEqual(readAhead.headStarts, 3)
        let send = readAhead.toRekordbox
        readAhead.toRekordbox = { _ in }
        readAhead.fromDeck(mountCall(), now: session.now) // rekordbox may have restarted.
        readAhead.toRekordbox = send
        let before = session.lookupsAtServer
        session.read([Step(handle: Self.folder, offset: 0, count: 0, name: "Söng 1")], port: 40004)
        session.run()
        XCTAssertEqual(session.lookupsAtServer - before, 1)
    }

    /// If rekordbox turns down our reads, the deck's own may still work.
    func testDeckOpensATrackThatTheHeadStartCouldNotRead() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead), answered = readAhead.answered
        session.isFailing = true
        session.after(1) { session.isFailing = false }
        load(songs[1], 1, session, port: 40001)
        XCTAssertEqual(readAhead.abandoned, 1)
        XCTAssertGreaterThan(readAhead.answered - answered, 3)
    }

    /// The deck's first read is already waiting here when rekordbox turns down ours.
    func testDeckOpensATrackWhileTheHeadStartIsTurnedDown() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead), answered = readAhead.answered
        session.isFailing = true
        session.after(0.12) { session.isFailing = false }
        load(songs[1], 1, session, port: 40001, wait: 0.095)
        XCTAssertEqual(readAhead.headStarts, 2)
        XCTAssertEqual(readAhead.abandoned, 1)
        XCTAssertGreaterThan(readAhead.answered - answered, 3)
    }

    func testDeckOpensATrackWhileTheHeadStartGetsShortPieces() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead), answered = readAhead.answered
        session.short = (offset: 0, times: 6)
        load(songs[1], 1, session, port: 40001, wait: 0.095)
        XCTAssertEqual(session.shortReplies, 6)
        XCTAssertEqual(readAhead.abandoned, 1)
        XCTAssertGreaterThan(readAhead.answered - answered, 3)
    }

    /// A deck read it only just now, so it gets no head start.
    func testLoadingAgainSoonAfterGivingUpWorksToo() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        load(songs[1], 1, session, port: 40001)
        session.isFailing = true
        session.after(0.5) { session.isFailing = false }
        session.read(wholeTrack(songs[1]), port: 40001)
        session.run()
        XCTAssertEqual(readAhead.abandoned, 1)
        let answered = readAhead.answered
        load(songs[1], 1, session, port: 40002)
        XCTAssertEqual(readAhead.headStarts, 2)
        XCTAssertEqual(readAhead.answered - answered, 6)
    }

    func testDeckFindsTheTrackIfOurLookupsAreNotAnswered() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        let send = readAhead.toRekordbox, lookups = session.lookupsAtServer, answered = readAhead.answered
        var tries = 0
        readAhead.toRekordbox = { frame in
            guard let udp = UDPPacket(frame), udp.sourcePort == ReadAhead.ownPort, case .lookup? = NFS.Call(udp.payload)?.kind else {
                return send(frame)
            }
            tries += 1
        }
        load(songs[1], 1, session, port: 40001, wait: 5)
        XCTAssertEqual(tries, 3)
        XCTAssertEqual(readAhead.headStarts, 1) // The first load.
        XCTAssertEqual(session.lookupsAtServer - lookups, 1) // The deck's own, for the file.
        XCTAssertEqual(readAhead.answered - answered, 5) // All but the first read.

        // From here on, it's like any other track.
        XCTAssertNotNil(readAhead.progress(of: 1))
        session.upload = 100_000
        session.loaded = [1]
        session.read([Step(handle: songs[1].handle, offset: 0, count: 8192, pause: 40)], port: 40002)
        session.run()
        XCTAssertEqual(readAhead.progress(of: 1), 1)
    }

    /// The deck got the folder from memory, and only its own request for the file gets through.
    func testDeckFindsTheTrackInAFolderThatWeFound() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)], new = Bytes(repeating: 0, count: 31) + [201]
        let readAhead = ReadAhead(), session = library(songs, readAhead), send = readAhead.toRekordbox
        session.folders[NFSSample.root]?["New"] = new
        session.folders[new] = ["Song": songs[1].handle]
        readAhead.toRekordbox = { frame in
            if let udp = UDPPacket(frame), udp.sourcePort == ReadAhead.ownPort,
               case .lookup(_, "Song", _)? = NFS.Call(udp.payload)?.kind { return }
            send(frame)
        }
        session.tellPath("/New/Song", track: 1)
        let lookups = session.lookupsAtServer
        session.read([Step(handle: NFSSample.root, offset: 0, count: 0, pause: 1, name: "New"),
                      Step(handle: new, offset: 0, count: 0, name: "Song")] + wholeTrack(songs[1]), port: 40001)
        session.run()
        XCTAssertEqual(session.lookupsAtServer - lookups, 2) // Ours for the folder, and the deck's for the file.
        XCTAssertEqual(readAhead.progress(of: 1), 1)
    }

    /// Should rekordbox give out paths at other times too, that mustn't go on using the link.
    func testStopsFetchingATrackThatNoDeckOpens() {
        let songs = [track(1, size: 100_000), track(2, size: 3_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        session.upload = 100_000
        let reads = session.readsAtServer, answered = readAhead.answered
        session.tellPath("/Music/Söng 1")
        session.read([Step(handle: NFSSample.root, offset: 0, count: 0, pause: 30, name: "Music")], port: 40001)
        session.run()
        XCTAssertEqual(readAhead.headStarts, 2)
        XCTAssertLessThan(Double(session.readsAtServer - reads), (ReadAhead.interest + 1) * 100_000 / 8192)
        XCTAssertEqual(readAhead.answered, answered)
    }

    func testHeadStartWhileAnotherTrackPlays() {
        let songs = [track(1, size: 2_000_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead), start = session.now
        session.read(wholeTrack(songs[0]).map { Step(handle: $0.handle, offset: $0.offset, count: $0.count, pause: 0.03) }, port: 40010)
        load(songs[1], 1, session, port: 40001) // The simulation checks the data that both get.
        XCTAssertEqual(readAhead.headStarts, 2)
        XCTAssertLessThan(session.finished[40001]! - start, Self.quick)
        XCTAssertLessThan(session.finished[40010]! - start, 245 * 0.03 + 0.5)
    }

    func testLoadingAgainAfterGivingUpGetsAHeadStart() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        load(songs[1], 1, session, port: 40001)
        session.isFailing = true // The rest of the track isn't here yet.
        session.after(0.5) { session.isFailing = false }
        session.read(wholeTrack(songs[1]), port: 40001)
        session.run()
        XCTAssertEqual(readAhead.abandoned, 1)
        session.read([Step(handle: NFSSample.root, offset: 0, count: 0, pause: ReadAhead.freshness + 1, name: "Music")], port: 40002)
        session.run()
        let answered = readAhead.answered
        load(songs[1], 1, session, port: 40003)
        XCTAssertEqual(readAhead.headStarts, 3)
        XCTAssertEqual(readAhead.answered - answered, 6)
    }

    func testAFileThatChangesIsLookedUpAgain() {
        let songs = [track(1, size: 2_000_000), track(2, size: 2_000_000, salt: 5)]
        let session = library(songs, ReadAhead()), changed = track(2, size: 2_000_000, modified: 9, salt: 50)
        let lookups = session.lookupsAtServer
        session.after(0.6) { session.tracks[changed.handle] = changed }
        load(songs[1], 1, session, port: 40001) // The simulation checks that the deck gets the new details.
        XCTAssertEqual(session.lookupsAtServer - lookups, 4) // Ours, then the deck's.
    }

    /// By then all of the old one can be here, so no reply to our own requests would show it.
    func testAFileReplacedBeforeTheDeckOpensItIsNoticed() throws {
        for (size, handle) in [(300_000, UInt8(2)), (3_000_000, 2), (300_000, 3), (3_000_000, 3)] { // It may get another handle.
            let songs = [track(1, size: 300_000), track(2, size: size, salt: 5)], readAhead = ReadAhead()
            let session = library(songs, readAhead), changed = track(handle, size: size, modified: 9, salt: 50)
            session.after(1) {
                XCTAssertEqual(readAhead.headStarts, 2)
                session.tracks[changed.handle] = changed
                session.folders[Self.folder]?["Söng 1"] = changed.handle
            }
            load(changed, 1, session, port: 40001) // The simulation checks that the deck gets only new data.
            XCTAssertNotNil(session.finished[40001])
            XCTAssertGreaterThan(try XCTUnwrap(readAhead.progress(of: 1)), 0)
            XCTAssertLessThanOrEqual(readAhead.cachedBytes, 300_000 + size) // Nothing is left of the old one.
        }
    }

    /// Another player may still have the old one, so what is here of it stays.
    func testAReplacedFileThatIsPlayingStays() {
        let songs = [track(1, size: 300_000), track(2, size: 300_000, salt: 5)], readAhead = ReadAhead()
        let session = library(songs, readAhead), changed = track(3, size: 300_000, modified: 9, salt: 50)
        load(songs[1], 1, session, port: 40001)
        session.tracks[changed.handle] = changed
        session.folders[Self.folder]?["Söng 1"] = changed.handle
        load(changed, 1, session, port: 40002)
        let answered = readAhead.answered
        session.read(wholeTrack(songs[1]), port: 40001)
        session.run()
        XCTAssertEqual(readAhead.answered - answered, wholeTrack(songs[1]).count)
    }

    /// Such as a new export of the same track, just after trying the old one.
    func testAReplacedFileIsNoticedByTheNextLoad() {
        for size in [300_000, 3_000_000] { // All of it is here by then, or only a part.
            let songs = [track(1, size: 300_000), track(2, size: size, salt: 5)], session = library(songs, ReadAhead())
            load(songs[1], 1, session, port: 40001)
            let changed = track(2, size: size, modified: 9, salt: 50)
            session.tracks[changed.handle] = changed
            load(changed, 1, session, port: 40002) // The simulation checks that the deck gets only new data.
            XCTAssertNotNil(session.finished[40002])
        }
    }

    /// The head start's reads failed, and by now rekordbox answers the lookup itself.
    func testALookupThatRekordboxAnswersGivesTheTrackAnotherChance() {
        let songs = [track(1, size: 100_000), track(2, size: 2_000_000, salt: 5)]
        let readAhead = ReadAhead(), session = library(songs, readAhead)
        load(songs[1], 1, session, port: 40001)
        session.isFailing = true
        session.after(0.5) { session.isFailing = false }
        session.read(wholeTrack(songs[1]), port: 40001)
        session.run()
        XCTAssertEqual(readAhead.abandoned, 1)
        let answered = readAhead.answered, lookups = session.lookupsAtServer
        session.read([Step(handle: Self.folder, offset: 0, count: 0, name: "Söng 1")] + wholeTrack(songs[1]), port: 40002)
        session.run()
        XCTAssertEqual(session.lookupsAtServer - lookups, 1)
        XCTAssertEqual(readAhead.answered - answered, wholeTrack(songs[1]).count)
    }

    /// After a restart, rekordbox could give a track's handle to another one.
    func testANameIsLookedUpAgainWhenItsHandleTurnsUpElsewhere() {
        let songs = [track(1, size: 300_000), track(2, size: 300_000, salt: 5)], session = library(songs, ReadAhead())
        load(songs[1], 1, session, port: 40001)
        let other = track(2, size: 300_000, modified: 9, salt: 50), moved = track(3, size: 300_000, salt: 5)
        for song in [other, moved] { session.tracks[song.handle] = song }
        session.folders[Self.folder] = ["Söng 1": moved.handle, "Söng 2": other.handle]
        load(other, 2, session, port: 40002)
        session.read([Step(handle: Self.folder, offset: 0, count: 0, name: "Söng 1")], port: 40003)
        session.run() // The simulation checks that the deck gets the new handle.
    }

    /// What the bridge sends for two decks, without anything answering.
    private final class TwoDecks {
        static let other = IPv4("10.77.83.130")!
        let readAhead = ReadAhead()
        private(set) var sent: [UDPPacket] = []
        private var sequence: UInt32 = 0, transaction: UInt32 = 0

        init() {
            readAhead.toRekordbox = { [unowned self] in
                if let udp = UDPPacket($0), udp.sourcePort == ReadAhead.ownPort { sent.append(udp) }
            }
        }

        func tell(_ deck: IPv4, _ path: String, kind: UInt32 = DatabaseStreams.Item.path) {
            let data = DatabaseSample.item(1, kind, 5, path)
            var frame = DatabaseSample.segment(data, at: sequence)
            frame.overwrite(at: 30, with: deck.bytes)
            sequence += UInt32(data.count)
            readAhead.fromRekordbox(frame, now: 0)
        }

        func look(_ deck: IPv4, _ parent: Bytes, _ name: String, stamp: UInt8 = 1, port: UInt16 = NFS.port) {
            transaction += 1
            let call = NFS.lookupCall(transaction, header: Self.header(stamp), parent, name)
            readAhead.fromDeck(UDPPacket.build(from: Sample.deck, deck, 40000, to: Sample.remote, NFSSample.serverIP, port, call),
                               now: 0)
        }

        static func header(_ stamp: UInt8) -> Bytes {
            var header = LinkSimulation.lookupHeader
            header[28] = stamp
            return header
        }
    }

    func testEachDeckUsesItsOwnCredentials() throws {
        let decks = TwoDecks()
        decks.tell(NFSSample.deckIP, "/Music/a")
        decks.look(NFSSample.deckIP, NFSSample.root, "Music", stamp: 1)
        decks.tell(TwoDecks.other, "/Music/b")
        XCTAssertFalse(decks.sent.contains { $0.source == TwoDecks.other }) // It hasn't shown us its own yet.
        decks.look(TwoDecks.other, NFSSample.root, "Music", stamp: 2)
        let ours = try XCTUnwrap(decks.sent.first { $0.source == TwoDecks.other })
        let transaction = try XCTUnwrap(ours.payload.uint32(at: 0))
        XCTAssertEqual(ours.payload, NFS.lookupCall(transaction, header: TwoDecks.header(2), NFSSample.root, "Music"))
    }

    func testOnlyTheFirstLookupShowsWherePathsStart() {
        for lookups in [["Other", "Music"], ["Music"]] {
            let decks = TwoDecks()
            decks.tell(NFSSample.deckIP, "/Music/a")
            decks.tell(TwoDecks.other, "/Other/b") // Not what this deck will look up.
            for name in lookups { decks.look(NFSSample.deckIP, lookups.count == 1 ? NFSSample.root : Self.folder, name) }
            decks.tell(NFSSample.deckIP, "/Music/c")
            XCTAssertEqual(decks.sent.count, lookups.count == 1 ? 2 : 0) // For a and c.
        }
    }

    /// Something else on that computer may be asked in the same way.
    func testLookupsElsewhereDoNotCount() {
        let decks = TwoDecks()
        for port in [NFS.port + 1, NFS.port] {
            decks.tell(NFSSample.deckIP, "/Music/a")
            decks.look(NFSSample.deckIP, NFSSample.root, "Music", port: port)
            decks.tell(NFSSample.deckIP, "/Music/\(port)")
            XCTAssertEqual(decks.sent.isEmpty, port != NFS.port)
        }
    }

    /// CDJ-3000s are said to get something else in the upper half of the kind.
    func testFollowsPathsWithMoreInTheirKind() {
        let decks = TwoDecks()
        decks.tell(NFSSample.deckIP, "/Music/a", kind: 0x0100_0000)
        decks.look(NFSSample.deckIP, NFSSample.root, "Music")
        decks.tell(NFSSample.deckIP, "/Music/b", kind: 4) // A title.
        XCTAssertEqual(decks.sent.count, 1) // Only the first path.
        decks.tell(NFSSample.deckIP, "/Music/b", kind: 0x0100_0000)
        XCTAssertEqual(decks.sent.count, 2)
    }

    func testDoesNotFollowRelativePaths() {
        let decks = TwoDecks()
        decks.tell(NFSSample.deckIP, "/Music/a")
        decks.look(NFSSample.deckIP, NFSSample.root, "Music")
        for path in ["/../b", "/Music/./b", "/Music/.."] { decks.tell(NFSSample.deckIP, path) }
        XCTAssertEqual(decks.sent.count, 1) // For the first path.
        decks.tell(NFSSample.deckIP, "/Music/..b")
        XCTAssertEqual(decks.sent.count, 2)
    }

    func testOtherTrafficGoesStraightThrough() {
        let readAhead = ReadAhead()
        var toDeck: [Bytes] = [], toRekordbox: [Bytes] = []
        readAhead.toDeck = { toDeck.append($0) }
        readAhead.toRekordbox = { toRekordbox.append($0) }
        let frames = [Sample.announcement(Sample.deck), Sample.arp(Sample.deck), Sample.unicast(Sample.deck, Sample.remote)]
            + UDPPacket.fragments(from: Sample.remote, IPv4("10.0.0.1")!, 2049, to: Sample.deck, IPv4("10.0.0.2")!, 40000,
                                  Bytes(repeating: 7, count: 5000), id: 3)
        for frame in frames {
            readAhead.fromDeck(frame, now: 0)
            readAhead.fromRekordbox(frame, now: 0)
        }
        XCTAssertEqual(toDeck, frames)
        XCTAssertEqual(toRekordbox, frames)
    }

    func testFragmentsInAnyOrder() {
        let payload = (0 ..< 8292).map { UInt8(truncatingIfNeeded: $0 * 7) }
        for port in [40000, ReadAhead.ownPort] {
            let frames = UDPPacket.fragments(from: Sample.remote, IPv4("10.0.0.1")!, 2049, to: Sample.deck,
                                             IPv4("10.0.0.2")!, port, payload, id: 3)
            XCTAssertEqual(frames.count, 6)
            for order in [frames, frames.reversed(), frames.shuffled()] {
                var buffer = FragmentBuffer(), passed: [Bytes] = [], complete: Datagram?
                for frame in order {
                    let result = buffer.add(frame, now: 0) { $1 == ReadAhead.ownPort }
                    passed += result.pass
                    complete = complete ?? result.complete
                }
                XCTAssertEqual(complete?.payload, payload)
                XCTAssertEqual(Set(passed), port == 40000 ? Set(frames) : [])
                XCTAssertEqual(buffer.count, 0)
            }
        }
    }

    /// Only addresses and a 16-bit ID say which fragments belong together. Mixed up, they'd be the wrong audio.
    func testFragmentsOfTwoPacketsAreNeverMixed() {
        let payloads = [3, 7].map { factor in (0 ..< 8292).map { UInt8(truncatingIfNeeded: $0 * factor) } }
        let frames = zip(payloads, [40000, ReadAhead.ownPort]).map { payload, port in
            UDPPacket.fragments(from: Sample.remote, IPv4("10.0.0.1")!, 2049, to: Sample.deck, IPv4("10.0.0.2")!, port,
                                payload, id: 3)
        }
        for first in 0 ... 1 {
            for split in 1 ..< 6 {
                var buffer = FragmentBuffer()
                for frame in frames[first][..<split] + frames[1 - first][split...] {
                    XCTAssertNil(buffer.add(frame, now: 0) { $1 == ReadAhead.ownPort }.complete)
                }
            }
        }
    }

    /// Then nothing says whether they belong together. The deck still gets them, and can decide for itself.
    func testPartsWithoutAChecksumAreOnlyPassedOn() {
        var frames = UDPPacket.fragments(from: Sample.remote, IPv4("10.0.0.1")!, 2049, to: Sample.deck, IPv4("10.0.0.2")!,
                                         40000, Bytes(repeating: 7, count: 8292), id: 3)
        frames[0].overwrite(at: 40, with: [0, 0])
        var buffer = FragmentBuffer()
        for frame in frames {
            let result = buffer.add(frame, now: 0) { $1 == ReadAhead.ownPort }
            XCTAssertEqual(result.pass, [frame])
            XCTAssertNil(result.complete)
        }
        XCTAssertEqual(buffer.count, 0)
    }

    /// The last fragment can start just below 64 KB, and end above it.
    func testIgnoresAPacketThatIsTooBig() {
        let whole = Bytes(repeating: 7, count: 65528 + 1000), most = 1480
        var buffer = FragmentBuffer()
        for start in stride(from: 0, to: whole.count, by: most) {
            let body = whole[start ..< min(start + most, whole.count)]
            var frame = Bytes(UDPPacket.fragments(from: Sample.remote, IPv4("10.0.0.1")!, 2049, to: Sample.deck,
                                                  IPv4("10.0.0.2")!, 40000, [0], id: 3)[0][..<34] + body)
            frame.overwrite(at: 16, with: Bytes(UInt16(20 + body.count)))
            frame.overwrite(at: 20, with: Bytes(UInt16(start / 8) | (start + most < whole.count ? 0x2000 : 0)))
            XCTAssertNil(buffer.add(frame, now: 0) { _, _ in false }.complete)
        }
        XCTAssertEqual(buffer.count, 0) // It did get to the end.
    }

    func testMalformedFramesNeverCrash() {
        let song = track(1, size: 100_000)
        let call = UDPPacket.build(from: Sample.deck, LinkSimulation.deck.ip, 40000, to: Sample.remote,
                                   LinkSimulation.server.ip, NFS.port,
                                   NFS.readCall(5, header: LinkSimulation.header, song.handle, offset: 0, count: 8192))
        let replies = UDPPacket.fragments(from: Sample.remote, LinkSimulation.server.ip, NFS.port, to: Sample.deck,
                                          LinkSimulation.deck.ip, 40000,
                                          NFS.readReply(5, attributes: song.attributes, Bytes(song.content.prefix(8192))), id: 1)
        let path = DatabaseSample.segment(DatabaseSample.item(1, DatabaseStreams.Item.path, 5, "/Song.wav"), at: 0)
        let real = [call, path, lookupCall(transaction: 6), mountCall(), lookupReply(song, transaction: 6)] + replies
        let readAhead = ReadAhead()
        var random = SeededRandom(state: 3), now = 0.0
        for frame in real {
            for size in 0 ... frame.count {
                readAhead.fromDeck(Bytes(frame[..<size]), now: 0)
                readAhead.fromRekordbox(Bytes(frame[..<size]), now: 0)
            }
        }
        for _ in 0 ..< 20000 {
            var frame = real.randomElement(using: &random)!
            for _ in 0 ..< Int.random(in: 0 ... 3, using: &random) {
                frame[Int.random(in: 0 ..< min(frame.count, 220), using: &random)] = UInt8.random(in: 0 ... 255, using: &random)
            }
            now += 0.01
            readAhead.fromDeck(frame, now: now)
            readAhead.fromRekordbox(frame, now: now)
            readAhead.tick(now: now)
        }
    }

    private func call(_ transaction: UInt32, program: UInt32, procedure: UInt32, to port: UInt16) -> Bytes {
        let payload = [transaction, 0, 2, program, 2, procedure, 0, 0, 0, 0].flatMap { Bytes($0) }
        return UDPPacket.build(from: Sample.deck, LinkSimulation.deck.ip, 40000, to: Sample.remote,
                               LinkSimulation.server.ip, port, payload)
    }

    private func readCall(_ transaction: UInt32, _ track: LinkSimulation.Track, block: Int) -> Bytes {
        UDPPacket.build(from: Sample.deck, LinkSimulation.deck.ip, 40000, to: Sample.remote, LinkSimulation.server.ip, NFS.port,
                        NFS.readCall(transaction, header: LinkSimulation.header, track.handle, offset: block * 8192, count: 8192))
    }

    private func readReply(_ transaction: UInt32, _ track: LinkSimulation.Track, block: Int) -> [Bytes] {
        let data = Bytes(track.content[block * 8192 ..< min((block + 1) * 8192, track.content.count)])
        return UDPPacket.fragments(from: Sample.remote, LinkSimulation.server.ip, NFS.port, to: Sample.deck,
                                   LinkSimulation.deck.ip, 40000,
                                   NFS.readReply(transaction, attributes: track.attributes, data), id: UInt16(transaction))
    }

    func mountCall() -> Bytes { call(4, program: 100_005, procedure: 1, to: 1048) }
    private func lookupCall(transaction: UInt32) -> Bytes { NFSSample.lookup(transaction, in: NFSSample.root, "Song.wav") }

    private func lookupReply(_ track: LinkSimulation.Track, transaction: UInt32) -> Bytes {
        let payload = [transaction, 1, 0, 0, 0, 0, 0].flatMap { Bytes($0) } + track.handle + track.attributes
        return UDPPacket.build(from: Sample.remote, LinkSimulation.server.ip, NFS.port, to: Sample.deck,
                               LinkSimulation.deck.ip, 40000, payload)
    }
}

/// Replays what an XDJ-XZ really read. Recordings hold music, so they aren't in
/// the repository: set PROLINK_RECORDING, or leave deck-traffic.pcap at the top
/// of it.
enum Recording {
    static func frames() throws -> [(TimeInterval, Bytes)] {
        let top = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let path = ProcessInfo.processInfo.environment["PROLINK_RECORDING"] ?? top.path + "/deck-traffic.pcap"
        guard let data = FileManager.default.contents(atPath: path) else { throw XCTSkip("no recording at \(path)") }
        return data.withUnsafeBytes { raw in
            func word(_ offset: Int) -> Int { Int(raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
            var found: [(TimeInterval, Bytes)] = [], offset = 24
            while offset + 16 <= raw.count, offset + 16 + word(offset + 8) <= raw.count {
                let end = offset + 16 + word(offset + 8)
                found.append((Double(word(offset)) + Double(word(offset + 4)) / 1e6, Bytes(raw[offset + 16 ..< end])))
                offset = end
            }
            return found
        }
    }
}

/// Set PROLINK_FULL_REPLAY to compare whole loads at several upload speeds,
/// which is slow without `-c release -Xswiftc -enable-testing`.
final class RecordedLoadTests: XCTestCase {
    private struct Exchange {
        let handle: Bytes, offset: Int, count: Int, port: UInt16
        let asked: TimeInterval
        var answered: TimeInterval = 0
        var reply: Bytes = []
        var frames: [Bytes] = []
    }

    /// From when rekordbox says where the track is, until the deck is ready to play it.
    func testRecordedLoadStarts() throws {
        struct Load {
            let path: String, since: TimeInterval
            var steps: [LinkSimulation.Step] = []
            var last: TimeInterval
            var port: UInt16 = 0
            var ready: TimeInterval?
        }
        var database = DatabaseStreams(), buffer = FragmentBuffer(), loads: [Load] = [], paths: [UInt32: String] = [:]
        var calls: [NFS.Caller: (step: LinkSimulation.Step, load: Int?)] = [:]
        var tracks: [Bytes: LinkSimulation.Track] = [:], folders: [Bytes: [String: Bytes]] = [:], lookupHeader: Bytes?
        /// A header without the credentials' stamp, which is different in every call.
        func unstamped(_ header: Bytes) -> Bytes { Bytes(header.prefix(28) + header.dropFirst(32)) }
        for (time, frame) in try Recording.frames() {
            for item in database.items(in: frame) where item.kind == DatabaseStreams.Item.path {
                paths[item.id] = item.text
                if loads.last?.path != item.text || loads.last?.steps.isEmpty == false {
                    loads.append(Load(path: item.text, since: time, last: time))
                }
            }
            if let udp = UDPPacket(frame) {
                if let status = PlayerStatus(udp), status.bpm != nil, let index = loads.indices.last,
                   loads[index].ready == nil, loads[index].path == paths[status.track], loads[index].steps.count > 10 {
                    loads[index].ready = time
                }
                if udp.destinationPort == NFS.port, let call = NFS.Call(udp.payload) {
                    let caller = NFS.Caller(server: NFSSample.serverIP, deck: udp.source, port: udp.sourcePort,
                                            transaction: call.transaction)
                    guard calls[caller] == nil else { continue }
                    var step: LinkSimulation.Step
                    switch call.kind {
                    case .mount: continue
                    case .lookup(let parent, let name, let header):
                        // Except for what fills up the last four bytes, where the deck leaves something random.
                        let ours = NFS.lookupCall(call.transaction, header: header, parent, name)
                        let end = ours.count - name.utf16.count % 2 * 2
                        XCTAssertEqual(ours.count, udp.payload.count)
                        XCTAssertEqual(ours.prefix(end), udp.payload.prefix(end), "our lookups look like the deck's")
                        lookupHeader = header
                        step = .init(handle: parent, offset: 0, count: 0, name: name)
                        if parent == NFSSample.root, let index = loads.indices.last { loads[index].port = udp.sourcePort }
                    case .read(let handle, let offset, let count, let header):
                        if let lookupHeader {
                            XCTAssertEqual(unstamped(NFS.readHeader(lookupHeader)), unstamped(header), "lookups show how to read")
                        }
                        step = .init(handle: handle, offset: offset, count: count)
                    }
                    // The deck moves to another port when it starts to play, so go by the track.
                    let index = loads.indices.last.flatMap { index -> Int? in
                        guard loads[index].ready == nil else { return nil }
                        if step.name != nil { return loads[index].port == udp.sourcePort ? index : nil }
                        let names = loads[index].path.split(separator: "/").map(String.init)
                        let file = names.reduce(NFSSample.root as Bytes?) { parent, name in parent.flatMap { folders[$0]?[name] } }
                        return file == step.handle ? index : nil
                    }
                    if let index { step.pause = max(0, time - loads[index].last) }
                    calls[caller] = (step, index)
                    continue
                }
            }
            guard let datagram = buffer.add(frame, now: time, isOurs: { _, _ in false }).complete else {
                buffer.expire(now: time)
                continue
            }
            guard datagram.sourcePort == NFS.port, let transaction = datagram.payload.uint32(at: 0), let call = calls.removeValue(
                forKey: .init(server: NFSSample.serverIP, deck: datagram.destination, port: datagram.destinationPort, transaction: transaction)) else { continue }
            if let name = call.step.name {
                guard let reply = NFS.LookupReply(datagram.payload) else { continue }
                folders[call.step.handle, default: [:]][name] = reply.handle
                if tracks[reply.handle] == nil {
                    tracks[reply.handle] = .init(handle: reply.handle, attributes: reply.attributes, content: [])
                }
            } else if let reply = NFS.ReadReply(datagram.payload) {
                XCTAssertEqual(reply.attributes, tracks[call.step.handle]?.attributes, "a lookup gives the same details")
                if tracks[call.step.handle]!.content.isEmpty {
                    tracks[call.step.handle]!.content = Bytes(repeating: 0, count: reply.identity.size)
                }
                tracks[call.step.handle]!.content.replaceSubrange(call.step.offset ..< call.step.offset + reply.data.count,
                                                                  with: reply.data)
            }
            if let index = call.load, loads[index].ready == nil {
                loads[index].steps.append(call.step)
                loads[index].last = time
            }
        }
        let complete = loads.filter { $0.ready != nil }
        XCTAssertFalse(complete.isEmpty)
        for load in complete {
            var line = String(format: "LOAD of %d reads, really took %.1f s", load.steps.filter { $0.name == nil }.count,
                              load.ready! - load.since)
            var times: [TimeInterval] = []
            for (label, readAhead, hasRoot) in [("now", nil, false), ("read-ahead", ReadAhead(), false),
                                                ("head start", ReadAhead(), true)] {
                let session = LinkSimulation(readAhead: readAhead)
                (session.tracks, session.folders) = (tracks, folders)
                session.onReply = { step, reply in
                    let content = tracks[step.handle]!.content, end = min(step.offset + step.count, content.count)
                    XCTAssertTrue(reply.data.elementsEqual(content[step.offset ..< end]))
                }
                let first = load.path.split(separator: "/").map(String.init)[0]
                if hasRoot { // An earlier load showed where paths start.
                    session.tellPath("/\(first)/none")
                    session.read([.init(handle: NFSSample.root, offset: 0, count: 0, pause: 0.5, name: first)], port: 39999)
                    session.run()
                }
                let start = session.now
                session.tellPath(load.path)
                session.read(load.steps, port: 40000)
                session.run()
                times.append((session.finished[40000] ?? .nan) - start)
                line += String(format: "  %@ %.1f s", label, times.last!)
            }
            print(line)
            XCTAssertLessThan(times[2], times[1])
            XCTAssertLessThan(times[2], times[0] / 1.5)
            XCTAssertLessThan(times[2], 2)
        }
    }

    func testRecordedLoads() throws {
        var exchanges: [Exchange] = [], open: [[UInt32]: Int] = [:], buffer = FragmentBuffer(), frames: [Bytes: [Bytes]] = [:]
        for (time, frame) in try Recording.frames() {
            if let udp = UDPPacket(frame), udp.destinationPort == NFS.port, let call = NFS.Call(udp.payload),
               case .read(let handle, let offset, let count, let header) = call.kind {
                XCTAssertEqual(NFS.readCall(call.transaction, header: header, handle, offset: offset, count: count),
                               udp.payload, "our requests look like the deck's")
                let key = [UInt32(udp.sourcePort), call.transaction]
                if open[key] == nil {
                    open[key] = exchanges.count
                    exchanges.append(Exchange(handle: handle, offset: offset, count: count, port: udp.sourcePort, asked: time))
                }
                continue
            }
            if frame.etherType == EtherType.ipv4, frame.count > 34, frame[23] == 17 {
                frames[Bytes(frame[18 ..< 20] + frame[26 ..< 34]), default: []].append(frame)
            }
            guard let datagram = buffer.add(frame, now: time, isOurs: { _, _ in false }).complete else {
                buffer.expire(now: time)
                continue
            }
            let whole = frames.removeValue(forKey: Bytes(frame[18 ..< 20] + frame[26 ..< 34])) ?? []
            guard datagram.sourcePort == NFS.port, let id = datagram.payload.uint32(at: 0),
                  let index = open[[UInt32(datagram.destinationPort), id]], exchanges[index].reply.isEmpty else { continue }
            exchanges[index].answered = time
            exchanges[index].reply = datagram.payload
            exchanges[index].frames = whole
        }
        exchanges.removeAll { $0.reply.isEmpty }
        XCTAssertGreaterThan(exchanges.count, 1000)

        // What we build is what rekordbox built, byte for byte.
        var tracks: [Bytes: LinkSimulation.Track] = [:], compared = 0
        for exchange in exchanges {
            guard let reply = NFS.ReadReply(exchange.reply), let id = exchange.reply.uint32(at: 0) else {
                XCTAssertEqual(exchange.offset, tracks[exchange.handle]?.content.count, "only reads at the end fail")
                continue
            }
            XCTAssertEqual(NFS.readReply(id, attributes: reply.attributes, reply.data), exchange.reply)
            if exchange.frames.count == 6, compared < 200 {
                let first = exchange.frames[0]
                XCTAssertEqual(UDPPacket.fragments(from: first.source!, first.sourceIP!, NFS.port,
                                                   to: first.destination!, first.destinationIP!,
                                                   exchange.port, exchange.reply, id: first.uint16(at: 18)!), exchange.frames)
                compared += 1
            }
            var track = tracks[exchange.handle] ?? .init(handle: exchange.handle, attributes: reply.attributes,
                                                         content: Bytes(repeating: 0, count: reply.identity.size))
            track.content.replaceSubrange(exchange.offset ..< exchange.offset + reply.data.count, with: reply.data)
            tracks[exchange.handle] = track
        }
        XCTAssertEqual(compared, 200)
        let isFull = ProcessInfo.processInfo.environment["PROLINK_FULL_REPLAY"] != nil

        for (handle, track) in tracks.sorted(by: { $0.value.content.count > $1.value.content.count }) {
            let reads = exchanges.filter { $0.handle == handle }
            guard reads.count > 1000 else { continue }
            // One after another, with the deck's own pauses between them.
            var last = reads[0].asked, steps: [LinkSimulation.Step] = []
            for read in isFull ? reads[...] : reads.prefix(300) {
                steps.append(.init(handle: handle, offset: read.offset, count: read.count, pause: max(0, read.asked - last)))
                last = read.answered
            }
            print(String(format: "TRACK %.1f MB, %d reads, really took %.0f s", Double(track.content.count) / 1e6,
                         reads.count, reads.last!.answered - reads[0].asked))
            for megabits in isFull ? [100.0, 20, 10, 5, 2] : [10] {
                var line = "  upload \(Int(megabits)) Mbit/s:"
                for isOn in [false, true] {
                    let simulation = LinkSimulation(readAhead: isOn ? ReadAhead() : nil)
                    simulation.upload = megabits * 125_000
                    simulation.tracks = [handle: track]
                    var wrong = 0
                    simulation.onReply = { step, reply in
                        let end = min(step.offset + step.count, track.content.count)
                        if !reply.data.elementsEqual(track.content[step.offset ..< end]) { wrong += 1 }
                    }
                    simulation.read(steps, port: 40000)
                    simulation.run()
                    XCTAssertEqual(wrong, 0)
                    line += String(format: "  %@ %.0f s, %d reads", isOn ? "read-ahead" : "now", simulation.finished[40000] ?? .nan,
                                   simulation.readsAtServer)
                }
                print(line)
            }
        }
    }
}
