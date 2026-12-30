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
    def __init__(self):
        if fail_cleanup:
            # Hold startup until the parent closes the pipe, before Address.
            deadline = time.monotonic() + 5
            while not bridge.tray.stopped and time.monotonic() < deadline:
                bridge.log("Configuring fake adapter")
                time.sleep(0.05)

    def close(self):
        pathlib.Path(sys.argv[-1] + ".closed").touch()
        if fail_cleanup:
            raise bridge.BridgeError("Simulated firewall cleanup failure")


bridge.is_admin = lambda: True
bridge.stay_awake = lambda: None
bridge.own_tailscale_ip = lambda: "100.64.0.1"
bridge.WindowsVirtualNic = FakePort
bridge.Tunnel = lambda bind, callback, on_session=None, allowed_ip=None: SimpleNamespace(
    sock=SimpleNamespace(getsockname=lambda: bind),
    up=False, caller=False, poll=lambda: time.sleep(0.05))
bridge.main()
