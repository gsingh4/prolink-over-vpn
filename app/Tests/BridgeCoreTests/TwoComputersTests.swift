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

    /// Such as after swapping the computers' names, or when one was there under another address.
    func testTheOtherCanTakeOverOnceTheFirstHasLeft() {
        join()
        var later: TimeInterval = 0, isDown = false // Only on `state`.
        func pose(_ size: Int) -> Bool {
            let fake = Sample.unicast(macs[0], Sample.deck, size: size), real = Sample.unicast(macs[1], Sample.deck, size: size + 1)
            remotePorts[1].deliver(fake)
            remotePorts[1].deliver(real)
            waitUntil { self.atDecks.written.contains(real) }
            return atDecks.written.contains(fake)
        }
        remotes[0].stop()
        let tunnel = decks.links[0].tunnel
        decks.state.sync {
            decks.clock = { ProcessInfo.processInfo.systemUptime + later }
            tunnel.clock = { ProcessInfo.processInfo.systemUptime + (isDown ? later : 0) }
        }
        XCTAssertFalse(pose(200))

        decks.state.sync { (later, isDown) = (30, true) } // It drops out for longer than devices usually wait.
        waitUntil { self.decks.state.sync { self.decks.status().links[0].isBridgingGap } }
        XCTAssertFalse(pose(300))
        decks.state.sync { isDown = false }
        XCTAssertFalse(pose(400)) // It's back, but hasn't said anything yet.
        decks.state.sync { later += BridgeSide.deviceTimeout + 1 }
        XCTAssertTrue(pose(500))
        let frame = toRemote(0) // Whatever is for it now goes to the other.
        atDecks.deliver(frame)
        waitUntil { self.remotePorts[1].written.contains(frame) }
    }

    func testReadAheadThroughBothConnections() {
        let port: UInt16 = 40000, count = 3 * 8192, handle = NFSSample.handle(10)
        let attributes = [1, 0x81A4, 1, 501, 20, UInt32(count), 4096, 0, 1, 2, 7, 0, 0, 1, 0, 0, 0].flatMap { Bytes($0) }
        join()
        var asked: [[UDPPacket]] = [[], []]
        let lock = NSLock()
        for index in 0 ..< 2 { // Each has another track with the same path, number and handle.
            let (computer, address, mac) = (remotePorts[index], addresses[index], macs[index])
            computer.onWrite = { frame in
                guard let udp = UDPPacket(frame), let call = NFS.Call(udp.payload) else { return }
                lock.withLock { asked[index].append(udp) }
                let reply: Bytes
                switch call.kind {
                case .mount: return
                case .lookup(_, let name, _):
                    reply = [call.transaction, 1, 0, 0, 0, 0, 0].flatMap { Bytes($0) }
                        + (name == "Music" ? NFSSample.handle(1) : handle) + attributes
                case .read:
                    reply = NFS.readReply(call.transaction, attributes: attributes, Bytes(repeating: UInt8(index + 1), count: 8192))
                }
                UDPPacket.fragments(from: mac, address, NFS.port, to: Sample.deck, Self.deckIP, udp.sourcePort, reply,
                                    id: UInt16(truncatingIfNeeded: call.transaction)).forEach(computer.deliver)
            }
        }
        var buffer = FragmentBuffer(), seen = 0, transaction: UInt32 = 0
        /// The deck asks, and waits for the answer.
        func ask(_ index: Int, _ call: (UInt32) -> Bytes) -> Bytes {
            transaction += 1
            var answer: Bytes?
            atDecks.deliver(UDPPacket.build(from: Sample.deck, Self.deckIP, port, to: macs[index], addresses[index], NFS.port,
                                            call(transaction)))
            waitUntil {
                let written = self.atDecks.written
                for frame in written[seen...] {
                    guard let datagram = buffer.add(frame, now: 0, isOurs: { _, _ in false }).complete,
                          datagram.payload.uint32(at: 0) == transaction else { continue }
                    XCTAssertEqual(datagram.source, self.addresses[index])
                    answer = datagram.payload
                }
                seen = written.count
                return answer != nil
            }
            return answer ?? []
        }
        for index in 0 ..< 2 {
            var path = from(index, DatabaseSample.segment(DatabaseSample.item(1, DatabaseStreams.Item.path, 5, "/Music/Song"), at: 0))
            path.overwrite(at: 6, with: macs[index].bytes)
            remotePorts[index].deliver(path)
            waitUntil { self.atDecks.written.contains(path) }
        }
        for index in 0 ..< 2 {
            for (parent, name) in [(NFSSample.root, "Music"), (NFSSample.handle(1), "Song")] {
                XCTAssertNotNil(NFS.LookupReply(ask(index) { NFS.lookupCall($0, header: LinkSimulation.lookupHeader, parent, name) }))
            }
        }
        for block in 0 ..< 3 {
            for index in 0 ..< 2 {
                let answer = ask(index) { NFS.readCall($0, header: LinkSimulation.header, handle, offset: block * 8192, count: 8192) }
                XCTAssertEqual(NFS.ReadReply(answer)?.data, Bytes(repeating: UInt8(index + 1), count: 8192))
            }
        }
        for index in 0 ..< 2 {
            let calls = lock.withLock { asked[index] }
            XCTAssertTrue(calls.contains { $0.sourcePort == ReadAhead.ownPort })
        }
        XCTAssertGreaterThan(decks.state.sync { decks.conversation.readAhead!.answered }, 3)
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
        XCTAssertEqual(watch.failure(now: 1), .init(reason: .missingDrive, name: "SSD", server: addresses[0]))
    }

    func testFailedLoadSaysOnWhichComputer() throws {
        let side = DecksSide(to: "")
        side.links = try ["127.0.0.1", "127.0.0.2"].map { // Neither answers.
            BridgeSide.Link(try Tunnel(bind: loopback, peer: Endpoint(ip: IPv4($0)!, port: 9)))
        }
        side.fromPort(Sample.announcement(Sample.deck, ip: "\(NFSSample.deckIP)"))
        (side.conversation.toDeck, side.conversation.toRekordbox) = ({ _ in }, { _ in })
        for index in 0 ..< 2 {
            let (link, transaction) = (side.links[index], UInt32(index + 1))
            func fail() {
                side.conversation.fromDeck(to(index, NFSSample.lookup(transaction, in: NFSSample.root, "Song.wav")))
                side.conversation.fromRekordbox(from(index, NFSSample.failed(transaction, 2)))
            }
            fail()
            XCTAssertEqual(side.loadProblems().map(\.computer), [nil]) // It hasn't said where it is.
            side.fromTunnel(hello(index), link)
            fail()
            XCTAssertEqual(side.loadProblems().map(\.computer), [link.ip])
        }
    }

    /// Learns where paths start on each computer, then prepares a track that only the second one has.
    func testReadAheadAsksWhoeverCanAnswer() throws {
        let readAhead = ReadAhead(), folder = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        readAhead.store = TrackStore(folder: folder)
        readAhead.store?.reserve = 0
        var sent: [Bytes] = [], gone: IPv4?
        readAhead.toRekordbox = { if UDPPacket($0)?.sourcePort == ReadAhead.ownPort { sent.append($0) } }
        readAhead.isReachable = { $0 != gone }
        readAhead.computers = { 2 }
        for index in 0 ..< 2 {
            let path = DatabaseSample.item(1, DatabaseStreams.Item.path, 5, "/Music/Song")
            readAhead.fromRekordbox(from(index, DatabaseSample.segment(path, at: 0)), now: 0)
            readAhead.fromDeck(to(index, NFSSample.lookup(1, in: NFSSample.root, "Music")), now: 0)
        }
        XCTAssertEqual(Set(sent.compactMap(\.destinationIP)), Set(addresses))
        func ask(_ time: TimeInterval) -> [Bytes] {
            sent = []
            readAhead.tick(now: time)
            return sent
        }
        gone = addresses[0]
        XCTAssertEqual(Set(ask(1).compactMap(\.destinationIP)), [addresses[1]]) // No retries are wasted on the other.
        gone = nil
        readAhead.prepare(["/Else"])
        var asked: [IPv4] = [], time: TimeInterval = 20 // After the searches for the loads have ended.
        for _ in 0 ..< 20 { time += 5; _ = ask(time) }
        for _ in 0 ..< 2 {
            time += 5
            let call = try XCTUnwrap(ask(time).last), transaction = try XCTUnwrap(UDPPacket(call)?.payload.uint32(at: 0))
            let server = try XCTUnwrap(call.destinationIP), index = try XCTUnwrap(addresses.firstIndex(of: server))
            asked.append(server)
            readAhead.fromRekordbox(from(index, NFSSample.failed(transaction, 2, port: ReadAhead.ownPort)), now: time)
        }
        _ = ask(time + 1)
        XCTAssertEqual(Set(asked), Set(addresses))
        XCTAssertEqual(readAhead.preparation?.missing, ["/Else"])
    }

    // MARK: - Preparing from two libraries

    /// Two computers that answer read-ahead's own requests, each with some files in /Music.
    private final class Libraries {
        static let attributes: Bytes = [1, 0x81A4, 1, 501, 20, 100, 4096, 0, 1, 2, 7, 0, 0, 1, 0, 0, 0].flatMap { Bytes(UInt32($0)) }
        let readAhead = ReadAhead()
        let addresses: [IPv4], macs: [MAC], files: [[String]]
        /// Those with no connection, those whose rekordbox is closed, and those with only empty files.
        var gone: Set<Int> = [], closed: Set<Int> = [], empty: Set<Int> = []
        /// Those that find files, but can't read them.
        var unreadable: Set<Int> = []
        /// Files that no reads are answered for, and those that can't be read.
        var silent: Set<String> = [], refused: Set<String> = []
        /// How often each computer was asked for each name.
        private(set) var lookups: [[String: Int]]
        private var sent: [Bytes] = [], time: TimeInterval = 0, sequence: [Int: UInt32] = [:]
        private var transaction: UInt32 = 1000

        init(_ addresses: [IPv4], _ macs: [MAC], _ folder: URL, _ files: [[String]]) {
            (self.addresses, self.macs, self.files, lookups) = (addresses, macs, files, addresses.map { _ in [:] })
            readAhead.store = TrackStore(folder: folder)
            readAhead.store?.reserve = 0
            readAhead.store?.queue = nil // The disk is real, so it can't keep up with a made-up clock.
            readAhead.computers = { addresses.count }
            readAhead.isReachable = { [unowned self] server in !gone.contains { addresses[$0] == server } }
            readAhead.toRekordbox = { [unowned self] in sent.append($0) }
        }

        func progress(_ index: Int) -> Double? { readAhead.progress(of: .init(server: addresses[index], number: 5)) }

        /// rekordbox on this computer restarted.
        func restart(_ index: Int) {
            var mount = ReadAheadTests().mountCall()
            mount.overwrite(at: 0, with: macs[index].bytes)
            mount.overwrite(at: 30, with: addresses[index].bytes)
            readAhead.fromDeck(mount, now: time)
            sent = []
        }

        /// A deck loads something from this computer.
        func show(_ index: Int, _ path: String = "/Music/x") {
            let item = DatabaseSample.item(1, DatabaseStreams.Item.path, 5, path)
            defer { sequence[index, default: 0] += UInt32(item.count) }
            for (offset, frame) in [DatabaseSample.segment(item, at: sequence[index, default: 0]),
                                    NFSSample.lookup(1, in: NFSSample.root, "Music")].enumerated() {
                var frame = frame
                frame.overwrite(at: offset == 0 ? 6 : 0, with: macs[index].bytes)
                frame.overwrite(at: offset == 0 ? 26 : 30, with: addresses[index].bytes)
                offset == 0 ? readAhead.fromRekordbox(frame, now: time) : readAhead.fromDeck(frame, now: time)
            }
        }

        /// What a deck gets when it reads this computer's first file, if that's answered from here.
        func read(_ index: Int) -> Bytes? {
            var answers: [Bytes] = []
            readAhead.toDeck = { answers.append($0) }
            defer { readAhead.toDeck = { _ in } }
            transaction += 1
            let call = NFS.readCall(transaction, header: LinkSimulation.header, NFSSample.handle(10), offset: 0, count: 100)
            readAhead.fromDeck(UDPPacket.build(from: Sample.deck, TwoComputersTests.deckIP, 40000, to: macs[index], addresses[index],
                                               NFS.port, call), now: time)
            return answers.first.flatMap { UDPPacket($0) }.flatMap { NFS.ReadReply($0.payload)?.data }
        }

        func run(_ duration: TimeInterval) {
            let end = time + duration
            while time < end {
                time += 0.1
                readAhead.tick(now: time)
                let frames = sent
                sent = []
                frames.forEach(answer)
            }
        }

        private func answer(_ frame: Bytes) {
            guard let udp = UDPPacket(frame), udp.sourcePort == ReadAhead.ownPort, let call = NFS.Call(udp.payload),
                  let server = frame.destinationIP, let index = addresses.firstIndex(of: server),
                  !gone.contains(index), !closed.contains(index) else { return }
            let reply: Bytes
            switch call.kind {
            case .lookup(_, let name, _):
                lookups[index][name, default: 0] += 1
                let start = [call.transaction, 1, 0, 0, 0, 0].flatMap { Bytes($0) }
                let handle = name == "Music" ? 1 : files[index].firstIndex(of: name).map { UInt8(10 + $0) }
                var attributes = Self.attributes
                if empty.contains(index), name != "Music" { attributes.overwrite(at: 20, with: [0, 0, 0, 0]) }
                reply = start + (handle.map { [0, 0, 0, 0] + NFSSample.handle($0) + attributes } ?? [0, 0, 0, 2])
            case .read(let handle, _, _, _):
                let name = files[index].enumerated().first { NFSSample.handle(UInt8(10 + $0.offset)) == handle }?.element ?? ""
                if silent.contains(name) { return }
                reply = unreadable.contains(index) || refused.contains(name) ? [call.transaction, 1, 0, 0, 0, 0, 13].flatMap { Bytes($0) }
                    : NFS.readReply(call.transaction, attributes: Self.attributes, Bytes(repeating: UInt8(index), count: 100))
            case .mount:
                return
            }
            UDPPacket.fragments(from: macs[index], server, NFS.port, to: Sample.deck, udp.source, ReadAhead.ownPort, reply,
                                id: 1).forEach { readAhead.fromRekordbox($0, now: time) }
        }
    }

    private func libraries(_ files: [[String]], in folder: URL? = nil) -> Libraries {
        if let folder { return Libraries(addresses, macs, folder, files) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("prolink-\(UUID())")
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return Libraries(addresses, macs, folder, files)
    }

    func testPreparesFromTheOneThatIsConnected() {
        for away in 0 ..< 2 {
            let both = libraries([["a"], ["b"]])
            both.show(0)
            both.show(1)
            both.gone = [away]
            both.readAhead.prepare(["/Music/a", "/Music/b", "/Music/none"])
            both.run(20)
            XCTAssertEqual(both.readAhead.preparation, .init(total: 3, ready: 1, isDisconnected: true))
            both.gone = []
            both.run(20)
            XCTAssertEqual(both.readAhead.preparation, .init(total: 3, ready: 2, missing: ["/Music/none"]))
        }
    }

    func testNothingIsMissingUntilBothWereAsked() {
        let both = libraries([["a"], ["b"]])
        both.show(0)
        both.readAhead.prepare(["/Music/b", "/Music/none", "/Music/a"])
        both.run(20)
        XCTAssertEqual(both.readAhead.preparation, .init(total: 3, ready: 1, isWaiting: true))
        both.show(1)
        both.run(20)
        XCTAssertEqual(both.readAhead.preparation, .init(total: 3, ready: 2, missing: ["/Music/none"]))
    }

    func testPreparesWhileOneRekordboxIsClosed() {
        for closed in 0 ..< 2 {
            let both = libraries([["a", "c"], ["b", "d"]])
            both.show(0)
            both.show(1)
            both.closed = [closed]
            both.readAhead.prepare(["/Music/a", "/Music/b", "/Music/c", "/Music/d"])
            both.run(60)
            XCTAssertEqual(both.readAhead.preparation?.ready, 2)
            XCTAssertEqual(both.readAhead.preparation?.missing, [])
        }
    }

    func testCarriesOnWithTheOtherWhenOneLeavesHalfway() {
        for leaving in 0 ..< 2 {
            let both = libraries([["a"], ["b"]])
            both.show(0)
            both.show(1)
            both.run(10)
            both.closed = [0, 1]
            both.readAhead.prepare(["/Music/a", "/Music/b"])
            both.run(0.2) // It's looking for the first one.
            (both.gone, both.closed) = ([leaving], [])
            both.run(60)
            XCTAssertEqual(both.readAhead.preparation, .init(total: 2, ready: 1, isDisconnected: true))
        }
    }

    func testAnEmptyFileMayBeWholeOnTheOther() {
        for empty in 0 ..< 2 {
            let both = libraries([["a"], ["a"]])
            both.show(0)
            both.show(1)
            both.empty = [empty]
            both.readAhead.prepare(["/Music/a"])
            both.run(20)
            XCTAssertEqual(both.readAhead.preparation, .init(total: 1, ready: 1))
        }
    }

    func testAFileThatCannotBeReadMayBeFineOnTheOther() {
        for unreadable in [[0], [1], [0, 1]] as [Set<Int>] {
            let both = libraries([["a"], ["a"]])
            both.show(0)
            both.show(1)
            both.unreadable = unreadable
            both.readAhead.prepare(["/Music/a"])
            both.run(20)
            XCTAssertEqual(both.readAhead.preparation, unreadable.count == 2 ? .init(total: 1, ready: 0, missing: ["/Music/a"])
                : .init(total: 1, ready: 1))
        }
    }

    /// Renaming a computer gives it another network card address, and another computer could get its old one.
    func testComputersAreToldApartByTheirTailscaleAddress() throws {
        let side = DecksSide(to: "", readAhead: true), names = ["127.0.0.2", "127.0.0.3"]
        side.port = FakePort()
        side.links = try names.map { .init(try Tunnel(bind: loopback, peer: Endpoint(ip: IPv4($0)!, port: 9))) }
        let computer = try XCTUnwrap(side.conversation.readAhead).computer
        for index in 0 ..< 2 { side.fromTunnel(hello(index), side.links[index]) }
        XCTAssertEqual(macs.map(computer), names)
        side.links = [.init(try Tunnel(bind: loopback, peer: Endpoint(ip: IPv4(names[0])!, port: 9)))]
        let renamed = MAC(Bytes([0x02, 0, 0, 0, 0, 0x77]))!
        side.fromTunnel(Sample.announcement(renamed, "rekordbox", ip: "\(addresses[0])"), side.links[0])
        XCTAssertEqual(computer(renamed), names[0])
    }

    func testAComputerWithoutAnAddressIsToldApartByItsNetworkCard() throws {
        let side = DecksSide(to: "", readAhead: true)
        side.port = FakePort()
        side.links = try (0 ..< 2).map { _ in .init(try Tunnel(bind: loopback)) }
        for index in 0 ..< 2 { side.fromTunnel(hello(index), side.links[index]) }
        XCTAssertEqual(macs.map(try XCTUnwrap(side.conversation.readAhead).computer), macs.map { "\($0)" })
    }

    /// Both have a file with the same path, size and date, but with other audio in it.
    func testPreparedTracksStayWithTheirComputer() throws {
        let audio = (0 ..< 2).map { Bytes(repeating: UInt8($0), count: 100) }
        for first in 0 ..< 2 {
            let both = libraries([["a"], ["a"]]), other = 1 - first
            both.readAhead.store?.queue = nil
            both.show(first)
            both.readAhead.prepare(["/Music/a"])
            both.run(10)
            XCTAssertEqual(both.readAhead.preparation, .init(total: 1, ready: 1))
            both.show(other, "/Music/a")
            both.run(5)
            XCTAssertEqual(both.read(other), audio[other])
            XCTAssertEqual(both.read(first), audio[first])

            // Later, with the other one's playlist.
            let folder = try XCTUnwrap(both.readAhead.store?.folder), later = libraries([["a"], ["a"]], in: folder)
            later.readAhead.store?.queue = nil
            later.show(other)
            later.readAhead.prepare(["/Music/a"])
            later.run(10)
            XCTAssertEqual(later.readAhead.preparation, .init(total: 1, ready: 1))
            XCTAssertEqual(later.read(other), audio[other])

            // Now each has its own copy, which is all there is.
            let last = libraries([["a"], ["a"]], in: folder)
            last.unreadable = [0, 1]
            for index in 0 ..< 2 { last.show(index, "/Music/a") }
            last.run(5)
            XCTAssertEqual([0, 1].map(last.progress), [1, 1])
            XCTAssertEqual([0, 1].map(last.read), audio)
        }
    }

    /// The same path and number on both, at the same time.
    func testRestartingOneLeavesTheOthersTracks() {
        let both = libraries([["a"], ["a"]])
        both.show(0, "/Music/a")
        both.show(1, "/Music/a")
        both.run(2)
        XCTAssertEqual([0, 1].map(both.progress), [1, 1])
        both.readAhead.keep([.init(server: addresses[1], number: 5)])
        both.restart(0)
        both.run(2)
        XCTAssertEqual([0, 1].map(both.progress), [nil, 1])
        both.show(0, "/Music/a")
        both.run(2)
        XCTAssertEqual([0, 1].map(both.progress), [1, 1])
    }

    func testRestartingOneLeavesWhatIsPreparedFromTheOther() {
        for isFound in [false, true] {
            let both = libraries([["a"], []])
            both.show(0)
            both.show(1)
            both.run(2)
            if isFound { both.silent = ["a"] } else { both.closed = [0] }
            both.readAhead.prepare(["/Music/a"])
            both.run(0.4) // Either may be asked first.
            both.restart(1)
            (both.silent, both.closed) = ([], [])
            both.run(5)
            XCTAssertEqual(both.readAhead.preparation, .init(total: 1, ready: 1))
            XCTAssertEqual(both.lookups[0]["a"], 1)
        }
    }

    /// What was under way for the old list must not count against the new one.
    func testReplacingTheListAfterARestartEndsTheOldOne() {
        let both = libraries([["old", "new"], []])
        both.show(0)
        both.show(1)
        both.run(2)
        both.silent = ["old", "new"]
        both.readAhead.prepare(["/Music/old"])
        both.run(0.4) // Either may be asked first.
        XCTAssertEqual(both.lookups[0]["old"], 1)
        both.restart(1)
        both.readAhead.prepare(["/Music/new"])
        both.run(0.4)
        XCTAssertEqual(both.lookups[0]["new"], 1)
        (both.silent, both.refused) = (["new"], ["old"])
        both.run(5)
        both.silent = []
        both.run(20)
        XCTAssertEqual(both.readAhead.preparation, .init(total: 1, ready: 1))
    }

    /// It's all here, so only the disk has to finish.
    func testKeepsATrackThatIsBeingSavedWhenItsComputerLeaves() {
        let both = libraries([["a"], ["b"]]), queue = DispatchQueue(label: "disk")
        both.readAhead.store?.queue = queue
        queue.suspend()
        both.show(0)
        both.show(1)
        both.readAhead.prepare(["/Music/a", "/Music/b"])
        both.run(5)
        XCTAssertEqual(both.readAhead.preparation, .init(total: 2, ready: 0))
        both.gone = [0]
        both.run(60)
        queue.resume()
        for _ in 0 ..< 10 {
            queue.sync {}
            both.run(1)
        }
        XCTAssertEqual(both.readAhead.preparation, .init(total: 2, ready: 2))
    }

    // MARK: - Requests with the same number

    func testLookupsWithTheSameNumberAtOnce() {
        var watch = LoadWatch()
        for (index, name) in ["Volumes", "Users"].enumerated() {
            watch.fromDeck(to(index, NFSSample.lookup(1, in: NFSSample.root, name)), now: 0)
        }
        for index in [1, 0] { watch.fromRekordbox(from(index, NFSSample.found(1, handle: 1)), now: 0) }
        XCTAssertNil(watch.failure(now: 10)) // Both were answered.
        watch.fromDeck(to(0, NFSSample.lookup(2, in: NFSSample.handle(1), "SSD")), now: 10)
        watch.fromRekordbox(from(1, NFSSample.failed(2, 13)), now: 10) // Not who was asked.
        XCTAssertNil(watch.failure(now: 10))
        watch.fromRekordbox(from(0, NFSSample.failed(2, 2)), now: 10)
        XCTAssertEqual(watch.failure(now: 10), .init(reason: .missingDrive, name: "SSD"))
    }

    func testADropOnlyEndsLookupsOnThatComputer() {
        var watch = LoadWatch()
        for (index, name) in ["Volumes", "Users"].enumerated() {
            watch.fromDeck(to(index, NFSSample.lookup(UInt32(index), in: NFSSample.root, name)), now: 0)
        }
        watch.linkDropped { $0 == self.addresses[0] }
        XCTAssertEqual(watch.failure(now: 10), .init(reason: .blocked, name: "Users", server: addresses[1]))
        watch.fromRekordbox(from(1, NFSSample.failed(1, 2)), now: 10)
        watch.fromRekordbox(from(0, NFSSample.found(0, handle: 1)), now: 11) // Late, because of the drop.
        XCTAssertEqual(watch.failure(now: 11), .init(reason: .missingFile, name: "Users", server: addresses[1]))
    }

    /// Some players are said to change the end of a handle.
    func testChangedHandlesAreOnlyComparedOnTheirOwnComputer() {
        var watch = LoadWatch()
        for (index, name) in ["Volumes", "Users"].enumerated() {
            watch.fromDeck(to(index, NFSSample.lookup(1, in: NFSSample.root, name)), now: 0)
            watch.fromRekordbox(from(index, NFSSample.found(1, handle: 1)), now: 0)
        }
        watch.fromDeck(to(0, NFSSample.lookup(2, in: NFSSample.handle(1).dropLast() + [9], "SSD")), now: 1)
        watch.fromRekordbox(from(0, NFSSample.failed(2, 2)), now: 1)
        XCTAssertEqual(watch.failure(now: 1), .init(reason: .missingDrive, name: "SSD"))
    }

    func testConnectingToOneAgainKeepsTheOthersMessage() {
        var watch = LoadWatch()
        for (index, name) in ["Old", "Gone"].enumerated() {
            let port = UInt16(40000 + index)
            watch.fromDeck(to(index, NFSSample.lookup(1, in: NFSSample.root, name, port: port)), now: 0)
            watch.fromRekordbox(from(index, NFSSample.failed(1, 2, port: port)), now: Double(index))
        }
        watch.fromDeck(to(0, NFSSample.mount()), now: 2)
        XCTAssertEqual(watch.failure(now: 2), .init(reason: .missingFile, name: "Gone", server: addresses[1]))
        watch.fromDeck(to(1, NFSSample.mount()), now: 2)
        XCTAssertNil(watch.failure(now: 2))
    }

    /// Whichever computer is asked, being far away isn't rekordbox's fault.
    func testTheSlowestConnectionSetsThePatience() throws {
        let side = DecksSide(to: "")
        var now: TimeInterval = 100
        side.clock = { now }
        for delay in [0, 1.5] {
            let remote = try Tunnel(bind: loopback), tunnel = try Tunnel(bind: loopback, peer: remote.socket.local)
            var time: TimeInterval = 100
            tunnel.clock = { time }
            tunnel.hello()
            remote.poll()
            time += delay
            tunnel.poll()
            XCTAssertEqual(tunnel.roundTrip, Int(delay * 1000))
            side.links.append(.init(tunnel))
        }
        side.conversation.toRekordbox = { _ in }
        side.conversation.fromDeck(to(1, NFSSample.lookup(1, in: NFSSample.root, "Users")))
        now += 3
        XCTAssertEqual(side.loadProblems(), [])
        now += 1.5
        XCTAssertEqual(side.loadProblems().map(\.code), [.blocked])
    }

    func testReadsWithTheSameNumberAtOnce() throws {
        let readAhead = ReadAhead(), handle = NFSSample.handle(10)
        var answers: [Bytes] = []
        for index in 0 ..< 2 { readAhead.fromDeck(to(index, NFSSample.read(5, handle)), now: 0) }
        for index in [1, 0] {
            let reply = NFS.readReply(5, attributes: Libraries.attributes, Bytes(repeating: UInt8(index), count: 100))
            UDPPacket.fragments(from: macs[index], addresses[index], NFS.port, to: Sample.deck, Self.deckIP, 40000, reply, id: 1)
                .forEach { readAhead.fromRekordbox($0, now: 0) }
        }
        readAhead.toDeck = { answers.append($0) }
        for index in 0 ..< 2 {
            answers = []
            readAhead.fromDeck(to(index, NFSSample.read(6, handle)), now: 0)
            let answer = try XCTUnwrap(answers.first.flatMap(UDPPacket.init))
            XCTAssertEqual(NFS.ReadReply(answer.payload)?.data, Bytes(repeating: UInt8(index), count: 100))
        }
    }

    // MARK: - Telling them apart

    func testDoesNotGuessWhoseTrackItIs() {
        var watch = PlayerWatch(), status = DatabaseSample.status(1, track: 5)
        status.overwrite(at: UDPPacket(status)!.payloadOffset + 0x28, with: [18])
        watch.fromDeck(status, now: 0)
        let titles = (0 ..< 2).map { from($0, DatabaseSample.segment(DatabaseSample.item(1, 0x04, 5, "From \($0)"), at: 0)) }
        watch.fromRekordbox(titles[1])
        XCTAssertEqual(watch.track(on: 1)?.server, addresses[1]) // There is only one.
        watch.fromRekordbox(titles[0])
        XCTAssertNil(watch.track(on: 1))
        watch.fromRekordbox(keepAlive(1, number: 18))
        XCTAssertEqual(watch.current(now: 0).map(\.name), ["From 1"])

        // One that gets a new address isn't a second one.
        var one = PlayerWatch(), other = DatabaseSample.status(1, track: 5)
        other.overwrite(at: UDPPacket(other)!.payloadOffset + 0x28, with: [99])
        one.fromDeck(other, now: 0)
        for index in 0 ..< 2 { one.fromRekordbox(keepAlive(index, number: 17)) }
        XCTAssertEqual(one.track(on: 1)?.server, addresses[1])
    }

    /// The first computer asks who has the second one's address, and says that it has this one.
    private func arp(_ sender: IPv4) -> Bytes {
        MAC.broadcast.bytes + macs[0].bytes + [8, 6, 0, 1, 8, 0, 6, 4, 0, 1] + macs[0].bytes + sender.bytes
            + Bytes(repeating: 0, count: 6) + addresses[1].bytes
    }

    func testOneCannotTakeTheOthersAddress() {
        join()
        remotePorts[0].deliver(arp(addresses[1]))
        remotePorts[0].deliver(arp(addresses[0]))
        waitUntil { [remotePorts[1], self.atDecks!].allSatisfy { $0.written.contains(self.arp(self.addresses[0])) } }
        for port in [remotePorts[1], atDecks!] { XCTAssertFalse(port.written.contains(arp(addresses[1]))) }
        // Once the other has gone, the address is free.
        remotes[1].stop()
        waitUntil { self.decks.state.sync { !self.decks.links[1].isTalking } }
        remotePorts[0].deliver(arp(addresses[1]))
        waitUntil { self.atDecks.written.contains(self.arp(self.addresses[1])) }
    }

    /// Until rekordbox says where it is, it could be on either computer.
    func testAnUnknownAddressIsOnlyReachableWhileBothAre() {
        let unknown = IPv4("10.77.83.190")!
        XCTAssertTrue(decks.state.sync { decks.isReachable(unknown) })
        join()
        remotes[0].stop()
        waitUntil { self.decks.state.sync { !self.decks.links[0].isTalking } }
        XCTAssertEqual(([unknown] + addresses).map { ip in decks.state.sync { decks.isReachable(ip) } }, [false, false, true])
    }

    func testOneCannotTakeADecksAddressOnTheOther() {
        var filter = DeckFilter()
        _ = filter.fromWire(Sample.announcement(Sample.deck, ip: "\(Self.deckIP)"))
        XCTAssertTrue(filter.allowsBetweenRemotes(arp(addresses[0])))
        XCTAssertFalse(filter.allowsBetweenRemotes(arp(Self.deckIP)))
    }

    func testTheSecondComputerIsADifferentOne() throws {
        XCTAssertEqual(try DecksSide.resolve(["127.0.0.1", "127.0.0.2"]).count, 2)
        XCTAssertThrowsError(try DecksSide.resolve(["127.0.0.1", "127.0.0.1"]))
    }
}
