import XCTest
@testable import BridgeCore

/// What players and rekordbox's database say.
enum DatabaseSample {
    static func status(_ number: UInt8, track: UInt32, slot: UInt8 = 4, flags: UInt8 = 0x40, state: UInt8 = 0, bpm: UInt16 = 12500,
                       pitch: UInt32 = 0x100000, size: Int = 0x11C) -> Bytes {
        var data = (ProLink.magic + [0x0A] as Bytes).padded(to: size)
        data[0x21] = number
        data[0x29] = slot
        data[0x7B] = state
        data[0x89] = flags
        data.overwrite(at: 0x2C, with: Bytes(track))
        data.overwrite(at: 0x8C, with: Bytes(pitch))
        data.overwrite(at: 0x92, with: Bytes(bpm))
        return UDPPacket.build(from: Sample.deck, NFSSample.deckIP, 40000, to: Sample.remote, NFSSample.serverIP, 50002, data)
    }

    static func item(_ transaction: UInt32, _ kind: UInt32, _ id: UInt32, _ text: String, _ second: String = "") -> Bytes {
        func number(_ value: UInt32) -> Bytes { [0x11] + Bytes(value) }
        func string(_ text: String) -> Bytes {
            [0x26] + Bytes(UInt32(text.utf16.count + 1)) + text.utf16.flatMap { Bytes($0) } + [0, 0]
        }
        return [0x11, 0x87, 0x23, 0x49, 0xAE] + number(transaction) + [0x10, 0x41, 0x01, 0x0F, 8, 0x14, 0, 0, 0, 12]
            + [6, 6, 6, 2, 6, 2, 6, 6, 0, 0, 0, 0] + number(1) + number(id) + number(0) + string(text) + number(0)
            + string(second) + number(kind) + number(0)
    }

    static func segment(_ data: Bytes, at sequence: UInt32) -> Bytes {
        let tcp = [0xC8, 0x57, 0xA3, 0xF7] + Bytes(sequence) + [0, 0, 0, 0, 0x50, 0x18, 0, 0, 0, 0, 0, 0] + data
        return Sample.deck.bytes + Sample.remote.bytes + [8, 0, 0x45, 0] + Bytes(UInt16(20 + tcp.count))
            + [0, 0, 0, 0, 64, 6, 0, 0] + NFSSample.serverIP.bytes + NFSSample.deckIP.bytes + tcp
    }
}

final class PlayerWatchTests: XCTestCase {
    private var watch = PlayerWatch(), sequence: UInt32 = 0

    override func setUp() { (watch, sequence) = (PlayerWatch(), .max - 50) } // Sequence numbers wrap around.

    private func answer(_ data: Bytes) {
        watch.fromRekordbox(DatabaseSample.segment(data, at: sequence))
        sequence &+= UInt32(data.count)
    }

    private func name(of track: UInt32) -> String? {
        watch.fromDeck(DatabaseSample.status(1, track: track), now: 0)
        return watch.current(now: 0).first?.name
    }

    func testPlayers() throws {
        answer(DatabaseSample.item(7, 0x04, 42, "Night 夜") + DatabaseSample.item(7, 0x07, 9, "Someone"))
        watch.fromDeck(DatabaseSample.status(2, track: 42, flags: 0x48, bpm: 13400, pitch: 0xF9000), now: 0)
        watch.fromDeck(DatabaseSample.status(1, track: 42, slot: 3, flags: 0, bpm: .max), now: 0) // The same number, on USB.
        watch.fromDeck(DatabaseSample.status(3, track: 0), now: 0)
        let players = watch.current(now: 1)
        XCTAssertEqual(players.map(\.number), [1, 2])
        XCTAssertEqual(players.map(\.name), ["Track not from rekordbox", "Someone – Night 夜"])
        XCTAssertEqual(players.map(\.isPlaying), [false, true])
        XCTAssertEqual(players.map(\.isOnAir), [false, true])
        XCTAssertNil(players[0].bpm)
        XCTAssertEqual(try XCTUnwrap(players[1].bpm), 130.3, accuracy: 0.05)
        XCTAssertEqual(watch.current(now: 11), []) // Switched off.
    }

    /// They have no flags, and only say what they're doing.
    func testPlayersFromBeforeNexus() {
        func isPlaying(_ state: UInt8, flags: UInt8 = 0, size: Int = 0xD0) -> Bool? {
            watch.fromDeck(DatabaseSample.status(1, track: 5, flags: flags, state: state, size: size), now: 0)
            return watch.current(now: 0).first?.isPlaying
        }
        XCTAssertEqual([3, 4, 5, 6, 9, 0x11].map { isPlaying($0) }, [true, true, false, false, false, false])
        XCTAssertEqual(isPlaying(3, size: 0x11C), true)
        XCTAssertEqual(isPlaying(3, flags: 0x84, size: 0x11C), false) // Newer ones know better.
    }

    func testCDJ3000sGetMoreInTheItemType() {
        answer(DatabaseSample.item(1, 0x0100_0004, 5, "Title") + DatabaseSample.item(1, 0x0100_0007, 6, "Artist"))
        answer(DatabaseSample.item(2, 0x0100_0704, 7, "Three", "Other"))
        XCTAssertEqual([5, 7].map(name), ["Artist – Title", "Other – Three"])
    }

    func testListsNameTracksToo() {
        answer(DatabaseSample.item(1, 0x04, 1, "One") + DatabaseSample.item(1, 0x04, 2, "Two"))
        answer(DatabaseSample.item(2, 0x0704, 3, "Three", "Artist"))
        answer(DatabaseSample.item(3, 0x07, 4, "Only an artist"))
        answer(DatabaseSample.item(4, 0x0D04, 1, "One", "128"))
        XCTAssertEqual([1, 2, 3, 4].map(name), ["One", "Two", "Artist – Three", "Unknown track"])
    }

    func testBlankTitleKeepsTheKnownOne() {
        answer(DatabaseSample.item(1, 0x04, 5, "Title") + DatabaseSample.item(1, 0x07, 6, "Artist"))
        answer(DatabaseSample.item(2, 0x04, 5, ""))
        XCTAssertEqual(name(of: 5), "Artist – Title")
    }

    func testMessagesSplitAnywhere() {
        let data = DatabaseSample.item(1, 0x04, 5, "Title") + DatabaseSample.item(1, 0x07, 6, "Artist")
        for cut in 5 ..< data.count {
            setUp()
            answer(Bytes(data[..<cut]))
            watch.fromRekordbox(DatabaseSample.segment(Bytes(data[..<cut]), at: .max - 50)) // Sent twice.
            answer(Bytes(data[cut...]))
            XCTAssertEqual(name(of: 5), "Artist – Title", "cut at \(cut)")
        }
    }

    func testPicksUpAgainAfterLoss() {
        let item = DatabaseSample.item(1, 0x04, 5, "Lost")
        answer(Bytes(item.prefix(60)))
        sequence &+= UInt32(item.count - 60)
        answer(DatabaseSample.item(2, 0x04, 6, "Found"))
        XCTAssertEqual([5, 6].map(name), ["Unknown track", "Found"])
    }

    func testMalformedFramesNeverCrash() {
        let real = [DatabaseSample.status(1, track: 5), DatabaseSample.segment(DatabaseSample.item(1, 0x04, 5, "Title", "x"), at: 0)]
        for frame in real {
            for size in 0 ... frame.count {
                watch.fromDeck(Bytes(frame[..<size]), now: 0)
                watch.fromRekordbox(Bytes(frame[..<size]))
            }
        }
        var random = SeededRandom(state: 11)
        for step in 0 ..< 20000 {
            var frame = real.randomElement(using: &random)!
            for _ in 0 ..< 3 { frame[Int.random(in: 0 ..< frame.count, using: &random)] = .random(in: 0 ... 255, using: &random) }
            watch.fromDeck(frame, now: Double(step))
            watch.fromRekordbox(frame)
            _ = watch.current(now: Double(step))
        }
    }

    func testNamesEveryTrackInTheRecording() throws {
        var played: Set<String> = []
        for (time, frame) in try Recording.frames() {
            guard frame.source.map({ $0.bytes[0] != 2 }) ?? false else { // It came from rekordbox.
                watch.fromRekordbox(frame)
                continue
            }
            watch.fromDeck(frame, now: time)
            for player in watch.current(now: time) where player.isPlaying && player.isFromRekordbox {
                played.insert(player.name)
            }
        }
        XCTAssertEqual(played.count, 3)
        XCTAssertFalse(played.contains("Unknown track"))
    }
}
