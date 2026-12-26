import XCTest
@testable import BridgeCore

/// Two rekordbox computers that share one set of decks.
final class TwoComputersTests: LoopbackTestCase {
    private static let other = MAC(Bytes([0x02, 0, 0, 0, 0, 0x99]))!
    private static let deckIP = IPv4("10.77.83.129")!
    private let addresses = [IPv4("10.77.83.183")!, IPv4("10.77.83.184")!]
    private let macs = [Sample.remote, TwoComputersTests.other]
    private var remotes: [RekordboxSide] = [], remotePorts: [FakePort] = []
    private var decks: DecksSide!, atDecks: FakePort!

    override func setUpWithError() throws {
        try super.setUpWithError()
        (remotes, remotePorts) = ([], [])
        decks = DecksSide(to: "", readAhead: true)
        decks.dhcp = DHCPServer()
        atDecks = FakePort()
        decks.port = atDecks
        for _ in 0 ..< 2 {
            let side = RekordboxSide(), port = FakePort(), tunnel = try Tunnel(bind: loopback)
            (side.tunnel, side.port) = (tunnel, port)
            decks.links.append(.init(try Tunnel(bind: loopback, peer: tunnel.socket.local)))
            remotes.append(side)
            remotePorts.append(port)
        }
        for side in remotes + [decks] as [BridgeSide] {
            side.startReader()
            Thread.detachNewThread { try? side.loop() }
        }
        waitUntil { self.decks.state.sync { self.decks.links.allSatisfy(\.tunnel.isUp) } }
        waitUntil { self.remotes.allSatisfy { side in side.state.sync { side.tunnel!.isUp } } }
    }

    override func tearDown() {
        (remotes + [decks] as [BridgeSide]).forEach { $0.stop() }
        super.tearDown()
    }

    private func hello(_ index: Int) -> Bytes { Sample.announcement(macs[index], "rekordbox", ip: "\(addresses[index])") }

    private func join() {
        let deck = Sample.announcement(Sample.deck, ip: "\(Self.deckIP)")
        atDecks.deliver(deck)
        waitUntil { self.remotePorts.allSatisfy { $0.written.contains(deck) } }
        for index in 0 ..< 2 {
            remotePorts[index].deliver(hello(index))
            waitUntil { self.atDecks.written.contains(self.hello(index)) }
        }
    }

    private func toRemote(_ index: Int, port: UInt16 = 50002, from mac: MAC = Sample.deck) -> Bytes {
        UDPPacket.build(from: mac, Self.deckIP, 40000, to: macs[index], addresses[index], port, ProLink.magic + [5, 1, 2, 3])
    }

    func testEachGetsItsOwnTrafficAndSeesTheOther() {
        join()
        waitUntil { self.remotePorts[0].written.contains(self.hello(1)) && self.remotePorts[1].written.contains(self.hello(0)) }
        let present = remotes[0].state.sync { remotes[0].present() }
        XCTAssertEqual(present.count, 2) // A deck and its own rekordbox. The other one isn't a deck.
        XCTAssertEqual(present.filter { $0.kind == .rekordbox }.map(\.ip), ["\(addresses[0])"])

        for index in 0 ..< 2 {
            let frame = toRemote(index)
            atDecks.deliver(frame)
            waitUntil { self.remotePorts[index].written.contains(frame) }
            XCTAssertFalse(remotePorts[1 - index].written.contains(frame))
            let answer = Sample.unicast(macs[index], Sample.deck, size: 1400)
            remotePorts[index].deliver(answer)
            waitUntil { self.atDecks.written.contains(answer) }
        }
        let status = decks.state.sync { decks.status() }
        XCTAssertEqual(status.links.map(\.up), [true, true])
        XCTAssertEqual(status.links.map(\.hasRekordbox), [true, true])
        XCTAssertEqual(status.devices.filter { $0.kind == .rekordbox }.count, 2)
        XCTAssertEqual(status.problems, [])
    }

    func testTheyCanAgreeOnNumbersButNotReachEachOthersFiles() {
        join()
        let number = toRemote(1, port: 50000, from: macs[0]), files = Sample.unicast(macs[0], macs[1])
        remotePorts[0].deliver(files)
        remotePorts[0].deliver(toRemote(1, port: 2049, from: macs[0]))
        remotePorts[0].deliver(number)
        waitUntil { self.remotePorts[1].written.contains(number) }
        XCTAssertFalse(remotePorts[1].written.contains(files))
        XCTAssertFalse(remotePorts[1].written.contains { UDPPacket($0)?.destinationPort == 2049 })
        XCTAssertFalse(atDecks.written.contains(number))
    }

    func testOneCannotPoseAsTheOther() {
        join()
        let fake = Sample.unicast(macs[0], Sample.deck, size: 200), real = Sample.unicast(macs[1], Sample.deck, size: 300)
        remotePorts[1].deliver(fake)
        remotePorts[1].deliver(real)
        waitUntil { self.atDecks.written.contains(real) }
        XCTAssertFalse(atDecks.written.contains(fake))
    }

    func testOneCarriesOnWhenTheOtherDrops() {
        join()
        remotes[0].stop()
        let before = atDecks.written.filter { $0 == hello(0) }.count
        waitUntil { self.atDecks.written.filter { $0 == self.hello(0) }.count > before } // The bridge stands in.
        XCTAssertEqual(addresses.map { ip in decks.state.sync { decks.isReachable(ip) } }, [false, true])
        let frame = toRemote(1)
        atDecks.deliver(frame)
        waitUntil { self.remotePorts[1].written.contains(frame) }
        let tunnel = decks.links[0].tunnel
        let status = decks.state.sync {
            tunnel.clock = { ProcessInfo.processInfo.systemUptime + Tunnel.timeout }
            decks.bridgeGap()
            return decks.status()
        }
        XCTAssertEqual(status.links.map(\.up), [false, true])
        XCTAssertTrue(status.up)
        XCTAssertEqual(status.links.map(\.isBridgingGap), [true, false])
    }

    // MARK: - Separate libraries

    private func from(_ index: Int, _ frame: Bytes) -> Bytes {
        var frame = frame
        frame.overwrite(at: 26, with: addresses[index].bytes)
        return frame
    }

    private func to(_ index: Int, _ frame: Bytes) -> Bytes {
        var frame = frame
        frame.overwrite(at: 30, with: addresses[index].bytes)
        return frame
    }

    private func keepAlive(_ index: Int, number: UInt8) -> Bytes {
        var frame = hello(index)
        frame.overwrite(at: UDPPacket(frame)!.payloadOffset + 0x24, with: [number])
        return frame
    }

    func testTracksWithTheSameNumber() {
        var watch = PlayerWatch()
        for index in 0 ..< 2 {
            watch.fromRekordbox(keepAlive(index, number: UInt8(17 + index)))
            watch.fromRekordbox(from(index, DatabaseSample.segment(DatabaseSample.item(1, 0x04, 5, "From \(index)"), at: 0)))
            var status = DatabaseSample.status(UInt8(1 + index), track: 5)
            status.overwrite(at: UDPPacket(status)!.payloadOffset + 0x28, with: [UInt8(17 + index)])
            watch.fromDeck(status, now: 0)
        }
        XCTAssertEqual(watch.current(now: 0).map(\.name), ["From 0", "From 1"])
        XCTAssertEqual([1, 2].map { watch.track(on: $0)?.server }, addresses)
    }

    func testFoldersWithTheSameHandle() {
        var watch = LoadWatch()
        for (index, name) in ["Volumes", "Users"].enumerated() {
            watch.fromDeck(to(index, NFSSample.lookup(1, in: NFSSample.root, name)), now: 0)
            watch.fromRekordbox(from(index, NFSSample.found(1, handle: 1)), now: 0)
        }
        watch.fromDeck(to(0, NFSSample.lookup(2, in: NFSSample.handle(1), "SSD")), now: 1)
        watch.fromRekordbox(from(0, NFSSample.failed(2, 2)), now: 1)
        XCTAssertEqual(watch.failure(now: 1), .init(reason: .missingDrive, name: "SSD"))
    }

    /// Learns where paths start on each computer, then prepares a track that only the second one has.
    func testReadAheadAsksWhoeverCanAnswer() throws {
        let readAhead = ReadAhead(), folder = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        readAhead.store = TrackStore(folder: folder)
        readAhead.store?.reserve = 0
        var sent: [Bytes] = [], gone: IPv4?
        readAhead.toRekordbox = { if UDPPacket($0)?.sourcePort == ReadAhead.ownPort { sent.append($0) } }
        func destination(_ frame: Bytes) -> IPv4? { IPv4(frame.bytes(at: 30, count: 4)) }
        readAhead.isReachable = { $0 != gone }
        for index in 0 ..< 2 {
            let path = DatabaseSample.item(1, DatabaseStreams.Item.path, 5, "/Music/Song")
            readAhead.fromRekordbox(from(index, DatabaseSample.segment(path, at: 0)), now: 0)
            readAhead.fromDeck(to(index, NFSSample.lookup(1, in: NFSSample.root, "Music")), now: 0)
        }
        XCTAssertEqual(Set(sent.compactMap(destination)), Set(addresses))
        func ask(_ time: TimeInterval) -> [Bytes] {
            sent = []
            readAhead.tick(now: time)
            return sent
        }
        gone = addresses[0]
        XCTAssertEqual(Set(ask(1).compactMap(destination)), [addresses[1]]) // No retries are wasted on the other.
        gone = nil
        readAhead.prepare(["/Else"])
        var asked: [IPv4] = [], time: TimeInterval = 20 // After the searches for the loads have ended.
        for _ in 0 ..< 20 { time += 5; _ = ask(time) }
        for _ in 0 ..< 2 {
            time += 5
            let call = try XCTUnwrap(ask(time).last), transaction = try XCTUnwrap(UDPPacket(call)?.payload.uint32(at: 0))
            let server = try XCTUnwrap(destination(call)), index = try XCTUnwrap(addresses.firstIndex(of: server))
            asked.append(server)
            readAhead.fromRekordbox(from(index, NFSSample.failed(transaction, 2, port: ReadAhead.ownPort)), now: time)
        }
        _ = ask(time + 1)
        XCTAssertEqual(Set(asked), Set(addresses))
        XCTAssertEqual(readAhead.preparation?.missing, ["/Else"])
    }
}
