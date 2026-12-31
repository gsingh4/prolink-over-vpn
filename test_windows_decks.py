"""Offline Windows decks tests. Npcap, PowerShell and physical ports are faked."""

import ctypes
import ipaddress
import queue
import threading
import time
import unittest
from unittest.mock import Mock, patch

import prolink_bridge as pb
from test_prolink_bridge import (DECK, HOST, REMOTE, LAPTOP, ROUTER, announcement,
                                 dhcp_request, options_of, unicast)


GUID = "{12345678-1234-1234-1234-123456789ABC}"
ETHERNET = pb.WiredPort("Deck switch", GUID, True)


class PortTests(unittest.TestCase):
    def test_only_physical_ethernet_but_exclude_all_host_macs(self):
        base = dict(Name="Deck switch", InterfaceGuid=GUID.lower(), Status="Up",
                    HardwareInterface=True, Virtual=False, InterfaceType=6,
                    MacAddress=pb.mac_text(HOST))
        ports, macs = pb.parse_windows_adapters([
            base, dict(base, Name="Wi-Fi", InterfaceType=71, MacAddress="02-AA-00-00-00-01"),
            dict(base, Name="TAP", HardwareInterface=False, MacAddress="02-AA-00-00-00-02"),
            dict(base, Virtual=True), dict(base, Status="Not Present"),
            dict(base, MacAddress=None)])
        self.assertEqual(ports, [ETHERNET])
        self.assertEqual(ETHERNET.device, "\\Device\\NPF_" + GUID)
        self.assertEqual(macs, {HOST, bytes.fromhex("02aa00000001"),
                                bytes.fromhex("02aa00000002")})

    def test_pick_by_name_guid_or_only_active(self):
        other = pb.WiredPort("Unplugged", "other", False)
        ports = [ETHERNET, other]
        for requested in (None, "deCK switch", GUID.lower()):
            self.assertEqual(pb.choose_windows_port(ports, requested), ETHERNET)
        for requested in ("Wi-Fi", "Unplugged"):
            with self.assertRaises(pb.BridgeError):
                pb.choose_windows_port(ports, requested)
        with self.assertRaisesRegex(pb.BridgeError, "More than one"):
            pb.choose_windows_port([ETHERNET, other._replace(active=True)], None)
        with self.assertRaisesRegex(pb.BridgeError, "No connected"):
            pb.choose_windows_port([other], None)

    def test_port_listing_needs_no_admin_or_capture(self):
        with patch.object(pb, "WINDOWS", True), \
                patch.object(pb.sys, "argv", ["bridge", "decks", "--list-interfaces"]), \
                patch.object(pb, "windows_adapters", return_value=([ETHERNET], {HOST})), \
                patch.object(pb, "is_admin", side_effect=AssertionError), \
                patch.object(pb, "load_npcap", side_effect=pb.BridgeError("Missing Npcap")), \
                patch("builtins.print") as output:
            pb.main()
        output.assert_any_call(f"Deck switch  (connected)  {GUID}")
        output.assert_any_call("WARNING: Missing Npcap")

    def test_tray_port_lookup_needs_no_admin_or_capture(self):
        with patch.object(pb, "WINDOWS", True), \
                patch.object(pb.sys, "argv", ["bridge", "decks", "--ports-json"]), \
                patch.object(pb, "windows_adapters", return_value=([ETHERNET], {HOST})), \
                patch.object(pb, "is_admin", side_effect=AssertionError), \
                patch.object(pb, "load_npcap", side_effect=AssertionError), \
                patch("builtins.print") as output:
            pb.main()
        self.assertEqual(pb.json.loads(output.call_args[0][0]), [
            {"Name": ETHERNET.name, "Id": GUID.strip("{}"), "Active": True}])

    def test_tray_requires_explicit_port_for_auto_dhcp_and_rejects_forced_mode(self):
        for args in (["--dhcp", "auto"], ["--interface", GUID, "--dhcp", "on"]):
            argv = ["bridge", "decks", "--to", "100.64.0.2", "--tray", "a" * 32] + args
            with patch.object(pb, "WINDOWS", True), patch.object(pb.sys, "argv", argv), \
                    patch.object(pb.sys, "stderr"), patch.object(pb.TrayChannel, "open", side_effect=AssertionError):
                with self.assertRaises(SystemExit) as error:
                    pb.main()
                self.assertEqual(error.exception.code, 2)

    def test_closed_tray_after_final_probe_cannot_start_dhcp(self):
        side = pb.DecksSide("100.64.0.2", GUID, "auto")
        channel = Mock(stopped=False)
        def probe():
            if side.router_answers.call_count == 4:
                channel.stopped = True
            return False
        side.router_answers = Mock(side_effect=probe)
        with patch.object(pb, "tray", channel), patch.object(pb, "DhcpServer", side_effect=AssertionError):
            side.check_dhcp()
        self.assertTrue(side.stopping.is_set())
        self.assertIsNone(side.dhcp)

    def test_interactive_uses_stable_port_and_online_computers(self):
        peers = [dict(name="offline", online=False, os="macOS", ip="100.64.0.1"),
                 dict(name="library", online=True, os="windows", ip="100.64.0.2")]
        for answer, mode in [("", None), ("y", "auto")]:
            args = Mock()
            with patch.object(pb, "windows_adapters", return_value=([ETHERNET], {HOST})), \
                    patch.object(pb, "tailscale_peers", return_value=peers), \
                    patch("builtins.print"), patch("builtins.input", side_effect=["1", "1", answer]):
                pb.setup_windows_decks(args)
            self.assertEqual((args.interface, args.to, args.dhcp),
                             (GUID, "100.64.0.2", mode))


class Driver:
    """Npcap returns pointers into a buffer reused on every read."""
    def __init__(self):
        self.frames = queue.Queue()
        self.sent = queue.Queue()
        self.buffer = ctypes.create_string_buffer(65535)
        self.header = pb.PcapHeader()
        self.pcap_open_live = Mock(return_value=123)
        self.pcap_datalink = Mock(return_value=1)
        self.pcap_setnonblock = Mock(return_value=0)
        self.pcap_geterr = Mock(return_value=b"adapter unavailable")
        self.pcap_close = Mock()

    def pcap_next_ex(self, handle, header, data):
        try:
            frame = self.frames.get_nowait()
        except queue.Empty:
            return 0
        if frame is None:
            return -1
        self.header.length = self.header.captured = len(frame)
        if frame == b"truncated frame":
            self.header.length += 1
        ctypes.memmove(self.buffer, frame, len(frame))
        ctypes.cast(header, ctypes.POINTER(ctypes.POINTER(pb.PcapHeader)))[0] = ctypes.pointer(self.header)
        ctypes.cast(data, ctypes.POINTER(ctypes.c_void_p))[0] = ctypes.addressof(self.buffer)
        return 1

    def pcap_sendpacket(self, handle, frame, size):
        self.sent.put(frame[:size])
        self.frames.put(frame[:size])  # Observe the local write again.
        return 0


class DriverTests(unittest.TestCase):
    def setUp(self):
        self.driver = Driver()
        loader = patch.object(pb, "load_npcap", return_value=self.driver)
        loader.start()
        self.addCleanup(loader.stop)

    def test_header_and_buffer_lifetime(self):
        self.assertEqual(ctypes.sizeof(pb.PcapHeader), 16)
        port = pb.NpcapPort(ETHERNET.device)
        self.driver.pcap_setnonblock.assert_called_once()
        a, b = announcement(DECK), unicast(REMOTE, DECK, 1472)
        for frame in (b"short", a, b"truncated frame", b):
            self.driver.frames.put(frame)
        self.assertEqual(port.read(), [a, b])
        port.write(b)
        self.assertEqual(self.driver.sent.get_nowait(), b)
        port.close()
        port.close()
        self.driver.pcap_close.assert_called_once_with(123)
        with self.assertRaises(pb.BridgeError):
            port.write(b)

    def test_reject_non_ethernet_and_blocking_capture(self):
        for link, mode in ((101, 0), (1, -1)):
            self.driver.pcap_datalink.return_value = link
            self.driver.pcap_setnonblock.return_value = mode
            with self.assertRaises(pb.BridgeError):
                pb.NpcapPort(ETHERNET.device)
        self.assertEqual(self.driver.pcap_close.call_count, 2)

    def test_io_errors_visible(self):
        port = pb.NpcapPort(ETHERNET.device)
        self.addCleanup(port.close)
        self.driver.frames.put(None)
        with self.assertRaisesRegex(pb.BridgeError, "adapter unavailable"):
            port.read()
        self.driver.pcap_sendpacket = Mock(return_value=-1)
        with self.assertRaisesRegex(pb.BridgeError, "send failed"):
            port.write(announcement(DECK))

    def test_bad_reader_does_not_enable_dhcp(self):
        side = pb.DecksSide("unused", dhcp="auto")
        side.port = Mock()
        side.failure = pb.BridgeError("unplugged")
        side.other_dhcp.wait = Mock(return_value=False)
        with self.assertRaisesRegex(pb.BridgeError, "unplugged"):
            side.check_dhcp()
        self.assertIsNone(side.dhcp)

    def test_cleanup_when_a_router_prevents_startup(self):
        side = pb.DecksSide("100.64.0.1", dhcp="on")
        side.router_answers = lambda: True
        tunnel = Mock()
        with patch.multiple(pb, WINDOWS=True, Tunnel=Mock(return_value=tunnel),
                            windows_adapters=lambda: ([ETHERNET], {HOST}),
                            own_tailscale_ip=lambda: "100.64.0.2", log=Mock()):
            with self.assertRaisesRegex(pb.BridgeError, "router"):
                side.run()
        self.assertIsNone(side.dhcp)
        self.driver.pcap_close.assert_called_once_with(123)
        tunnel.sock.close.assert_called_once()
        tunnel.hello.assert_not_called()

    def test_echoes_and_unrelated_traffic_do_not_reach_recording_or_tunnel(self):
        side = pb.DecksSide("unused")
        side.filter = pb.DeckFilter([HOST])
        side.tunnel, side.port, side.recorder = Mock(), Mock(), Mock()
        rb = announcement(REMOTE, "rekordbox")
        with patch.object(pb, "WINDOWS", True):
            side.from_tunnel(rb)
            side.from_port(rb)
            side.from_port(announcement(HOST))
            side.from_port(unicast(LAPTOP, REMOTE))
            side.from_port(announcement(DECK))
        self.assertEqual([call.args[0] for call in side.recorder.add.call_args_list],
                         [rb, announcement(DECK)])
        side.tunnel.send_frame.assert_called_once_with(announcement(DECK))

    def test_windows_decks_over_loopback(self):
        # Only the library's UDP endpoint is needed. No TAP, Tailscale or LAN.
        received = []
        library = pb.Tunnel(("127.0.0.1", 0), received.append)
        self.addCleanup(library.sock.close)
        side = pb.DecksSide("127.0.0.1", GUID, dhcp="auto")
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
                self.assertLess(time.monotonic(), deadline, "loopback timed out")
                library.poll()

        library.sock.settimeout(0.02)
        with patch.multiple(pb, WINDOWS=True, PORT=library.sock.getsockname()[1],
                            TAILNET=ipaddress.ip_network("127.0.0.0/8"),
                            windows_adapters=lambda: ([ETHERNET], {HOST}),
                            own_tailscale_ip=lambda: "127.0.0.2", log=Mock()), \
                patch.object(side.other_dhcp, "wait", return_value=False):
            thread = threading.Thread(target=run, daemon=True)
            thread.start()
            try:
                wait(lambda: library.up and side.tunnel.up)
                self.assertIsNotNone(side.dhcp)
                self.assertEqual(self.driver.pcap_open_live.call_args.args[:4],
                                 (ETHERNET.device.encode(), 65535, 1, 1))
                self.driver.frames.put(dhcp_request(DECK, pb.DISCOVER))
                while True:
                    reply = self.driver.sent.get(timeout=2)
                    if pb.parse_udp(reply)[1] == 67:
                        break
                self.assertEqual(reply[0:6], pb.BROADCAST)
                self.assertEqual(pb.parse_udp(reply)[3][28:34], DECK)
                self.assertEqual(options_of(reply)[53], bytes([pb.OFFER]))
                library.send_frame(dhcp_request(REMOTE, pb.DISCOVER))
                wait(lambda: bool(received))
                self.assertEqual(options_of(received.pop())[53], bytes([pb.OFFER]))
                self.driver.frames.put(announcement(HOST))
                self.driver.frames.put(unicast(LAPTOP, REMOTE))
                self.driver.frames.put(announcement(DECK))
                wait(lambda: bool(received))
                self.assertEqual(received, [announcement(DECK)])
                rb = announcement(REMOTE, "rekordbox")
                library.send_frame(rb)
                self.assertEqual(self.driver.sent.get(timeout=2), rb)
                data = unicast(REMOTE, DECK, 1472)
                library.send_frame(data)
                self.assertEqual(self.driver.sent.get(timeout=2), data)
                self.driver.frames.put(unicast(DECK, REMOTE))
                wait(lambda: len(received) >= 2)
                self.assertEqual(received[1:], [unicast(DECK, REMOTE)])
                self.assertEqual(side.filter.decks, {DECK})
                self.assertFalse(side.other_dhcp.is_set())
            finally:
                side.stopping.set()
                thread.join(3)
            self.assertFalse(thread.is_alive())
            self.assertEqual(errors, [])
            self.driver.pcap_close.assert_called_once_with(123)
            self.assertEqual(side.tunnel.sock.fileno(), -1)
