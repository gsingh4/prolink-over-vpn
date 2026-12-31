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
        helper.owner = getuid()
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: folder) }

    func testKnowsWhetherItIsInstalledAndCurrent() throws {
        let app = folder.appendingPathComponent("app")
        try Data("version 1".utf8).write(to: app)
        func state(_ requirement: String = "anchor apple", user: uid_t = 501) -> Helper.State {
            helper.state(current: app, app: requirement, user: user)
        }
        XCTAssertEqual(state(), .missing)
        try helper.place(Data(contentsOf: app), at: helper.program, mode: 0o755)
        XCTAssertEqual(state(), .missing)
        try helper.place(PropertyListSerialization.data(fromPropertyList: helper.settings(for: 501, app: "anchor apple"),
                                                        format: .xml, options: 0), at: helper.job, mode: 0o644)
        XCTAssertEqual(state(), .ready)
        XCTAssertEqual(state(user: 502), .missing) // Someone else's.
        XCTAssertEqual(state("anchor trusted"), .outdated) // The app changed, but not the program inside.
        try Data("version 2".utf8).write(to: app)
        XCTAssertEqual(state(), .outdated)
        try helper.place(Data(contentsOf: app), at: helper.program, mode: 0o755)
        XCTAssertEqual(state(), .ready)
        for file in [helper.program, helper.job] { // Others could change it.
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as! Int
            chmod(file.path, 0o777)
            XCTAssertEqual(state(), .outdated)
            chmod(file.path, mode_t(mode))
        }
        helper.owner = 0
        XCTAssertEqual(state(), .outdated)
        let attributes = try FileManager.default.attributesOfItem(atPath: helper.program.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o755)
        try Command.output("/usr/bin/plutil", ["-lint", helper.job.path])
    }

    func testPinnedLibraryRequest() throws {
        let args = ["rekordbox", "--from-computer"]
        XCTAssertEqual(try Options(request: args + ["100.64.0.8"]).allowedPeer, IPv4("100.64.0.8"))
        for ip in ["192.168.0.1", "invalid"] {
            XCTAssertThrowsError(try Options(request: args + [ip]))
        }
    }

    func testOnlyBridgesCanBeRequested() throws {
        XCTAssertEqual(try Options(request: ["rekordbox"]).action, .rekordbox)
        XCTAssertNoThrow(try Options(request: ["decks", "--to", "100.64.0.1", "--dhcp", "auto", "--interface", "en7", "--read-ahead"]))
        XCTAssertNoThrow(try Options(request: ["decks", "--to", "100.64.0.1", "--also", "100.64.0.2"]))
        for request in [[], ["rehearse"], ["remove-helper"], ["install-helper", "--user", "0", "--app", "anchor apple"],
                        ["serve", "--user", "0", "--app", "anchor apple"], ["answer"], ["--help"],
                        ["decks", "--to", "x", "--record", "/etc/x"], ["rekordbox", "--status-socket", "/tmp/x"],
                        ["decks", "--to", "x", "--status-socket", "/tmp/x"]] {
            XCTAssertThrowsError(try Options(request: request), "\(request)")
        }
    }

    func testHelperCommands() throws {
        XCTAssertEqual(try Options(["serve", "--user", "501", "--app", "anchor apple"]).action, .serve(user: 501, app: "anchor apple"))
        XCTAssertEqual(try Options(["install-helper", "--user", "501", "--app", "x"]).action, .installHelper(user: 501, app: "x"))
        XCTAssertEqual(try Options(["remove-helper"]).action, .removeHelper)
        for bad in [["serve", "--user", "501"], ["install-helper", "--app", "x"], ["serve", "--user", "me", "--app", "x"]] {
            XCTAssertThrowsError(try Options(bad), "\(bad)")
        }
        XCTAssertThrowsError(try helper.install(from: folder, user: 501, app: "nonsense("))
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

    /// As app/build.sh signs the app, and as other programs may be signed.
    func testTellsWhetherAProgramHasTheHardenedRuntime() throws {
        let program = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        defer { try? FileManager.default.removeItem(at: program) }
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: program)
        for options in [["--options", "runtime"], []] {
            try Command.output("/usr/bin/codesign", ["--force", "--sign", "-"] + options + [program.path])
            var code: SecStaticCode?
            XCTAssertEqual(SecStaticCodeCreateWithPath(program as CFURL, [], &code), errSecSuccess)
            XCTAssertEqual(try CodeIdentity.hasHardenedRuntime(XCTUnwrap(code)), !options.isEmpty)
        }
    }
}
