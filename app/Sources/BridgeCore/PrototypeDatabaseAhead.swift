import Foundation

// PROTOTYPE. Throwaway code that answers one question: can the bridge answer the decks' database questions
// itself, and how much sooner does a track load and artwork show? Not for main. See docs/prototype-database.md.

/// Sits in the decks' TCP connections to rekordbox's database, on the Mac by the decks.
///
/// The handshake goes through, so that both ends keep their own numbers. After it, this ends the deck's connection
/// here in rekordbox's place, and rekordbox's in the deck's place, and passes whole messages between them. That
/// lets it ask rekordbox for more than the deck did, and answer from what is already here.
///
/// - Loading: every load asks the same questions about another track. So it remembers those of the last load, and
///   once a deck asks the first one about a new track, asks all the others at once.
/// - Browsing: a list of tracks says which artwork goes with each, so it asks for that before the deck does.
///
/// Not thread-safe; use it on a side's `state` queue.
final class PrototypeDatabaseAhead {
    var toDeck: (Bytes) -> Void = { _ in }
    var toRekordbox: (Bytes) -> Void = { _ in }
    /// What to try, for comparing.
    var loadsAhead = true, artworkAhead = true
    /// How much artwork to ask for at once. The deck's own questions wait behind it.
    static let artworkAtOnce = 3
    /// How long answers about a track are good for. Long enough for one load, and too short for an edit in rekordbox.
    static let freshness: TimeInterval = 10

    private(set) var asked = 0, answeredHere = 0, askedAhead = 0, unused = 0
    private var reported = 0

    private struct Flow: Hashable { let deck: IPv4, deckPort: UInt16, server: IPv4, serverPort: UInt16 }
    private var connections: [Flow: Connection] = [:]
    /// Which port each rekordbox's database is on. Decks ask port 12523 for it.
    private var ports: Set<[UInt32]> = []
    private var artwork: [IPv4: [UInt32: Answer]] = [:]
    /// What the last load asked, by deck.
    private var routines: [IPv4: Routine] = [:]

    // MARK: - Frames

    func fromDeck(_ frame: Bytes, now: TimeInterval) {
        guard let segment = TCPSegment(frame) else { return toRekordbox(frame) }
        let flow = Flow(deck: segment.source, deckPort: segment.sourcePort, server: segment.destination, serverPort: segment.destinationPort)
        if segment.isSYN {
            guard ports.contains([flow.server.value, UInt32(flow.serverPort)]) else { return toRekordbox(frame) }
            if let known = connections[flow], known.isOpen, known.syn.sequence == segment.sequence { return toDeck(known.synAnswer) }
            connections[flow] = Connection(flow.server, flow.deck, segment)
            return toRekordbox(frame)
        }
        guard let connection = connections[flow], connection.isOpen else { return toRekordbox(frame) } // From before we started.
        connection.deck.receive(segment, now: now)
        read(connection, now: now)
        flush(connection, now: now)
    }

    func fromRekordbox(_ frame: Bytes, now: TimeInterval) {
        guard let segment = TCPSegment(frame) else { return toDeck(frame) }
        if segment.sourcePort == 12523, segment.payload.count == 2, let port = segment.payload.uint16(at: 0), port != .max {
            ports.insert([segment.source.value, UInt32(port)])
        }
        let flow = Flow(deck: segment.destination, deckPort: segment.destinationPort, server: segment.source, serverPort: segment.sourcePort)
        guard let connection = connections[flow] else { return toDeck(frame) }
        if segment.isSYN {
            if !connection.isOpen { connection.open(segment, frame, now: now) }
            return toDeck(frame)
        }
        guard connection.isOpen else { return toDeck(frame) }
        connection.server.receive(segment, now: now)
        read(connection, now: now)
        flush(connection, now: now)
    }

    /// Call often.
    func tick(now: TimeInterval) {
        for (flow, connection) in connections where connection.isOpen {
            flush(connection, now: now)
            if connection.isOver { connections[flow] = nil }
        }
    }

    func report() -> String? {
        guard asked != reported else { return nil }
        reported = asked
        return "PROTOTYPE database: answered \(answeredHere) of \(asked) questions, asked \(askedAhead) ahead, \(connections.count) connections"
    }

    private func flush(_ connection: Connection, now: TimeInterval) {
        connection.deck.send(now: now).forEach(toDeck)
        connection.server.send(now: now).forEach(toRekordbox)
    }

    // MARK: - Messages

    /// One answer can take several messages.
    private final class Answer {
        var messages: [DatabaseMessage] = []
        var isWhole = false
        var since: TimeInterval = 0
        var wasUsed = false
        /// The deck's questions that wait for it.
        var waiting: [(connection: Connection, transaction: UInt32)] = []
    }

    /// What a load asks, with the track's and the player's numbers left open.
    private struct Routine {
        struct Question: Hashable {
            /// The player whose connection it goes over, or nil for the one that loads.
            let player: UInt8?
            let kind: UInt16
            let isAboutTrack: Bool
            let template: Bytes
        }
        var questions: [Question] = []
        var track: UInt32
        var player: UInt8
        var since: TimeInterval
        var isLearned = false
    }

    private final class Connection {
        let server: TCPEnd, deck: TCPEnd
        let serverIP: IPv4, deckIP: IPv4, syn: TCPSegment
        var synAnswer: Bytes = [], isOpen = false
        var player: UInt8?
        var fromDeck: Bytes = [], fromServer: Bytes = []
        /// Something isn't as expected, so only pass on what comes.
        var isPlain = false
        /// A list has to be opened before its lines can be asked for. Which one the deck means by each menu, and
        /// which one rekordbox has open there.
        var deckMenu: [UInt32: DatabaseMessage] = [:], serverMenu: [UInt32: Bytes] = [:]
        /// What we asked, by our own transaction. Nil is for answers that nobody needs.
        var ours: [UInt32: Answer?] = [:]
        /// What the deck asked, and rekordbox will answer.
        var theirs: [UInt32: DatabaseMessage] = [:]
        var answers: [Bytes: Answer] = [:]
        var wanted: [UInt32] = [], artworkUnderWay = 0
        var transaction: UInt32 = 0x7000_0000

        init(_ serverIP: IPv4, _ deckIP: IPv4, _ syn: TCPSegment) {
            (self.serverIP, self.deckIP, self.syn) = (serverIP, deckIP, syn)
            (server, deck) = (TCPEnd(), TCPEnd())
        }

        func open(_ answer: TCPSegment, _ frame: Bytes, now: TimeInterval) {
            (synAnswer, isOpen) = (frame, true)
            deck.start(peer: syn, us: answer, now: now)
            server.start(peer: answer, us: syn, now: now)
            server.owesAck = true // The deck's own only gets as far as here.
        }

        var isOver: Bool { deck.isOver && server.isOver }
    }

    private func read(_ connection: Connection, now: TimeInterval) {
        connection.fromDeck += connection.deck.takeReceived()
        connection.fromServer += connection.server.takeReceived()
        take(&connection.fromDeck, connection, connection.server) { [unowned self] in question($0, connection, now: now) }
        take(&connection.fromServer, connection, connection.deck) { [unowned self] in answer($0, connection, now: now) }
        // Each end hears that the other has finished, or gave up.
        if connection.deck.hasFinished { connection.server.finish() }
        if connection.server.hasFinished { connection.deck.finish() }
        if connection.deck.isReset { connection.server.reset() }
        if connection.server.isReset { connection.deck.reset() }
    }

    private func take(_ data: inout Bytes, _ connection: Connection, _ other: TCPEnd, _ handle: (DatabaseMessage) -> Void) {
        var start = 0
        while start < data.count, !connection.isPlain {
            if data[start...].starts(with: DatabaseMessage.greeting) { // Each side starts with this.
                other.queue += DatabaseMessage.greeting
                start += DatabaseMessage.greeting.count
                continue
            }
            switch DatabaseMessage.read(data, at: start) {
            case .incomplete:
                data.removeFirst(start)
                return
            case .broken:
                Log.write("PROTOTYPE database: can't read a message, so only passing them on")
                connection.isPlain = true
            case .message(let message):
                start += message.bytes.count
                handle(message)
            }
        }
        if connection.isPlain { other.queue += data[start...] }
        data = []
    }

    private func question(_ message: DatabaseMessage, _ connection: Connection, now: TimeInterval) {
        if message.kind == DatabaseMessage.cancel {
            // Without an answer yet, so rekordbox should stop, or we should forget about it.
            if connection.theirs[message.transaction] != nil { connection.server.queue += message.bytes }
            for answer in connection.answers.values { answer.waiting.removeAll { $0.transaction == message.transaction } }
            artwork[connection.serverIP]?.values.forEach { answer in
                answer.waiting.removeAll { $0.connection === connection && $0.transaction == message.transaction }
            }
            return
        }
        asked += 1
        let menu = message.numbers.first ?? 0
        if message.numbers.count > 0, connection.player == nil { connection.player = UInt8(truncatingIfNeeded: message.kind == 0 ? menu : menu >> 24) } // The first question is who it is.
        if message.kind == DatabaseMessage.trackDetails, let track = message.numbers.last { startLoad(track, connection, message, now: now) }
        learn(message, connection, now: now)
        if message.kind != DatabaseMessage.lines { connection.deckMenu[menu] = message }

        let known = message.kind == DatabaseMessage.artwork ? artwork[connection.serverIP]?[message.numbers[1]]
            : connection.answers[key(message, connection.deckMenu[menu])].flatMap { !$0.isWhole || now - $0.since < Self.freshness ? $0 : nil }
        if let known {
            answeredHere += 1
            known.wasUsed = true
            if known.isWhole { send(known, message.transaction, connection) } else { known.waiting.append((connection, message.transaction)) }
            return
        }
        if message.kind == DatabaseMessage.artwork { connection.wanted.removeAll { $0 == message.numbers[1] } }
        if message.kind == DatabaseMessage.lines, let opened = connection.deckMenu[menu], connection.serverMenu[menu] != opened.withoutTransaction {
            ask(opened, connection, for: nil) // rekordbox has another list open here, because of us.
        }
        if message.kind != DatabaseMessage.lines { connection.serverMenu[menu] = message.withoutTransaction }
        connection.theirs[message.transaction] = message
        connection.server.queue += message.bytes
    }

    private func answer(_ message: DatabaseMessage, _ connection: Connection, now: TimeInterval) {
        if let ours = connection.ours[message.transaction] {
            if message.isLast { connection.ours[message.transaction] = nil }
            guard let ours else { return }
            ours.messages.append(message)
            guard message.isLast else { return }
            (ours.isWhole, ours.since) = (true, now)
            let waiting = ours.waiting
            ours.waiting = []
            for (other, transaction) in waiting {
                send(ours, transaction, other)
                if other !== connection { flush(other, now: now) }
            }
            if message.isArtwork {
                connection.artworkUnderWay -= 1
                fetchArtwork(connection)
            }
            return
        }
        connection.deck.queue += message.bytes
        if let question = connection.theirs[message.transaction] {
            if question.kind == DatabaseMessage.artwork, artworkAhead {
                let answer = Answer()
                (answer.messages, answer.isWhole, answer.since, answer.wasUsed) = ([message], true, now, true)
                artwork[connection.serverIP, default: [:]][question.numbers[1]] = answer
            }
            if message.isLast { connection.theirs[message.transaction] = nil }
        }
        if artworkAhead, let picture = message.listedArtwork, artwork[connection.serverIP]?[picture] == nil {
            connection.wanted.removeAll { $0 == picture }
            connection.wanted = connection.wanted.suffix(15) + [picture] // What scrolled away comes last, or not at all.
        }
        if message.kind == DatabaseMessage.endOfLines { fetchArtwork(connection) }
    }

    private func send(_ answer: Answer, _ transaction: UInt32, _ connection: Connection) {
        for message in answer.messages { connection.deck.queue += message.with(transaction) }
    }

    /// What makes a question the same as another. Lines depend on which list is open.
    private func key(_ message: DatabaseMessage, _ opened: DatabaseMessage?) -> Bytes {
        message.withoutTransaction + (message.kind == DatabaseMessage.lines ? opened?.withoutTransaction ?? [] : [])
    }

    private func ask(_ message: DatabaseMessage, _ connection: Connection, for answer: Answer?) {
        connection.transaction &+= 1
        connection.ours[connection.transaction] = .some(answer)
        if message.kind != DatabaseMessage.lines { connection.serverMenu[message.numbers.first ?? 0] = message.withoutTransaction }
        connection.server.queue += message.with(connection.transaction)
    }

    // MARK: - Artwork

    private func fetchArtwork(_ connection: Connection) {
        guard let player = connection.player else { return }
        while connection.artworkUnderWay < Self.artworkAtOnce, let picture = connection.wanted.popLast() {
            guard artwork[connection.serverIP]?[picture] == nil else { continue }
            let answer = Answer()
            artwork[connection.serverIP, default: [:]][picture] = answer
            askedAhead += 1
            connection.artworkUnderWay += 1
            ask(.artwork(picture, player: player), connection, for: answer)
        }
    }

    // MARK: - Loads

    private func startLoad(_ track: UInt32, _ connection: Connection, _ message: DatabaseMessage, now: TimeInterval) {
        guard loadsAhead, let player = connection.player else { return }
        let last = routines[connection.deckIP]
        if let last, last.track == track, last.player == player, now - last.since < 5 { return } // It asks more than once.
        if let last, last.questions.count > 5 { askAll(last.questions, track, player, connection, message, now: now) }
        routines[connection.deckIP] = Routine(questions: last?.questions ?? [], track: track, player: player, since: now)
    }

    private func askAll(_ questions: [Routine.Question], _ track: UInt32, _ player: UInt8, _ loading: Connection,
                        _ first: DatabaseMessage, now: TimeInterval) {
        var touched: [ObjectIdentifier: Connection] = [:]
        for connection in connections.values where connection.deckIP == loading.deckIP { connection.answers = [:] }
        var opened: [ObjectIdentifier: DatabaseMessage] = [:]
        for question in questions {
            guard let connection = question.player == nil ? loading : connections.values.first(where: {
                $0.isOpen && $0.deckIP == loading.deckIP && $0.serverIP == loading.serverIP && $0.player == question.player
            }), let message = DatabaseMessage(question.template, track: track, player: question.player ?? player) else { continue }
            if message.kind != DatabaseMessage.lines { opened[ObjectIdentifier(connection)] = message }
            let key = key(message, opened[ObjectIdentifier(connection)])
            guard connection.answers[key] == nil else { continue }
            let answer = Answer()
            connection.answers[key] = answer
            askedAhead += 1
            ask(message, connection, for: answer)
            touched[ObjectIdentifier(connection)] = connection
        }
        for connection in touched.values where connection !== loading { flush(connection, now: now) }
    }

    /// Remembers what a load asks, for the next one.
    private func learn(_ message: DatabaseMessage, _ connection: Connection, now: TimeInterval) {
        guard loadsAhead, var routine = routines[connection.deckIP], now - routine.since < 3, let player = connection.player else { return }
        let menu = message.numbers.first ?? 0
        let isAbout = message.numbers.dropFirst().contains(routine.track)
        guard isAbout || message.kind == DatabaseMessage.lines && connection.deckMenu[menu]?.numbers.dropFirst().contains(routine.track) == true,
              message.kind != DatabaseMessage.artwork else { return }
        let question = Routine.Question(player: player == routine.player ? nil : player, kind: message.kind, isAboutTrack: isAbout,
                                        template: message.template(track: routine.track))
        if !routine.isLearned { (routine.questions, routine.isLearned) = ([], true) }
        // Lines belong to the list before them, so the same ones can be needed more than once.
        routine.questions.append(question)
        routines[connection.deckIP] = routine
    }
}

/// One message between a deck and rekordbox's database.
struct DatabaseMessage {
    static let cancel: UInt16 = 0x0001, artwork: UInt16 = 0x2003, trackDetails: UInt16 = 0x2102, lines: UInt16 = 0x3000
    static let endOfLines: UInt16 = 0x4201
    static let greeting: Bytes = [0x11, 0, 0, 0, 1]
    private static let magic: Bytes = [0x11, 0x87, 0x23, 0x49, 0xAE]
    private static let marker: UInt32 = 0xFFFF_FFF7

    let bytes: Bytes
    let transaction: UInt32, kind: UInt16
    /// Only its numbers, in order, and where each one is.
    private(set) var numbers: [UInt32] = []
    private var places: [Int] = []

    enum Result { case message(DatabaseMessage), incomplete, broken }

    static func read(_ data: Bytes, at start: Int) -> Result {
        guard data.count >= start + 20 else { return .incomplete }
        guard data[start ..< start + 5].elementsEqual(magic), data[start + 5] == 0x11, data[start + 10] == 0x10,
              data[start + 13] == 0x0F, data[start + 15] == 0x14, let tagCount = data.uint32(at: start + 16), tagCount <= 64,
              Int(tagCount) >= Int(data[start + 14]) else { return .broken }
        var position = start + 20 + Int(tagCount), numbers: [UInt32] = [], places: [Int] = []
        guard data.count >= position else { return .incomplete }
        for index in 0 ..< Int(data[start + 14]) {
            if data[start + 20 + index] == 3, numbers.last == 0 { continue } // An empty one is left out.
            guard position < data.count else { return .incomplete }
            switch data[position] {
            case 0x0F, 0x10, 0x11:
                let size = 1 << Int(data[position] - 0x0F)
                guard let value = data.bytes(at: position + 1, count: size) else { return .incomplete }
                numbers.append(value.reduce(0) { $0 << 8 | UInt32($1) })
                places.append(position - start)
                position += 1 + size
            case 0x14, 0x26:
                guard let count = data.uint32(at: position + 1) else { return .incomplete }
                guard count < 1 << 24 else { return .broken }
                position += 5 + Int(count) * (data[position] == 0x26 ? 2 : 1)
                guard position <= data.count else { return .incomplete }
            default:
                return .broken
            }
        }
        return .message(DatabaseMessage(Bytes(data[start ..< position]), numbers, places))
    }

    private init(_ bytes: Bytes, _ numbers: [UInt32], _ places: [Int]) {
        (self.bytes, self.numbers, self.places) = (bytes, numbers, places)
        (transaction, kind) = (bytes.uint32(at: 6)!, bytes.uint16(at: 11)!)
    }

    /// Whether nothing more comes after this in the same answer.
    var isLast: Bool { ![0x4001, 0x4101].contains(kind) }
    var isArtwork: Bool { kind == 0x4002 && numbers.first == UInt32(Self.artwork) }
    /// The artwork of the track or album that this line of a list is about.
    var listedArtwork: UInt32? { kind == 0x4101 && numbers.count >= 7 && numbers[4] & 0xFF == 4 && numbers[6] != 0 ? numbers[6] : nil }

    var withoutTransaction: Bytes { Bytes(bytes.dropFirst(10)) }
    func with(_ transaction: UInt32) -> Bytes {
        var out = bytes
        out.overwrite(at: 6, with: Bytes(transaction))
        return out
    }

    func template(track: UInt32) -> Bytes {
        var out = bytes
        for (number, place) in zip(numbers, places) where number == track && bytes[place] == 0x11 { out.overwrite(at: place + 1, with: Bytes(Self.marker)) }
        return out
    }

    init?(_ template: Bytes, track: UInt32, player: UInt8) {
        guard case .message(let open) = Self.read(template, at: 0) else { return nil }
        var out = template
        for (index, (number, place)) in zip(open.numbers, open.places).enumerated() where open.bytes[place] == 0x11 {
            if index == 0 { out[place + 1] = player } else if number == Self.marker { out.overwrite(at: place + 1, with: Bytes(track)) }
        }
        guard case .message(let message) = Self.read(out, at: 0) else { return nil }
        self = message
    }

    /// As an XDJ-XZ asks for it.
    static func artwork(_ picture: UInt32, player: UInt8) -> DatabaseMessage {
        let head: Bytes = magic + [0x11, 0, 0, 0, 0, 0x10] + Bytes(artwork) + [0x0F, 3, 0x14, 0, 0, 0, 12, 6, 6, 6] + Bytes(repeating: 0, count: 9)
        guard case .message(let message) = read(head + [0x11, player, 8, 4, 1, 0x11] + Bytes(picture) + [0x11, 0, 0, 0, 0], at: 0) else { fatalError() }
        return message
    }
}

struct TCPSegment {
    static let fin: UInt8 = 1, syn: UInt8 = 2, rst: UInt8 = 4, push: UInt8 = 8, ack: UInt8 = 16

    let from: MAC, to: MAC, source: IPv4, destination: IPv4
    let sourcePort: UInt16, destinationPort: UInt16
    let sequence: UInt32, acknowledged: UInt32, flags: UInt8, window: UInt16
    let payload: Bytes
    private(set) var largest = 536, scale = 0, stamp: UInt32?

    var isSYN: Bool { flags & Self.syn != 0 }

    init?(_ frame: Bytes) {
        guard frame.etherType == EtherType.ipv4, frame.count >= 54, frame[23] == 6, let fragment = frame.uint16(at: 20), fragment & 0x3FFF == 0,
              let length = frame.uint16(at: 16), let source = frame.sourceIP, let destination = frame.destinationIP else { return nil }
        let tcp = 14 + Int(frame[14] & 0x0F) * 4, end = min(14 + Int(length), frame.count)
        guard tcp + 20 <= end, case let start = tcp + Int(frame[tcp + 12] >> 4) * 4, tcp + 20 <= start, start <= end else { return nil }
        (from, to, self.source, self.destination) = (frame.source!, frame.destination!, source, destination)
        (sourcePort, destinationPort) = (frame.uint16(at: tcp)!, frame.uint16(at: tcp + 2)!)
        (sequence, acknowledged) = (frame.uint32(at: tcp + 4)!, frame.uint32(at: tcp + 8)!)
        (flags, window) = (frame[tcp + 13], frame.uint16(at: tcp + 14)!)
        payload = Bytes(frame[start ..< end])
        var option = tcp + 20
        while option < start, frame[option] != 0 {
            if frame[option] == 1 { option += 1; continue }
            guard option + 1 < start, frame[option + 1] >= 2, option + Int(frame[option + 1]) <= start else { break }
            switch (frame[option], frame[option + 1]) {
            case (2, 4): largest = Int(frame.uint16(at: option + 2)!)
            case (3, 3): scale = Int(frame[option + 2])
            case (8, 10): stamp = frame.uint32(at: option + 2)
            default: break
            }
            option += Int(frame[option + 1])
        }
    }

    static func build(from: MAC, _ source: IPv4, _ sourcePort: UInt16, to: MAC, _ destination: IPv4, _ destinationPort: UInt16,
                      sequence: UInt32, acknowledged: UInt32, flags: UInt8, window: UInt16, options: Bytes = [], _ payload: Bytes = [], id: UInt16) -> Bytes {
        let size = 20 + options.count + payload.count
        var tcp = Bytes(sourcePort) + Bytes(destinationPort) + Bytes(sequence) + Bytes(acknowledged)
        tcp += [UInt8((20 + options.count) / 4) << 4, flags] + Bytes(window) + [0, 0, 0, 0] + options + payload
        tcp.overwrite(at: 16, with: Bytes(checksum(tcp, source, destination)))
        var ip: Bytes = [0x45, 0] + Bytes(UInt16(20 + size)) + Bytes(id) + [0x40, 0, 64, 6, 0, 0] + source.bytes + destination.bytes
        ip.overwrite(at: 10, with: Bytes(UDPPacket.checksum(ip)))
        return to.bytes + from.bytes + Bytes(EtherType.ipv4) + ip + tcp
    }

    /// Zero for one that already has the right checksum.
    static func checksum(_ tcp: Bytes, _ source: IPv4, _ destination: IPv4) -> UInt16 {
        UDPPacket.checksum((source.bytes + destination.bytes + [0, 6] + Bytes(UInt16(tcp.count)) + tcp).padded(to: 12 + (tcp.count + 1) & ~1))
    }
}

/// Our end of a TCP connection, in the place of the host that `peer` thinks it's talking to.
///
/// Only what this needs: no congestion control, because one side is a cable and the other only gets short questions.
final class TCPEnd {
    private var peer: TCPSegment!, us: TCPSegment!
    var isStarted: Bool { peer != nil }
    /// What still has to be sent or acknowledged, from `unacknowledged` on.
    var queue: Bytes = []
    private var unacknowledged: UInt32 = 0, next: UInt32 = 0, expected: UInt32 = 0
    private var window = 0, stamp: UInt32 = 0, started: TimeInterval = 0
    private var early: [UInt32: Bytes] = [:], received: Bytes = []
    var owesAck = false
    private var isFinishing = false, sentFinish = false, finishAcknowledged = false
    private(set) var hasFinished = false, isReset = false
    private var needsReset = false, wasReset = false
    private var deadline: TimeInterval?, wait: TimeInterval = 0.25
    private(set) var resent = 0
    private var packetID = UInt16.random(in: 0 ... .max)

    var isOver: Bool { wasReset || isReset || hasFinished && finishAcknowledged }

    /// - Parameters: The SYNs that both sent.
    func start(peer: TCPSegment, us: TCPSegment, now: TimeInterval) {
        (self.peer, self.us, started) = (peer, us, now)
        (unacknowledged, next, expected) = (us.sequence &+ 1, us.sequence &+ 1, peer.sequence &+ 1)
        (window, stamp) = (Int(peer.window), peer.stamp ?? 0)
    }

    private static func distance(_ from: UInt32, _ to: UInt32) -> Int { Int(Int32(bitPattern: to &- from)) }

    func receive(_ segment: TCPSegment, now: TimeInterval) {
        if segment.flags & TCPSegment.rst != 0 {
            if segment.sequence == expected { isReset = true }
            return
        }
        if let new = segment.stamp, Self.distance(segment.sequence, expected) >= 0 { stamp = new }
        if segment.flags & TCPSegment.ack != 0 {
            window = Int(segment.window) << peer.scale
            let moved = Self.distance(unacknowledged, segment.acknowledged)
            if moved > 0, Self.distance(segment.acknowledged, next) >= 0 {
                if sentFinish, moved > queue.count { finishAcknowledged = true }
                queue.removeFirst(min(moved, queue.count))
                unacknowledged = segment.acknowledged
                (deadline, wait) = (unacknowledged == next ? nil : now + 0.25, 0.25)
            }
        }
        let isEnd = segment.flags & TCPSegment.fin != 0
        guard !segment.payload.isEmpty || isEnd else { return }
        owesAck = true
        if !segment.payload.isEmpty { early[segment.sequence] = segment.payload }
        while let (start, data) = early.first(where: { Self.distance($0.key, expected) >= 0 }) {
            early[start] = nil
            let known = Self.distance(start, expected)
            if known < data.count {
                received += data[known...]
                expected &+= UInt32(data.count - known)
            }
        }
        if isEnd, !hasFinished, segment.sequence &+ UInt32(segment.payload.count) == expected {
            expected &+= 1
            hasFinished = true
        }
    }

    func takeReceived() -> Bytes {
        defer { received = [] }
        return received
    }

    /// Once everything in the queue is sent.
    func finish() { isFinishing = true }
    func reset() { needsReset = !wasReset }

    func send(now: TimeInterval) -> [Bytes] {
        guard !wasReset, !isReset else { return [] }
        if needsReset {
            wasReset = true
            return [segment(at: next, TCPSegment.rst | TCPSegment.ack, [], now: now)]
        }
        if let due = deadline, now >= due { // Start again from what didn't arrive.
            resent += 1
            next = unacknowledged
            sentFinish = false
            wait = min(wait * 2, 4)
            deadline = nil
        }
        var out: [Bytes] = []
        let largest = min(peer.largest, 1460) - (us.stamp == nil ? 0 : 12)
        while case let sent = Self.distance(unacknowledged, next), sent < queue.count, sent < max(window, 1) {
            let data = Bytes(queue[sent ..< min(sent + largest, queue.count, max(window, 1))])
            out.append(segment(at: next, TCPSegment.ack | TCPSegment.push, data, now: now))
            next &+= UInt32(data.count)
        }
        if isFinishing, !sentFinish, !finishAcknowledged, Self.distance(unacknowledged, next) == queue.count {
            out.append(segment(at: next, TCPSegment.ack | TCPSegment.fin, [], now: now))
            next &+= 1
            sentFinish = true
        }
        if out.isEmpty, owesAck { out.append(segment(at: next, TCPSegment.ack, [], now: now)) }
        owesAck = false
        if deadline == nil, next != unacknowledged { deadline = now + wait }
        return out
    }

    private func segment(at sequence: UInt32, _ flags: UInt8, _ payload: Bytes, now: TimeInterval) -> Bytes {
        packetID &+= 1
        var options: Bytes = []
        if let first = us.stamp { // Both count milliseconds.
            options = [1, 1, 8, 10] + Bytes(first &+ UInt32((now - started) * 1000)) + Bytes(stamp)
        }
        return TCPSegment.build(from: us.from, us.source, us.sourcePort, to: peer.from, peer.source, peer.sourcePort, sequence: sequence,
                                acknowledged: expected, flags: flags, window: UInt16(65535 >> max(0, us.scale - 2)), options: options, payload, id: packetID)
    }
}
