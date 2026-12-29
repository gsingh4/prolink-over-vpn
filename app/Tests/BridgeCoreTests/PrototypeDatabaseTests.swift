import XCTest
@testable import BridgeCore

// PROTOTYPE. Replays the decks' database questions from the recording over a pretend link. See docs/prototype-database.md.

/// Two or more players that ask rekordbox's database, over TCP, on a pretend clock.
private final class DatabaseSimulation {
    struct Step {
        let player: Int
        let question: DatabaseMessage
        let pause: TimeInterval
    }
    struct Reply { let messages: [DatabaseMessage], delay: TimeInterval }

    private final class Line {
        let deck = TCPEnd(), server = TCPEnd()
        var syn: Bytes = [], answer: Bytes = []
        var fromServer: Bytes = [], fromDeck: Bytes = []
        var isOpen = false, free: TimeInterval = 0
        var menus: [UInt32: Bytes] = [:]
    }

    static let port: UInt16 = 51337
    let conversation = Conversation(readAhead: ReadAhead()) // As the bridge uses it.
    /// By question, and for lines also by the list that is open.
    var replies: [Bytes: Reply] = [:]
    var oneWay = 0.018, upload = 1_250_000.0, loss = 0.0
    private(set) var now: TimeInterval = 0
    private(set) var bytesOverLink = 0, wrong = 0, unknown = 0, maximum = 0
    private var events: [(time: TimeInterval, order: Int, run: () -> Void)] = [], order = 0, uploadFree: TimeInterval = 0
    private var lines: [Int: Line] = [:], random = SeededRandom(state: 3)
    /// The one question that the deck waits for.
    private var asked: (step: Step, transaction: UInt32, since: TimeInterval, messages: [DatabaseMessage], wanted: Bytes)?
    private(set) var waits: [TimeInterval] = []
    private var deckMenus: [String: Bytes] = [:], transaction: UInt32 = 100

    init(_ database: PrototypeDatabaseAhead?, players: [Int]) {
        conversation.database = database
        conversation.clock = { [unowned self] in now }
        conversation.toDeck = { [unowned self] in toDeck($0) }
        conversation.toRekordbox = { [unowned self] in overLink($0, up: false) }
        // The deck asks where the database is.
        let answer = TCPSegment.build(from: Sample.remote, NFSSample.serverIP, 12523, to: Sample.deck, NFSSample.deckIP, 48000,
                                      sequence: 1, acknowledged: 1, flags: 24, window: 100, Bytes(Self.port), id: 1)
        conversation.fromRekordbox(answer)
        for player in players { connect(player) }
        run(until: 1)
        for player in players { lines[player]!.deck.queue += DatabaseMessage.greeting }
        for player in players { flush(player) }
        run(until: 2)
    }

    private func connect(_ player: Int) {
        let line = Line(), port = UInt16(41000 + player)
        lines[player] = line
        // The options that the XDJ-XZ and rekordbox for Mac sent.
        line.syn = TCPSegment.build(from: Sample.deck, NFSSample.deckIP, port, to: Sample.remote, NFSSample.serverIP, Self.port, sequence: .max - 50,
                                    acknowledged: 0, flags: 2, window: 14600, options: Sample.hex("020405b40402080a000b148f0000000001030304"), id: 1)
        line.answer = TCPSegment.build(from: Sample.remote, NFSSample.serverIP, Self.port, to: Sample.deck, NFSSample.deckIP, port, sequence: 7000,
                                       acknowledged: .max - 49, flags: 18, window: 65535,
                                       options: Sample.hex("020405b4010303060101080ac4aebea4000b148f04020000"), id: 1)
        fromDeck(line.syn)
    }

    private func after(_ delay: TimeInterval, _ run: @escaping () -> Void) {
        order += 1
        events.append((now + delay, order, run))
    }

    func run(until end: TimeInterval) {
        while let index = events.indices.min(by: { (events[$0].time, events[$0].order) < (events[$1].time, events[$1].order) }), events[index].time <= end {
            let event = events.remove(at: index)
            now = event.time
            event.run()
        }
        now = end
    }

    private func fromDeck(_ frame: Bytes) { conversation.fromDeck(frame) }

    private func overLink(_ frame: Bytes, up: Bool) {
        bytesOverLink += frame.count
        if up { uploadFree = max(uploadFree, now) + Double(frame.count + 80) / upload }
        if loss > 0, !TCPSegment(frame)!.isSYN, Double.random(in: 0 ..< 1, using: &random) < loss { return }
        after((up ? uploadFree - now : 0) + oneWay) { [unowned self] in
            if up { conversation.fromRekordbox(frame) } else { serverGets(frame) }
        }
    }

    private func player(_ port: UInt16) -> Int { Int(port) - 41000 }

    private func serverGets(_ frame: Bytes) {
        let segment = TCPSegment(frame)!, player = player(segment.sourcePort), line = lines[player]!
        if segment.isSYN {
            line.server.start(peer: segment, us: TCPSegment(line.answer)!, now: now)
            return overLink(line.answer, up: true)
        }
        line.server.receive(segment, now: now)
        line.fromServer += line.server.takeReceived()
        while !line.fromServer.isEmpty {
            if line.fromServer.starts(with: DatabaseMessage.greeting) {
                line.server.queue += DatabaseMessage.greeting
                line.fromServer.removeFirst(5)
                continue
            }
            guard case .message(let message) = DatabaseMessage.read(line.fromServer, at: 0) else { break }
            line.fromServer.removeFirst(message.bytes.count)
            serve(message, line, player)
        }
        flush(player)
    }

    /// One question after another on each connection. If it isn't so, this makes asking ahead look slower than it is.
    private func serve(_ message: DatabaseMessage, _ line: Line, _ player: Int) {
        guard message.kind != DatabaseMessage.cancel else { return }
        let menu = message.numbers.first ?? 0
        if message.kind != DatabaseMessage.lines { line.menus[menu] = message.withoutTransaction }
        let reply = replies[Self.key(message, line.menus[menu])] ?? unrecorded(message)
        line.free = max(line.free, now) + reply.delay
        after(line.free - now) { [unowned self] in
            for part in reply.messages { line.server.queue += part.with(message.transaction) }
            flush(player)
        }
    }

    private static let average = Bytes(repeating: 7, count: 1748)

    /// For artwork that the deck never asked for in the recording: as big as the others on average.
    private func unrecorded(_ message: DatabaseMessage) -> Reply {
        XCTAssertEqual(message.kind, DatabaseMessage.artwork, "it asked for something the deck never did")
        unknown += 1
        let head: Bytes = [0x11, 0x87, 0x23, 0x49, 0xAE, 0x11, 0, 0, 0, 0, 0x10, 0x40, 0x02, 0x0F, 4, 0x14, 0, 0, 0, 12, 6, 6, 6, 3, 0, 0, 0, 0, 0, 0, 0, 0]
        let size = UInt32(Self.average.count)
        guard case .message(let answer) = DatabaseMessage.read(head + [0x11, 0, 0, 0x20, 3, 0x11, 0, 0, 0, 0, 0x11] + Bytes(size) + [0x14] + Bytes(size) + Self.average, at: 0)
        else { fatalError() }
        return Reply(messages: [answer], delay: 0.0127)
    }

    static func key(_ message: DatabaseMessage, _ opened: Bytes?) -> Bytes {
        message.withoutTransaction + (message.kind == DatabaseMessage.lines ? opened ?? [] : [])
    }

    private func toDeck(_ frame: Bytes) {
        let segment = TCPSegment(frame)!, player = player(segment.destinationPort)
        guard let line = lines[player] else { return } // The answer about the port.
        if segment.isSYN {
            line.deck.start(peer: segment, us: TCPSegment(line.syn)!, now: now)
            line.deck.owesAck = true
            return flush(player)
        }
        line.deck.receive(segment, now: now)
        line.fromDeck += line.deck.takeReceived()
        while !line.fromDeck.isEmpty {
            if line.fromDeck.starts(with: DatabaseMessage.greeting) { line.fromDeck.removeFirst(5); continue }
            guard case .message(let message) = DatabaseMessage.read(line.fromDeck, at: 0) else { break }
            line.fromDeck.removeFirst(message.bytes.count)
            XCTAssertEqual(message.transaction, asked?.transaction, "the deck got an answer that it didn't ask for")
            asked?.messages.append(message)
            guard message.isLast, let asked, let reply = replies[asked.wanted] else { continue }
            if asked.messages.map(\.withoutTransaction) != reply.messages.map(\.withoutTransaction) { wrong += 1 }
            waits.append(now - asked.since)
            self.asked = nil
            next()
        }
        flush(player)
    }

    private func flush(_ player: Int) {
        guard let line = lines[player] else { return }
        if line.syn.isEmpty { return }
        if deckIsReady(line) { line.deck.send(now: now).forEach(fromDeck) }
        if serverIsReady(line) { line.server.send(now: now).forEach { overLink($0, up: true) } }
    }
    private func deckIsReady(_ line: Line) -> Bool { line.deck.isStarted }
    private func serverIsReady(_ line: Line) -> Bool { line.server.isStarted }

    private var steps: ArraySlice<Step> = []

    /// The deck asks these, one after another. Returns how long that took.
    func ask(_ steps: [Step]) -> TimeInterval {
        self.steps = steps[...]
        let start = now
        next()
        var end = now
        while asked != nil || !self.steps.isEmpty || isPausing {
            run(until: now + 0.01)
            conversation.tick()
            lines.keys.forEach(flush)
            end = lastAnswer
            if now - start > 120 { XCTFail("the deck never got its answer"); break }
        }
        return end - start
    }

    private var isPausing = false, lastAnswer: TimeInterval = 0

    private func next() {
        lastAnswer = now
        guard let step = steps.popFirst() else { return }
        isPausing = true
        after(step.pause) { [unowned self] in
            isPausing = false
            transaction += 1
            let menu = "\(step.player) \(step.question.numbers.first ?? 0)"
            if step.question.kind != DatabaseMessage.lines { deckMenus[menu] = step.question.withoutTransaction }
            asked = (step, transaction, now, [], Self.key(step.question, deckMenus[menu]))
            lines[step.player]!.deck.queue += step.question.with(transaction)
            flush(step.player)
        }
    }
}

final class PrototypeDatabaseTests: XCTestCase {
    private struct Exchange {
        let player: Int, question: DatabaseMessage, asked: TimeInterval
        /// The question that opened the list, for lines.
        let opening: DatabaseMessage?
        var opened: Bytes? { opening?.withoutTransaction }
        var answered: TimeInterval = 0, messages: [DatabaseMessage] = [], isCancelled = false
    }

    /// Every question in the recording and its answer.
    private func exchanges() throws -> (all: [Exchange], frames: Int) {
        var ends: [[UInt16]: UInt32] = [:], data: [[UInt16]: Bytes] = [:], open: [[UInt32]: Int] = [:], menus: [[UInt32]: DatabaseMessage] = [:]
        var found: [Exchange] = [], players: [UInt16: Int] = [:], checked = 0
        for (time, frame) in try Recording.frames() {
            guard let segment = TCPSegment(frame), segment.sourcePort != 12523, segment.destinationPort != 12523 else { continue }
            let key = [segment.sourcePort, segment.destinationPort], start = 14 + Int(frame[14] & 15) * 4
            // What we work out for a checksum is what a deck or rekordbox did, except where the network card does it.
            if TCPSegment.checksum(Bytes(frame[start ..< 14 + Int(frame.uint16(at: 16)!)]), segment.source, segment.destination) == 0 { checked += 1 }
            if segment.isSYN { (ends[key], data[key]) = (segment.sequence &+ 1, []); continue }
            guard let end = ends[key], case let known = Int(Int32(bitPattern: end &- segment.sequence)), known >= 0, known < segment.payload.count else { continue }
            data[key]! += segment.payload[known...]
            ends[key] = end &+ UInt32(segment.payload.count - known)
            while !data[key]!.isEmpty {
                if data[key]!.starts(with: DatabaseMessage.greeting) { data[key]!.removeFirst(5); continue }
                guard case .message(let message) = DatabaseMessage.read(data[key]!, at: 0) else { break }
                data[key]!.removeFirst(message.bytes.count)
                let isAnswer = message.kind >= 0x4000, port = isAnswer ? key[1] : key[0], id = [UInt32(port), message.transaction]
                if isAnswer {
                    guard let index = open[id] else { continue }
                    found[index].messages.append(message)
                    found[index].answered = time
                    if message.isLast { open[id] = nil }
                } else if message.kind == DatabaseMessage.cancel {
                    if let index = open[id] { found[index].isCancelled = true }
                } else {
                    let menu = [UInt32(port), message.numbers.first ?? 0]
                    if players[port] == nil, !message.numbers.isEmpty { players[port] = Int(message.kind == 0 ? message.numbers[0] : message.numbers[0] >> 24) }
                    if message.kind != DatabaseMessage.lines { menus[menu] = message }
                    guard let player = players[port] else { continue } // Its first says which player it is.
                    open[id] = found.count
                    found.append(Exchange(player: player, question: message, asked: time, opening: menus[menu]))
                }
            }
        }
        return (found.filter { $0.messages.last?.isLast == true }, checked)
    }

    private func simulation(_ all: [Exchange], _ database: PrototypeDatabaseAhead?) -> DatabaseSimulation {
        let simulation = DatabaseSimulation(database, players: Array(Set(all.map(\.player))).sorted())
        for exchange in all where simulation.replies[DatabaseSimulation.key(exchange.question, exchange.opened)] == nil {
            simulation.replies[DatabaseSimulation.key(exchange.question, exchange.opened)]
                = .init(messages: exchange.messages, delay: max(0.001, exchange.answered - exchange.asked - 0.036))
        }
        return simulation
    }

    /// One after another, with the deck's own pauses between them.
    private func steps(_ exchanges: [Exchange]) -> [DatabaseSimulation.Step] {
        var last = exchanges.first?.asked ?? 0
        return exchanges.map { exchange in
            defer { last = exchange.answered }
            return .init(player: exchange.player, question: exchange.question, pause: min(max(0, exchange.asked - last), 0.2))
        }
    }

    private func loads(_ all: [Exchange]) -> [[Exchange]] {
        var loads: [[Exchange]] = []
        for exchange in all where exchange.question.kind == DatabaseMessage.trackDetails {
            let track = exchange.question.numbers.last!
            if let first = loads.last?.first, first.question.numbers.last == track, exchange.asked - first.asked < 5 { continue }
            // Until it has asked for the details for the last time, which is when it opens the file.
            let end = all.filter { $0.question.kind == DatabaseMessage.lines && $0.opened == exchange.question.withoutTransaction
                && $0.asked - exchange.asked < 2 && $0.asked >= exchange.asked }.map(\.asked).max() ?? exchange.asked
            loads.append(all.filter { exchange.asked ... end ~= $0.asked && !$0.isCancelled })
        }
        return loads
    }

    func testLoads() throws {
        let (all, checked) = try exchanges()
        print("\(all.count) questions in the recording, \(checked) checksums as we'd make them")
        for (label, upload, loss) in [("10 Mbit/s", 1_250_000.0, 0.0), ("2 Mbit/s", 250_000, 0), ("10 Mbit/s, 1% lost", 1_250_000, 0.01)] {
            var lines: [String] = [], times: [[TimeInterval]] = [[], []], bytes: [Int] = []
            for (index, database) in [nil, PrototypeDatabaseAhead()].enumerated() {
                let session = simulation(all, database)
                (session.upload, session.loss) = (upload, loss)
                for load in loads(all) {
                    times[index].append(session.ask(steps(load)))
                    session.run(until: session.now + 12)
                }
                XCTAssertEqual(session.wrong, 0)
                bytes.append(session.bytesOverLink)
                if let database { lines.append("  answered \(database.answeredHere) of \(database.asked) here") }
            }
            print("LOADS, \(label), \(bytes[0] / 1000) and \(bytes[1] / 1000) KB over the link")
            for (now, ahead) in zip(times[0], times[1]) { print(String(format: "  now %.2f s  ahead %.2f s", now, ahead)) }
            lines.forEach { print($0) }
        }
    }

    func testArtwork() throws {
        let (all, _) = try exchanges()
        // What it asked while the lists scrolled, without what it gave up on. It opens a list first, if that was before this.
        let answered = Set(all.map { DatabaseSimulation.key($0.question, $0.opened) })
        var browsing: [Exchange] = [], open: [[UInt32]: Bytes] = [:]
        for exchange in all where 776 ... 812 ~= exchange.asked - (all[0].asked - 731.3) && !exchange.isCancelled {
            let menu = [UInt32(exchange.player), exchange.question.numbers.first ?? 0]
            if exchange.question.kind == DatabaseMessage.lines, open[menu] != exchange.opened {
                guard let opening = exchange.opening, answered.contains(opening.withoutTransaction) else { continue }
                browsing.append(all.first { $0.question.withoutTransaction == opening.withoutTransaction }!)
                open[menu] = opening.withoutTransaction
            }
            if exchange.question.kind != DatabaseMessage.lines { open[menu] = exchange.question.withoutTransaction }
            browsing.append(exchange)
        }
        for (label, upload) in [("10 Mbit/s", 1_250_000.0), ("2 Mbit/s", 250_000)] {
            for isOn in [false, true] {
                let database = isOn ? PrototypeDatabaseAhead() : nil, session = simulation(all, database)
                session.upload = upload
                let start = session.waits.count, took = session.ask(steps(browsing))
                XCTAssertEqual(session.wrong, 0)
                let waits = zip(browsing, session.waits[start...]), pictures = waits.filter { $0.0.question.kind == DatabaseMessage.artwork }.map(\.1).sorted()
                let rest = waits.filter { $0.0.question.kind != DatabaseMessage.artwork }.map(\.1).sorted()
                print(String(format: "BROWSING, %@, %@: %d questions in %.1f s. Artwork: %d, waited %.1f s, median %.0f ms, longest %.0f ms, %d at once here. "
                        + "Others: %d, median %.0f ms, longest %.0f ms. %d KB over the link, %d pictures never asked for", label, isOn ? "ahead" : "now",
                    browsing.count, took, pictures.count, pictures.reduce(0, +), pictures[pictures.count / 2] * 1000, pictures.last! * 1000,
                    pictures.filter { $0 < 0.005 }.count, rest.count, rest[rest.count / 2] * 1000, rest.last! * 1000, session.bytesOverLink / 1000, session.unknown))
            }
        }
    }
}
