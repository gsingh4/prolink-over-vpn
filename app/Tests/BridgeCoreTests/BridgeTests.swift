import XCTest
@testable import BridgeCore

let loopback = Endpoint(ip: IPv4("127.0.0.1")!, port: 0)

extension Tunnel {
    /// Handles one datagram, and returns the frame if that completed one.
    @discardableResult
    func poll() -> Bytes? { socket.receive().flatMap { handle($0.data, from: $0.sender) } }
}

class LoopbackTestCase: XCTestCase {
    private let tailnet = Tunnel.tailnet

    override func setUpWithError() throws { Tunnel.tailnet = IPv4Network(IPv4("127.0.0.0")!, prefix: 8) }
    override func tearDown() { Tunnel.tailnet = tailnet }
}

final class TunnelTests: LoopbackTestCase {
    private var remote: Tunnel!, decks: Tunnel!

    override func setUpWithError() throws {
        try super.setUpWithError()
        remote = try Tunnel(bind: loopback)
        decks = try Tunnel(bind: loopback, peer: remote.socket.local)
        decks.hello()
        remote.poll()
        decks.poll()
    }

    func testHelloBringsBothEndsUp() throws {
        XCTAssertTrue(remote.isUp && decks.isUp)
        XCTAssertLessThan(try XCTUnwrap(decks.roundTrip), 1000)
        XCTAssertEqual(decks.peerVersion, Tunnel.version)
        decks.clock = { ProcessInfo.processInfo.systemUptime + 7 }
        XCTAssertFalse(decks.isUp)
    }

    func testLargeFrameSurvivesBothWays() {
        let frame = Sample.unicast(Sample.deck, Sample.remote, size: 1472)
        XCTAssertEqual(frame.count, 1514)
        decks.send(frame)
        XCTAssertNil(remote.poll())
        XCTAssertEqual(remote.poll(), frame)
        remote.send(frame)
        XCTAssertNil(decks.poll())
        XCTAssertEqual(decks.poll(), frame)
    }

    func testDatagramsFitTailscale() {
        XCTAssertLessThanOrEqual(Tunnel.chunk + Tunnel.headerSize + 28, 1280)
    }

    func testLostFragmentsDoNotPileUp() {
        for number in 0 ..< 500 {
            XCTAssertNil(remote.handle([0x50, 0x42, 3, 0x02] + Bytes(UInt32(number)) + [1], from: decks.socket.local))
        }
        XCTAssertLessThanOrEqual(remote.partialCount, 65)
    }

    func testBrokenDatagramsAreIgnored() {
        for data in [[], [0x50], [0x50, 0x42, 3, 0x11, 0, 0, 0], [0x50, 0x42, 3, 0, 0, 0, 0, 1],
                     [0x50, 0x42, 9, 0, 0, 0, 0, 1], [0x50, 0x42, 3, 0x11, 0, 0, 0, 1]] as [Bytes] {
            XCTAssertNil(remote.handle(data, from: decks.socket.local))
        }
    }

    func testSecondCallerCannotTakeOver() throws {
        let other = try Tunnel(bind: loopback, peer: remote.socket.local)
        other.hello()
        remote.poll()
        XCTAssertEqual(remote.peer, decks.socket.local)
    }

    /// What the app reads, all the way from the deck's request.
    func testStatusIncludesFailedLoads() throws {
        let start = ProcessInfo.processInfo.systemUptime
        for readAhead in [false, true] {
            let side = DecksSide(to: "", readAhead: readAhead)
            var now: TimeInterval = 100, isConnected = true
            decks.clock = { start + (isConnected ? 0 : Tunnel.timeout + 1) }
            (side.tunnel, side.clock) = (decks, { now })
            side.fromPort(Sample.announcement(Sample.deck))
            side.fromTunnel(Sample.announcement(Sample.remote, "rekordbox", ip: "\(NFSSample.serverIP)"))
            side.fromPort(NFSSample.lookup(1, in: NFSSample.root, "Volumes"))
            side.fromTunnel(NFSSample.found(1, handle: 1))
            side.fromPort(NFSSample.lookup(2, in: NFSSample.handle(1), "Music SSD"))
            side.fromTunnel(NFSSample.failed(2, 2))
            isConnected = false
            XCTAssertEqual(side.status().problems, []) // Not connected, which matters more.
            isConnected = true
            let line = BridgeMessage.status(side.status()).line
            XCTAssertTrue(String(decoding: line, as: UTF8.self).contains(#""name":"Music SSD""#))
            guard case .status(let status)? = BridgeMessage(line: line.dropLast()) else { return XCTFail("no status") }
            XCTAssertEqual(status.problems.map(\.code), [.missingDrive])
            now += BridgeSide.deviceTimeout + 1
            side.fromPort(Sample.announcement(Sample.deck))
            XCTAssertEqual(side.status().problems.map(\.code), [.noRekordbox, .missingDrive]) // The app shows the first.
        }
    }

    func testOldCopyOnTheOtherComputerIsReported() {
        let side = DecksSide(to: "")
        side.tunnel = decks
        XCTAssertNotEqual(side.problems().first?.code, .version)
        remote.send(.helloReply, number: 0) // As version 2 did.
        decks.poll()
        XCTAssertEqual(side.problems().first?.code, .version)
        XCTAssertTrue(side.problems()[0].text.contains("version 1 or 2"))
    }

    /// The answer got lost with the link, so it isn't rekordbox's fault.
    func testADropoutIsNotShownAsAFailedLoad() {
        for hasDropped in [false, true] {
            let side = DecksSide(to: ""), start = ProcessInfo.processInfo.systemUptime
            var now = start
            (side.tunnel, side.clock) = (decks, { now })
            decks.clock = { hasDropped ? now : start }
            side.fromPort(Sample.announcement(Sample.deck))
            side.fromTunnel(Sample.announcement(Sample.remote, "rekordbox", ip: "\(NFSSample.serverIP)"))
            side.fromPort(NFSSample.lookup(1, in: NFSSample.root, "Users"))
            now += 2
            side.bridgeGap()
            now += 1
            XCTAssertEqual(side.loadProblems().map(\.code), hasDropped ? [] : [.blocked])
        }
    }

    /// Twice as long as the deck's silence would allow, because the track is loaded.
    func testStatusTellsHowMuchOfALoadedTrackIsHere() throws {
        let side = DecksSide(to: "", readAhead: true), readAhead = try XCTUnwrap(side.readAhead), size = 2_000_000
        var now: TimeInterval = 100, sent: [UDPPacket] = []
        side.tunnel = decks
        side.clock = { now }
        readAhead.toRekordbox = { frame in
            if let udp = UDPPacket(frame), udp.sourcePort == ReadAhead.ownPort { sent.append(udp) }
        }
        func answer(_ payload: Bytes) {
            UDPPacket.fragments(from: Sample.remote, NFSSample.serverIP, NFS.port, to: Sample.deck, NFSSample.deckIP,
                                ReadAhead.ownPort, payload, id: UInt16(truncatingIfNeeded: sent.count)).forEach(side.fromTunnel)
        }
        func fetched() -> [Double?] {
            side.fromPort(DatabaseSample.status(1, track: 5))
            side.fromPort(DatabaseSample.status(2, track: 5, slot: 3)) // The same number, but on a USB stick.
            return side.status().players.map(\.fetched)
        }
        side.fromPort(Sample.announcement(Sample.deck))
        side.fromTunnel(Sample.announcement(Sample.remote, "rekordbox", ip: "\(NFSSample.serverIP)"))
        side.fromTunnel(DatabaseSample.segment(DatabaseSample.item(1, DatabaseStreams.Item.path, 5, "/Song.wav"), at: 0))
        XCTAssertEqual(fetched(), [nil, nil])
        side.fromPort(NFSSample.lookup(1, in: NFSSample.root, "Song.wav"))
        let attributes = Bytes(repeating: 0, count: 20) + Bytes(UInt32(size)) + Bytes(repeating: 0, count: 44)
        let transaction = try XCTUnwrap(sent.first?.payload.uint32(at: 0))
        answer([transaction, 1, 0, 0, 0, 0, 0].flatMap { Bytes($0) } + NFSSample.handle(1) + attributes)
        XCTAssertEqual(fetched(), [0, nil])
        sent.removeFirst()
        for _ in 0 ..< 40 {
            now += 1
            let asked = sent
            sent = []
            for request in asked {
                guard let call = NFS.Call(request.payload), case .read(_, let offset, let count, _) = call.kind else { continue }
                answer(NFS.readReply(call.transaction, attributes: attributes, Bytes(repeating: 1, count: min(count, size - offset))))
            }
            _ = fetched()
            side.whileUp(now: now)
        }
        XCTAssertEqual(fetched(), [1, nil])
    }
}

extension DecksSide {
    convenience init(to peer: String, dhcp: DHCPMode? = nil, readAhead: Bool = false) {
        self.init(DecksOptions(to: peer, also: nil, interface: nil, dhcp: dhcp, record: nil, readAhead: readAhead))
    }
}

extension BridgeSide {
    func fromTunnel(_ frame: Bytes) { fromTunnel(frame, links[0]) }
}

final class SideTests: XCTestCase {
    private var now: TimeInterval = 100

    private func see(_ side: BridgeSide, _ mac: MAC, _ ip: String, _ kind: BridgeStatus.Device.Kind = .deck) {
        side.clock = { self.now }
        side.announce(Sample.announcement(mac, ip: ip), kind) { _, _ in "" }
    }

    func testDecksSideExplainsEachStage() {
        let side = DecksSide(to: "")
        side.dhcp = DHCPServer()
        XCTAssertEqual(side.problems().map(\.code), [.noDecks])
        see(side, Sample.deck, "169.254.223.189")
        XCTAssertEqual(side.problems().map(\.code), [.oldAddress])
        XCTAssertEqual(side.problems()[0].name, "CDJ-3000")
        see(side, Sample.deck, "10.77.83.50")
        XCTAssertEqual(side.problems().map(\.code), [.noRekordbox])
        see(side, Sample.remote, "10.77.83.60", .rekordbox)
        XCTAssertEqual(side.problems(), [])
        now += BridgeSide.deviceTimeout + 1
        XCTAssertEqual(side.problems().map(\.code), [.noDecks])
    }

    /// Both ends see the same thing, so whoever is at either one can fix it.
    func testBothSidesExplainAFailedLoad() throws {
        for side in [DecksSide(to: ""), RekordboxSide()] as [BridgeSide] {
            let tunnel = try Tunnel(bind: loopback)
            side.tunnel = tunnel
            side.clock = { self.now }
            let isDecks = side is DecksSide
            let deck: (Bytes) -> Void = { isDecks ? side.fromPort($0) : side.fromTunnel($0) }
            let rekordbox: (Bytes) -> Void = { isDecks ? side.fromTunnel($0) : side.fromPort($0) }
            deck(Sample.announcement(Sample.deck))
            rekordbox(Sample.announcement(Sample.remote, "rekordbox", ip: "\(NFSSample.serverIP)"))
            XCTAssertEqual(side.loadProblems(), [])
            deck(NFSSample.lookup(1, in: NFSSample.root, "Volumes"))
            rekordbox(NFSSample.found(1, handle: 1))
            deck(NFSSample.lookup(2, in: NFSSample.handle(1), "Music SSD"))
            rekordbox(NFSSample.failed(2, 2))
            XCTAssertEqual(side.loadProblems().map(\.code), [.missingDrive])
            XCTAssertEqual(side.loadProblems()[0].name, "Music SSD")
            rekordbox(DatabaseSample.segment(DatabaseSample.item(1, 0x04, 5, "Title"), at: 0))
            deck(DatabaseSample.status(1, track: 5))
            XCTAssertEqual(side.players.current(now: now).map(\.name), ["Title"])
        }
    }

    /// rekordbox never sees a lookup that read-ahead answers, but the load is fine.
    func testAnswersFromReadAheadAreNotFailedLoads() throws {
        let side = DecksSide(to: "", readAhead: true), readAhead = try XCTUnwrap(side.readAhead)
        side.tunnel = try Tunnel(bind: loopback)
        side.clock = { self.now }
        var sent: [Bytes] = []
        readAhead.toRekordbox = { sent.append($0) }
        func tellPath(_ name: String, at sequence: UInt32) -> Int {
            let data = DatabaseSample.item(1, DatabaseStreams.Item.path, 5, "/Users/\(name)")
            side.fromTunnel(DatabaseSample.segment(data, at: sequence))
            return data.count
        }
        side.fromPort(Sample.announcement(Sample.deck))
        side.fromTunnel(Sample.announcement(Sample.remote, "rekordbox", ip: "\(NFSSample.serverIP)"))
        let next = tellPath("a", at: 0)
        side.fromPort(NFSSample.lookup(1, in: NFSSample.root, "Users"))
        side.fromTunnel(NFSSample.found(1, handle: 1))
        _ = tellPath("b", at: UInt32(next))
        let ours = try XCTUnwrap(sent.last.flatMap(UDPPacket.init)), transaction = try XCTUnwrap(ours.payload.uint32(at: 0))
        XCTAssertEqual(ours.sourcePort, ReadAhead.ownPort)
        side.fromTunnel(NFSSample.found(transaction, handle: 1, port: ReadAhead.ownPort))
        sent = []
        side.fromPort(NFSSample.lookup(2, in: NFSSample.root, "Users"))
        XCTAssertEqual(sent, [])
        now += LoadWatch.patience + 1
        XCTAssertEqual(side.loadProblems(), [])
    }

    func testRekordboxSideExplainsEachStage() {
        let side = RekordboxSide()
        XCTAssertEqual(side.problems().map(\.code), [.noDecks])
        see(side, Sample.deck, "10.77.83.50")
        XCTAssertEqual(side.problems().map(\.code), [.noRekordbox])
        see(side, Sample.remote, "10.77.83.60", .rekordbox)
        XCTAssertEqual(side.problems(), [])
        side.addressProblem = .init(.clash)
        XCTAssertEqual(side.problems().map(\.code), [.clash])
    }

    func testWhoHandsOutAddresses() throws {
        func hasServer(_ mode: DecksSide.DHCPMode?, router: Bool) throws -> Bool {
            let side = DecksSide(to: "", dhcp: mode)
            side.routerAnswers = { router }
            try side.checkDHCP()
            return side.state.sync { side.dhcp != nil }
        }
        XCTAssertTrue(try hasServer(.auto, router: false))
        XCTAssertFalse(try hasServer(.auto, router: true))
        XCTAssertTrue(try hasServer(.on, router: false))
        XCTAssertFalse(try hasServer(nil, router: false))
        XCTAssertThrowsError(try hasServer(.on, router: true))
    }

    func testStopsHandingOutAddressesWhenRouterIsPluggedIn() throws {
        let side = DecksSide(to: "", dhcp: .auto), router = Flag()
        side.routerCheckInterval = 0.01
        side.routerAnswers = { router.isSet }
        try side.checkDHCP()
        XCTAssertNotNil(side.state.sync { side.dhcp })
        router.set()
        waitUntil { side.state.sync { side.dhcp == nil } }
    }

    func testRouterIsFoundFromItsReply() throws {
        let side = DecksSide(to: "", dhcp: .auto), cable = FakePort()
        side.port = cable
        side.startReader()
        cable.onWrite = { query in // Answer as a router would.
            let id = DHCP.transaction(UDPPacket(query)!)!
            var reply = Sample.dhcpReply(to: Sample.router, [53, 1, 2])
            reply.overwrite(at: 42 + 4, with: Bytes(id))
            cable.deliver(reply)
        }
        try side.checkDHCP()
        XCTAssertNil(side.state.sync { side.dhcp })
    }
}

/// Both ends of the bridge, with only the network adapters faked.
final class SessionTests: LoopbackTestCase {
    func testSession() throws {
        let remote = RekordboxSide(), decks = DecksSide(to: "")
        let atRekordbox = FakePort(), atDecks = FakePort()
        let tunnel = try Tunnel(bind: loopback)
        remote.tunnel = tunnel
        decks.tunnel = try Tunnel(bind: loopback, peer: tunnel.socket.local)
        decks.dhcp = DHCPServer()
        decks.filter = DeckFilter(hostMACs: [Sample.host])
        remote.port = atRekordbox
        decks.port = atDecks
        for side in [remote, decks] {
            side.startReader()
            Thread.detachNewThread { try? side.loop() }
        }
        defer { [remote, decks].forEach { $0.stop() } }
        waitUntil { [remote, decks].allSatisfy { side in side.state.sync { side.tunnel!.isUp } } }

        // The remote computer gets an address through the tunnel.
        atRekordbox.deliver(Sample.dhcpRequest(Sample.remote, DHCP.discover))
        waitUntil { atRekordbox.written.contains { Sample.options($0)[53] == [DHCP.offer] } }
        // Decks and rekordbox discover each other.
        atDecks.deliver(Sample.announcement(Sample.deck))
        waitUntil { atRekordbox.written.contains(Sample.announcement(Sample.deck)) }
        atRekordbox.deliver(Sample.announcement(Sample.remote, "rekordbox"))
        waitUntil { atDecks.written.contains(Sample.announcement(Sample.remote, "rekordbox")) }
        // A full-size frame of track data arrives intact.
        let data = Sample.unicast(Sample.remote, Sample.deck, size: 1472)
        atRekordbox.deliver(data)
        waitUntil { atDecks.written.contains(data) }

        let status = decks.state.sync { decks.status() }
        XCTAssertEqual(status.problems, [])
        XCTAssertEqual(Set(status.devices.map(\.name)), ["CDJ-3000", "rekordbox"])
        XCTAssertEqual(status.links.map(\.ip), ["127.0.0.1"])
        XCTAssertNotNil(status.links[0].speed)
        XCTAssertNil(status.links[0].loss) // Too early to tell.
        for _ in 0 ..< LinkMeter.enough { atRekordbox.deliver(Sample.announcement(Sample.remote, "rekordbox")) }
        waitUntil { decks.state.sync { decks.status().links[0].loss } == 0 }
    }

    /// A deck reads a track from rekordbox through both ends of the bridge.
    private func readTrack(readAhead: Bool) throws -> (replies: [Bytes], readsAtRekordbox: Int) {
        let remote = RekordboxSide(), decks = DecksSide(to: "", readAhead: readAhead)
        let atRekordbox = FakePort(), atDecks = FakePort(), tunnel = try Tunnel(bind: loopback)
        remote.tunnel = tunnel
        decks.tunnel = try Tunnel(bind: loopback, peer: tunnel.socket.local)
        remote.port = atRekordbox
        decks.port = atDecks
        let words = [1, 0x81A4, 1, 501, 20, UInt32(Self.track.count), 4096, 0, 1, 2, 7, 0, 0, 1, 0, 0, 0] as [UInt32]
        let deckIP = IPv4("10.77.83.129")!, serverIP = IPv4("10.77.83.183")!, handle = Bytes(repeating: 7, count: 32)
        var id: UInt16 = 0
        atRekordbox.onWrite = { frame in
            guard let udp = UDPPacket(frame), let call = NFS.Call(udp.payload),
                  case .read(_, let offset, let count, _) = call.kind else { return }
            id += 1
            let data = Bytes(Self.track[offset ..< min(offset + count, Self.track.count)])
            UDPPacket.fragments(from: Sample.remote, serverIP, NFS.port, to: Sample.deck, deckIP, udp.sourcePort,
                                NFS.readReply(call.transaction, attributes: words.flatMap { Bytes($0) }, data), id: id)
                .forEach(atRekordbox.deliver)
        }
        for side in [remote, decks] {
            side.startReader()
            Thread.detachNewThread { try? side.loop() }
        }
        defer { [remote, decks].forEach { $0.stop() } }
        waitUntil { [remote, decks].allSatisfy { side in side.state.sync { side.tunnel!.isUp } } }
        atDecks.deliver(Sample.announcement(Sample.deck))
        atRekordbox.deliver(Sample.announcement(Sample.remote, "rekordbox"))
        waitUntil { atDecks.written.contains(Sample.announcement(Sample.remote, "rekordbox")) }

        var replies: [Bytes] = []
        for (index, offset) in stride(from: 0, to: Self.track.count, by: 8192).enumerated() {
            let call = NFS.readCall(UInt32(index), header: LinkSimulation.header, handle, offset: offset, count: 8192)
            atDecks.deliver(UDPPacket.build(from: Sample.deck, deckIP, 40000, to: Sample.remote, serverIP, NFS.port, call))
            waitUntil {
                var buffer = FragmentBuffer()
                let found = atDecks.written.compactMap { buffer.add($0, now: 0, isOurs: { _, _ in false }).complete }
                    .first { $0.destinationPort == 40000 && $0.payload.uint32(at: 0) == UInt32(index) }
                if let found { replies.append(NFS.ReadReply(found.payload)?.data ?? []) }
                return found != nil
            }
        }
        XCTAssertFalse(atDecks.written.contains { UDPPacket($0)?.destinationPort == ReadAhead.ownPort })
        XCTAssertEqual(decks.state.sync { decks.extraReport() != nil }, readAhead)
        let ports = atRekordbox.written.compactMap(UDPPacket.init).filter { $0.destinationPort == NFS.port }.map(\.sourcePort)
        XCTAssertEqual(ports.contains(ReadAhead.ownPort), readAhead)
        return (replies, ports.filter { $0 == 40000 }.count)
    }

    private static let track = (0 ..< 200_003).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 5) }

    func testReadAheadIsOffUnlessAskedFor() throws {
        let plain = try readTrack(readAhead: false), ahead = try readTrack(readAhead: true)
        XCTAssertEqual(plain.replies.flatMap { $0 }, Self.track)
        XCTAssertEqual(ahead.replies.flatMap { $0 }, Self.track)
        XCTAssertEqual(plain.readsAtRekordbox, 25)
        XCTAssertEqual(ahead.readsAtRekordbox, 1) // Then the bridge asks instead.
    }

    /// The deck goes on seeing rekordbox. `DropoutTests` has the details.
    func testRidesOutADropout() throws {
        let remote = RekordboxSide(), decks = DecksSide(to: "")
        let atRekordbox = FakePort(), atDecks = FakePort(), tunnel = try Tunnel(bind: loopback)
        remote.tunnel = tunnel
        decks.tunnel = try Tunnel(bind: loopback, peer: tunnel.socket.local)
        (remote.port, decks.port) = (atRekordbox, atDecks)
        for side in [remote, decks] {
            side.startReader()
            Thread.detachNewThread { try? side.loop() }
        }
        defer { [remote, decks].forEach { $0.stop() } }
        waitUntil { [remote, decks].allSatisfy { side in side.state.sync { side.tunnel!.isUp } } }
        let rekordbox = Sample.announcement(Sample.remote, "rekordbox", ip: "10.77.83.183"), deck = Sample.announcement(Sample.deck)
        atDecks.deliver(deck)
        atRekordbox.deliver(rekordbox)
        waitUntil { atDecks.written.contains(rekordbox) && atRekordbox.written.contains(deck) }

        remote.stop() // Its bridge goes quiet.
        let before = atDecks.written.filter { $0 == rekordbox }.count
        waitUntil(10) { atDecks.written.filter { $0 == rekordbox }.count > before }
        XCTAssertTrue(decks.state.sync { decks.links[0].standIn.isActive })
        atDecks.deliver(StandInTests.whoHas("10.77.83.183"))
        waitUntil { atDecks.written.contains { $0.etherType == EtherType.arp } }
        XCTAssertFalse(atRekordbox.written.contains { $0.etherType == EtherType.arp })
    }

    func testLoopEndsWhenAdapterFails() throws {
        let side = DecksSide(to: ""), cable = FakePort()
        side.tunnel = try Tunnel(bind: loopback, peer: loopback)
        side.port = cable
        side.startReader()
        cable.fail()
        XCTAssertThrowsError(try side.loop()) {
            XCTAssertTrue($0.localizedDescription.hasPrefix("The network adapter stopped working"))
        }
    }
}

/// The copy that Windows runs has to understand this one.
final class PythonTests: LoopbackTestCase {
    func testTalksToPython() throws {
        let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        // Listens like the rekordbox side, and sends every frame back.
        let code = """
        import sys, ipaddress
        sys.path.insert(0, sys.argv[1])
        sys.dont_write_bytecode = True
        import prolink_bridge as pb
        pb.TAILNET = ipaddress.ip_network("127.0.0.0/8")
        tunnel = pb.Tunnel(("127.0.0.1", 0), lambda frame: tunnel.send_frame(frame))
        print(tunnel.sock.getsockname()[1], flush=True)
        while True:
            tunnel.poll()
        """
        let python = Process(), output = Pipe()
        python.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        python.arguments = ["-c", code, folder.path]
        python.standardOutput = output
        try python.run()
        defer { python.terminate() }
        let line = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self)
        let port = try XCTUnwrap(UInt16(line.trimmingCharacters(in: .whitespacesAndNewlines)))

        let tunnel = try Tunnel(bind: loopback, peer: Endpoint(ip: loopback.ip, port: port))
        tunnel.hello()
        tunnel.poll()
        XCTAssertTrue(tunnel.isUp)
        XCTAssertEqual(tunnel.peerVersion, Tunnel.version)
        for size in [18, 1158, 1159, 1472, 9000] { // Around the split into datagrams, and jumbo.
            let frame = Sample.unicast(Sample.deck, Sample.remote, size: size)
            // Half a frame, as if the rest got lost, must not affect the next.
            tunnel.send(.frame, fragment: 0x02, number: UInt32(900_000 + size), [1, 2, 3])
            tunnel.send(frame)
            var echoed: Bytes?
            for _ in 0 ..< 10 where echoed == nil { echoed = tunnel.poll() }
            XCTAssertEqual(echoed, frame, "size \(size)")
        }
        // It numbers its frames the same way, so loss can be measured.
        for _ in 0 ..< 120 {
            tunnel.send(Sample.announcement(Sample.deck))
            _ = tunnel.poll()
        }
        XCTAssertEqual(tunnel.meter.loss(now: tunnel.clock() + 1), 0)
    }
}

// MARK: - Helpers

func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) {
    let deadline = Date().addingTimeInterval(timeout)
    while !condition() {
        guard Date() < deadline else { return XCTFail("timed out", file: file, line: line) }
        usleep(5000)
    }
}

final class Flag {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

/// One end of an in-memory cable.
final class FakePort: FramePort {
    private let condition = NSCondition()
    private var inbox: [Bytes] = [], sent: [Bytes] = [], isBroken = false
    var onWrite: ((Bytes) -> Void)?

    var written: [Bytes] { condition.withLock { sent } }

    func deliver(_ frame: Bytes) {
        condition.withLock {
            inbox.append(frame)
            condition.signal()
        }
    }

    func fail() {
        condition.withLock {
            isBroken = true
            condition.signal()
        }
    }

    func read() throws -> [Bytes] {
        try condition.withLock {
            while inbox.isEmpty, !isBroken { condition.wait() }
            if isBroken { throw POSIXError(.ENXIO) }
            defer { inbox = [] }
            return inbox
        }
    }

    func write(_ frame: Bytes) {
        condition.withLock { sent.append(frame) }
        onWrite?(frame)
    }
}
