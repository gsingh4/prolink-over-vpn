"""Synthetic packets only. No access to installed drivers or the local network."""
import ipaddress
import socket
import struct
import threading
import time
import unittest
from unittest.mock import Mock, patch

import prolink_bridge as pb
from test_prolink_bridge import DECK, REMOTE, HOST, announcement, unicast
from test_windows_decks import ETHERNET

A, B, PLAYER = "10.77.83.11", "10.77.83.12", "10.77.83.22"


def keepalive(mac, ip, number):
    frame = bytearray(announcement(mac, "rekordbox", ip))
    frame[42 + 0x24] = number
    return bytes(frame)


def status(number=1, source=17, track=99, flags=0x48):
    data = bytearray(0xd4)
    data[:11] = pb.PROLINK_MAGIC + b"\x0a"
    data[0x21], data[0x28], data[0x29], data[0x89] = number, source, 4, flags
    struct.pack_into(">I", data, 0x2c, track)
    struct.pack_into(">I", data, 0x8c, 0x100000)
    struct.pack_into(">H", data, 0x92, 12800)
    return pb.build_udp(DECK, REMOTE, PLAYER, A, 50002, 50002, bytes(data))


def menu_item(kind, text, second=""):
    fields = [0, 99, 0, text, 0, second, kind]
    data = pb.DatabaseStreams.MAGIC + b"\x11" + struct.pack(">I", 2)
    data += b"\x10\x41\x01\x0f\x07\x14" + struct.pack(">I", 12) + bytes(12)
    for field in fields:
        if isinstance(field, str):
            raw = (field + "\0").encode("utf-16-be")
            data += b"\x26" + struct.pack(">I", len(raw) // 2) + raw
        else:
            data += b"\x11" + struct.pack(">I", field)
    return data


def database(ip, data, seq=0):
    frame = bytearray(pb.build_udp(REMOTE, DECK, ip, PLAYER, 11000, 30000, bytes(12) + data))
    frame[23], frame[46] = 6, 0x50
    struct.pack_into(">I", frame, 38, seq)
    return bytes(frame)


class WatchTests(unittest.TestCase):
    def test_two_servers_split_retransmitted_metadata_and_expiry(self):
        watch = pb.PlayerWatch()
        watch.library(keepalive(REMOTE, A, 17))
        watch.library(keepalive(HOST, B, 18))
        data = menu_item(4, "First\n") + menu_item(7, "Artist")
        watch.library(database(A, data[:45]))
        watch.library(database(A, data[30:], 30))
        watch.library(database(B, menu_item(0x704, "Second", "Other")))
        watch.deck(status(), 0)
        watch.deck(status(2, 18, flags=1), 0)
        first, second = watch.current(1, multiple=True)
        self.assertEqual((first["Artist"], first["Title"], first["Bpm"]), ("Artist", "First", 128))
        self.assertTrue(first["OnAir"] and first["Playing"])
        self.assertEqual((second["Artist"], second["Title"]), ("Other", "Second"))
        self.assertFalse(second["Playing"])
        watch.deck(status(track=0), 5)
        self.assertEqual(len(watch.current(6)), 1)
        self.assertEqual(watch.current(11), [])


class Libraries(unittest.TestCase):
    def test_only_discovery_crosses_between_libraries(self):
        side = pb.DecksSide("unused")
        side.filter, side.port = pb.DeckFilter(), Mock()
        first = side.tunnel = Mock(up=True)
        second = side.second = Mock(up=True)
        side.from_port(announcement(DECK, ip=PLAYER))
        first.send_frame.assert_called_once()
        second.send_frame.assert_called_once()
        side.from_tunnel(keepalive(REMOTE, A, 17))
        side.from_tunnel(keepalive(HOST, B, 18), second)
        second.send_frame.assert_called_with(keepalive(REMOTE, A, 17))
        first.send_frame.assert_called_with(keepalive(HOST, B, 18))
        first.send_frame.reset_mock()
        second.send_frame.reset_mock()
        side.from_tunnel(unicast(REMOTE, HOST))
        side.from_tunnel(unicast(HOST, REMOTE), second)
        side.from_tunnel(keepalive(REMOTE, B, 18), second)
        first.send_frame.assert_not_called()
        second.send_frame.assert_not_called()
        side.from_port(unicast(DECK, REMOTE))
        first.send_frame.assert_called_once_with(unicast(DECK, REMOTE))
        second.send_frame.assert_not_called()

    def test_two_udp_sessions_one_drops_and_rejoins(self):
        libraries = [pb.Tunnel(("127.0.0.1", 0), Mock())]
        port = libraries[0].sock.getsockname()[1]
        libraries.append(pb.Tunnel(("127.0.0.2", port), Mock()))
        for library in libraries:
            library.sock.settimeout(.01)
            self.addCleanup(library.sock.close)
        side = pb.DecksSide("127.0.0.1", also="127.0.0.2", read_ahead=True)
        side.router_answers = lambda: True
        side.start_reader = lambda: None
        errors = []

        def run():
            try:
                side.run()
            except Exception as error:
                errors.append(error)

        def wait(condition):
            deadline = time.monotonic() + 4
            while not condition():
                self.assertFalse(errors, errors)
                self.assertLess(time.monotonic(), deadline)
                for library in libraries:
                    library.poll()

        channel = pb.TrayChannel(None)
        channel.send = Mock()
        with patch.multiple(pb, WINDOWS=True, PORT=port, log=Mock(),
                            TAILNET=ipaddress.ip_network("127.0.0.0/8"),
                            windows_adapters=lambda: ([ETHERNET], set()), NpcapPort=Mock(),
                            own_tailscale_ip=lambda: "127.0.0.3"):
            thread = threading.Thread(target=run, daemon=True)
            thread.start()
            try:
                wait(lambda: side.second and all(l.up for l in side.links))
                side.tunnel.last_heard -= pb.LINK_TIMEOUT + 1
                channel.poll(side, time.monotonic())
                snapshot = channel.send.call_args.kwargs
                self.assertEqual(snapshot["Peer"], "127.0.0.2")
                self.assertEqual([link["Up"] for link in snapshot["Links"]], [False, True])
                side.from_port(announcement(DECK))
                wait(lambda: libraries[1].on_frame.called)
                wait(lambda: side.tunnel.up)
            finally:
                side.stopping.set()
                thread.join(2)
            self.assertFalse(thread.is_alive())
            self.assertFalse(errors, errors)
            self.assertEqual([l.sock.fileno() for l in side.links], [-1, -1])


def rpc(xid, op=6, handle=b"h" * 32, offset=0, count=8192, name=""):
    data = struct.pack(">6I", xid, 0, 2, 100003, 2, op) + bytes(16) + handle
    if op == 4:
        raw = name.encode("utf-16-le")
        return data + struct.pack(">I", len(raw)) + raw + bytes(-len(raw) % 4)
    return data + struct.pack(">3I", offset, count, 0)


def answer(xid, data, size=16384, handle=None):
    attrs = bytearray(68)
    struct.pack_into(">I", attrs, 0, 1)
    struct.pack_into(">I", attrs, 20, size)
    head = struct.pack(">II", xid, 1) + bytes(20)
    if handle:
        return head + handle + attrs
    return head + attrs + struct.pack(">I", len(data)) + data + bytes(-len(data) % 4)


class ReadAheadTests(unittest.TestCase):
    def setUp(self):
        self.sent, self.delivered = [], []
        self.ahead = pb.ReadAhead(self.sent.append, self.delivered.append, lambda route: True)
        self.watch = pb.PlayerWatch()
        self.now = time.monotonic()
        self.a = DECK, REMOTE, PLAYER, A
        self.b = DECK, HOST, PLAYER, B

    def call(self, route, data):
        self.ahead.deck(pb.build_udp(*route, 7777, 2049, data), self.now)

    def reply(self, route, payload, private=False):
        mac, server, src, dest = route
        frames = list(pb.udp_fragments((server, mac, dest, src), 2049,
                                       self.ahead.PORT if private else 7777, payload, 81))
        for frame in reversed(frames):
            self.ahead.library(frame, self.now)
        return frames

    def test_two_players_and_libraries_through_bridge(self):
        side = pb.DecksSide("unused", also="other", read_ahead=True)
        side.port, side.filter = Mock(), pb.DeckFilter()
        side.tunnel, side.second = Mock(up=True), Mock(up=True)
        other_deck = bytes.fromhex("c83dfc010204")
        routes = [self.a, (other_deck, HOST, "10.77.83.23", B)]
        for index, (deck, mac, player, ip) in enumerate(routes):
            side.from_port(announcement(deck, ip=player))
            side.from_tunnel(keepalive(mac, ip, 17 + index), side.links[index])
        for link in side.links:
            link.send_frame.reset_mock()
        for index, (deck, mac, player, ip) in enumerate(routes):
            side.from_port(pb.build_udp(deck, mac, player, ip, 7777, 2049, rpc(1)))
            side.links[index].send_frame.assert_called_once()
            for frame in pb.udp_fragments((mac, deck, ip, player), 2049, 7777,
                                          answer(1, bytes(8192)), 1):
                side.from_tunnel(frame, side.links[index])
        side.ahead.tick(time.monotonic(), side.watch)
        for index, (deck, mac, player, ip) in enumerate(routes):
            link = side.links[index]
            self.assertEqual(link.send_frame.call_count, 2)
            call = link.send_frame.call_args.args[0]
            self.assertEqual(call[:12], mac + deck)
            xid = pb.uint(pb.parse_udp(call)[3], 0)
            data = bytes([index + 3]) * 8192
            for frame in pb.udp_fragments((mac, deck, ip, player), 2049, pb.ReadAhead.PORT,
                                          answer(xid, data), 2):
                side.from_tunnel(frame, link)
            side.from_port(pb.build_udp(deck, mac, player, ip, 7777, 2049,
                                        rpc(2, offset=8192, count=5)))
            local = side.port.write.call_args.args[0]
            self.assertEqual(local[:12], deck + mac)
            self.assertEqual(pb.parse_udp(local)[3], answer(2, data[:5]))
            self.assertEqual(link.send_frame.call_count, 2)
        self.assertEqual(side.ahead.hits, 2)

    def test_fragmented_replies_and_cross_block_hit(self):
        self.call(self.a, rpc(1))
        frames = self.reply(self.a, answer(1, b"a" * 8192))
        self.assertEqual(self.delivered, frames)
        self.ahead.tick(self.now, self.watch)
        self.assertEqual(len(self.sent), 2)
        _, port, _, data = pb.parse_udp(self.sent[-1])
        self.assertEqual(port, self.ahead.PORT)
        self.assertEqual(pb.nfs_call(data)[-1], (8192, 8192))
        self.reply(self.a, answer(pb.uint(data, 0), b"b" * 8192), True)
        self.assertEqual(self.delivered, frames)
        self.delivered.clear()
        self.call(self.a, rpc(2, offset=4096))
        self.assertEqual(len(self.sent), 2)
        self.assertEqual(self.ahead.hits, 1)
        self.assertTrue(all(len(f) <= 1514 and pb.checksum(f[14:34]) == 0 for f in self.delivered))
        body = b"".join(f[34:] for f in self.delivered)
        self.assertEqual(body[8:], answer(2, b"a" * 4096 + b"b" * 4096))

    def test_damaged_fragments_are_forwarded_but_never_cached(self):
        self.call(self.a, rpc(1))
        frames = list(pb.udp_fragments((REMOTE, DECK, A, PLAYER), 2049, 7777,
                                       answer(1, b"a" * 8192), 54))
        frames[-1] = frames[-1][:-1] + b"b"
        for frame in frames:
            self.ahead.library(frame, self.now)
        self.assertEqual(self.delivered, frames)
        self.assertFalse(self.ahead.files)

    def test_same_handle_and_transaction_are_isolated_and_mount_invalidates(self):
        for route in (self.a, self.b):
            self.call(route, rpc(7))
        self.reply(self.a, answer(7, b"x" * 8192))
        self.reply(self.b, answer(7, b"y" * 8192))
        for route, expected in [(self.a, b"x"), (self.b, b"y")]:
            self.call(route, rpc(8, count=1))
            self.assertEqual(pb.parse_udp(self.delivered[-1])[3], answer(8, expected))
        self.call(self.a, struct.pack(">6I", 2, 0, 2, 100005, 1, 1))
        self.call(self.a, rpc(3))
        self.assertEqual(len(self.sent), 4)
        self.assertEqual(self.ahead.cached, 8192)

    def test_path_head_start_and_player_progress(self):
        self.watch.library(database(A, menu_item(0, "/track")), self.ahead)
        self.call(self.a, rpc(8, op=4, name="track"))
        self.assertEqual(len(self.sent), 2)
        xid = pb.uint(pb.parse_udp(self.sent[0])[3], 0)
        self.reply(self.a, answer(xid, b"", handle=b"h" * 32), True)
        self.assertEqual(self.ahead.early, 1)
        self.ahead.tick(self.now, self.watch)
        self.assertEqual(len(self.sent), 4)
        xid = pb.uint(pb.parse_udp(self.sent[2])[3], 0)
        self.reply(self.a, answer(xid, b"z" * 8192), True)
        self.watch.library(keepalive(REMOTE, A, 17))
        self.watch.deck(status(), self.now)
        self.assertEqual(self.watch.current(self.now, self.ahead)[0]["Fetched"], .5)

    def test_inflight_block_is_shared_and_a_slow_one_falls_back(self):
        self.call(self.a, rpc(1))
        self.reply(self.a, answer(1, b"x" * 8192, size=24576))
        self.ahead.tick(self.now, self.watch)
        self.call(self.a, rpc(2, offset=8192))
        self.call(self.a, rpc(3, offset=16384))
        self.assertEqual(len(self.sent), 3)
        xid = pb.uint(pb.parse_udp(self.sent[1])[3], 0)
        self.reply(self.a, answer(xid, b"y" * 8192, size=24576), True)
        self.ahead.tick(self.now + .1, self.watch)
        self.assertEqual(self.ahead.hits, 1)
        self.ahead.tick(self.now + .4, self.watch)
        self.assertEqual(pb.parse_udp(self.sent[-1])[3], rpc(3, offset=16384))
        self.assertFalse(self.ahead.waiting)

    def test_changed_lookup_invalidates_inflight_blocks(self):
        self.call(self.a, rpc(1))
        self.reply(self.a, answer(1, b"x" * 8192))
        self.ahead.tick(self.now, self.watch)
        xid = pb.uint(pb.parse_udp(self.sent[-1])[3], 0)
        self.call(self.a, rpc(2, op=4, name="new"))
        self.reply(self.a, answer(2, b"", size=32768, handle=b"h" * 32))
        self.reply(self.a, answer(xid, b"y" * 8192), True)
        self.assertEqual(self.ahead.cached, 0)
        self.call(self.a, rpc(3))
        self.assertEqual(pb.parse_udp(self.sent[-1])[3], rpc(3))

    def test_cache_eviction_and_oversized_file(self):
        self.ahead.CAPACITY = 8192
        for route in (self.a, self.b):
            self.call(route, rpc(1))
            self.reply(route, answer(1, b"x" * 8192, size=8192))
            self.assertEqual(self.ahead.cached, 8192)
        self.assertEqual(len(self.ahead.files), 1)
        self.call(self.a, rpc(2))
        self.reply(self.a, answer(2, b"x" * 8192))
        self.assertNotIn((A, b"h" * 32), self.ahead.files)

    def test_retry_exhaustion_falls_back_to_real_library(self):
        self.call(self.a, rpc(1))
        self.reply(self.a, answer(1, b"x" * 8192))
        for step in range(5):
            self.ahead.tick(self.now + step * 1.1, self.watch)
        self.assertFalse(self.ahead.requests)
        self.assertFalse(self.ahead.files)
        self.call(self.a, rpc(2))
        self.assertEqual(pb.parse_udp(self.sent[-1])[3], rpc(2))
