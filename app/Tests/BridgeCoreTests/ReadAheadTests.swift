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
    }

    static let server = (mac: Sample.remote, ip: IPv4("10.77.83.183")!)
    static let deck = (mac: Sample.deck, ip: IPv4("10.77.83.129")!)
    /// As the XDJ-XZ sent it: version 2, NFS, read, with its credentials.
    static let header = Sample.hex("0000000000000002000186a30000000200000006"
        + "000000010000001448c350c800000000000000000000000000000000" + "0000000000000000")

    let readAhead: ReadAhead?
    var tracks: [Bytes: Track] = [:]
    var oneWay = 0.018, upload = 1_250_000.0 // Bytes per second.
    var loss = 0.0
    var isFailing = false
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

    private func tick() {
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
        let frame = UDPPacket.build(from: Self.deck.mac, Self.deck.ip, port, to: Self.server.mac, Self.server.ip, NFS.port,
                                    NFS.readCall(transaction, header: Self.header, step.handle, offset: step.offset,
                                                 count: step.count))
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
        guard let udp = UDPPacket(frame), let call = NFS.Call(udp.payload),
              case .read(let handle, let offset, let count, _) = call.kind else { return XCTFail("not a read") }
        readsAtServer += 1
        var reply = Bytes(call.transaction) + [0, 0, 0, 1] + Bytes(repeating: 0, count: 16) + [0, 0, 0, 5]
        // rekordbox answers a read at the very end with an error, too.
        if !isFailing, let track = tracks[handle], offset < track.content.count {
            let end = min(offset + count, track.content.count)
            var data = Bytes(track.content[offset ..< end])
            if udp.sourcePort == ReadAhead.ownPort, let short, short.offset == offset, shortReplies < short.times {
                shortReplies += 1
                data.removeLast(data.count / 2)
            }
            reply = NFS.readReply(call.transaction, attributes: track.attributes, data)
        }
        packetID &+= 1
        for fragment in UDPPacket.fragments(from: Self.server.mac, Self.server.ip, NFS.port, to: Self.deck.mac,
                                            Self.deck.ip, udp.sourcePort, reply, id: packetID) {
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
        if let reply = NFS.ReadReply(datagram.payload) {
            onReply(step, reply)
        } else if step.offset < tracks[step.handle]!.content.count {
            return // An error that will pass; ask again.
        }
        waiting[transaction] = nil
        next(rest, port: port)
    }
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

    private func track(_ number: UInt8, size: Int, modified: UInt32 = 1, salt: Int = 0) -> LinkSimulation.Track {
        let words = [1, 0x81A4, 1, 501, 20, UInt32(size), 4096, 0, 1, 2, UInt32(number), 0, 0, modified, 0, 0, 0]
        return .init(handle: Bytes(repeating: 0, count: 28) + [0, 0, 0, number], attributes: words.flatMap { Bytes($0) },
                     content: (0 ..< size).map { UInt8(truncatingIfNeeded: ($0 + salt) &* 31 >> 5) })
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
        let real = [call, lookupCall(transaction: 6), mountCall(), lookupReply(song, transaction: 6)] + replies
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

    private func mountCall() -> Bytes { call(4, program: 100_005, procedure: 1, to: 1048) }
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
                XCTAssertEqual(UDPPacket.fragments(from: first.source!, IPv4(first.bytes(at: 26, count: 4))!, NFS.port,
                                                   to: first.destination!, IPv4(first.bytes(at: 30, count: 4))!,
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
