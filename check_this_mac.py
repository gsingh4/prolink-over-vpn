#!/usr/bin/env python3
"""Rehearse the bridge on one Mac with a simulated CDJ. Needs sudo.

Uses the real macOS virtual adapters and address assignment; only the decks
and the Tailscale hop are simulated. Everything it creates is removed on exit.
"""

import ipaddress
import os
import socket
import struct
import sys
import threading
import time

import prolink_bridge as pb

WIRE, WIRE_FAR = "feth7350", "feth7351"
CDJ_MAC, CDJ_IP = bytes.fromhex("c83dfc0a0b0c"), "10.77.83.5"


def keep_alive():
    payload = (pb.PROLINK_MAGIC + b"\x06\x00" + b"CDJ-SIMULATED".ljust(20, b"\0")
               + b"\x01\x02\x00\x36\x03\x01" + CDJ_MAC + socket.inet_aton(CDJ_IP)
               + b"\x01\x00\x00\x00\x01\x00")
    return pb.build_udp(CDJ_MAC, pb.BROADCAST, CDJ_IP, "10.77.83.255",
                        50000, 50000, payload)


class SimulatedCdj:
    def __init__(self, port):
        self.port, self.received, self.names = port, [], set()
        self.rekordbox_mac = None
        for job in (self.announce, self.listen):
            threading.Thread(target=job, daemon=True).start()

    def announce(self):
        while True:
            self.port.write(keep_alive())
            time.sleep(1.5)

    def listen(self):
        while True:
            for frame in self.port.read():
                self.handle(frame)

    def handle(self, frame):
        me = socket.inet_aton(CDJ_IP)
        if pb.ethertype(frame) == pb.ARP and frame[38:42] == me:
            if frame[20:22] == b"\x00\x01":
                asker = frame[22:32]
                self.port.write(frame[6:12] + CDJ_MAC + frame[12:20]
                                + b"\x00\x02" + CDJ_MAC + me + asker)
        elif pb.prolink_name(frame):
            self.names.add(pb.prolink_name(frame))
        elif frame[:6] == CDJ_MAC and pb.parse_udp(frame):
            self.rekordbox_mac = frame[6:12]
            self.received.append(pb.parse_udp(frame))


def wait(seconds, condition):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        result = condition()
        if result:
            return result
        time.sleep(0.25)
    return None


def check(label, passed, hint=""):
    print(f"{'PASS' if passed else 'FAIL'}  {label}"
          + (f"\n      {hint}" if hint and not passed else ""), flush=True)
    return bool(passed)


def rehearse():
    pb.TAILNET = ipaddress.ip_network("127.0.0.0/8")
    for name in (WIRE, WIRE_FAR):
        pb.run("ifconfig", name, "destroy", check=False)
        pb.run("ifconfig", name, "create")
    pb.run("ifconfig", WIRE, "peer", WIRE_FAR)
    pb.run("ifconfig", WIRE, "up")
    pb.run("ifconfig", WIRE_FAR, "up")

    remote, decks = pb.RekordboxSide(), pb.DecksSide("unused")
    remote.tunnel = pb.Tunnel(("127.0.0.1", 0), remote.from_tunnel)
    decks.tunnel = pb.Tunnel(("127.0.0.1", 0), decks.from_tunnel,
                             peer=remote.tunnel.sock.getsockname())
    decks.dhcp, decks.filter = pb.DhcpServer(), pb.DeckFilter()
    decks.port = pb.BpfPort(WIRE)
    remote.port = pb.MacVirtualNic()
    try:
        cdj = SimulatedCdj(pb.BpfPort(WIRE_FAR))
        decks.start_reader()
        threading.Thread(target=decks.loop, daemon=True).start()
        threading.Thread(target=remote.loop, daemon=True,
                         args=(remote.connected,)).start()

        def address():
            return next((ip for name, ip, _ in pb.local_addresses()
                         if name == remote.port.name
                         and ip.startswith("10.77.83.")), None)

        ip = wait(30, address)
        if not check("virtual adapter got an address from the bridge", ip):
            return False
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
            s.bind((ip, 0))
            s.settimeout(5)
            big = os.urandom(1400)
            s.sendto(big, (CDJ_IP, 50002))
            reached = wait(5, lambda: any(p[3] == big for p in cdj.received))
            ok = check("this Mac can send to the simulated CDJ", reached)
            if reached:
                cdj.port.write(pb.build_udp(
                    CDJ_MAC, cdj.rekordbox_mac, CDJ_IP, ip, 50002,
                    s.getsockname()[1], big))
                try:
                    answered = s.recvfrom(2048)[0] == big
                except socket.timeout:
                    answered = False
                ok = check("the simulated CDJ can send back", answered,
                           "The macOS firewall may be blocking it.") and ok
        print("\nNow open rekordbox (restart it if it was already open). "
              "Waiting up to 3 minutes...", flush=True)
        found = wait(180, lambda: cdj.names)
        return check("rekordbox joined the simulated deck network"
                     + (f" ({', '.join(found)})" if found else ""), found,
                     "It never finished joining.") and ok
    finally:
        # Threads still using the adapters fail as we remove them.
        threading.excepthook = lambda args: None
        remote.port.close()
        for name in (WIRE, WIRE_FAR):
            pb.run("ifconfig", name, "destroy", check=False)


if __name__ == "__main__":
    if sys.platform != "darwin" or os.geteuid():
        sys.exit("Run this on a Mac with: sudo /usr/bin/python3 check_this_mac.py")
    try:
        sys.exit(0 if rehearse() else 1)
    except pb.BridgeError as e:
        sys.exit(f"Error: {e}")
    except KeyboardInterrupt:
        print("\nStopped")
