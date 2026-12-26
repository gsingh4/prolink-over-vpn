import Combine
import XCTest
@testable import BridgeKit

final class SummaryTests: XCTestCase {
    private func summary(_ status: BridgeStatus, _ role: Role = .decks) -> Summary {
        Summary(phase: .running(status), role: role, peer: "studio-mac")
    }

    private let deck = BridgeStatus.Device(name: "XDJ-XZ", ip: "10.77.83.129", kind: .deck)

    func testLinkedNamesTheDeckAndComputer() {
        let linked = summary(BridgeStatus(up: true, devices: [deck]))
        XCTAssertEqual(linked, Summary(.ready, "Linked", "XDJ-XZ can play from studio-mac."))
    }

    func testProblemWinsOverConnectionState() {
        let status = BridgeStatus(up: false, waiting: true, problems: [.init(code: "no_cable")])
        XCTAssertEqual(summary(status).title, "Plug in the decks")
    }

    func testEveryBridgeCodeHasItsOwnWords() throws {
        // Read the codes from the bridge itself, so a new one can't be missed.
        let script = try String(contentsOf: Self.repository.appendingPathComponent("prolink_bridge.py"), encoding: .utf8)
        let pattern = try NSRegularExpression(pattern: #"(?:Problem|NotReady)\(\s*"(\w+)""#)
        let range = NSRange(script.startIndex..., in: script)
        let codes = Set(pattern.matches(in: script, range: range).map { String(script[Range($0.range(at: 1), in: script)!]) })
        XCTAssertGreaterThanOrEqual(codes.count, 9)
        for code in codes {
            for role in Role.allCases {
                let words = summary(BridgeStatus(up: true, problems: [.init(code: code, device: "XDJ-XZ")]), role)
                XCTAssertNotEqual(words.title, "Needs attention", code)
            }
        }
    }

    func testUnknownProblemShowsTheBridgesOwnText() {
        let words = summary(BridgeStatus(up: true, problems: [.init(code: "new", text: "do this")]))
        XCTAssertEqual(words.detail, "Do this")
    }

    static let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
}

final class ParsingTests: XCTestCase {
    func testMessages() {
        let status = #"{"type":"status","role":"decks","up":true,"waiting":false,"address":null,"rtt":36,"sent":1,"received":2,"devices":[{"name":"XDJ-XZ","ip":"10.0.0.1","kind":"deck"}],"problems":[]}"#
        XCTAssertEqual(BridgeMessage(line: Data(status.utf8)),
                       .status(BridgeStatus(up: true, rtt: 36, devices: [.init(name: "XDJ-XZ", ip: "10.0.0.1", kind: .deck)])))
        XCTAssertEqual(BridgeMessage(line: Data(#"{"type":"error","text":"No"}"#.utf8)), .error("No"))
        XCTAssertNil(BridgeMessage(line: Data("nonsense".utf8)))
    }

    func testPeers() {
        let json = #"{"BackendState":"Running","Peer":{"a":{"DNSName":"old.x.ts.net.","OS":"macOS","Online":false,"TailscaleIPs":["100.64.0.1"]},"b":{"DNSName":"studio.x.ts.net.","OS":"macOS","Online":true,"TailscaleIPs":["fd7a::1","100.64.0.2"]},"c":{"DNSName":"phone.x.ts.net.","OS":"iOS","Online":true,"TailscaleIPs":["100.64.0.3"]}}}"#
        let tailscale = Tailscale.parse(Data(json.utf8))
        XCTAssertEqual(tailscale?.isRunning, true)
        XCTAssertEqual(tailscale?.peers.map(\.name), ["studio", "old"])
        XCTAssertEqual(tailscale?.peers.first?.ip, "100.64.0.2")
    }

    func testTailscaleThatIsStillStarting() {
        let starting = Tailscale.parse(Data(#"{"BackendState":"NoState","Peer":null}"#.utf8))
        XCTAssertEqual(starting, Tailscale(isRunning: false, peers: []))
    }

    func testPorts() {
        let text = "\nHardware Port: USB LAN\nDevice: en7\nEthernet Address: x\n\nHardware Port: Wi-Fi\nDevice: en0\n\nHardware Port: Thunderbolt Bridge\nDevice: bridge0\n"
        XCTAssertEqual(EthernetPort.parse(text), [EthernetPort(id: "en7", name: "USB LAN")])
    }

    func testArguments() {
        XCTAssertEqual(BridgeSettings(role: .rekordbox, peerIP: "1.2.3.4").arguments(socket: "/s"),
                       ["rekordbox", "--status-socket", "/s"])
        XCTAssertEqual(BridgeSettings(role: .decks, peerIP: "1.2.3.4", port: "en7").arguments(socket: "/s"),
                       ["decks", "--to", "1.2.3.4", "--dhcp", "auto", "--interface", "en7", "--status-socket", "/s"])
    }
}

/// Runs the real Python reporting code, without the parts that need root.
final class BridgeTests: XCTestCase {
    private var observers: Set<AnyCancellable> = []
    private var process: Process?

    private func bridge(running body: String, timeout: TimeInterval = 10) -> Bridge {
        let code = """
        import sys, time, signal
        sys.path.insert(0, \(SummaryTests.repository.path.debugDescription))
        sys.dont_write_bytecode = True
        import prolink_bridge as pb
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        pb.FEED = pb.StatusFeed(sys.argv[sys.argv.index("--status-socket") + 1])
        \(body)
        """
        return Bridge(timeout: timeout) { arguments, done in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = ["-c", code] + arguments
            process.standardOutput = FileHandle.nullDevice
            try! process.run()
            self.process = process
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

    func testFollowsStatusThenStopsTheBridgeOnDisconnect() {
        let bridge = bridge(running: "pb.log('Hello'); pb.RekordboxSide().report(); time.sleep(60)")
        bridge.connect(BridgeSettings(role: .rekordbox))
        XCTAssertEqual(bridge.phase, .starting)
        wait(bridge) { $0 == .running(BridgeStatus(up: false)) }
        XCTAssertEqual(bridge.log.map(\.text), ["Hello"])
        bridge.disconnect()
        XCTAssertEqual(bridge.phase, .off)
        let deadline = Date().addingTimeInterval(5)
        while process!.isRunning, Date() < deadline { usleep(50000) }
        XCTAssertFalse(process!.isRunning, "the bridge kept running")
    }

    func testBridgeErrorIsShown() {
        let bridge = bridge(running: "pb.FEED.send('error', text='No luck')")
        bridge.connect(BridgeSettings(role: .rekordbox))
        wait(bridge) { $0 == .failed("No luck") }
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
        _ = try Command.output("/usr/bin/osacompile", ["-o", compiled, "-e", AdminLauncher.source])
    }
}
