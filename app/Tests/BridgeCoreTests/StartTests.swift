import XCTest
@testable import BridgeCore

/// What happens before the two computers are connected.
final class StartTests: LoopbackTestCase {
    private let noTailscale = BridgeError("Tailscale is off", waitingFor: .noTailscale)
    private let noCable = BridgeError("No cable", waitingFor: .noCable)

    private func waits(_ app: FakeApp, for code: ProblemCode) {
        waitUntil { app.statuses.last?.problems.map(\.code) == [code] }
        XCTAssertEqual(app.statuses.last?.waiting, true)
    }

    /// Nobody has to enter their password again after plugging in a cable.
    func testWaitsForWhatIsMissingWhenAnAppStartedIt() throws {
        let app = try FakeApp(), hasTailscale = Flag(), hasCable = Flag(), cable = FakePort()
        defer { app.close() }
        let far = try Tunnel(bind: loopback), near = try Tunnel(bind: loopback, peer: far.socket.local)
        var surroundings = Surroundings.fake(cable, tunnels: [near])
        surroundings.ownAddress = { [noTailscale] in
            guard hasTailscale.isSet else { throw noTailscale }
            return loopback.ip
        }
        surroundings.findDecksPort = { [noCable] requested, patience in
            XCTAssertNil(requested)
            XCTAssertEqual(patience, 1) // The app says what's missing, so it should hear it soon.
            guard hasCable.isSet else { throw noCable }
            return EthernetPort(id: "en7", name: "Fake")
        }
        let side = DecksSide(feed: app.feed, in: surroundings)
        side.runInBackground()
        defer { side.end() }
        waits(app, for: .noTailscale)
        hasTailscale.set()
        waits(app, for: .noCable)
        XCTAssertEqual(cable.written, [])
        hasCable.set()
        waitUntil { far.poll() != nil || far.isUp } // It calls.
        waitUntil { app.statuses.last?.links.first?.up == true }
        XCTAssertEqual(app.statuses.last?.waiting, false)
    }

    func testStopsWithTheReasonInATerminal() {
        var surroundings = Surroundings.fake()
        surroundings.findDecksPort = { [noCable] _, patience in
            XCTAssertEqual(patience, 10)
            throw noCable
        }
        XCTAssertThrowsError(try DecksSide(in: surroundings).run()) { XCTAssertEqual($0 as? BridgeError, self.noCable) }
        surroundings.ownAddress = { [noTailscale] in throw noTailscale }
        XCTAssertThrowsError(try RekordboxSide(in: surroundings).run()) { XCTAssertEqual($0 as? BridgeError, self.noTailscale) }
    }

    func testCanBeStoppedWhileItWaits() throws {
        let app = try FakeApp(), hasEnded = Flag()
        defer { app.close() }
        var surroundings = Surroundings.fake()
        surroundings.ownAddress = { [noTailscale] in throw noTailscale }
        let side = RekordboxSide(feed: app.feed, in: surroundings)
        Thread.detachNewThread {
            do { try side.run() } catch { XCTFail("\(error)") }
            hasEnded.set()
        }
        waits(app, for: .noTailscale)
        side.stop()
        waitUntil { hasEnded.isSet }
    }

    /// The search takes seconds, so a stop can come in the middle of it.
    func testCanBeStoppedWhileItLooksForARouter() {
        let cable = FakePort(), hasEnded = Flag()
        var surroundings = Surroundings.fake(cable)
        surroundings.routerPatience = 60
        let side = DecksSide(dhcp: .on, in: surroundings)
        Thread.detachNewThread {
            do { try side.run() } catch { XCTFail("\(error)") }
            hasEnded.set()
        }
        waitUntil { !cable.written.isEmpty }
        side.end()
        waitUntil { hasEnded.isSet }
        XCTAssertEqual(cable.written.count, 1)
        XCTAssertNil(side.state.sync { side.dhcp })
    }

    func testStopsLookingForARouterWhenStopped() throws {
        let cable = FakePort(), side = try DecksSide(dhcp: .on, in: .fake(cable)).started(in: self)
        waitUntil { cable.written.count > 6 } // 4 while starting, then one every 0.01 s.
        side.end()
        let asked = cable.written.count
        Thread.sleep(forTimeInterval: 0.1)
        XCTAssertEqual(cable.written.count, asked)
    }

    func testTheSecondComputerIsADifferentOne() throws {
        var surroundings = Surroundings.fake()
        surroundings.findComputer = { _ in loopback.ip } // Two names for one.
        XCTAssertThrowsError(try DecksSide(computers: 2, in: surroundings).start()) {
            XCTAssertEqual($0.localizedDescription, "--to and --also are the same computer.")
        }
    }

    /// rekordbox's adapter only gets going once there is something at the other end.
    func testRekordboxSideUsesItsAdapterOnceConnected() throws {
        let adapter = FakePort(), far = try Tunnel(bind: loopback), near = try Tunnel(bind: loopback, peer: far.socket.local)
        let side = RekordboxSide(in: .fake(adapter, tunnels: [far]))
        side.runInBackground()
        let frame = Sample.announcement(Sample.remote, "rekordbox")
        adapter.deliver(frame)
        waitUntil { side.state.sync { !side.links.isEmpty } }
        XCTAssertFalse(adapter.isConnected)
        near.hello()
        near.poll()
        waitUntil { near.poll() == frame }
        XCTAssertTrue(adapter.isConnected)
        XCTAssertFalse(adapter.isClosed)
        side.stop()
        XCTAssertTrue(adapter.isClosed)
    }

    func testDoesWhatTheAppAsks() throws {
        let app = try FakeApp()
        defer { app.close() }
        let side = DecksSide(readAhead: true, feed: app.feed, in: .fake())
        side.runInBackground()
        defer { side.end() }
        app.send(.prepare(["/Song.wav"]))
        waitUntil { app.statuses.last?.preparation != nil }
    }
}
