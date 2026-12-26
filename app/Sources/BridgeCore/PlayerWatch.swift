import Foundation

/// Follows what each player has loaded and is playing.
///
/// Decks tell rekordbox several times a second. They only give the track's
/// number, so its title comes from rekordbox's answers when a deck browses or
/// loads. Use it on a side's `state` queue.
struct PlayerWatch {
    /// Each rekordbox numbers its tracks separately.
    struct TrackID: Hashable {
        let server: IPv4
        let number: UInt32
    }

    private struct Seen {
        var status: PlayerStatus
        let time: TimeInterval
    }

    private struct Track {
        var title: String
        var artist: String?
    }

    private var players: [Int: Seen] = [:]
    private var tracks: [TrackID: Track] = [:]
    /// Which address each device number of a rekordbox belongs to.
    private var servers: [Int: IPv4] = [:]
    /// Every rekordbox we've heard from.
    private var known: Set<IPv4> = []
    private var streams = DatabaseStreams()
    /// The track that each answer is about, so its artist can be added.
    private var subjects: [DatabaseStreams.Answer: TrackID] = [:]

    mutating func fromDeck(_ frame: Bytes, now: TimeInterval) {
        guard let udp = UDPPacket(frame), let status = PlayerStatus(udp) else { return }
        players[status.number] = Seen(status: status, time: now)
    }

    mutating func fromRekordbox(_ frame: Bytes) {
        if let number = ProLink.number(frame), let udp = UDPPacket(frame) {
            if let old = servers.updateValue(udp.source, forKey: number), old != udp.source { known.remove(old) }
            known.insert(udp.source)
        }
        guard let server = IPv4(frame.bytes(at: 26, count: 4)) else { return }
        for item in streams.items(in: frame) {
            known.insert(server)
            let id = TrackID(server: server, number: item.id)
            // The low byte is what the item is, and the next what its second text is. CDJ-3000s get more above those.
            switch (item.kind & 0xFF, item.kind >> 8 & 0xFF) {
            case (0x04, let second):
                if tracks.count > 5000 { tracks = tracks.filter { id, _ in players.values.contains { $0.status.track == id.number } } }
                if subjects.count > 100 { subjects = [:] }
                subjects[item.answer] = id
                guard !item.text.isEmpty else { break } // Sometimes it leaves out a title it gave before.
                tracks[id, default: Track(title: "")].title = item.text
                if second == 0x07, !item.secondText.isEmpty { tracks[id]?.artist = item.secondText }
            case (0x07, 0):
                if let track = subjects[item.answer], !item.text.isEmpty { tracks[track]?.artist = item.text }
            default:
                break
            }
        }
    }

    /// What a player has loaded, if it's from rekordbox. With several of them, it
    /// takes a keep-alive to know which one, for up to 2 seconds.
    func track(on player: Int) -> TrackID? {
        guard let status = players[player]?.status, status.isFromRekordbox, status.track != 0,
              let server = servers[status.source] ?? (known.count == 1 ? known.first : nil) else { return nil }
        return TrackID(server: server, number: status.track)
    }

    /// Players that have a track, in order.
    func current(now: TimeInterval) -> [BridgeStatus.Player] {
        players.values.filter { now - $0.time <= BridgeSide.deviceTimeout && $0.status.track != 0 }
            .map(\.status).sorted { $0.number < $1.number }
            .map { status in
                let track = track(on: status.number).flatMap { tracks[$0] }
                return BridgeStatus.Player(number: status.number, track: status.track, isFromRekordbox: status.isFromRekordbox,
                                           title: track?.title, artist: track?.artist, bpm: status.bpm,
                                           isPlaying: status.isPlaying, isOnAir: status.isOnAir,
                                           source: status.source)
            }
    }
}

/// What a player says about itself.
struct PlayerStatus {
    let number: Int
    /// Zero if nothing is loaded.
    let track: UInt32
    let isFromRekordbox: Bool
    /// The device number of whatever has the track.
    let source: Int
    let isPlaying: Bool
    /// Whether the mixer lets it be heard. Always false with mixers that don't say.
    let isOnAir: Bool
    /// With the tempo slider taken into account.
    let bpm: Double?

    init?(_ udp: UDPPacket) {
        let data = udp.payload
        guard udp.destinationPort == 50002, data.starts(with: ProLink.magic + [0x0A]), data.count > 0x9E,
              let track = data.uint32(at: 0x2C), let pitch = data.uint32(at: 0x8C), let bpm = data.uint16(at: 0x92) else { return nil }
        number = Int(data[0x21])
        self.track = track
        isFromRekordbox = data[0x29] == 4
        source = Int(data[0x28])
        // Players from before the nexus series send shorter packets without flags, only what they're doing.
        let hasFlags = data.count >= 0xD4 && data[0x89] != 0, isPlayingOrLooping = [3, 4].contains(data[0x7B])
        isPlaying = hasFlags ? data[0x89] & 0x40 != 0 : isPlayingOrLooping
        isOnAir = data[0x89] & 0x08 != 0
        self.bpm = bpm == .max || pitch == 0 ? nil : Double(bpm) / 100 * Double(pitch) / 0x100000
    }
}

/// Picks the lines of text out of rekordbox's database answers, which travel
/// over TCP. The port isn't always the same, so it goes by how they start.
struct DatabaseStreams {
    struct Answer: Hashable {
        fileprivate let stream: Bytes
        let transaction: UInt32
    }

    struct Item {
        /// The kind whose text is where a track's file is.
        static let path: UInt32 = 0

        let answer: Answer
        let kind: UInt32
        let id: UInt32
        let text: String
        let secondText: String

        /// A CDJ-3000 is said to put something else in the upper half.
        var isPath: Bool { kind & 0xFFFF == Self.path }
    }

    private struct Stream {
        var next: UInt32
        var data: Bytes
    }

    private static let magic: Bytes = [0x11, 0x87, 0x23, 0x49, 0xAE]
    private static let menuItem: UInt16 = 0x4101
    private static let mostData = 1 << 20

    private var streams: [Bytes: Stream] = [:]

    mutating func items(in frame: Bytes) -> [Item] {
        guard frame.etherType == EtherType.ipv4, frame.count > 54, frame[23] == 6,
              let fragment = frame.uint16(at: 20), fragment & 0x3FFF == 0, let length = frame.uint16(at: 16) else { return [] }
        let tcp = 14 + Int(frame[14] & 0x0F) * 4, end = min(14 + Int(length), frame.count)
        guard tcp + 13 <= end, let sequence = frame.uint32(at: tcp + 4), let ports = frame.bytes(at: tcp, count: 4) else { return [] }
        let start = tcp + Int(frame[tcp + 12] >> 4) * 4
        guard start < end else { return [] }
        var body = Bytes(frame[start ..< end])
        let key = Bytes(frame[26 ..< 34]) + ports
        var stream: Stream
        if let known = streams[key], case let ahead = Int32(bitPattern: sequence &- known.next), abs(Int(ahead)) < Self.mostData {
            stream = known
            if ahead < 0 { // Sent again. Part of it may be new.
                guard body.count > -Int(ahead) else { return [] }
                body.removeFirst(-Int(ahead))
            } else if ahead > 0 { // Something got lost, so pick it up at the next message.
                stream.data = []
                stream.next = sequence
            }
        } else {
            guard body.starts(with: Self.magic) else { return [] } // Not the database, or not from the start.
            if streams.count > 50 { streams = [:] }
            stream = Stream(next: sequence, data: [])
        }
        stream.next &+= UInt32(body.count)
        stream.data += body

        var items: [Item] = [], position = 0
        reading: while true {
            guard let found = Self.find(in: stream.data, from: position) else {
                position = max(position, stream.data.count - Self.magic.count + 1)
                break
            }
            position = found
            switch Self.parse(stream.data, at: position) {
            case .incomplete:
                break reading
            case .broken:
                position += Self.magic.count
            case .message(let transaction, let kind, let values, let end):
                position = end
                if kind == Self.menuItem, let item = Self.item(values, Answer(stream: key, transaction: transaction)) { items.append(item) }
            }
        }
        stream.data.removeFirst(min(position, stream.data.count))
        if stream.data.count > Self.mostData { stream.data = [] }
        streams[key] = stream
        return items
    }

    private static func find(in data: Bytes, from start: Int) -> Int? {
        guard data.count >= start + magic.count else { return nil }
        return (start ... data.count - magic.count).first { data[$0] == magic[0] && data[$0 ..< $0 + magic.count].elementsEqual(magic) }
    }

    private enum Value {
        case number(UInt32), text(String), data
    }

    private enum Parsed {
        case message(transaction: UInt32, kind: UInt16, values: [Value], end: Int)
        case incomplete, broken
    }

    /// Each field starts with a byte for its type.
    private static func parse(_ data: Bytes, at start: Int) -> Parsed {
        var position = start + magic.count
        // Transaction, message type, number of values, then a 12-byte list of their types.
        guard let head = data.bytes(at: position, count: 27) else { return .incomplete }
        guard head[0] == 0x11, head[5] == 0x10, head[8] == 0x0F, head[10] == 0x14, head.uint32(at: 11) == 12, head[9] <= 12,
              let transaction = head.uint32(at: 1), let kind = head.uint16(at: 6) else { return .broken }
        position += 27
        var values: [Value] = []
        for index in 0 ..< Int(head[9]) {
            let isBlob = head[15 + index] == 3
            guard position < data.count else { return isBlob && index == Int(head[9]) - 1
                ? .message(transaction: transaction, kind: kind, values: values + [.data], end: position) : .incomplete }
            switch data[position] {
            case _ where isBlob && data[position] != 0x14: // An empty one is left out.
                values.append(.data)
                continue
            case 0x0F:
                guard position + 2 <= data.count else { return .incomplete }
                values.append(.number(UInt32(data[position + 1])))
                position += 2
            case 0x10:
                guard let number = data.uint16(at: position + 1) else { return .incomplete }
                values.append(.number(UInt32(number)))
                position += 3
            case 0x11:
                guard let number = data.uint32(at: position + 1) else { return .incomplete }
                values.append(.number(number))
                position += 5
            case let type where type == 0x14 || type == 0x26:
                guard let count = data.uint32(at: position + 1) else { return .incomplete }
                let length = Int(count) * (type == 0x26 ? 2 : 1)
                guard length <= mostData else { return .broken }
                guard let bytes = data.bytes(at: position + 5, count: length) else { return .incomplete }
                values.append(type == 0x26 ? .text(text(bytes)) : .data)
                position += 5 + length
            default:
                return .broken
            }
        }
        return .message(transaction: transaction, kind: kind, values: values, end: position)
    }

    private static func text(_ bytes: Bytes) -> String {
        let units = stride(from: 0, to: bytes.count - 1, by: 2).map { UInt16(bytes[$0]) << 8 | UInt16(bytes[$0 + 1]) }
        return String(decoding: units.prefix { $0 != 0 }, as: UTF16.self).withoutControlCharacters
    }

    private static func item(_ values: [Value], _ answer: Answer) -> Item? {
        guard values.count >= 7, case .number(let id) = values[1], case .text(let text) = values[3],
              case .text(let second) = values[5], case .number(let kind) = values[6] else { return nil }
        return Item(answer: answer, kind: kind, id: id, text: text, secondText: second)
    }
}

extension String {
    /// Safe to show, for names that come from the network.
    var withoutControlCharacters: String {
        String(String.UnicodeScalarView(unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
    }
}
