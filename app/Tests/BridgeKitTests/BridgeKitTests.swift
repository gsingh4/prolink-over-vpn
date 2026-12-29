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
        let missing = summary(BridgeStatus(up: true, problems: [.init(.missingFile, name: "Song.wav")]))
        XCTAssertEqual(missing.title, "Track not found")
        XCTAssertTrue(missing.detail.contains("Song.wav"))
        let blocked = summary(BridgeStatus(up: true, problems: [.init(.blocked, name: "Downloads")]))
        XCTAssertEqual(blocked.title, "Can't open Downloads")
        XCTAssertFalse(blocked.detail.contains("macOS")) // rekordbox may be on Windows.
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

    func testLauncherScriptCompilesAndQuotesArguments() throws {
        let quoting = AdminLauncher.source.replacingOccurrences(
            of: #"do shell script .*"#, with: "return command", options: .regularExpression)
        let output = try Command.output("/usr/bin/osascript", ["-e", quoting, "a b", "x'; rm -rf y"])
        XCTAssertEqual(String(decoding: output, as: UTF8.self), "'a b' 'x'\\''; rm -rf y' \n")
        let compiled = NSTemporaryDirectory() + "launcher.scpt"
        try Command.output("/usr/bin/osacompile", ["-o", compiled, "-e", AdminLauncher.source])
    }
}
