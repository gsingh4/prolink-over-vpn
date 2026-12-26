import XCTest
@testable import BridgeCore

final class HelperTests: XCTestCase {
    private var folder: URL!
    private var helper = Helper()

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        helper = Helper()
        helper.program = folder.appendingPathComponent("tools/helper")
        helper.job = folder.appendingPathComponent("jobs/helper.plist")
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    func testKnowsWhetherItIsInstalledAndCurrent() throws {
        let app = folder.appendingPathComponent("app")
        try Data("version 1".utf8).write(to: app)
        XCTAssertEqual(helper.state(current: app, user: 501), .missing)
        try helper.place(Data(contentsOf: app), at: helper.program, mode: 0o755)
        XCTAssertEqual(helper.state(current: app, user: 501), .missing)
        try helper.place(PropertyListSerialization.data(fromPropertyList: helper.settings(for: 501), format: .xml, options: 0),
                         at: helper.job, mode: 0o644)
        XCTAssertEqual(helper.state(current: app, user: 501), .ready)
        XCTAssertEqual(helper.state(current: app, user: 502), .outdated)
        try Data("version 2".utf8).write(to: app)
        XCTAssertEqual(helper.state(current: app, user: 501), .outdated)
        try helper.place(Data(contentsOf: app), at: helper.program, mode: 0o755)
        XCTAssertEqual(helper.state(current: app, user: 501), .ready)
        let attributes = try FileManager.default.attributesOfItem(atPath: helper.program.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o755)
        try Command.output("/usr/bin/plutil", ["-lint", helper.job.path])
    }

    func testOnlyBridgesCanBeRequested() throws {
        XCTAssertEqual(try Options(request: ["rekordbox"]).action, .rekordbox)
        XCTAssertNoThrow(try Options(request: ["decks", "--to", "100.64.0.1", "--dhcp", "auto", "--interface", "en7", "--read-ahead"]))
        XCTAssertNoThrow(try Options(request: ["decks", "--to", "100.64.0.1", "--also", "100.64.0.2"]))
        for request in [[], ["rehearse"], ["remove-helper"], ["install-helper", "--user", "0"], ["serve", "--user", "0"], ["--help"],
                        ["decks", "--to", "x", "--record", "/etc/x"], ["rekordbox", "--status-socket", "/tmp/x"],
                        ["decks", "--to", "x", "--status-socket", "/tmp/x"]] {
            XCTAssertThrowsError(try Options(request: request), "\(request)")
        }
    }

    func testRequestsAreOneShortLine() throws {
        func request(_ data: Data) throws -> (arguments: [String], rest: Int) {
            var ends: [Int32] = [0, 0]
            socketpair(AF_UNIX, SOCK_STREAM, 0, &ends)
            defer { close(ends[0]) }
            _ = data.withUnsafeBytes { write(ends[1], $0.baseAddress, $0.count) }
            close(ends[1])
            let arguments = try Helper.request(from: ends[0])
            var rest = Bytes(repeating: 0, count: 100)
            return (arguments, read(ends[0], &rest, rest.count))
        }
        let result = try request(Data("[\"rekordbox\"]\nnext".utf8))
        XCTAssertEqual(result.arguments, ["rekordbox"])
        XCTAssertEqual(result.rest, 4) // Left for whoever reads next.
        for bad in ["", "[\"rekordbox\"]", "nonsense\n", "{}\n", String(repeating: " ", count: 5000) + "[]\n"] {
            XCTAssertThrowsError(try request(Data(bad.utf8)))
        }
    }
}
