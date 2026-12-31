import XCTest
@testable import BridgeCore

final class FilterTests: XCTestCase {
    private var filter = DeckFilter(hostMACs: [Sample.host])

    override func setUp() {
        XCTAssertTrue(filter.allowsFromTunnel(Sample.arp(Sample.remote)))
        XCTAssertNotNil(filter.fromWire(Sample.announcement(Sample.deck)))
    }

    func testDecksAndRemoteCanTalk() {
        XCTAssertNotNil(filter.fromWire(Sample.unicast(Sample.deck, Sample.remote)))
        XCTAssertTrue(filter.allowsFromTunnel(Sample.unicast(Sample.remote, Sample.deck)))
        XCTAssertTrue(filter.allowsFromTunnel(Sample.announcement(Sample.remote)))
    }

    func testRestOfLANIsHidden() {
        XCTAssertNil(filter.fromWire(Sample.arp(Sample.laptop)))
        XCTAssertNil(filter.fromWire(Sample.unicast(Sample.laptop, Sample.remote)))
        XCTAssertNil(filter.fromWire(Sample.unicast(Sample.deck, Sample.laptop)), "stays between the decks")
        XCTAssertFalse(filter.allowsFromTunnel(Sample.unicast(Sample.remote, Sample.laptop)))
        XCTAssertFalse(filter.allowsFromTunnel(Sample.unicast(Sample.remote, Sample.router)))
    }

    func testHostIsNeverADeck() {
        XCTAssertNil(filter.fromWire(Sample.announcement(Sample.host)))
        XCTAssertFalse(filter.allowsFromTunnel(Sample.unicast(Sample.remote, Sample.host)))
    }

    func testDHCPReplyLosesRouterAndDNSOnly() {
        let reply = Sample.dhcpReply(to: Sample.remote, [53, 1, 5, 3, 4, 192, 168, 1, 1, 6, 4, 192, 168, 1, 1,
                                                         1, 4, 255, 255, 255, 0])
        let out = filter.fromWire(reply)
        XCTAssertEqual(Set(Sample.options(out).keys), [53, 1])
        XCTAssertEqual(out?.count, reply.count)
        XCTAssertNil(filter.fromWire(Sample.dhcpReply(to: Sample.laptop, [53, 1, 5])))
    }
}

final class DHCPTests: XCTestCase {
    private let server = DHCPServer()

    private func offer(_ mac: MAC) throws -> String {
        let reply = server.answer(Sample.dhcpRequest(mac, DHCP.discover))
        XCTAssertEqual(Sample.options(reply)[53], [DHCP.offer])
        return try XCTUnwrap(IPv4(reply.flatMap(UDPPacket.init)?.payload.bytes(at: 16, count: 4))).description
    }

    func testOfferThenAck() throws {
        let ip = try offer(Sample.deck)
        let options = Sample.options(server.answer(
            Sample.dhcpRequest(Sample.deck, DHCP.request, wanted: ip, server: "10.77.83.1")))
        XCTAssertEqual(options[53], [DHCP.ack])
        XCTAssertNil(options[3])
    }

    func testAddressesAreUniqueAndSurviveRestart() throws {
        let macs = (0 ..< 100).map { MAC([2, 0, 0, 0, 0, $0])! }
        let ips = try macs.map(offer)
        XCTAssertEqual(Set(ips).count, 100)
        XCTAssertEqual(DHCPServer().lease(macs[0])?.description, ips[0])
    }

    func testOldAddressIsRefused() {
        XCTAssertEqual(Sample.options(server.answer(
            Sample.dhcpRequest(Sample.deck, DHCP.request, wanted: "192.168.1.5")))[53], [DHCP.nak])
        XCTAssertNil(server.answer(
            Sample.dhcpRequest(Sample.deck, DHCP.request, wanted: "192.168.1.5", server: "192.168.1.1")))
    }

    func testClientGetsAddressFromServer() {
        let client = DHCPClient(mac: Sample.remote)
        let lease = client.acquire { _ = client.handle(self.server.answer($0)!) }
        XCTAssertEqual(lease, .init(address: server.lease(Sample.remote)!, netmask: IPv4("255.255.255.0")!,
                                    seconds: 7 * 86400))
    }

    func testClientGetsAddressFromRouterThroughFilter() {
        let client = DHCPClient(mac: Sample.remote), router = IPv4("192.168.1.1")!, ip = IPv4("192.168.1.77")!
        var filter = DeckFilter(hostMACs: [Sample.host])
        let lease = client.acquire { frame in
            XCTAssertTrue(filter.allowsFromTunnel(frame))
            var payload = Bytes(UDPPacket(frame)!.payload[..<240])
            payload[0] = 2
            payload.overwrite(at: 16, with: ip.bytes)
            payload += [53, 1, Sample.options(frame)[53] == [DHCP.discover] ? DHCP.offer : DHCP.ack, 54, 4] + router.bytes
            payload += [3, 4] + router.bytes + [1, 4, 255, 255, 255, 0, 255]
            _ = client.handle(filter.fromWire(UDPPacket.build(from: Sample.router, router, 67, to: Sample.remote, ip, 68,
                                                              payload))!)
        }
        XCTAssertEqual(lease, .init(address: ip, netmask: IPv4("255.255.255.0")!, seconds: 3600))
        XCTAssertFalse(client.handle(Sample.dhcpReply(to: Sample.laptop, [53, 1, 5])))
    }

    func testClientGivesUpWhenNobodyAnswers() {
        let client = DHCPClient(mac: Sample.remote)
        client.patience = 0.05
        XCTAssertNil(client.acquire { _ in })
    }
}

final class LookupTests: XCTestCase {
    func testAddressClash() {
        let mine = LocalAddress(interface: "feth", ip: IPv4("192.168.1.9")!, prefix: 24)
        let same = LocalAddress(interface: "en0", ip: IPv4("192.168.1.4")!, prefix: 24)
        let other = LocalAddress(interface: "en0", ip: IPv4("192.168.7.4")!, prefix: 24)
        XCTAssertEqual(mine.clash(in: [mine, other, same]), same)
        XCTAssertNil(mine.clash(in: [mine, other]))
        XCTAssertEqual(RekordboxSide.problem(with: mine, among: [same], waited: 0)?.code, .clash)
        XCTAssertEqual(RekordboxSide.problem(with: nil, among: [same], waited: 21)?.code, .noAddress)
        XCTAssertNil(RekordboxSide.problem(with: nil, among: [same], waited: 5))
    }

    func testThisMacsAddresses() {
        XCTAssertTrue(LocalAddress.all().contains(LocalAddress(interface: "lo0", ip: IPv4("127.0.0.1")!, prefix: 8)))
        XCTAssertFalse(LocalAddress.hostMACs().isEmpty)
    }

    func testPeers() throws {
        let json = #"{"BackendState":"Running","Peer":{"a":{"DNSName":"old.x.ts.net.","OS":"macOS","Online":false,"TailscaleIPs":["100.64.0.1"]},"b":{"DNSName":"studio.x.ts.net.","OS":"macOS","Online":true,"TailscaleIPs":["fd7a::1","100.64.0.2"]},"c":{"DNSName":"phone.x.ts.net.","OS":"iOS","Online":true,"TailscaleIPs":["100.64.0.3"]}}}"#
        let tailscale = try XCTUnwrap(Tailscale.parse(Data(json.utf8)))
        XCTAssertTrue(tailscale.isRunning)
        XCTAssertEqual(tailscale.peers.map(\.name), ["studio", "old"])
        XCTAssertEqual(try Tailscale.find("Studio", in: tailscale.peers).ip, "100.64.0.2")
        XCTAssertEqual(try Tailscale.find("old.x.ts.net", in: tailscale.peers).ip, "100.64.0.1")
        XCTAssertThrowsError(try Tailscale.find("nope", in: tailscale.peers))
    }

    func testRouteToTheOtherComputer() throws {
        let nodes = [("1", #""Active":true,"CurAddr":"1.2.3.4:41641","Relay":"iad""#), ("2", #""Active":true,"CurAddr":"","Relay":"iad""#),
                     ("3", #""Active":false,"CurAddr":"","Relay":"iad""#), ("4", #""Online":true"#)]
            .map { #""\#($0)":{"DNSName":"pc\#($0).","OS":"macOS","TailscaleIPs":["100.64.0.\#($0)"],\#($1)}"# }
        let json = #"{"BackendState":"Running","Peer":{\#(nodes.joined(separator: ","))}}"#
        let tailscale = try XCTUnwrap(Tailscale.parse(Data(json.utf8)))
        XCTAssertEqual((1 ... 5).map { tailscale.route(to: "100.64.0.\($0)") }, [.direct, .relayed, nil, nil, nil])
    }

    func testTailscaleThatIsStillStarting() {
        XCTAssertEqual(Tailscale.parse(Data(#"{"BackendState":"NoState","Peer":null}"#.utf8)),
                       Tailscale(isRunning: false, peers: []))
    }

    func testRemoteStartIdentities() throws {
        let json = """
        {"BackendState":"Running","TailscaleIPs":["fd7a::1","100.64.0.8"],"Peer":{
          "a":{"ID":"stable-id","HostName":"studio","OS":"windows","Online":true,"TailscaleIPs":["100.64.0.1"]},
          "b":{"ID":"other","HostName":"mac","OS":"macOS","Online":true,"TailscaleIPs":["100.64.0.2"]}}}
        """
        let status = try XCTUnwrap(Tailscale.parse(Data(json.utf8)))
        XCTAssertEqual(status.localIP, "100.64.0.8")
        XCTAssertEqual(status.peers.compactMap(\.nodeID).sorted(), ["other", "stable-id"])
    }

    func testPorts() throws {
        let lan = EthernetPort(id: "en7", name: "USB LAN"), other = EthernetPort(id: "en8", name: "USB LAN 2")
        XCTAssertNil(try EthernetPort.choose(from: []))
        XCTAssertEqual(try EthernetPort.choose(from: [lan]), lan)
        XCTAssertThrowsError(try EthernetPort.choose(from: [lan, other])) {
            XCTAssertEqual(($0 as? BridgeError)?.waitingFor, .manyPorts)
        }
        XCTAssertTrue(EthernetPort(id: "en1", name: "Thunderbolt 1").isThunderbolt)
        XCTAssertThrowsError(try EthernetPort.forDecks(requested: "nope", patience: 0)) {
            XCTAssertEqual(($0 as? BridgeError)?.waitingFor, .noCable)
        }
    }

    func testOptions() throws {
        XCTAssertEqual(try Options(["rekordbox", "--status-socket", "/s"]).statusSocket, "/s")
        XCTAssertEqual(try Options(["decks", "--to", "pc", "--dhcp", "--interface", "en7"]).action,
                       .decks(DecksOptions(to: "pc", also: nil, interface: "en7", dhcp: .on, record: nil, readAhead: false)))
        XCTAssertEqual(try Options(["decks", "--to", "pc", "--dhcp", "auto", "--record", "f"]).action,
                       .decks(DecksOptions(to: "pc", also: nil, interface: nil, dhcp: .auto, record: "f", readAhead: false)))
        XCTAssertEqual(try Options(["decks", "--read-ahead", "--to", "pc"]).action,
                       .decks(DecksOptions(to: "pc", also: nil, interface: nil, dhcp: nil, record: nil, readAhead: true)))
        XCTAssertEqual(try Options(["decks", "--to", "pc", "--also", "mac"]).action,
                       .decks(DecksOptions(to: "pc", also: "mac", interface: nil, dhcp: nil, record: nil, readAhead: false)))
        XCTAssertEqual(try Options(["decks", "--help"]).action, .help)
        for bad in [[], ["decks"], ["decks", "--to"], ["decks", "--to", "pc", "--dhcp", "maybe"],
                    ["rekordbox", "--to", "pc"], ["rekordbox", "--read-ahead"],
                    ["decks", "--to", "pc", "--read-ahead", "yes"], ["nope"]] {
            XCTAssertThrowsError(try Options(bad), "\(bad)")
        }
    }

    /// Every combination of options survives being written and read back, and
    /// the helper starts exactly those that don't record.
    func testDecksOptionsAsArguments() throws {
        var all: [DecksOptions] = []
        for to in ["pc", ""] {
            for also in [nil, "mac"] {
                for interface in [nil, "en7"] {
                    for dhcp in [nil, DecksSide.DHCPMode.on, .auto] {
                        for record in [nil, "f"] {
                            for readAhead in [false, true] {
                                all.append(DecksOptions(to: to, also: also, interface: interface, dhcp: dhcp, record: record,
                                                        readAhead: readAhead))
                            }
                        }
                    }
                }
            }
        }
        for options in all {
            let arguments = options.arguments
            XCTAssertEqual(try Options(arguments).action, .decks(options), "\(arguments)")
            if options.record == nil {
                XCTAssertEqual(try Options(request: arguments).action, .decks(options), "\(arguments)")
            } else {
                XCTAssertThrowsError(try Options(request: arguments), "\(arguments)")
            }
            XCTAssertThrowsError(try Options(request: arguments + ["--status-socket", "/s"]), "\(arguments)")
        }
    }
}
