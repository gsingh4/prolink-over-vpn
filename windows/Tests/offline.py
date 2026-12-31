"""Offline child process for the tray tests. Never open TAP or UDP."""
import pathlib
import sys
import time
from types import SimpleNamespace

sys.path.insert(0, str(pathlib.Path(__file__).parent))
import prolink_bridge as bridge

fail_cleanup = sys.argv[1] == "--fail-cleanup"
if fail_cleanup:
    sys.argv.pop(1)


class FakePort:
    def __init__(self, device=None):
        if fail_cleanup:
            # Hold startup until the parent closes the pipe, before Address.
            deadline = time.monotonic() + 5
            while not bridge.tray.stopped and time.monotonic() < deadline:
                bridge.log("Configuring fake adapter")
                time.sleep(0.05)

    def read(self):
        time.sleep(0.01)
        return []

    def write(self, frame):
        pass

    def close(self):
        pathlib.Path(sys.argv[-1] + ".closed").touch()
        if fail_cleanup:
            raise bridge.BridgeError("Simulated firewall cleanup failure")


bridge.is_admin = lambda: True
bridge.stay_awake = lambda: None
bridge.own_tailscale_ip = lambda: "100.64.0.1"
bridge.WindowsVirtualNic = FakePort
bridge.NpcapPort = FakePort
bridge.windows_adapters = lambda: ([bridge.WiredPort(
    "Ethernet", "{11111111-1111-1111-1111-111111111111}", True)], set())
bridge.DecksSide.router_answers = lambda self: time.sleep(0.1) or True
bridge.Tunnel = lambda bind, callback, peer=None, **kwargs: SimpleNamespace(
    sock=SimpleNamespace(getsockname=lambda: bind, close=lambda: None),
    up=bool(peer), peer=peer, peer_version=None, rtt=27, sent=20, received=42,
    meter=bridge.LinkMeter(), caller=bool(peer), hello=lambda: None, poll=lambda: time.sleep(0.05))
if "--also" in sys.argv:
    bridge.select = SimpleNamespace(select=lambda *args: ([], [], []))
    def simulate_player(self):
        data = bytearray(0xd4)
        data[:11] = bridge.PROLINK_MAGIC + b"\x0a"
        data[0x21], data[0x28], data[0x29], data[0x2f], data[0x89] = 1, 17, 4, 33, 0x48
        self.watch.deck(bridge.build_udp(bytes(6), bytes(6), "10.0.0.1", "10.0.0.2",
                                         50002, 50002, bytes(data)), time.monotonic())
        return True
    bridge.DecksSide.router_answers = simulate_player
bridge.main()
