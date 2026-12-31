"""Prepare over the normal NFS path, using simulated decks and library replies."""
import struct
import tempfile
import time
import unittest
from pathlib import Path

import prolink_bridge as pb
from test_windows_parity import A, B, DECK, HOST, PLAYER, REMOTE, answer, database, menu_item, rpc


class PrepareTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.folder = Path(tmp.name) / "Tracks"
        self.store = pb.TrackStore(self.folder)
        self.addCleanup(self.store.worker.shutdown)
        self.store.reserve = 0
        self.routes = [(DECK, REMOTE, PLAYER, A), (DECK, HOST, PLAYER, B)]
        self.reset()

    def reset(self, count=1):
        self.sent, self.delivered = [], []
        self.watch = pb.PlayerWatch()
        self.ahead = pb.ReadAhead(self.sent.append, self.delivered.append, lambda route: True)
        self.plan = self.ahead.plan = pb.Preparation(self.store, lambda r: r[3], count)
        self.now = time.monotonic()

    def reply(self, route, data):
        deck, server, src, dst = route
        for frame in pb.udp_fragments((server, deck, dst, src), 2049, self.ahead.PORT, data, 81):
            self.ahead.library(frame, self.now)

    def step(self):
        self.now += .01
        self.ahead.tick(self.now, self.watch)
        self.store.worker.submit(lambda: None).result(timeout=3)

    def root(self, route):
        header = pb.nfs_call(rpc(1, op=4, name="Music"))[1]
        self.ahead.roots[route[3], PLAYER] = route, header, bytes(32)

    def simulate(self, missing=(), size=16384):
        lookups, reads = [], 0
        for _ in range(100):
            self.step()
            while self.sent:
                frame = self.sent.pop(0)
                route = next(r for r in self.routes if r[1] == frame[:6])
                data = pb.parse_udp(frame)[3]
                xid = pb.uint(data, 0)
                op, _, _, args = pb.nfs_call(data)
                if op == "lookup":
                    lookups.append((route[3], args))
                    if (route[3], args) in missing:
                        self.reply(route, answer(xid, b"")[:24] + struct.pack(">I", 2))
                    else:
                        self.reply(route, answer(xid, b"", size, b"h" * 32))
                else:
                    reads += 1
                    self.reply(route, answer(xid, b"z" * min(8192, size - args[0]), size))
            if self.plan.state == "done" or self.plan.problem:
                return lookups, reads
        self.fail(self.plan.status())

    def test_windows_playlist_cache_reuse_change_and_removal(self):
        route = self.routes[0]
        self.root(route)
        self.plan.start([r"c:\Music\A.wav", "/Music/../file"], 1)
        names, reads = self.simulate()
        self.assertEqual(names, [(A, "C:"), (A, "Music"), (A, "A.wav")])
        self.assertEqual(reads, 2)
        self.assertEqual(self.plan.status(), dict(Id=1, Ready=1, Missing=[1], State="done"))
        self.assertEqual(self.store.files()[0].read_bytes(), b"z" * 16384)
        self.reset()
        self.root(route)
        self.plan.start(["/C:/Music/A.wav"], 2)
        self.assertEqual(self.simulate()[1], 0)
        self.ahead.deck(pb.build_udp(*route, 7777, 2049, rpc(9, count=5)), self.now)
        self.assertEqual(pb.parse_udp(self.delivered[-1])[3], answer(9, b"zzzzz"))
        self.reset()
        self.root(route)
        self.plan.start(["C:/Music/A.wav"], 3)
        self.assertEqual(self.simulate(size=8193)[1], 2)
        self.plan.start([], 4, remove=True)
        self.step()
        self.step()
        self.assertEqual(self.plan.state, "removed")
        self.assertEqual(self.store.files(), [])

    def test_second_library_and_missing(self):
        self.reset(2)
        for route in self.routes:
            self.root(route)
        self.plan.start(["/Music/A", "/absent"], 1)
        names, reads = self.simulate({(A, "Music"), (A, "absent"), (B, "absent")})
        self.assertIn((B, "Music"), names)
        self.assertEqual((reads, self.plan.ready, self.plan.missing), (2, 1, [1]))

    def test_automatic_restore_without_playlist_after_restart(self):
        route = self.routes[0]
        self.root(route)
        self.plan.start(["C:/Song"], 1)
        self.simulate()
        self.reset()
        self.watch.library(database(A, menu_item(0, "C:\\Song")), self.ahead)
        self.ahead.deck(pb.build_udp(*route, 7777, 2049, rpc(8, op=4, name="Song")), self.now)
        xid = pb.uint(pb.parse_udp(self.sent[0])[3], 0)
        self.reply(route, answer(xid, b"", handle=b"h" * 32))
        self.step()
        self.step()
        self.assertEqual(self.ahead.files[A, b"h" * 32].read(0, 5), b"zzzzz")
        self.assertEqual(len(self.sent), 2)

    def test_larger_than_memory_budget(self):
        self.ahead.CAPACITY = 8192
        self.root(self.routes[0])
        self.plan.start(["/Music/Long.wav"], 1)
        self.simulate(size=65537)
        self.assertEqual(self.plan.ready, 1)
        self.assertEqual(self.ahead.cached, 0)
        self.assertEqual(self.ahead.files[A, b"h" * 32].read(65535, 3), b"zz")

    def test_live_read_during_preparation_is_not_held_for_disk(self):
        route = self.routes[0]
        self.root(route)
        self.plan.start(["/Song"], 1)
        self.step()
        xid = pb.uint(pb.parse_udp(self.sent.pop())[3], 0)
        self.reply(route, answer(xid, b"", handle=b"h" * 32))
        self.step()
        self.step()
        self.assertTrue(self.plan.current.pending)
        live = pb.build_udp(*route, 7777, 2049, rpc(9, count=5))
        self.ahead.deck(live, self.now)
        self.assertEqual(self.sent[-1], live)
        self.plan.start([], 2)

    def test_cancel_mid_track_discards_partial_data(self):
        self.root(self.routes[0])
        self.plan.start(["/Song"], 1)
        self.step()
        xid = pb.uint(pb.parse_udp(self.sent.pop())[3], 0)
        self.reply(self.routes[0], answer(xid, b"", handle=b"h" * 32))
        self.step()
        self.step()
        self.assertIsNotNone(self.plan.current.stage)
        self.plan.start([], 2)
        self.step()
        self.assertEqual(list(self.folder.iterdir()), [])

    def test_clear_and_prepare_again_in_same_session(self):
        self.root(self.routes[0])
        self.plan.start(["/Song"], 1)
        self.simulate()
        self.plan.start([], 2, remove=True)
        self.step()
        self.step()
        self.plan.start(["/Song"], 3)
        self.assertEqual(self.simulate()[1], 2)
        self.assertEqual(self.plan.ready, 1)

    def test_second_library_takes_over_after_dropout(self):
        self.reset(2)
        for route in self.routes:
            self.root(route)
        self.plan.start(["/Song"], 1)
        self.step()
        self.sent.clear()
        self.ahead.reachable = lambda r: r[3] == B
        self.step()
        self.assertEqual(self.plan.state, "offline")
        self.now += 31
        names, reads = self.simulate()
        self.assertEqual(names, [(B, "Song")])
        self.assertEqual(reads, 2)

    def test_space_and_eviction(self):
        self.store.limit = 16384
        self.root(self.routes[0])
        self.plan.start(["/Music/A"], 1)
        self.simulate()
        first = self.store.files()[0]
        pb.os.utime(first, (1, 1))
        self.reset()
        self.root(self.routes[0])
        self.plan.start(["/Music/B"], 2)
        self.simulate()
        self.assertEqual(self.plan.ready, 1)
        self.assertFalse(first.exists())
        self.store.limit = 1024
        self.reset()
        self.root(self.routes[0])
        self.plan.start(["/Music/C"], 3)
        self.simulate()
        self.assertEqual(self.plan.problem, "full")
