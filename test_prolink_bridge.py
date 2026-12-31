"""Run with: python3 -m unittest"""

import socket
import struct
import tempfile
import threading
import time
import unittest

import prolink_bridge as pb


def setUpModule():
    pb.log = lambda message: None


DECK = bytes.fromhex("c83dfc010203")
REMOTE = bytes.fromhex("020000000001")
ROUTER = bytes.fromhex("aabbcc000001")
LAPTOP = bytes.fromhex("aabbcc000002")
HOST = bytes.fromhex("020000000002")


def announcement(mac, name="CDJ-3000", ip="10.77.83.50"):
    payload = (pb.PROLINK_MAGIC + b"\x06\x00" + name.encode().ljust(20, b"\0")
               + b"\x01\x03\x00\x36\x01\x01" + mac + socket.inet_aton(ip)
               + b"\x01\x00\x00\x00\x01\x00")
    return pb.build_udp(mac, pb.BROADCAST, ip, "10.77.83.255", 50000, 50000,
                        payload)


def unicast(src, dst, size=100):
    return pb.build_udp(src, dst, "10.0.0.1", "10.0.0.2", 2049, 2049,
                        bytes(range(256)) * (size // 256) + bytes(size % 256))


def arp(src, dst=pb.BROADCAST):
    return dst + src + b"\x08\x06" + bytes(28)


def dhcp_reply(mac, options):
    payload = (b"\x02\x01\x06\0" + bytes(24) + mac.ljust(16, b"\0")
               + bytes(192) + pb.DHCP_COOKIE + options + b"\xff")
    return pb.build_udp(ROUTER, pb.BROADCAST, "192.168.1.1", "255.255.255.255",
                        67, 68, payload)


def dhcp_request(mac, kind, wanted=None, server=None):
    payload = (struct.pack(">BBBBI", 1, 1, 6, 0, 0x1234) + bytes(20)
               + mac.ljust(16, b"\0") + bytes(192) + pb.DHCP_COOKIE
               + bytes([53, 1, kind]))
    if wanted:
        payload += b"\x32\x04" + socket.inet_aton(wanted)
    if server:
        payload += b"\x36\x04" + socket.inet_aton(server)
    return pb.build_udp(mac, pb.BROADCAST, "0.0.0.0", "255.255.255.255",
                        68, 67, payload + b"\xff")


def options_of(frame):
    payload = pb.parse_udp(frame)[3]
    return {c: payload[s + 2:e] for c, s, e in pb.dhcp_options(payload)}


class PacketTests(unittest.TestCase):
    def test_built_packet_parses_and_has_valid_ip_checksum(self):
        frame = announcement(DECK)
        self.assertEqual(pb.checksum(frame[14:34]), 0)
        self.assertEqual(pb.parse_udp(frame)[:3],
                         ("10.77.83.50", 50000, 50000))

    def test_name_is_read_from_announcement(self):
        self.assertEqual(pb.prolink_name(announcement(DECK)), "CDJ-3000")
        self.assertIsNone(pb.prolink_name(unicast(DECK, REMOTE)))

    # What rekordbox for Mac really sent, from a recording: (hex, MAC offset).
    REKORDBOX = [
        ("5173707431576d4a4f4c000072656b6f7264626f78000000000000000000000001"
         "03002c0104000000000000", 0x26),
        ("5173707431576d4a4f4c020072656b6f7264626f78000000000000000000000001"
         "0300320a4d53b700000000000011010401", 0x28)]

    def test_missing_mac_is_filled_in(self):
        for text, offset in self.REKORDBOX:
            before = bytes.fromhex(text)
            frame = pb.build_udp(REMOTE, pb.BROADCAST, "10.77.83.183",
                                 "10.77.83.255", 50000, 50000, before)
            after = pb.parse_udp(pb.fill_in_mac(frame))[3]
            self.assertEqual(after, before[:offset] + REMOTE
                             + before[offset + 6:])

    def test_other_traffic_is_not_rewritten(self):
        named = pb.fill_in_mac(announcement(DECK))
        for frame in (named, unicast(REMOTE, DECK), arp(REMOTE)):
            self.assertEqual(pb.fill_in_mac(frame), frame)

    def test_only_joined_devices_are_named(self):
        frame = pb.build_udp(REMOTE, pb.BROADCAST, "10.77.83.183",
                             "10.77.83.255", 50000, 50000,
                             bytes.fromhex(self.REKORDBOX[0][0]))
        self.assertIsNone(pb.prolink_name(frame))

    def test_adapter_name_fits_rekordbox(self):
        self.assertLessEqual(len(pb.MacVirtualNic.name), 7)

    def test_truncated_frames_are_ignored(self):
        frame = announcement(DECK)
        for size in range(len(frame)):
            pb.prolink_name(frame[:size])
            pb.fill_in_mac(frame[:size])
            pb.DeckFilter().from_wire(frame[:size])
            pb.DhcpServer().answer(frame[:size])

    def test_bpf_buffer_is_split_into_frames(self):
        frames = [b"a" * 61, b"b" * 1514, b"c" * 60]
        data = b""
        for f in frames:
            record = struct.pack("=IIIIH", 0, 0, len(f), len(f), 18) + f
            data += record + bytes(-len(record) % 4)
        self.assertEqual(list(pb.split_bpf(data)), frames)


class FilterTests(unittest.TestCase):
    def setUp(self):
        self.filter = pb.DeckFilter([HOST])
        self.assertTrue(self.filter.from_tunnel(arp(REMOTE)))
        self.assertIsNotNone(self.filter.from_wire(announcement(DECK)))

    def test_decks_and_remote_can_talk(self):
        self.assertIsNotNone(self.filter.from_wire(unicast(DECK, REMOTE)))
        self.assertTrue(self.filter.from_tunnel(unicast(REMOTE, DECK)))
        self.assertTrue(self.filter.from_tunnel(announcement(REMOTE)))

    def test_rest_of_lan_is_hidden(self):
        self.assertIsNone(self.filter.from_wire(arp(LAPTOP)))
        self.assertIsNone(self.filter.from_wire(unicast(LAPTOP, REMOTE)))
        self.assertFalse(self.filter.from_tunnel(unicast(REMOTE, LAPTOP)))
        self.assertFalse(self.filter.from_tunnel(unicast(REMOTE, ROUTER)))

    def test_deck_to_deck_traffic_stays_local(self):
        self.assertIsNone(self.filter.from_wire(unicast(DECK, LAPTOP)))

    def test_host_is_never_a_deck(self):
        self.assertIsNone(self.filter.from_wire(announcement(HOST)))
        self.assertFalse(self.filter.from_tunnel(unicast(REMOTE, HOST)))

    def test_dhcp_reply_loses_router_and_dns_only(self):
        ip = socket.inet_aton("192.168.1.1")
        reply = dhcp_reply(REMOTE, b"\x35\x01\x05" + b"\x03\x04" + ip
                           + b"\x06\x04" + ip + b"\x01\x04\xff\xff\xff\0")
        out = self.filter.from_wire(reply)
        self.assertEqual(set(options_of(out)), {53, 1})
        self.assertEqual(len(out), len(reply))

    def test_other_computers_dhcp_replies_are_hidden(self):
        self.assertIsNone(self.filter.from_wire(
            dhcp_reply(LAPTOP, b"\x35\x01\x05")))


class RecorderTests(unittest.TestCase):
    def test_file_has_header_then_frames(self):
        with tempfile.TemporaryDirectory() as folder:
            path = folder + "/capture.pcap"
            recorder = pb.Recorder(path)
            recorder.add(announcement(DECK))
            recorder.file.close()
            with open(path, "rb") as f:
                data = f.read()
        self.assertEqual(data[:4], struct.pack("=I", 0xA1B2C3D4))
        self.assertEqual(data[24 + 16:], announcement(DECK))


class ProblemTests(unittest.TestCase):
    def setUp(self):
        self.side = pb.DecksSide("unused")
        self.side.dhcp = pb.DhcpServer()

    def see(self, mac, ip, kind="deck"):
        self.side.announce(announcement(mac, ip=ip), kind, "")

    def first(self):
        return self.side.problems()[0]

    def test_each_stage_is_explained(self):
        self.assertIn("no decks", self.first())
        self.see(DECK, "169.254.223.189")
        self.assertIn("CDJ-3000 still has its old address (169.254.223.189)",
                      self.first())
        self.see(DECK, "10.77.83.50")
        self.assertIn("rekordbox hasn't joined", self.first())
        self.see(REMOTE, "10.77.83.60", "rekordbox")
        self.assertEqual(self.side.problems(), [])

    def test_device_that_goes_quiet_is_dropped(self):
        self.see(DECK, "10.77.83.50")
        device = self.side.devices[DECK]
        self.side.devices[DECK] = device._replace(
            seen=device.seen - pb.DEVICE_TIMEOUT - 1)
        self.assertEqual(self.side.present(), [])
        self.assertIn("no decks", self.first())

    def test_rekordbox_side_explains_each_stage(self):
        self.side = pb.RekordboxSide()
        self.assertIn("no decks", self.first())
        self.see(DECK, "10.77.83.50")
        self.assertIn("rekordbox hasn't joined", self.first())
        self.see(REMOTE, "10.77.83.60", "rekordbox")
        self.assertEqual(self.side.problems(), [])
        self.side.address_problem = "address clash"
        self.assertEqual(self.first(), "address clash")


class DhcpModeTests(unittest.TestCase):
    """Whether the bridge hands out addresses, with and without a router."""

    def start(self, mode, router):
        side = pb.DecksSide("unused", dhcp=mode)
        side.router_answers = lambda: router
        side.make_way_for_router = lambda: None
        side.check_dhcp()
        return bool(side.dhcp)

    def test_modes(self):
        self.assertTrue(self.start("auto", router=False))
        self.assertFalse(self.start("auto", router=True))
        self.assertTrue(self.start("on", router=False))
        self.assertFalse(self.start(None, router=False))
        with self.assertRaises(pb.BridgeError):
            self.start("on", router=True)

    def test_stops_when_router_is_plugged_in_later(self):
        side = pb.DecksSide("unused", dhcp="auto")
        side.dhcp, side.router_answers = pb.DhcpServer(), lambda: True
        side.make_way_for_router()
        self.assertIsNone(side.dhcp)


class DhcpServerTests(unittest.TestCase):
    def setUp(self):
        self.server = pb.DhcpServer()

    def offer(self, mac):
        reply = self.server.answer(dhcp_request(mac, pb.DISCOVER))
        self.assertEqual(options_of(reply)[53], bytes([pb.OFFER]))
        return socket.inet_ntoa(pb.parse_udp(reply)[3][16:20])

    def test_offer_then_ack(self):
        ip = self.offer(DECK)
        reply = self.server.answer(
            dhcp_request(DECK, pb.REQUEST, ip, self.server.ADDRESS))
        options = options_of(reply)
        self.assertEqual(options[53], bytes([pb.ACK]))
        self.assertNotIn(3, options)

    def test_addresses_are_unique_and_survive_restart(self):
        macs = [bytes([2, 0, 0, 0, 0, i]) for i in range(100)]
        ips = [self.offer(m) for m in macs]
        self.assertEqual(len(set(ips)), 100)
        self.assertEqual(pb.DhcpServer().lease(macs[0]), ips[0])

    def test_old_address_is_refused(self):
        reply = self.server.answer(
            dhcp_request(DECK, pb.REQUEST, "192.168.1.5"))
        self.assertEqual(options_of(reply)[53], bytes([pb.NAK]))

    def test_request_to_another_server_is_ignored(self):
        self.assertIsNone(self.server.answer(
            dhcp_request(DECK, pb.REQUEST, "192.168.1.5", "192.168.1.1")))


class DhcpClientTests(unittest.TestCase):
    def test_gets_address_from_server(self):
        client, server = pb.DhcpClient(REMOTE), pb.DhcpServer()
        ip, netmask, lease = client.acquire(
            lambda frame: client.handle(server.answer(frame)))
        self.assertEqual(ip, server.lease(REMOTE))
        self.assertEqual((netmask, lease), ("255.255.255.0", 7 * 86400))

    def test_gets_address_from_router_through_filter(self):
        client, deck_filter = pb.DhcpClient(REMOTE), pb.DeckFilter([HOST])
        ip = socket.inet_aton("192.168.1.1")

        def router(frame):
            self.assertTrue(deck_filter.from_tunnel(frame))
            query = pb.parse_udp(frame)[3]
            kind = {1: b"\x02", 3: b"\x05"}[options_of(frame)[53][0]]
            payload = (b"\x02" + query[1:16] + socket.inet_aton("192.168.1.77")
                       + query[20:240] + b"\x35\x01" + kind + b"\x36\x04" + ip
                       + b"\x03\x04" + ip + b"\x01\x04\xff\xff\xff\0\xff")
            client.handle(deck_filter.from_wire(pb.build_udp(
                ROUTER, REMOTE, "192.168.1.1", "192.168.1.77", 67, 68,
                payload)))

        self.assertEqual(client.acquire(router),
                         ("192.168.1.77", "255.255.255.0", 3600))

    def test_ignores_replies_for_others(self):
        self.assertFalse(pb.DhcpClient(REMOTE).handle(
            dhcp_reply(LAPTOP, b"\x35\x01\x05")))


class LinkMeterTests(unittest.TestCase):
    def test_loss_requires_enough_complete_frames_and_credits_late_ones(self):
        meter = pb.LinkMeter()
        for i in range(98):
            meter.received(i, 100, 0)
        self.assertIsNone(meter.sample(1)[1])
        meter.received(99, 100, 1)
        self.assertIsNone(meter.sample(1)[1])
        self.assertEqual(meter.sample(2)[1], .01)
        meter.received(99, 100, 2)
        self.assertEqual(meter.sample(3)[1], .01)
        meter.received(98, 100, 3)
        self.assertEqual(meter.sample(4), (2000, 0))
        self.assertEqual(meter.sample(120), (0, 0))
        self.assertEqual(meter.sample(121), (0, None))

    def test_speed_uses_busy_direction_and_last_five_complete_seconds(self):
        meter = pb.LinkMeter()
        meter.sent(800, 1)
        meter.received(1, 500, 1)
        meter.received(2, 1000, 2)
        self.assertEqual(meter.sample(2)[0], 160)
        self.assertEqual(meter.sample(6)[0], 360)
        self.assertEqual(meter.sample(7)[0], 200)
        self.assertEqual(meter.sample(8)[0], 0)

    def test_wrap_restart_and_short_window(self):
        meter = pb.LinkMeter()
        for i in range(100):
            meter.received((i - 50) & 0xffffffff, 5, 1)
        self.assertEqual(meter.sample(2)[1], 0)
        meter.received(100, 5, 2)
        self.assertGreater(meter.sample(3)[1], .3)
        for i in range(101, 201):
            meter.received(i, 5, 35)
        self.assertEqual(meter.sample(36)[1], 0)
        meter.received(12345678, 5, 37)
        self.assertIsNone(meter.sample(38)[1])


class TunnelTests(unittest.TestCase):
    def setUp(self):
        self.tailnet, pb.TAILNET = (pb.TAILNET,
                                    pb.ipaddress.ip_network("127.0.0.0/8"))
        self.at_remote, self.at_decks = [], []
        self.remote = pb.Tunnel(("127.0.0.1", 0), self.at_remote.append)
        self.decks = pb.Tunnel(("127.0.0.1", 0), self.at_decks.append,
                               peer=self.remote.sock.getsockname())
        self.decks.hello()
        self.remote.poll()
        self.decks.poll()

    def tearDown(self):
        pb.TAILNET = self.tailnet
        self.remote.sock.close()
        self.decks.sock.close()

    def test_hello_brings_both_ends_up(self):
        self.assertTrue(self.remote.up and self.decks.up)
        self.assertLess(self.decks.rtt, 1000)
        self.assertEqual(self.decks.peer_version, pb.VERSION)
        self.remote.hello()
        self.decks.poll()
        self.remote.poll()
        self.assertLess(self.remote.rtt, 1000)

    def test_old_copy_on_the_other_computer_is_reported(self):
        side = pb.DecksSide("unused")
        side.tunnel, side.filter = self.decks, pb.DeckFilter()
        self.assertNotIn("runs version", side.problems()[0])
        self.remote._send(pb.Tunnel.HELLO_REPLY, 0, 0, b"")  # As version 2 did.
        self.decks.poll()
        self.assertIn("version 1 or 2", side.problems()[0])

    def test_large_frame_survives_fragmentation_both_ways(self):
        frame = unicast(DECK, REMOTE, 1472)
        self.assertEqual(len(frame), 1514)
        self.decks.send_frame(frame)
        self.remote.poll(), self.remote.poll()
        self.remote.send_frame(frame)
        self.decks.poll(), self.decks.poll()
        self.assertEqual((self.at_remote, self.at_decks), ([frame], [frame]))

    def test_datagrams_fit_tailscale_mtu(self):
        self.assertLessEqual(
            pb.Tunnel.CHUNK + pb.Tunnel.HEADER.size + 28, 1280)

    def test_lost_fragments_do_not_pile_up(self):
        for i in range(500):
            self.remote._reassemble(0 << 4 | 2, i, b"x")
        self.assertLessEqual(len(self.remote.partial), 65)

    def test_second_caller_cannot_take_over(self):
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as other:
            other.sendto(pb.Tunnel.HEADER.pack(b"PB", 1, 0, 0),
                         self.remote.sock.getsockname())
            self.remote.poll()
        self.assertEqual(self.remote.peer, self.decks.sock.getsockname())


class FakePort:
    """One end of an in-memory cable."""

    def __init__(self):
        self.inbox, self.ready, self.written = [], threading.Condition(), []

    def deliver(self, frame):
        with self.ready:
            self.inbox.append(frame)
            self.ready.notify()

    def read(self):
        with self.ready:
            self.ready.wait_for(lambda: self.inbox)
            frames, self.inbox = self.inbox, []
            return frames

    def write(self, frame):
        self.written.append(frame)


class EndToEndTests(TunnelTests):
    """Both ends of the bridge, with only the network adapters faked."""

    def setUp(self):
        super().setUp()
        self.rb = pb.RekordboxSide()
        self.dk = pb.DecksSide("unused")
        self.dk.dhcp = pb.DhcpServer()
        self.dk.filter = pb.DeckFilter([HOST])
        for side, tunnel in ((self.rb, self.remote), (self.dk, self.decks)):
            side.port, side.tunnel = FakePort(), tunnel
            tunnel.on_frame = side.from_tunnel
            side.start_reader()
        self.running = True
        self.threads = [threading.Thread(target=self.pump, args=(t,))
                        for t in (self.remote, self.decks)]
        for thread in self.threads:
            thread.start()

    def pump(self, tunnel):
        while self.running:
            tunnel.poll()

    def tearDown(self):
        self.running = False
        for thread in self.threads:
            thread.join()
        super().tearDown()

    def wait(self, condition):
        deadline = time.monotonic() + 3
        while not condition():
            self.assertLess(time.monotonic(), deadline, "timed out")
            time.sleep(0.01)

    def test_session(self):
        # The remote computer gets an address through the tunnel.
        self.rb.port.deliver(dhcp_request(REMOTE, pb.DISCOVER))
        self.wait(lambda: self.rb.port.written)
        self.assertEqual(options_of(self.rb.port.written.pop())[53],
                         bytes([pb.OFFER]))
        # Decks and rekordbox discover each other.
        self.dk.port.deliver(announcement(DECK))
        self.wait(lambda: self.rb.port.written == [announcement(DECK)])
        self.rb.port.deliver(announcement(REMOTE, "rekordbox"))
        self.wait(lambda: announcement(REMOTE, "rekordbox")
                  in self.dk.port.written)
        # A full-size frame of track data arrives intact.
        data = unicast(REMOTE, DECK, 1472)
        self.rb.port.deliver(data)
        self.wait(lambda: data in self.dk.port.written)

    # The inherited tests poll the sockets by hand, which the pumps now do.
    test_hello_brings_both_ends_up = None
    test_old_copy_on_the_other_computer_is_reported = None
    test_large_frame_survives_fragmentation_both_ways = None
    test_datagrams_fit_tailscale_mtu = None
    test_lost_fragments_do_not_pile_up = None
    test_second_caller_cannot_take_over = None


class ParsingTests(unittest.TestCase):
    IFCONFIG = """\
en0: flags=8863<UP> mtu 1500
\tether 02:00:00:00:00:03
\tinet 192.168.7.42 netmask 0xffffff00 broadcast 192.168.7.255
\tstatus: active
en7: flags=8822<BROADCAST> mtu 1500
\tether 02:00:00:00:00:02
\tstatus: inactive
"""

    def test_ifconfig(self):
        info = pb.parse_ifconfig(self.IFCONFIG)
        self.assertEqual(info["en0"]["ips"], [("192.168.7.42", 24)])
        self.assertEqual(info["en7"]["mac"], HOST)
        self.assertEqual([info[i]["active"] for i in ("en0", "en7")],
                         [True, False])

    def test_address_clash(self):
        mine = ("feth", "192.168.1.9", 24)
        same, other = ("en0", "192.168.1.4", 24), ("en0", "192.168.7.4", 24)
        self.assertEqual(pb.address_clash(mine, [mine, same]), same)
        self.assertIsNone(pb.address_clash(mine, [mine, other]))

    def test_find_peer(self):
        peers = [{"name": n, "ip": "100.64.0.1", "os": "windows",
                  "online": True} for n in ("pc-2.a.ts.net", "mac.a.ts.net")]
        self.assertEqual(pb.find_peer("PC-2", peers), peers[0])
        self.assertEqual(pb.find_peer("mac.a.ts.net", peers), peers[1])
        with self.assertRaises(pb.BridgeError):
            pb.find_peer("nope", peers)


class TrayTests(unittest.TestCase):
    def test_named_computer_and_legacy_option_restrict_the_listener(self):
        from unittest.mock import patch
        for option in ("--from-computer", "--from-mac"):
            with patch.object(pb, "WINDOWS", True), patch.object(pb, "is_admin", return_value=True), \
                    patch.object(pb, "stay_awake"), patch.object(pb.signal, "signal"), \
                    patch.object(pb.sys, "argv", ["bridge", "rekordbox", option, "100.64.0.2"]), \
                    patch.object(pb, "RekordboxSide") as listener:
                pb.main()
                listener.assert_called_once_with("100.64.0.2")

    def test_selected_computer_only_across_reconnects(self):
        from unittest.mock import patch
        with patch.object(socket, "socket"):
            tunnel = pb.Tunnel(("100.64.0.1", pb.PORT), lambda frame: None,
                               allowed_ip="100.64.0.2")
        hello = tunnel.HEADER.pack(tunnel.MAGIC, tunnel.HELLO, 0, 1)
        other = ("100.64.0.3", 4000)
        for port in (5000, 5001):
            tunnel.sock.recvfrom.return_value = hello, other
            tunnel.poll()
            self.assertFalse(tunnel.up)
            chosen = ("100.64.0.2", port)
            tunnel.sock.recvfrom.return_value = hello, chosen
            tunnel.poll()
            self.assertTrue(tunnel.up)
            self.assertEqual(tunnel.peer, chosen)
            tunnel.last_heard -= pb.LINK_TIMEOUT + 1

    def test_new_session_drops_old_decks_before_first_snapshot(self):
        from unittest.mock import Mock, patch
        bridge = pb.RekordboxSide()
        bind = ("100.64.0.1", pb.PORT)
        with patch.object(socket, "socket"):
            tunnel = bridge.tunnel = pb.Tunnel(
                bind, bridge.from_tunnel, on_session=bridge.reset_decks)
        tunnel.sock.getsockname.return_value = bind
        hello = tunnel.HEADER.pack(tunnel.MAGIC, tunnel.HELLO, 0, 1)
        tunnel.sock.recvfrom.return_value = hello, ("100.64.0.2", 1)
        tunnel.poll()
        seen = time.monotonic() - pb.LINK_TIMEOUT - 0.1
        bridge.devices = {
            DECK: pb.Device("old player", "deck-ip", "deck", seen),
            REMOTE: pb.Device("local", "rb-ip", "rekordbox", seen)}
        tunnel.poll()  # Routine HELLO from the active peer must keep the deck.
        self.assertTrue(bridge.present("deck"))
        tunnel.last_heard = seen
        tunnel.sock.recvfrom.return_value = hello, ("100.64.0.3", 2)
        tunnel.poll()
        channel = pb.TrayChannel(None)
        channel.send = Mock()
        channel.poll(bridge, time.monotonic())
        snapshot = channel.send.call_args.kwargs
        self.assertEqual(snapshot["Peer"], "100.64.0.3")
        self.assertEqual(snapshot["Decks"], [])
        self.assertEqual(snapshot["Local"], [{"Name": "local", "Address": "rb-ip"}])

    def test_snapshot_expires_devices_and_drops_disconnected_peer(self):
        from types import SimpleNamespace
        from unittest.mock import Mock
        bridge = pb.RekordboxSide()
        sock = Mock()
        sock.getsockname.return_value = ("100.64.0.1", pb.PORT)
        bridge.tunnel = SimpleNamespace(sock=sock, up=True, peer=("100.64.0.2", 1),
                                        sent=300, received=100, meter=pb.LinkMeter(), rtt=None)
        channel = pb.TrayChannel(None)
        channel.send = Mock()
        now = time.monotonic()
        bridge.devices = {
            DECK: pb.Device("player", "deck-ip", "deck", now),
            REMOTE: pb.Device("local", "rb-ip", "rekordbox", now)}
        channel.poll(bridge, now)
        channel.send.assert_called_once_with(Address="100.64.0.1", Peer="100.64.0.2",
                                             Decks=[{"Name": "player", "Address": "deck-ip"}],
                                             Local=[{"Name": "local", "Address": "rb-ip"}],
                                             Sent=300, Received=100, Problem=None, LinkSpeed=0, Loss=None)
        bridge.tunnel.received += 512
        bridge.devices[DECK] = bridge.devices[DECK]._replace(seen=now - pb.DEVICE_TIMEOUT - 1)
        channel.poll(bridge, now + 1)
        self.assertEqual(channel.send.call_args.kwargs["Decks"], [])
        self.assertEqual(channel.send.call_args.kwargs["Speed"], 512)
        self.assertIn("no decks", channel.send.call_args.kwargs["Problem"])
        bridge.tunnel.up = False
        channel.poll(bridge, now + 2)
        channel.send.assert_called_with(Address="100.64.0.1")
        bridge.tunnel.up = True
        channel.poll(bridge, now + 3)
        self.assertNotIn("Speed", channel.send.call_args.kwargs)

    def test_lost_ui_stops_listener_and_closes_adapter(self):
        from unittest.mock import patch
        with (patch.object(pb, "tray", pb.TrayChannel(123)),
              patch.object(pb, "own_tailscale_ip", return_value="100.64.0.1"),
              patch.object(pb, "WINDOWS", True),
              patch.object(pb, "WindowsVirtualNic") as adapter,
              patch.object(pb, "Tunnel") as tunnel,
              patch.object(pb.os, "write", side_effect=BrokenPipeError)):
            tunnel.return_value.up = False
            tunnel.return_value.sock.getsockname.return_value = ("100.64.0.1", pb.PORT)
            pb.RekordboxSide().run()
            adapter.return_value.close.assert_called_once()
            adapter.return_value.connect.assert_not_called()


if __name__ == "__main__":
    unittest.main()
