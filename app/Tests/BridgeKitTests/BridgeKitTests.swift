import BridgeCore
import Combine
import XCTest
@testable import BridgeKit

private let up = BridgeStatus.Link(ip: "1", up: true), off = BridgeStatus.Link(ip: "1", up: false)

final class SummaryTests: XCTestCase {
    private func summary(_ status: BridgeStatus, _ role: Role = .decks) -> Summary {
        Summary(phase: .running(status), settings: BridgeSettings(role: role, names: ["1": "studio-mac"]))
    }

    func testLinkedNamesTheDeckAndComputer() {
        let deck = BridgeStatus.Device(name: "XDJ-XZ", ip: "10.77.83.129", kind: .deck)
        XCTAssertEqual(summary(BridgeStatus(links: [up], devices: [deck])),
                       Summary(.ready, "Linked", "XDJ-XZ can play from studio-mac."))
    }

    func testProblemWinsOverConnectionState() {
        let status = BridgeStatus(waiting: true, problems: [.init(.noCable)])
        XCTAssertEqual(summary(status).title, "Plug in the decks")
    }

    func testFailedLoadSaysWhereToFixIt() {
        let status = BridgeStatus(links: [up], problems: [.init(.missingDrive, name: "Music SSD")])
        XCTAssertEqual(summary(status).title, "Connect Music SSD")
        XCTAssertTrue(summary(status).detail.contains("studio-mac"))
        XCTAssertTrue(summary(status, .rekordbox).detail.contains("this Mac"))
        let missing = summary(BridgeStatus(links: [up], problems: [.init(.missingFile, name: "Song.wav")]))
        XCTAssertEqual(missing.title, "Track not found")
        XCTAssertTrue(missing.detail.contains("Song.wav"))
        let blocked = summary(BridgeStatus(links: [up], problems: [.init(.blocked, name: "Downloads")]))
        XCTAssertEqual(blocked.title, "Can't open Downloads")
        XCTAssertFalse(blocked.detail.contains("macOS")) // rekordbox may be on Windows.
    }

    func testTwoComputersInWords() {
        let names = ["1": "ann-mac", "2": "ben-mac"], deck = BridgeStatus.Device(name: "XDJ-XZ", ip: "3", kind: .deck)
        func summary(_ first: BridgeStatus.Link, _ second: BridgeStatus.Link) -> Summary {
            Summary(phase: .running(BridgeStatus(links: [first, second], devices: [deck])),
                    settings: BridgeSettings(role: .decks, names: names))
        }
        let ann = BridgeStatus.Link(ip: "1", up: true, rtt: 12, loss: 0)
        XCTAssertEqual(summary(ann, .init(ip: "2", up: true)).detail, "XDJ-XZ can play from ann-mac and ben-mac.")
        XCTAssertEqual(summary(ann, .init(ip: "2", up: false, hasRekordbox: false)).detail,
                       "XDJ-XZ can play from ann-mac. Waiting for ben-mac.")
        XCTAssertEqual(summary(ann, .init(ip: "2", up: true, hasRekordbox: false)).detail,
                       "XDJ-XZ can play from ann-mac. Open rekordbox on ben-mac.")
        XCTAssertEqual(summary(ann, .init(ip: "2", up: false, isBridgingGap: true)),
                       Summary(.attention, "ben-mac dropped out", "Reconnecting. XDJ-XZ can still play from ann-mac."))
        let both = summary(.init(ip: "1", up: false, isBridgingGap: true), .init(ip: "2", up: false, isBridgingGap: true))
        XCTAssertEqual(both.title, "Connection dropped")
        XCTAssertEqual(both.detail, "Reconnecting to ann-mac and ben-mac.")
        XCTAssertEqual(summary(.init(ip: "1", up: false), .init(ip: "2", up: false)).title, "Looking for ann-mac and ben-mac…")
        let rows = LinkQuality([ann, .init(ip: "2", up: false)], names: names, routes: ["1": .direct]).rows
        XCTAssertEqual(rows, [.init(title: "ann-mac", value: "12 ms, no loss, direct"), .init(title: "ben-mac", value: "Not connected")])
    }

    /// The advice is about the computer with the problem, or all of them if that isn't known.
    func testProblemNamesItsComputer() {
        func detail(_ code: ProblemCode, _ computer: String?) -> String {
            let status = BridgeStatus(links: [up, .init(ip: "2", up: true)], problems: [.init(code, name: "SSD", computer: computer)])
            return Summary(phase: .running(status), settings: BridgeSettings(role: .decks, names: ["1": "ann-mac", "2": "ben-mac"])).detail
        }
        for code in [ProblemCode.missingDrive, .missingFile, .blocked, .version] {
            XCTAssertTrue(detail(code, "2").contains("ben-mac"), "\(code)")
            XCTAssertFalse(detail(code, "2").contains("ann-mac"), "\(code)")
            XCTAssertTrue(detail(code, nil).contains("ann-mac and ben-mac"), "\(code)")
        }
    }

    /// The decks' computer has an address, but the app doesn't know its name.
    func testDropoutOnTheRekordboxSide() {
        let gone = BridgeStatus(links: [.init(ip: "100.64.0.9", up: false, isBridgingGap: true)])
        XCTAssertEqual(Summary(phase: .running(gone), settings: BridgeSettings(role: .rekordbox)),
                       Summary(.attention, "Connection dropped", "Reconnecting to the other computer."))
    }

    func testReadsAPlaylistFromRekordbox() throws {
        let text = "\u{FEFF}#EXTM3U\r\n#EXTINF:210,An Artist - A Title, Part 2\r\n/Users/dj/Music/A Title.mp3\r\n"
            + "\r\n/Volumes/SSD/B.wav\r\n/Volumes/SSD/B.wav\r\nfile:///Music/C%20D.aiff\r\nE.mp3"
        XCTAssertEqual(try Playlist.tracks(in: text), [
            .init(path: "/Users/dj/Music/A Title.mp3", name: "An Artist - A Title, Part 2"),
            .init(path: "/Volumes/SSD/B.wav", name: "B"), .init(path: "/Music/C D.aiff", name: "C D"),
            .init(path: "E.mp3", name: "E"), // It'll show up as not found.
        ])
        XCTAssertEqual(try Playlist.tracks(in: "c:\\Music\\A.mp3\r\nfile:///C:/Music/A.mp3\nD:/Music/B.wav"),
                       [.init(path: "/C:/Music/A.mp3", name: "A"), .init(path: "/D:/Music/B.wav", name: "B")])
        for text in ["", "#EXTM3U\n", "relative.mp3"] { XCTAssertThrowsError(try Playlist.tracks(in: text)) }
    }

    func testPreparationInWords() {
        let playlist = Playlist(name: "Saturday", tracks: (1 ... 4).map { .init(path: "/\($0)", name: "\($0)") })
        func summary(_ preparation: BridgeStatus.Preparation?, up: Bool = true, ahead: Bool = true) -> PreparationSummary {
            PreparationSummary(playlist, readsAhead: ahead, status: BridgeStatus(links: [.init(ip: "1", up: up)], preparation: preparation))
        }
        XCTAssertEqual(PreparationSummary(playlist, readsAhead: true, status: nil).detail, "Connect to start.")
        XCTAssertTrue(summary(nil, ahead: false).detail.hasPrefix("Turn on Load tracks ahead"))
        XCTAssertEqual(summary(.init(total: 4, ready: 0, isWaiting: true)).detail, "Load any track from rekordbox on a deck to start.")
        XCTAssertEqual(summary(.init(total: 4, ready: 1, isDisconnected: true)).detail, "Waiting for the other computer.")
        let two = BridgeStatus(links: [up, .init(ip: "2", up: true)], preparation: .init(total: 4, ready: 1, isWaiting: true))
        XCTAssertEqual(PreparationSummary(playlist, readsAhead: true, status: two).detail,
                       "Load a track from each rekordbox computer on a deck, so both can be searched.")
        let half = summary(.init(total: 4, ready: 1, missing: ["/2"]))
        XCTAssertEqual(half.title, "1 of 4 tracks ready")
        XCTAssertEqual(half.progress, 0.5)
        XCTAssertNil(summary(.init(total: 4, ready: 1), up: false).progress)
        XCTAssertEqual(summary(.init(total: 4, ready: 4)).detail, "They load from this computer now.")
        XCTAssertEqual(summary(.init(total: 4, ready: 3, missing: ["/2"])).detail, "rekordbox couldn't open the rest.")
        XCTAssertTrue(summary(.init(total: 4, ready: 3, isFull: true)).detail.hasPrefix("There isn't room"))
        XCTAssertTrue(summary(.init(total: 4, ready: 3, hasDiskError: true)).detail.hasPrefix("This computer couldn't save"))
    }

    func testDropoutInWords() {
        let full = BridgeStatus.Player(number: 1, track: 1, title: "A", fetched: 1)
        let summaries = [[], [full]].map {
            Summary(phase: .running(BridgeStatus(links: [.init(ip: "1", up: false, isBridgingGap: true)], players: $0)),
                    settings: BridgeSettings(role: .decks, names: ["1": "studio-mac"]))
        }
        XCTAssertEqual(summaries.map(\.title), ["Connection dropped", "Connection dropped"])
        XCTAssertEqual(summaries.map(\.detail), ["Reconnecting to studio-mac.",
                                                 "Reconnecting to studio-mac. Fully loaded tracks should keep playing."])
    }

    func testHowMuchIsHereInWords() {
        let words = [nil, 0, 0.629, 0.9999, 1, 2, -1, .nan].map { BridgeStatus.Player(number: 1, track: 1, title: "A", fetched: $0).fetchedText }
        XCTAssertEqual(words, [nil, "0% here", "62% here", "99% here", "Fully loaded", "Fully loaded", "0% here", "0% here"])
    }

    func testLinkQualityInWords() {
        func rows(_ loss: Double?, _ speed: Int, _ route: Route?) -> [String] {
            LinkQuality([.init(ip: "1", up: true, rtt: 36, loss: loss, speed: speed)], names: [:], routes: route.map { ["1": $0] } ?? [:]).rows.map(\.value)
        }
        XCTAssertEqual(rows(nil, 900, nil), ["36 ms", "Measuring…", "Idle"])
        XCTAssertEqual(rows(0, 163_000, .direct), ["36 ms", "None", "163 KB/s", "Direct"])
        XCTAssertEqual(rows(0.0004, 1_240_000, .relayed), ["36 ms", "Under 0.1%", "1.2 MB/s", "Relayed by Tailscale, may be slower"])
        XCTAssertEqual(rows(0.0126, 0, nil)[1], "1.3%")
    }

    func testMessagesSurviveTheTrip() {
        let status = BridgeStatus(links: [.init(ip: "100.64.0.1", up: true, rtt: 36, loss: 0.01, speed: 5)],
                                  devices: [.init(name: "XDJ-XZ", ip: "10.0.0.1", kind: .deck)],
                                  players: [.init(number: 1, track: 5, title: "夜", artist: "A", bpm: 130.25, isPlaying: true, isOnAir: true),
                                            .init(number: 2, track: 6, isFromRekordbox: false, title: nil)],
                                  problems: [.init(.oldAddress, "text", name: "XDJ-XZ"), .init(.missingDrive, name: "SSD", computer: "100.64.0.1")])
        for message in [.status(status), .log(time: "1", text: "a\nb"), .error("No")] as [BridgeMessage] {
            XCTAssertEqual(message.line.filter { $0 == 0x0A }.count, 1)
            XCTAssertEqual(BridgeMessage(line: message.line.dropLast()), message)
        }
        XCTAssertNil(BridgeMessage(line: Data("nonsense".utf8)))
    }

    func testArguments() {
        XCTAssertEqual(BridgeSettings(role: .rekordbox, peerIP: "1.2.3.4").arguments(socket: "/s"),
                       ["rekordbox", "--status-socket", "/s"])
        XCTAssertEqual(BridgeSettings(role: .decks, peerIP: "1.2.3.4", port: "en7").arguments(socket: "/s"),
                       ["decks", "--to", "1.2.3.4", "--dhcp", "auto", "--interface", "en7", "--status-socket", "/s"])
        XCTAssertEqual(BridgeSettings(role: .decks, peerIP: "1.2.3.4", readsAhead: true).arguments(socket: "/s"),
                       ["decks", "--to", "1.2.3.4", "--dhcp", "auto", "--read-ahead", "--status-socket", "/s"])
        XCTAssertEqual(BridgeSettings(role: .decks, peerIP: "1.2.3.4", otherIP: "5.6.7.8").arguments(),
                       ["decks", "--to", "1.2.3.4", "--dhcp", "auto", "--also", "5.6.7.8"])
        XCTAssertFalse(BridgeSettings(role: .rekordbox, readsAhead: true).arguments(socket: "/s").contains("--read-ahead"))
    }
}

final class SetHistoryTests: XCTestCase {
    private var history = SetHistory(file: nil), now = Date(timeIntervalSince1970: 1_000_000)
    /// The other computer.
    private var peer = "100.64.0.1"

    private func player(_ number: Int, _ track: UInt32, playing: Bool = true, onAir: Bool = true, title: String? = "") -> BridgeStatus.Player {
        .init(number: number, track: track, title: title.map { $0.isEmpty ? "Track \(track)" : $0 }, isPlaying: playing, isOnAir: onAir)
    }

    private func dropOut(_ seconds: Int) {
        for _ in 0 ..< seconds {
            history.update(BridgeStatus(links: [.init(ip: peer, up: false)]), role: .decks, at: now)
            now += 1
        }
    }

    private func play(_ seconds: Int, _ players: BridgeStatus.Player...) {
        for _ in 0 ..< seconds {
            history.update(BridgeStatus(links: [.init(ip: peer, up: true)], players: players), role: .decks, at: now)
            now += 1
        }
    }

    /// The rekordbox computer keeps showing the decks as they were, which isn't playing time.
    func testDropoutDoesNotCountOnTheRekordboxSide() {
        for (role, count) in [(Role.rekordbox, 0), (.decks, 1)] {
            history = SetHistory(file: nil)
            let player = BridgeStatus.Player(number: 1, track: 1, title: "A", isPlaying: true, isOnAir: true)
            for second in 0 ..< 60 {
                now += 1
                let link = BridgeStatus.Link(ip: "1", up: second < 10, isBridgingGap: second >= 10, isRepeating: second >= 10)
                history.update(BridgeStatus(links: [link], players: [player]), role: role, at: now)
            }
            XCTAssertEqual(history.entries.count, count)
        }
    }

    func testADropoutIsNotAnotherComputer() {
        play(20, player(1, 1))
        for _ in 0 ..< 15 {
            history.update(BridgeStatus(links: [.init(ip: peer, up: false, isBridgingGap: true, isRepeating: true)], players: [player(1, 1)]),
                           role: .decks, at: now)
            now += 1
        }
        XCTAssertEqual(history.entries.count, 1)
    }

    /// Repeating starts before the link counts as down, so the same goes for those seconds.
    func testTheFirstSecondsOfADropoutDoNotCountEither() {
        for (role, count) in [(Role.rekordbox, 0), (.decks, 1)] {
            history = SetHistory(file: nil)
            for second in 0 ..< 35 { // Heard for 27 s before the link dropped.
                now += 1
                let link = BridgeStatus.Link(ip: "1", up: second < 32, isBridgingGap: second >= 32, isRepeating: second >= 28)
                history.update(BridgeStatus(links: [link], players: [player(1, 1)]), role: role, at: now)
            }
            XCTAssertEqual(history.entries.count, count)
            for _ in 0 ..< 5 { // Back again, and still playing.
                now += 1
                history.update(BridgeStatus(links: [up], players: [player(1, 1)]), role: role, at: now)
            }
            XCTAssertEqual(history.entries.count, 1)
        }
    }

    func testTracklistOfAMix() {
        play(60, player(1, 1), player(2, 2, playing: false))
        play(20, player(1, 1), player(2, 2, onAir: false)) // Cueing it up.
        play(100, player(1, 1), player(2, 2))
        play(3700, player(1, 3, playing: false), player(2, 2))
        play(40, player(1, 3), player(2, 2, playing: false))
        XCTAssertEqual(history.sets.map(\.tracklist), ["00:00 Track 1\n01:20 Track 2\n1:04:40 Track 3\n"])
    }

    func testShortPlaysDoNotCount() {
        play(25, player(1, 1))
        play(25, player(1, 2))
        XCTAssertEqual(history.entries, [])
        play(10, player(1, 2, playing: false)) // Paused, then carries on.
        play(10, player(1, 2))
        XCTAssertEqual(history.entries.map(\.name), ["Track 2"])
    }

    func testMixerThatDoesNotSayWhatIsOnAir() {
        play(40, player(1, 1, onAir: false))
        XCTAssertEqual(history.entries.count, 1)
        play(1, player(1, 1)) // This one does say.
        play(40, player(1, 2, onAir: false))
        XCTAssertEqual(history.entries.count, 1)
        history.start() // Connected again, maybe to other decks.
        play(40, player(1, 2, onAir: false))
        XCTAssertEqual(history.entries.count, 2)
        play(1, player(1, 2))
        play(Int(SetHistory.pause), player(1, 3, onAir: false))
        XCTAssertEqual(history.entries.count, 2)
        play(40, player(1, 3, onAir: false)) // It has said nothing for an hour.
        XCTAssertEqual(history.entries.count, 3)
    }

    func testTrackThatPlaysThroughADropoutIsOneEntry() {
        play(40, player(1, 1))
        dropOut(300)
        play(3) // Connected, but the player hasn't been heard yet.
        play(40, player(1, 1))
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(history.entries[0].ended.timeIntervalSince(history.entries[0].started), 382)
        dropOut(20)
        play(40, player(1, 2)) // Another one was loaded meanwhile.
        XCTAssertEqual(history.entries.map(\.name), ["Track 1", "Track 2"])
        play(15) // Taken out.
        play(40, player(1, 2))
        XCTAssertEqual(history.entries.count, 3)
        dropOut(Int(SetHistory.pause) + 60)
        play(40, player(1, 2)) // The next day, say.
        XCTAssertEqual(history.sets.map(\.entries.count), [1, 3])
    }

    /// Each rekordbox counts its own tracks.
    func testTracksWithTheSameNumberFromTwoComputers() {
        for source in [17, 18] {
            play(40, .init(number: 1, track: 1, title: "From \(source)", isPlaying: true, isOnAir: true, source: source))
        }
        XCTAssertEqual(history.entries.map(\.name), ["From 17", "From 18"])
    }

    /// Libraries number their tracks in the same way.
    func testTheSameNumberOnAnotherComputerIsAnotherTrack() {
        for isReconnected in [true, false] { // The decks' side can also change while this one keeps waiting for it.
            history = SetHistory(file: nil)
            peer = "100.64.0.1"
            play(40, player(1, 42, title: "A"))
            let first = history.entries
            if isReconnected { history.start() }
            peer = "100.64.0.2"
            dropOut(5)
            play(29, player(1, 42, title: "B"))
            XCTAssertEqual(history.entries, first)
            play(11, player(1, 42, title: "B"))
            XCTAssertEqual(history.entries.map(\.name), ["A", "B"])
            XCTAssertEqual(history.entries[0], first[0])
        }
    }

    func testTimeOnAnotherComputerDoesNotCount() {
        play(20, player(1, 42))
        peer = "100.64.0.2"
        play(20, player(1, 42))
        XCTAssertEqual(history.entries, [])
    }

    /// Whether by itself or by hand, and even if another one was tried in between.
    func testReconnectingToTheSameComputerCarriesOn() {
        play(40, player(1, 42))
        history.start()
        peer = "100.64.0.2"
        dropOut(20) // Never connected.
        history.start()
        peer = "100.64.0.1"
        dropOut(5)
        play(40, player(1, 42))
        XCTAssertEqual(history.entries.count, 1)
        XCTAssertEqual(history.entries[0].ended.timeIntervalSince(history.entries[0].started), 104)
    }

    func testAnotherComputersMixerMayNotSayWhatIsOnAir() {
        play(40, player(1, 1))
        peer = "100.64.0.2"
        play(40, player(1, 2, onAir: false))
        XCTAssertEqual(history.entries.count, 2)
    }

    func testOneOfTwoComputersComingOrGoingIsNotAnotherOne() {
        let ips = ["100.64.0.1", "100.64.0.2"]
        func play(_ seconds: Int, _ up: [Bool]) {
            for _ in 0 ..< seconds {
                history.update(BridgeStatus(links: zip(ips, up).map { .init(ip: $0, up: $1) }, players: [player(1, 42)]), role: .decks, at: now)
                now += 1
            }
        }
        play(10, [true]) // Then the other one is added.
        play(10, [true, true])
        play(5, [false, true])
        play(10, [true, true])
        XCTAssertEqual(history.entries.count, 1)
        peer = ips[1] // It may have the first one's number now.
        self.play(40, player(1, 42))
        XCTAssertEqual(history.entries.count, 2)
    }

    func testDropoutDoesNotCountAsPlaying() {
        play(20, player(1, 1))
        dropOut(60)
        play(5, player(1, 1))
        XCTAssertEqual(history.entries, [])
        play(10, player(1, 1))
        XCTAssertEqual(history.entries.count, 1)
    }

    func testTimeWithoutTheBridgeDoesNotCount() {
        play(5, player(1, 1))
        now += 600
        play(5, player(1, 1))
        XCTAssertEqual(history.entries, [])
    }

    func testNameThatArrivesLate() {
        play(40, player(1, 1, title: nil))
        XCTAssertEqual(history.entries.map(\.name), ["Unknown track"])
        play(1, player(1, 1))
        XCTAssertEqual(history.entries.map(\.name), ["Track 1"])
    }

    func testLongPauseStartsANewSet() {
        play(40, player(1, 1))
        now += SetHistory.pause + 60
        play(40, player(1, 2))
        XCTAssertEqual(history.sets.map { $0.entries.map(\.name) }, [["Track 2"], ["Track 1"]])
        history.remove(history.sets[0])
        play(40, player(1, 2)) // Still playing, but deleted.
        XCTAssertEqual(history.entries.map(\.name), ["Track 1"])
    }

    func testSurvivesARestart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("app/history.json")
        history = SetHistory(file: file)
        play(40, player(1, 1))
        history.save()
        XCTAssertEqual(SetHistory(file: file).entries, history.entries)
        try Data("nonsense".utf8).write(to: file)
        XCTAssertEqual(SetHistory(file: file).entries, [])
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path + ".unreadable"))
        for (number, text) in [(2, "more nonsense"), (3, "even more")] { // None of them replaces another.
            try Data(text.utf8).write(to: file)
            history = SetHistory(file: file)
            history.save()
            XCTAssertTrue(try XCTUnwrap(history.problem).contains("\(file.lastPathComponent).unreadable.\(number)")) // Even once it can be saved.
            XCTAssertNil(SetHistory(file: file).problem)
            XCTAssertEqual(try String(contentsOfFile: file.path + ".unreadable.\(number)", encoding: .utf8), text)
        }
        XCTAssertEqual(try String(contentsOfFile: file.path + ".unreadable", encoding: .utf8), "nonsense")
    }

    func testSaysWhenItCannotSaveAndTriesAgain() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            chmod(folder.path, 0o700)
            try? FileManager.default.removeItem(at: folder)
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("history.json")
        history = SetHistory(file: file)
        chmod(folder.path, 0o500)
        play(40, player(1, 1))
        XCTAssertNotNil(history.problem)
        chmod(folder.path, 0o700)
        play(31, player(1, 1, playing: false))
        XCTAssertNil(history.problem)
        XCTAssertEqual(SetHistory(file: file).entries, history.entries)
        chmod(folder.path, 0o500)
        history.remove(history.sets[0])
        XCTAssertNotNil(history.problem)
        chmod(folder.path, 0o700)
        XCTAssertEqual(SetHistory(file: file).entries.count, 1)
        now = Date() // Deleting goes by the real time.
        play(31, player(1, 1, playing: false)) // Nothing new to save, but the last time failed.
        XCTAssertNil(history.problem)
        XCTAssertEqual(SetHistory(file: file).entries, [])

        // One that can be neither read nor moved stays as it is.
        try Data("nonsense".utf8).write(to: file)
        chmod(folder.path, 0o500)
        history = SetHistory(file: file)
        XCTAssertNotNil(history.problem)
        chmod(folder.path, 0o700)
        play(40, player(1, 1))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "nonsense")
    }

    func testKeepsTheLatest() {
        let old = (0 ..< SetHistory.mostEntries).map {
            SetHistory.Entry(started: Date(timeIntervalSince1970: Double($0)), ended: Date(timeIntervalSince1970: Double($0)), name: "\($0)")
        }
        history = SetHistory(file: nil, entries: old)
        play(40, player(1, 1))
        XCTAssertEqual(history.entries.count, SetHistory.mostEntries)
        XCTAssertEqual([history.entries.first?.name, history.entries.last?.name], ["1", "Track 1"])
    }
}

final class BridgeTests: XCTestCase {
    private var observers: Set<AnyCancellable> = []

    /// An app's bridge, with its other end in this process.
    private func bridge(_ connected: @escaping (StatusFeed) -> Void) -> Bridge {
        Bridge(timeout: 10) { arguments, done in
            connected(try! StatusFeed(path: arguments.last!))
            done(.started)
        }
    }

    private func wait(_ bridge: Bridge, for condition: @escaping (Phase) -> Bool) {
        let reached = expectation(description: "phase")
        reached.assertForOverFulfill = false
        bridge.$phase.sink { if condition($0) { reached.fulfill() } }.store(in: &observers)
        wait(for: [reached], timeout: 10)
        observers = []
    }

    func testAppsCommandsReachTheBridge() {
        let commands: [BridgeCommand] = [.prepare((0 ..< 5000).map { "/Music/Söng \($0)\n.mp3" }), .prepare([]), .removePrepared]
        let arrived = expectation(description: "commands")
        var received: [BridgeCommand] = [], feed: StatusFeed?
        let bridge = bridge {
            feed = $0
            $0.onCommand = {
                received.append($0)
                if received.count == commands.count { arrived.fulfill() }
            }
            $0.whenAppCloses {}
            $0.send(.status(BridgeStatus(links: [off])))
        }
        bridge.connect(BridgeSettings(role: .decks))
        wait(bridge) { $0 != .starting }
        commands.forEach(bridge.send)
        wait(for: [arrived], timeout: 10)
        XCTAssertEqual(received, commands)
        bridge.disconnect()
        bridge.send(.removePrepared) // Nobody there, and no crash.
        withExtendedLifetime(feed) {}
    }

    /// A small file can still be too much for the bridge: its accents take twice the room there.
    func testPlaylistThatIsTooLongForTheBridgeIsRefused() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m3u8")
        defer { try? FileManager.default.removeItem(at: file) }
        func open(_ count: Int) throws -> Playlist {
            let accents = String(repeating: "é", count: 200)
            let text = (0 ..< count).map { "/Music/\(accents)\(10000 + $0).wav\n" }.joined()
            let data = try XCTUnwrap(text.data(using: .isoLatin1))
            XCTAssertLessThan(data.count, 10 << 20)
            try data.write(to: file)
            return try Playlist(contentsOf: file)
        }
        XCTAssertThrowsError(try open(45000)) { XCTAssertTrue($0.localizedDescription.contains("too long"), "\($0)") }
        let size = try open(39000).command.line.count
        XCTAssertTrue(BridgeCommand.longestLine * 9 / 10 ... BridgeCommand.longestLine ~= size)
    }

    func testTheLongestCommandReachesTheBridge() throws {
        let room = BridgeCommand.longestLine - BridgeCommand.prepare([""]).line.count
        let longest = BridgeCommand.prepare([String(repeating: "a", count: room)])
        XCTAssertEqual(longest.line.count, BridgeCommand.longestLine)
        let arrived = expectation(description: "commands")
        var received: [BridgeCommand] = [], feed: StatusFeed?
        let bridge = bridge {
            feed = $0
            $0.onCommand = {
                received.append($0)
                if $0 == .removePrepared { arrived.fulfill() }
            }
            $0.whenAppCloses {}
            $0.send(.status(BridgeStatus(links: [off])))
        }
        bridge.connect(BridgeSettings(role: .decks))
        wait(bridge) { $0 != .starting }
        [longest, .removePrepared].forEach(bridge.send)
        wait(for: [arrived], timeout: 30)
        XCTAssertTrue(received == [longest, .removePrepared]) // Too long to print.
        bridge.disconnect()
        withExtendedLifetime(feed) {}
    }

    /// The bridge may be busy for a while. Then the command waits, all of it.
    func testCommandWaitsForABusyBridge() throws {
        let socket = try StatusSocket()
        socket.start(onMessage: { _ in }, onClose: {})
        let bridge = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        defer { close(bridge) }
        XCTAssertEqual(UnixSocket.withAddress(socket.path) { connect(bridge, $0, $1) }, 0)
        Thread.sleep(forTimeInterval: 0.5) // Until the socket has noticed.
        let commands: [BridgeCommand] = [.prepare((0 ..< 20000).map { "/Music/\($0).mp3" }), .removePrepared]
        commands.forEach(socket.send)
        Thread.sleep(forTimeInterval: 1)
        var data = Data(), buffer = [UInt8](repeating: 0, count: 65536)
        while data.filter({ $0 == 0x0A }).count < 2 {
            var ready = pollfd(fd: bridge, events: Int16(POLLIN), revents: 0)
            guard poll(&ready, 1, 3000) > 0 else { return XCTFail("only \(data.count) bytes came") }
            data.append(contentsOf: buffer[..<max(read(bridge, &buffer, buffer.count), 0)])
        }
        XCTAssertEqual(data.split(separator: 0x0A).compactMap { BridgeCommand(line: Data($0)) }, commands)

        commands.forEach(socket.send) // Nobody reads these, but it can still be closed.
        Thread.sleep(forTimeInterval: 0.3)
        let start = Date()
        socket.close()
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
    }

    func testFollowsStatusThenTellsTheBridgeToStop() {
        let stopped = expectation(description: "bridge told to stop")
        var feed: StatusFeed?
        let bridge = bridge {
            feed = $0
            $0.whenAppCloses { stopped.fulfill() }
            $0.send(.log(time: "12:00", text: "Hello"))
            $0.send(.status(BridgeStatus(links: [off])))
        }
        bridge.connect(BridgeSettings(role: .rekordbox))
        XCTAssertEqual(bridge.phase, .starting)
        wait(bridge) { $0 == .running(BridgeStatus(links: [off])) }
        XCTAssertEqual(bridge.log.map(\.text), ["Hello"])
        bridge.disconnect()
        XCTAssertEqual(bridge.phase, .off)
        wait(for: [stopped], timeout: 5)
        feed?.send(.status(BridgeStatus(links: [up]))) // Too late, and harmless.
    }

    /// Launches the program that ships in the app. Without root it can only
    /// get as far as saying so.
    func testRealProgramReportsItsErrors() throws {
        try XCTSkipIf(geteuid() == 0, "would start a real bridge")
        let program = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("prolink-bridge")
        let bridge = Bridge(timeout: 10) { arguments, done in
            let process = Process()
            process.executableURL = program
            process.arguments = arguments
            process.standardError = FileHandle.nullDevice
            try! process.run()
            done(.started)
        }
        bridge.connect(BridgeSettings(role: .decks, peerIP: "100.64.0.1", port: "en7"))
        wait(bridge) { $0 == .failed("Run this with sudo; it needs access to the network adapter.") }
    }

    func testCancelledPasswordTurnsOff() {
        let bridge = Bridge { _, done in done(.cancelled) }
        bridge.connect(BridgeSettings(role: .rekordbox))
        XCTAssertEqual(bridge.phase, .off)
    }

    func testBridgeThatNeverReportsFails() {
        let bridge = Bridge(timeout: 0.5) { _, done in done(.started) }
        bridge.connect(BridgeSettings(role: .rekordbox))
        wait(bridge) { if case .failed = $0 { return true } else { return false } }
    }

    func testLauncherScriptsCompileAndQuoteArguments() throws {
        for source in [AdminLauncher.bridge, AdminLauncher.helper] {
            let quoting = source.replacingOccurrences(of: #"do shell script .*"#, with: "return command", options: .regularExpression)
            let output = try Command.output("/usr/bin/osascript", ["-e", quoting, "a b", "x'; rm -rf y"])
            XCTAssertEqual(String(decoding: output, as: UTF8.self), "'a b' 'x'\\''; rm -rf y' \n")
            let compiled = NSTemporaryDirectory() + "launcher.scpt"
            try Command.output("/usr/bin/osacompile", ["-o", compiled, "-e", source])
        }
    }

    // MARK: - Helper

    private var program: URL {
        Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("prolink-bridge")
    }

    /// The real helper, but in this process and without root.
    private func serve(user: uid_t = getuid(), app: String? = nil) throws -> (server: HelperServer, connect: () -> NSXPCConnection) {
        let listener = NSXPCListener.anonymous()
        let server = try HelperServer(listener, user: user, app: app ?? ownRequirement(), program: program)
        return (server, { NSXPCConnection(listenerEndpoint: listener.endpoint) })
    }

    /// What recognizes the program that runs these tests.
    private func ownRequirement() throws -> String {
        var code: SecCode?, file: SecStaticCode?, requirement: SecRequirement?, text: CFString?
        SecCodeCopySelf([], &code)
        SecCodeCopyStaticCode(try XCTUnwrap(code), [], &file)
        SecCodeCopyDesignatedRequirement(try XCTUnwrap(file), [], &requirement)
        SecRequirementCopyString(try XCTUnwrap(requirement), [], &text)
        return try XCTUnwrap(text) as String
    }

    func testHelperStartsTheBridgeWithoutAPassword() throws {
        let (server, connect) = try serve()
        let bridge = Bridge(timeout: 10, helper: connect) { _, _ in XCTFail("asked for a password") }
        for _ in 0 ..< 2 { // It keeps listening.
            bridge.connect(BridgeSettings(role: .rekordbox))
            wait(bridge) { !$0.isActive }
            XCTAssertFalse(bridge.asksPassword)
            // As far as it gets without root, which shows that the request and the answer arrived.
            guard case .failed(let message) = bridge.phase else { return XCTFail("\(bridge.phase)") }
            XCTAssertTrue(message.contains("Run this with sudo"), message)
        }
        withExtendedLifetime(server) {}
    }

    func testHelperOnlyListensToItsAppAndUser() throws {
        let other = "cdhash H\"\(String(repeating: "0", count: 40))\""
        for (user, app) in [(getuid(), other), (getuid() + 1, nil)] {
            let (server, connect) = try serve(user: user, app: app)
            XCTAssertThrowsError(try StatusSocket(helper: connect(), arguments: ["rekordbox"]))
            var asked = false
            let bridge = Bridge(helper: connect) { asked = true; $1(.cancelled) }
            bridge.connect(BridgeSettings(role: .rekordbox))
            wait(bridge) { !$0.isActive }
            XCTAssertTrue(asked)
            withExtendedLifetime(server) {}
        }
        XCTAssertThrowsError(try serve(app: "nonsense("))
    }

    func testNeedsAnAppThatOthersCannotLoadCodeInto() {
        XCTAssertThrowsError(try CodeIdentity.current(tool: program)) // Tests don't have the hardened runtime.
        var result: LaunchResult?
        AdminLauncher(program: program).installHelper { result = $0 }
        guard case .failed(let message)? = result else { return XCTFail("\(String(describing: result))") }
        XCTAssertTrue(message.contains("build.sh"), message)
    }

    /// What the installer runs as root, but here without root.
    func testInstallerOnlyRunsTheProgramItChecked() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prolink '\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func run(_ requirement: String) throws -> String {
            let arguments = ["-c", AdminLauncher.checked(in: folder.path), "sh", program.path, requirement, "--help"]
            return String(decoding: try Command.output("/bin/sh", arguments), as: UTF8.self)
        }
        let signature = try Command.output("/bin/sh", ["-c", "codesign -d -r- \"$1\" 2>/dev/null", "sh", program.path])
        let requirement = String(decoding: signature, as: UTF8.self).components(separatedBy: "designated => ").last!
        XCTAssertTrue(try run(requirement.trimmingCharacters(in: .whitespacesAndNewlines)).contains("usage: prolink-bridge"))
        XCTAssertThrowsError(try run("cdhash H\"\(String(repeating: "0", count: 40))\""))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), [])
    }

    func testRemoteRequestNeverFallsBackToPassword() {
        let bridge = Bridge { _, _ in XCTFail("A remote request opened a password prompt") }
        bridge.connect(BridgeSettings(role: .decks, peerIP: "100.64.0.1"), requireHelper: true)
        guard case .failed = bridge.phase else { return XCTFail("Missing helper was accepted") }
        XCTAssertNil(bridge.settings)
    }

    func testRemoteRequestWithUnresponsiveHelper() {
        let slow = SlowHelper(delay: nil)
        let bridge = Bridge(helper: slow.connect, helperTimeout: 0.1) { _, _ in XCTFail("password prompt") }
        bridge.connect(BridgeSettings(role: .decks, peerIP: "100.64.0.1"), requireHelper: true)
        wait(bridge) { !$0.isActive }
        guard case .failed = bridge.phase else { return XCTFail("Expected helper failure") }
    }

    func testAsksForAPasswordIfTheHelperIsGone() {
        var arguments: [String] = []
        let bridge = Bridge(helper: { NSXPCConnection(machServiceName: "com.gsingh4.nowhere") }) { arguments = $0; $1(.cancelled) }
        bridge.connect(BridgeSettings(role: .rekordbox))
        wait(bridge) { !$0.isActive }
        XCTAssertTrue(bridge.asksPassword)
        XCTAssertEqual(arguments.dropLast(), ["rekordbox", "--status-socket"])
    }

    /// A helper that takes its time, or never answers.
    private final class SlowHelper: NSObject, NSXPCListenerDelegate, HelperRequests {
        let listener = NSXPCListener.anonymous()
        /// These get the app's connection when it asks, and once a "bridge" has started.
        var onRequest: (FileHandle) -> Void = { _ in }, onStart: (FileHandle) -> Void = { _ in }
        private let delay: TimeInterval?

        init(delay: TimeInterval?) {
            self.delay = delay
            super.init()
            listener.delegate = self
            listener.resume()
        }

        func connect() -> NSXPCConnection { NSXPCConnection(listenerEndpoint: listener.endpoint) }

        func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
            connection.exportedInterface = NSXPCInterface(with: HelperRequests.self)
            connection.exportedObject = self
            connection.resume()
            return true
        }

        func start(_ connection: FileHandle, reply: @escaping (Bool) -> Void) {
            onRequest(connection)
            guard let delay else { return }
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) {
                reply(true)
                self.onStart(connection)
            }
        }
    }

    func testAppKeepsWorkingWhileTheHelperIsSlow() throws {
        let slow = SlowHelper(delay: nil)
        var asked = 0
        let bridge = Bridge(helper: slow.connect, helperTimeout: 1) { asked += 1; $1(.cancelled) }
        let start = Date()
        var clicked: Date?
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { clicked = Date() } // Anything else the user does.
        bridge.connect(BridgeSettings(role: .rekordbox))
        XCTAssertEqual(bridge.phase, .starting)
        XCTAssertFalse(bridge.asksPassword)
        XCTAssertEqual(asked, 0)
        wait(bridge) { !$0.isActive }
        XCTAssertLessThan(try XCTUnwrap(clicked).timeIntervalSince(start), 0.8)
        XCTAssertEqual(asked, 1) // It gave up on the helper.
        XCTAssertTrue(bridge.asksPassword)
    }

    func testCancellingWhileTheHelperIsSlow() {
        let slow = SlowHelper(delay: 0.5), stopped = expectation(description: "bridge told to stop")
        slow.onStart = { connection in
            while !connection.availableData.isEmpty {} // The request, then the end.
            stopped.fulfill()
        }
        let bridge = Bridge(helper: slow.connect) { _, _ in XCTFail("asked for a password") }
        bridge.connect(BridgeSettings(role: .rekordbox))
        bridge.disconnect()
        XCTAssertEqual(bridge.phase, .off)
        wait(for: [stopped], timeout: 5)
        XCTAssertEqual(bridge.phase, .off)
    }

    /// So a bridge that starts after that has nothing to do.
    func testCancellingClosesTheConnectionAtOnce() {
        let slow = SlowHelper(delay: nil), asked = expectation(description: "asked"), closed = expectation(description: "closed")
        var received: Data?
        slow.onRequest = { connection in
            asked.fulfill()
            DispatchQueue.global().async {
                received = connection.availableData
                closed.fulfill()
            }
        }
        let bridge = Bridge(helper: slow.connect, helperTimeout: 30) { _, _ in XCTFail("asked for a password") }
        bridge.connect(BridgeSettings(role: .rekordbox))
        wait(for: [asked], timeout: 5)
        bridge.disconnect()
        wait(for: [closed], timeout: 5)
        XCTAssertEqual(received, Data()) // The end, with no request before it.
        XCTAssertEqual(bridge.phase, .off)
    }

    /// The request is on its way by then, so the bridge starts, but it's told to stop.
    func testCancellingJustAfterTheHelperAnswered() {
        let slow = SlowHelper(delay: 0), requested = DispatchSemaphore(value: 0), stopped = expectation(description: "bridge told to stop")
        var request = Data()
        slow.onStart = { connection in
            request = connection.availableData
            requested.signal()
            while !connection.availableData.isEmpty {}
            stopped.fulfill()
        }
        let bridge = Bridge(helper: slow.connect) { _, _ in XCTFail("asked for a password") }
        bridge.connect(BridgeSettings(role: .rekordbox))
        XCTAssertEqual(requested.wait(timeout: .now() + 5), .success) // The app can't notice, as this holds up the main thread.
        XCTAssertEqual(request, Data("[\"rekordbox\"]\n".utf8))
        XCTAssertEqual(bridge.phase, .starting)
        bridge.disconnect()
        wait(for: [stopped], timeout: 5)
        XCTAssertEqual(bridge.phase, .off)
    }

    func testOnlyTheFirstAnswerCounts() {
        let cancelled = HelperAnswer(), started = HelperAnswer(), late = HelperAnswer()
        XCTAssertTrue(cancelled.cancel())
        XCTAssertFalse(cancelled.give(true))
        XCTAssertFalse(cancelled.wait(5))
        XCTAssertTrue(started.give(true))
        XCTAssertFalse(started.cancel())
        XCTAssertTrue(started.wait(5))
        XCTAssertFalse(late.wait(0.01))
        XCTAssertFalse(late.give(true))
    }

    /// Whoever cancels in time can be sure that the bridge has nothing to do.
    func testNoRequestIsSentOnceCancelled() {
        for round in 0 ..< 100 {
            let slow = SlowHelper(delay: 0), answer = HelperAnswer(), asked = DispatchSemaphore(value: 0)
            let closed = expectation(description: "closed")
            var received: Data?, socket: StatusSocket?
            slow.onRequest = { _ in asked.signal() }
            slow.onStart = { connection in
                received = connection.readDataToEndOfFile()
                closed.fulfill()
            }
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                socket = try? StatusSocket(helper: slow.connect(), arguments: ["rekordbox"], answer: answer)
                done.signal()
            }
            XCTAssertEqual(asked.wait(timeout: .now() + 5), .success)
            usleep(UInt32(round % 20) * 10)
            let isInTime = answer.cancel()
            XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
            XCTAssertEqual(socket == nil, isInTime)
            socket = nil // This closes it.
            wait(for: [closed], timeout: 5)
            XCTAssertEqual(received, isInTime ? Data() : Data("[\"rekordbox\"]\n".utf8))
        }
    }

    /// Whichever comes first. Thread Sanitizer would notice if one could read what the other is writing.
    func testCancellingWhileTheHelperAnswers() {
        for round in 0 ..< 100 {
            let slow = SlowHelper(delay: 0), asked = DispatchSemaphore(value: 0), closed = expectation(description: "closed")
            slow.onRequest = { _ in asked.signal() }
            slow.onStart = { connection in
                let received = connection.readDataToEndOfFile()
                XCTAssertTrue([Data(), Data("[\"rekordbox\"]\n".utf8)].contains(received)) // All of it, or nothing.
                closed.fulfill()
            }
            let bridge = Bridge(helper: slow.connect) { _, _ in XCTFail("asked for a password") }
            bridge.connect(BridgeSettings(role: .rekordbox))
            XCTAssertEqual(asked.wait(timeout: .now() + 5), .success)
            usleep(UInt32(round % 20) * 10)
            bridge.disconnect()
            wait(for: [closed], timeout: 5)
            XCTAssertEqual(bridge.phase, .off)
        }
    }

    func testHelperRefusesOtherRequests() throws {
        let (server, connect) = try serve()
        for arguments in [["rehearse"], ["decks", "--to", "x", "--record", "/etc/x"], ["rekordbox", "--status-socket", "/tmp/x"]] {
            let closed = expectation(description: "closed")
            var messages: [BridgeMessage] = []
            let socket = try StatusSocket(helper: connect(), arguments: arguments)
            socket.start(onMessage: { messages.append($0) }, onClose: { closed.fulfill() })
            wait(for: [closed], timeout: 10)
            guard case .error(let text)? = messages.first else { XCTFail("\(messages)"); continue }
            XCTAssertTrue(text.contains("only starts the bridge"), text)
        }
        withExtendedLifetime(server) {}
    }

    // MARK: - What belongs to a connection

    func testForgetsItsSettingsHoweverItEnds() {
        let settings = BridgeSettings(role: .decks, peerIP: "100.64.0.1", names: ["100.64.0.1": "ann-mac"])
        for result in [.cancelled, .failed("No.")] as [LaunchResult] {
            var used: BridgeSettings?, bridge: Bridge!
            bridge = Bridge { _, done in
                used = bridge.settings
                done(result)
            }
            bridge.connect(settings)
            XCTAssertEqual(used, settings)
            XCTAssertNil(bridge.settings)
        }

        let silent = Bridge(timeout: 0.1) { _, done in done(.started) }
        silent.connect(settings)
        wait(silent) { !$0.isActive }
        XCTAssertNil(silent.settings)

        var feed: StatusFeed?
        let stopping = bridge {
            feed = $0
            $0.send(.status(BridgeStatus(links: [off])))
        }
        stopping.connect(settings)
        wait(stopping) { $0 == .running(BridgeStatus(links: [off])) }
        XCTAssertEqual(stopping.settings, settings)
        feed = nil // The bridge stops by itself.
        wait(stopping) { !$0.isActive }
        XCTAssertNil(stopping.settings)
        withExtendedLifetime(feed) {}
    }

    func testSendsThePlaylistOnceForEachConnection() {
        let playlist = Playlist(name: "Saturday", tracks: [.init(path: "/a", name: "A")])
        var received: [BridgeCommand] = [], feed: StatusFeed?
        let bridge = bridge {
            feed = $0
            $0.onCommand = { command in DispatchQueue.main.async { received.append(command) } }
            $0.whenAppCloses {}
            $0.send(.status(BridgeStatus(links: [off])))
        }
        func waitForCommands(_ count: Int) {
            let deadline = Date().addingTimeInterval(10)
            while received.count < count, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        }
        bridge.prepare(playlist) // Before there is a connection.
        for connection in 1 ... 2 {
            bridge.connect(BridgeSettings(role: .decks, readsAhead: true))
            wait(bridge) { $0 == .running(BridgeStatus(links: [off])) }
            feed?.send(.status(BridgeStatus(links: [up])))
            wait(bridge) { $0 == .running(BridgeStatus(links: [up])) }
            waitForCommands(connection)
            XCTAssertEqual(received, Array(repeating: .prepare(["/a"]), count: connection))
            if connection == 1 { bridge.disconnect() }
        }
        bridge.prepare(playlist) // Chosen again, such as after making room on the disk.
        bridge.removePreparedTracks()
        waitForCommands(4)
        XCTAssertEqual(received.dropFirst(2), [.prepare(["/a"]), .removePrepared])
        XCTAssertNil(bridge.playlist)
        bridge.disconnect()
    }

    func testFollowsTheRouteOnlyWhileLinked() {
        var feed: StatusFeed?
        let asked = expectation(description: "asked"), answer = DispatchSemaphore(value: 0)
        asked.expectedFulfillmentCount = 2
        asked.assertForOverFulfill = false // It asks again every few seconds.
        let bridge = Bridge(timeout: 10, findRoutes: { ips in
            asked.fulfill()
            if ips == ["2"] { answer.wait() }
            return Dictionary(uniqueKeysWithValues: ips.map { ($0, .direct) })
        }) { arguments, done in
            feed = try! StatusFeed(path: arguments.last!)
            feed!.send(.status(BridgeStatus(links: [off])))
            done(.started)
        }
        func waitForRoutes(_ routes: [String: Route]) {
            let deadline = Date().addingTimeInterval(10)
            while bridge.routes != routes, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            XCTAssertEqual(bridge.routes, routes)
        }
        bridge.connect(BridgeSettings(role: .decks))
        wait(bridge) { $0 == .running(BridgeStatus(links: [off])) }
        feed?.send(.status(BridgeStatus(links: [up])))
        waitForRoutes(["1": .direct])
        feed?.send(.status(BridgeStatus(links: [off, .init(ip: "2", up: true)])))
        waitForRoutes([:])
        wait(for: [asked], timeout: 10)
        bridge.disconnect()
        answer.signal() // Too late.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(bridge.routes, [:])
    }

    func testIgnoresARouteFromAnEarlierConnection() {
        var feed: StatusFeed?
        let asked = expectation(description: "asked"), answer = DispatchSemaphore(value: 0), lock = NSLock()
        var lookups = 0
        let bridge = Bridge(timeout: 10, findRoutes: { _ in
            let isFirst = lock.withLock { lookups += 1; return lookups == 1 }
            guard isFirst else { return ["1": .direct] }
            asked.fulfill()
            answer.wait()
            return ["1": .relayed]
        }) { arguments, done in
            feed = try! StatusFeed(path: arguments.last!)
            feed!.send(.status(BridgeStatus(links: [up])))
            done(.started)
        }
        bridge.connect(BridgeSettings(role: .decks))
        wait(for: [asked], timeout: 10)
        bridge.disconnect()
        bridge.connect(BridgeSettings(role: .decks)) // To the same computer.
        let deadline = Date().addingTimeInterval(10)
        while bridge.routes.isEmpty, Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(bridge.routes, ["1": .direct])
        answer.signal() // Too late.
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(bridge.routes, ["1": .direct])
        bridge.disconnect()
        withExtendedLifetime(feed) {}
    }

    func testShowsWhyItCannotConnect() {
        let bridge = Bridge { _, _ in }
        bridge.fail("No.")
        XCTAssertEqual(bridge.phase, .failed("No."))
        bridge.connect(BridgeSettings(role: .rekordbox))
        bridge.fail("Too late.")
        XCTAssertEqual(bridge.phase, .starting)
    }
}
