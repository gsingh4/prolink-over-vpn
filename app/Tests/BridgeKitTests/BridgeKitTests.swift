import BridgeCore
import Combine
import XCTest
@testable import BridgeKit

final class SummaryTests: XCTestCase {
    private func summary(_ status: BridgeStatus, _ role: Role = .decks) -> Summary {
        Summary(phase: .running(status), role: role, peer: "studio-mac")
    }

    func testLinkedNamesTheDeckAndComputer() {
        let deck = BridgeStatus.Device(name: "XDJ-XZ", ip: "10.77.83.129", kind: .deck)
        XCTAssertEqual(summary(BridgeStatus(up: true, devices: [deck])),
                       Summary(.ready, "Linked", "XDJ-XZ can play from studio-mac."))
    }

    func testProblemWinsOverConnectionState() {
        let status = BridgeStatus(up: false, waiting: true, problems: [.init(.noCable)])
        XCTAssertEqual(summary(status).title, "Plug in the decks")
    }

    func testFailedLoadSaysWhereToFixIt() {
        let status = BridgeStatus(up: true, problems: [.init(.missingDrive, name: "Music SSD")])
        XCTAssertEqual(summary(status).title, "Connect Music SSD")
        XCTAssertTrue(summary(status).detail.contains("studio-mac"))
        XCTAssertTrue(summary(status, .rekordbox).detail.contains("this Mac"))
    }

    func testTwoComputersInWords() {
        let names = ["1": "ann-mac", "2": "ben-mac"], deck = BridgeStatus.Device(name: "XDJ-XZ", ip: "3", kind: .deck)
        func summary(_ first: BridgeStatus.Link, _ second: BridgeStatus.Link) -> Summary {
            let status = BridgeStatus(up: first.up || second.up, isBridgingGap: first.isBridgingGap || second.isBridgingGap,
                                      devices: [deck], links: [first, second])
            return Summary(phase: .running(status), role: .decks, peer: "ann-mac", names: names)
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

    func testReadsAPlaylistFromRekordbox() throws {
        let text = "\u{FEFF}#EXTM3U\r\n#EXTINF:210,An Artist - A Title, Part 2\r\n/Users/dj/Music/A Title.mp3\r\n"
            + "\r\n/Volumes/SSD/B.wav\r\n/Volumes/SSD/B.wav\r\nfile:///Music/C%20D.aiff\r\nE.mp3"
        XCTAssertEqual(try Playlist.tracks(in: text), [
            .init(path: "/Users/dj/Music/A Title.mp3", name: "An Artist - A Title, Part 2"),
            .init(path: "/Volumes/SSD/B.wav", name: "B"), .init(path: "/Music/C D.aiff", name: "C D"),
        ])
        for text in ["", "#EXTM3U\n", "C:\\Music\\A.mp3"] { XCTAssertThrowsError(try Playlist.tracks(in: text)) }
    }

    func testPreparationInWords() {
        let playlist = Playlist(name: "Saturday", tracks: (1 ... 4).map { .init(path: "/\($0)", name: "\($0)") })
        func summary(_ preparation: BridgeStatus.Preparation?, up: Bool = true, ahead: Bool = true) -> PreparationSummary {
            PreparationSummary(playlist, readsAhead: ahead, status: BridgeStatus(up: up, preparation: preparation))
        }
        XCTAssertEqual(PreparationSummary(playlist, readsAhead: true, status: nil).detail, "Connect to start.")
        XCTAssertTrue(summary(nil, ahead: false).detail.hasPrefix("Turn on Load tracks ahead"))
        XCTAssertEqual(summary(.init(total: 4, ready: 0, isWaiting: true)).detail, "Load any track from rekordbox on a deck to start.")
        XCTAssertEqual(summary(.init(total: 4, ready: 1, isDisconnected: true)).detail, "Waiting for the other computer.")
        let two = BridgeStatus(up: true, preparation: .init(total: 4, ready: 1, isWaiting: true),
                               links: [.init(ip: "1", up: true), .init(ip: "2", up: true)])
        XCTAssertEqual(PreparationSummary(playlist, readsAhead: true, status: two).detail,
                       "Load a track from each rekordbox computer on a deck, so both can be searched.")
        let half = summary(.init(total: 4, ready: 1, missing: ["/2"]))
        XCTAssertEqual(half.title, "1 of 4 tracks ready")
        XCTAssertEqual(half.progress, 0.5)
        XCTAssertNil(summary(.init(total: 4, ready: 1), up: false).progress)
        XCTAssertEqual(summary(.init(total: 4, ready: 4)).detail, "They load from this Mac now.")
        XCTAssertEqual(summary(.init(total: 4, ready: 3, missing: ["/2"])).detail, "rekordbox couldn't open the rest.")
        XCTAssertTrue(summary(.init(total: 4, ready: 3, isFull: true)).detail.hasPrefix("There isn't room"))
    }

    func testDropoutInWords() {
        let full = BridgeStatus.Player(number: 1, track: 1, title: "A", fetched: 1)
        let summaries = [[], [full]].map {
            Summary(phase: .running(BridgeStatus(up: false, isBridgingGap: true, players: $0)), role: .decks, peer: "studio-mac")
        }
        XCTAssertEqual(summaries.map(\.title), ["Connection dropped", "Connection dropped"])
        XCTAssertEqual(summaries.map(\.detail), ["Reconnecting to studio-mac.",
                                                 "Reconnecting to studio-mac. Fully loaded tracks should keep playing."])
    }

    func testHowMuchIsHereInWords() {
        let words = [nil, 0, 0.629, 0.9999, 1].map { BridgeStatus.Player(number: 1, track: 1, title: "A", fetched: $0).fetchedText }
        XCTAssertEqual(words, [nil, "0% here", "62% here", "99% here", "Fully loaded"])
    }

    func testLinkQualityInWords() {
        func rows(_ loss: Double?, _ speed: Int, _ route: Route?) -> [String] {
            LinkQuality(BridgeStatus(up: true, rtt: 36, loss: loss, speed: speed), route: route).rows.map(\.value)
        }
        XCTAssertEqual(rows(nil, 900, nil), ["36 ms", "Measuring…", "Idle"])
        XCTAssertEqual(rows(0, 163_000, .direct), ["36 ms", "None", "163 KB/s", "Direct"])
        XCTAssertEqual(rows(0.0004, 1_240_000, .relayed), ["36 ms", "Under 0.1%", "1.2 MB/s", "Relayed by Tailscale, may be slower"])
        XCTAssertEqual(rows(0.0126, 0, nil)[1], "1.3%")
    }

    func testMessagesSurviveTheTrip() {
        let status = BridgeStatus(up: true, rtt: 36, loss: 0.01, speed: 5, peer: "100.64.0.1", devices: [.init(name: "XDJ-XZ", ip: "10.0.0.1", kind: .deck)],
                                  problems: [.init(.oldAddress, "text", name: "XDJ-XZ")])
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

    private func player(_ number: Int, _ track: UInt32, playing: Bool = true, onAir: Bool = true, title: String? = "") -> BridgeStatus.Player {
        .init(number: number, track: track, title: title.map { $0.isEmpty ? "Track \(track)" : $0 }, isPlaying: playing, isOnAir: onAir)
    }

    private func play(_ seconds: Int, _ players: BridgeStatus.Player...) {
        for _ in 0 ..< seconds {
            history.update(players, at: now)
            now += 1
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
            $0.send(.status(BridgeStatus(up: false)))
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

    func testFollowsStatusThenTellsTheBridgeToStop() {
        let stopped = expectation(description: "bridge told to stop")
        var feed: StatusFeed?
        let bridge = bridge {
            feed = $0
            $0.whenAppCloses { stopped.fulfill() }
            $0.send(.log(time: "12:00", text: "Hello"))
            $0.send(.status(BridgeStatus(up: false)))
        }
        bridge.connect(BridgeSettings(role: .rekordbox))
        XCTAssertEqual(bridge.phase, .starting)
        wait(bridge) { $0 == .running(BridgeStatus(up: false)) }
        XCTAssertEqual(bridge.log.map(\.text), ["Hello"])
        bridge.disconnect()
        XCTAssertEqual(bridge.phase, .off)
        wait(for: [stopped], timeout: 5)
        feed?.send(.status(BridgeStatus(up: true))) // Too late, and harmless.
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

    /// Stands in for launchd: runs the real program with each connection as its standard input.
    private func serve(at path: String, user: uid_t = getuid()) throws -> Int32 {
        let program = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("prolink-bridge")
        let listener = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertEqual(UnixSocket.withAddress(path) { Darwin.bind(listener, $0, $1) }, 0)
        XCTAssertEqual(listen(listener, 1), 0)
        Thread.detachNewThread {
            let connection = accept(listener, nil, nil), process = Process()
            guard connection >= 0 else { return }
            let handle = FileHandle(fileDescriptor: connection, closeOnDealloc: true)
            process.executableURL = program
            process.arguments = ["serve", "--user", "\(user)"]
            (process.standardInput, process.standardOutput, process.standardError) = (handle, handle, handle)
            try? process.run()
            process.waitUntilExit()
        }
        return listener
    }

    func testHelperStartsTheBridgeWithoutAPassword() throws {
        let path = NSTemporaryDirectory() + "helper-\(UInt32.random(in: 0 ... .max)).sock"
        let listener = try serve(at: path)
        defer { close(listener); unlink(path) }
        let bridge = Bridge(timeout: 10, helper: { path }) { _, _ in XCTFail("asked for a password") }
        bridge.connect(BridgeSettings(role: .rekordbox))
        XCTAssertFalse(bridge.asksPassword)
        wait(bridge) { !$0.isActive }
        // As far as it gets without root, which shows that the request and the answer arrived.
        guard case .failed(let message) = bridge.phase else { return XCTFail("\(bridge.phase)") }
        XCTAssertTrue(message.contains("Run this with sudo"), message)
    }

    func testAsksForAPasswordIfTheHelperIsGone() {
        var arguments: [String] = []
        let bridge = Bridge(helper: { "/nowhere.sock" }) { arguments = $0; $1(.cancelled) }
        bridge.connect(BridgeSettings(role: .rekordbox))
        XCTAssertTrue(bridge.asksPassword)
        XCTAssertEqual(arguments.dropLast(), ["rekordbox", "--status-socket"])
    }

    func testHelperRefusesOtherUsersAndOtherRequests() throws {
        for (user, arguments, problem) in [(getuid() + 1, ["rekordbox"], nil), (getuid(), ["rehearse"], "only starts the bridge"),
                                           (getuid(), ["decks", "--to", "x", "--record", "/etc/x"], "only starts the bridge")] {
            let path = NSTemporaryDirectory() + "helper-\(UInt32.random(in: 0 ... .max)).sock"
            let listener = try serve(at: path, user: user), closed = expectation(description: "closed")
            defer { close(listener); unlink(path) }
            var messages: [BridgeMessage] = []
            let socket = try StatusSocket(helper: path, arguments: arguments)
            socket.start(onMessage: { messages.append($0) }, onClose: { closed.fulfill() })
            wait(for: [closed], timeout: 10)
            guard let problem else { XCTAssertEqual(messages.count, 0); continue }
            guard case .error(let text)? = messages.first else { XCTFail("\(messages)"); continue }
            XCTAssertTrue(text.contains(problem), text)
        }
    }
}
