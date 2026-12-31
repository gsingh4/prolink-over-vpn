#!/usr/bin/env python3
"""Pro DJ Link over Tailscale.

Makes a remote computer running rekordbox appear to be plugged into the same
Ethernet switch as your decks, by carrying Ethernet frames over Tailscale.

    rekordbox computer (macOS/Windows):  prolink_bridge.py rekordbox
    computer wired to decks (macOS/Windows): prolink_bridge.py decks --to NAME

Windows decks require Npcap. No Python packages needed. See README.md.
"""

import argparse
import errno
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import collections
import ctypes
import hashlib
import ipaddress
import json
import os
import platform
import queue
import re
import shutil
import select
import signal
import socket
import struct
import subprocess
import sys
import threading
import time

VERSION = "3"  # Raise with every change that both computers need.
PORT = 47800
TAILNET = ipaddress.ip_network("100.64.0.0/10")
BROADCAST = b"\xff" * 6
ARP, IPV4 = 0x0806, 0x0800
PROLINK_PORTS = (50000, 50001, 50002)
PROLINK_MAGIC = b"Qspt1WmJOL"
LINK_TIMEOUT = 6.0
DEVICE_TIMEOUT = 10.0
WINDOWS = sys.platform == "win32"


class BridgeError(Exception):
    """A problem the user can fix; shown without a traceback."""


class TrayChannel:
    """Session pipe. Only the deck worker accepts playlist commands. A closed tray pipe means stop, including UI loss."""

    NO_READER = 125  # PythonWorker treats this as benign only on cancellation.

    @classmethod
    def open(cls, session):
        # Restrict impersonation by the tray. Explicitly request
        # SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS on the elevated client.
        import msvcrt
        from ctypes import wintypes as w

        create = ctypes.WinDLL("kernel32", use_last_error=True).CreateFileW
        create.argtypes = (w.LPCWSTR, w.DWORD, w.DWORD, w.LPVOID, w.DWORD,
                           w.DWORD, w.HANDLE)
        create.restype = w.HANDLE
        handle = create(r"\\.\pipe\ProLink-" + session, 0xc0000000, 0, None,
                        3, 0x100000, None)
        if handle == ctypes.c_void_p(-1).value:
            raise ctypes.WinError(ctypes.get_last_error())
        return cls(msvcrt.open_osfhandle(handle, os.O_RDWR | os.O_BINARY))

    def __init__(self, pipe):
        self.pipe = pipe
        self.lock = threading.Lock()
        self.stopped = False
        self.next_update = 0
        self.sample = None
        self.buffer = bytearray()

    def commands(self, plan):
        # Synchronous Windows pipe. Never block the bridge waiting for the UI.
        import msvcrt
        available = ctypes.c_ulong()
        handle = ctypes.c_void_p(msvcrt.get_osfhandle(self.pipe))
        if not ctypes.windll.kernel32.PeekNamedPipe(handle, None, 0, None, ctypes.byref(available), None):
            self.stopped = True
            return
        if not available.value:
            return
        try:
            self.buffer.extend(os.read(self.pipe, min(available.value, 65536)))
            if len(self.buffer) > 10 << 20:
                raise ValueError()
            while b"\n" in self.buffer:
                line, _, self.buffer = self.buffer.partition(b"\n")
                cmd = json.loads(line)
                if not isinstance(cmd, dict):
                    raise ValueError()
                paths, ident = cmd.get("Paths"), cmd.get("Id")
                if (not isinstance(paths, list) or len(paths) > 10000 or type(ident) is not int
                        or not 0 <= ident <= 2147483647 or not all(isinstance(p, str) for p in paths)):
                    raise ValueError()
                for path in paths:
                    path.encode("utf-8")
                plan.start(paths, ident, not paths and cmd.get("Remove") is True)
        except (ValueError, OSError, RecursionError):
            self.stopped = True

    def send(self, **fields):
        data = (json.dumps(fields) + "\n").encode("ascii")
        with self.lock:
            if not self.stopped:
                try:
                    if os.write(self.pipe, data) != len(data):
                        self.stopped = True
                except OSError:
                    self.stopped = True

    def poll(self, bridge, now):
        if isinstance(bridge, DecksSide) and bridge.ahead and bridge.ahead.plan:
            self.commands(bridge.ahead.plan)
        # Heartbeat even when nothing changes, to notice a lost reader.
        if now >= self.next_update:
            self.next_update = now + 0.5
            links = bridge.links
            live = [link for link in links if link.up]
            tunnel = live[0] if live else links[0]
            status = {"Address": tunnel.sock.getsockname()[0]}
            if len(links) == 1 and live:
                status["LinkSpeed"], status["Loss"] = tunnel.meter.sample(now)
                if tunnel.rtt is not None:
                    status["Delay"] = tunnel.rtt
            if isinstance(bridge, DecksSide):
                status.update(Ethernet=bridge.port_name, Serving=bridge.dhcp is not None)
                if len(links) > 1:
                    status["Links"] = []
                    for link in links:
                        up = link.up
                        speed, loss = link.meter.sample(now) if up else (None, None)
                        status["Links"].append(dict(Address=link.peer[0], Up=up, Delay=link.rtt if up else None,
                                                    Speed=speed, Loss=loss, Sent=link.sent, Received=link.received))
                if bridge.ahead:
                    status.update(Reads=bridge.ahead.reads, Hits=bridge.ahead.hits)
                    if bridge.ahead.plan:
                        status["Preparation"] = bridge.ahead.plan.status()
            if live:
                players = bridge.watch.current(now, bridge.ahead, len(links) > 1)
                if players:
                    status["Players"] = players
                def devices(kind):
                    return [{"Name": d.name, "Address": d.ip}
                            for d in bridge.present(kind)]

                sent, received = sum(l.sent for l in links), sum(l.received for l in links)
                total = sent + received
                if self.sample and self.sample[0] == tunnel.peer:
                    _, previous, then = self.sample
                    status["Speed"] = round((total - previous) / (now - then))
                self.sample = tunnel.peer, total, now
                status.update(Peer=tunnel.peer[0],
                              Decks=devices("deck"), Local=devices("rekordbox"),
                              Sent=sent, Received=received,
                              Problem=next(iter(bridge.problems()), None))
            else:
                self.sample = None
            self.send(**status)
        return self.stopped


tray = None


def log(message):
    if tray:
        tray.send(Log=message)
    else:
        print(time.strftime("%H:%M:%S"), message, flush=True)


def run(*cmd, check=True):
    result = subprocess.run(cmd, capture_output=True, text=True,
                            creationflags=subprocess.CREATE_NO_WINDOW if tray else 0)
    if check and result.returncode:
        detail = (result.stderr or result.stdout).strip()
        raise BridgeError(f"`{' '.join(cmd)}` failed: {detail}")
    return result.stdout


def mac_text(mac):
    return ":".join(f"{b:02x}" for b in mac)


def stable_mac(seed):
    """A locally administered MAC that stays the same between runs."""
    return b"\x02" + hashlib.sha256(seed.encode()).digest()[:5]


# --------------------------------------------------------------------------
# Packets
# --------------------------------------------------------------------------

def ethertype(frame):
    return int.from_bytes(frame[12:14], "big") if len(frame) >= 14 else 0


def parse_udp(frame):
    """(source IP, source port, destination port, payload), or None."""
    if ethertype(frame) != IPV4 or len(frame) < 42:
        return None
    header = (frame[14] & 0x0F) * 4
    fragmented = int.from_bytes(frame[20:22], "big") & 0x3FFF
    start = 14 + header
    if frame[23] != 17 or fragmented or len(frame) < start + 8:
        return None
    sport, dport, length = struct.unpack(">HHH", frame[start:start + 6])
    return (socket.inet_ntoa(frame[26:30]), sport, dport,
            frame[start + 8:start + max(length, 8)])


def prolink_name(frame):
    """Name of the device if this is a Pro DJ Link keep-alive, else None.

    Devices only send these once they have finished joining the network.
    """
    udp = parse_udp(frame)
    if (not udp or udp[2] != 50000
            or not udp[3].startswith(PROLINK_MAGIC + b"\x06")):
        return None
    name = udp[3][0x0C:0x20].split(b"\0")[0].decode("ascii", "replace").strip()
    return name or "unnamed device"


# Where Pro DJ Link messages hold the sender's MAC address, by message type.
PROLINK_MAC_OFFSET = {0x00: 0x26, 0x02: 0x28, 0x06: 0x26}


def fill_in_mac(frame):
    """Add the MAC address that rekordbox for Mac leaves out.

    It looks the address up in the hardware registry, which doesn't list
    virtual adapters, and then announces itself as 00:00:00:00:00:00.
    """
    udp = parse_udp(frame)
    if (not udp or udp[2] != 50000 or len(udp[3]) < 11
            or not udp[3].startswith(PROLINK_MAGIC)):
        return frame
    offset = PROLINK_MAC_OFFSET.get(udp[3][10])
    if offset is None or udp[3][offset:offset + 6] != bytes(6):
        return frame
    base = 14 + (frame[14] & 0x0F) * 4 + 8
    out = bytearray(frame)
    out[base + offset:base + offset + 6] = frame[6:12]
    out[base - 2:base] = b"\0\0"  # The old UDP checksum no longer applies.
    return bytes(out)


def checksum(data):
    total = sum(struct.unpack(f">{len(data) // 2}H", data))
    while total >> 16:
        total = (total & 0xFFFF) + (total >> 16)
    return ~total & 0xFFFF


def build_udp(src_mac, dst_mac, src_ip, dst_ip, sport, dport, payload):
    ip = struct.pack(">BBHHHBBH4s4s", 0x45, 0, 28 + len(payload), 0, 0, 64, 17,
                     0, socket.inet_aton(src_ip), socket.inet_aton(dst_ip))
    ip = ip[:10] + struct.pack(">H", checksum(ip)) + ip[12:]
    # A zero UDP checksum means "not computed", which IPv4 allows.
    udp = struct.pack(">HHHH", sport, dport, 8 + len(payload), 0)
    return dst_mac + src_mac + struct.pack(">H", IPV4) + ip + udp + payload


# --------------------------------------------------------------------------
# DHCP
# --------------------------------------------------------------------------

DHCP_COOKIE = b"\x63\x82\x53\x63"
DISCOVER, OFFER, REQUEST, ACK, NAK = 1, 2, 3, 5, 6
# Router, DNS, domain, static routes, search list, WPAD. If the rekordbox
# computer took these from the deck network, its internet traffic (including
# Tailscale itself) would be routed back into this tunnel.
STRIPPED_OPTIONS = {3, 6, 15, 33, 119, 121, 249, 252}


def dhcp_options(payload):
    """Yield (code, start, end) for each option in a DHCP payload."""
    i = 240
    while i < len(payload) and payload[i] != 255:
        if payload[i] == 0:
            i += 1
            continue
        if i + 1 >= len(payload):
            return
        end = i + 2 + payload[i + 1]
        yield payload[i], i, end
        i = end


def is_dhcp(udp, sport, dport):
    return bool(udp and udp[1] == sport and udp[2] == dport
                and len(udp[3]) >= 240 and udp[3][236:240] == DHCP_COOKIE)


def strip_dhcp_routes(frame):
    """Blank out routing and DNS options in a DHCP reply."""
    payload = parse_udp(frame)[3]
    base = 14 + (frame[14] & 0x0F) * 4 + 8
    out = bytearray(frame)
    for code, start, end in dhcp_options(payload):
        if code in STRIPPED_OPTIONS:
            end = min(end, len(payload))
            out[base + start:base + end] = bytes(end - start)
    out[base - 2:base] = b"\0\0"
    return bytes(out)


def dhcp_query(mac, xid, kind, extra=b""):
    payload = struct.pack(">BBBBIHH", 1, 1, 6, 0, xid, 0, 0x8000) + bytes(16)
    payload += mac.ljust(16, b"\0") + bytes(192) + DHCP_COOKIE
    payload += bytes([53, 1, kind]) + extra + b"\xff"
    return build_udp(mac, BROADCAST, "0.0.0.0", "255.255.255.255", 68, 67,
                     payload.ljust(300, b"\0"))


class DhcpClient:
    """Gets an address for the Mac's virtual adapter.

    macOS only does this for ports listed in System Settings, and "fake
    Ethernet" interfaces never are.
    """

    def __init__(self, mac):
        self.mac = mac
        self.xid = None
        self.replies = queue.Queue()

    def handle(self, frame):
        """Whether this frame was a DHCP reply for us, and so is dealt with."""
        udp = parse_udp(frame)
        if not is_dhcp(udp, 67, 68) or udp[3][28:34] != self.mac:
            return False
        if udp[3][4:8] == self.xid:
            self.replies.put(udp[3])
        return True

    def _exchange(self, send, kind, expected, extra=b""):
        """Send a query and return (address, options) from its reply."""
        send(dhcp_query(self.mac, int.from_bytes(self.xid, "big"), kind, extra))
        deadline = time.monotonic() + 3
        while True:
            try:
                reply = self.replies.get(
                    timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                return None
            options = {c: reply[s + 2:e] for c, s, e in dhcp_options(reply)}
            if options.get(53) == bytes([expected]):
                return reply[16:20], options

    def acquire(self, send):
        """(ip, netmask, lease seconds), or None if nobody answered."""
        self.xid = os.urandom(4)
        wanted = b"\x37\x03\x01\x1c\x33"  # Ask for netmask, broadcast, lease.
        offer = self._exchange(send, DISCOVER, OFFER, wanted)
        if not offer or 54 not in offer[1]:
            return None
        ack = self._exchange(send, REQUEST, ACK, b"\x32\x04" + offer[0]
                             + b"\x36\x04" + offer[1][54] + wanted)
        if not ack or len(ack[1].get(1, b"")) != 4:
            return None
        lease = int.from_bytes(ack[1].get(51, b"\0\0\x0e\x10"), "big")
        return socket.inet_ntoa(ack[0]), socket.inet_ntoa(ack[1][1]), lease


class DhcpServer:
    """Hands out addresses when the decks sit on a switch with no router."""

    NETWORK = ipaddress.ip_network("10.77.83.0/24")
    ADDRESS = "10.77.83.1"

    def __init__(self):
        self.mac = stable_mac("prolink-bridge-dhcp")
        self.leases = {}
        self.confirmed = set()
        self.lock = threading.Lock()

    def lease(self, mac):
        # Derived from the MAC, so addresses survive a restart of the bridge.
        with self.lock:
            if mac not in self.leases:
                taken = set(self.leases.values())
                first = int.from_bytes(hashlib.sha256(mac).digest()[:4], "big")
                for i in range(200):
                    ip = str(self.NETWORK[20 + (first + i) % 200])
                    if ip not in taken:
                        self.leases[mac] = ip
                        break
                else:
                    return None
            return self.leases[mac]

    def answer(self, frame):
        """The reply to a DHCP request, or None if no reply is due."""
        udp = parse_udp(frame)
        if not is_dhcp(udp, 68, 67):
            return None
        query = udp[3]
        options = {c: query[s + 2:e] for c, s, e in dhcp_options(query)}
        kind = options.get(53, b"\0")[:1]
        server = socket.inet_aton(self.ADDRESS)
        if options.get(54, server) != server:
            return None
        mac = query[28:34]
        ip = self.lease(mac)
        if ip is None:
            return None
        if kind == bytes([DISCOVER]):
            reply = OFFER
        elif kind == bytes([REQUEST]):
            wanted = options.get(50) or query[12:16]
            reply = ACK if wanted == socket.inet_aton(ip) else NAK
        else:
            return None

        if reply == ACK and mac not in self.confirmed:
            self.confirmed.add(mac)
            log(f"Gave {ip} to {mac_text(mac)}")

        yiaddr = bytes(4) if reply == NAK else socket.inet_aton(ip)
        payload = (b"\x02" + query[1:3] + b"\0" + query[4:8] + b"\0\0"
                   + b"\x80\0" + bytes(4) + yiaddr + bytes(8) + query[28:44]
                   + bytes(192) + DHCP_COOKIE
                   + bytes([53, 1, reply, 54, 4]) + server)
        if reply != NAK:
            payload += (b"\x33\x04" + struct.pack(">I", 7 * 86400)
                        + b"\x01\x04" + self.NETWORK.netmask.packed
                        + b"\x1c\x04" + self.NETWORK.broadcast_address.packed)
        payload = (payload + b"\xff").ljust(300, b"\0")
        return build_udp(self.mac, BROADCAST, self.ADDRESS, "255.255.255.255",
                         67, 68, payload)


# --------------------------------------------------------------------------
# What may cross the bridge
# --------------------------------------------------------------------------

class DeckFilter:
    """Lets the remote computer talk to Pro DJ Link gear and nothing else.

    Devices on the wire count as decks once they send a Pro DJ Link packet.
    This keeps the rest of the LAN private, and stops Tailscale from finding
    a "shortcut" to its peer through its own tunnel.
    """

    def __init__(self, host_macs=()):
        self.host_macs = set(host_macs)
        self.decks = set()
        self.deck_ips = set()
        self.remotes = set()

    def from_wire(self, frame):
        """The frame to send to the remote computer, or None."""
        dst, src = frame[:6], frame[6:12]
        if ethertype(frame) not in (IPV4, ARP) or src in self.host_macs:
            return None
        udp = parse_udp(frame)
        if (udp and udp[2] in PROLINK_PORTS and udp[3].startswith(PROLINK_MAGIC)
                and src not in self.remotes):
            self.decks.add(src)
            self.deck_ips.add(udp[0])
        if dst != BROADCAST and dst not in self.remotes:
            return None
        if is_dhcp(udp, 67, 68):
            mine = udp[3][28:34] in self.remotes
            return strip_dhcp_routes(frame) if mine else None
        return frame if src in self.decks else None

    def from_tunnel(self, frame):
        """Whether to put this frame from the remote computer on the wire."""
        dst, src = frame[:6], frame[6:12]
        kind = ethertype(frame)
        if (kind not in (IPV4, ARP) or src[0] & 1 or src in self.host_macs
                or src in self.decks):
            return False
        self.remotes.add(src)
        if dst == BROADCAST:
            udp = parse_udp(frame)
            return (kind == ARP or is_dhcp(udp, 68, 67)
                    or bool(udp and udp[2] in PROLINK_PORTS))
        return dst in self.decks


# --------------------------------------------------------------------------
# Tunnel
# --------------------------------------------------------------------------

class LinkMeter:
    """Matching the Mac meter, count complete incoming frames, not UDP fragments."""
    def __init__(self):
        # Second -> [sent bytes, received bytes, expected, arrived, highest id]
        self.seconds = {}
        self.highest = self.first = None
        self.seen, self.old = set(), set()
        self.lock = threading.Lock()

    def _second(self, now):
        second = int(now)
        if second not in self.seconds:
            while self.seconds and next(iter(self.seconds)) < second - 120:
                del self.seconds[next(iter(self.seconds))]
            self.seconds[second] = [0] * 5
        return self.seconds[second]

    @staticmethod
    def distance(start, end):
        return ((end - start + 0x80000000) & 0xffffffff) - 0x80000000

    def sent(self, size, now):
        with self.lock:
            self._second(now)[0] += size

    def received(self, number, size, now):
        with self.lock:
            row = self._second(now)
            step = 1 if self.highest is None else self.distance(self.highest, number)
            restart = abs(step) >= 1_000_000
            if not restart and step <= 0:
                if step <= -1000 or self.distance(self.first, number) < 0 or number in self.seen:
                    self.old.add(number)
                    if len(self.old) < 30:
                        return
                    restart = True
            if restart:
                for previous in self.seconds.values():
                    previous[2] = previous[3] = 0
                self.first = None
                self.seen.clear()
                step = 1
            if step > 0:
                if self.first is None:
                    self.first = number
                self.highest = number
                self.old.clear()
                row[2] += step
                row[3] += 1
                row[4] = number
            else:
                # Credit a late frame to the second in which its gap appeared.
                for previous in reversed(self.seconds.values()):
                    if 0 <= self.distance(number, previous[4]) < previous[2]:
                        previous[3] += 1
                        break
            row[1] += size
            self.seen.add(number)
            if len(self.seen) > 2000:
                self.seen = {n for n in self.seen if self.distance(n, self.highest) < 1000}

    def sample(self, now):
        with self.lock:
            expected = arrived = speed = 0
            for second, (sent, received, count, actual, _) in reversed(self.seconds.items()):
                age = int(now) - second
                if age <= 0:
                    continue
                if age <= 5:
                    speed += max(sent, received)
                if age > 120 or (age > 30 and expected >= 100):
                    break
                expected += count
                arrived += actual
            return speed // 5, (expected - arrived) / expected if expected >= 100 else None


class Tunnel:
    """Ethernet frames in UDP datagrams between two Tailscale addresses.

    The decks side always calls the rekordbox side: a machine shared into
    your tailnet by someone else can answer connections but not start them.
    """

    HEADER = struct.Struct(">2sBBI")  # magic, type, fragment index/count, id
    MAGIC = b"PB"
    HELLO, HELLO_REPLY, FRAME = 1, 2, 3
    CHUNK = 1200  # keeps datagrams under Tailscale's 1280-byte MTU

    def __init__(self, bind, on_frame, peer=None, on_session=None, allowed_ip=None):
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1 << 20)
        self.sock.settimeout(0.5)
        try:
            self.sock.bind(bind)
        except OSError as e:
            raise BridgeError(f"Can't listen on {bind[0]}:{bind[1]} ({e}). "
                              "Is the bridge already running?")
        self.on_frame = on_frame
        self.on_session = on_session
        self.allowed_ip = allowed_ip
        self.caller = peer is not None
        self.peer = peer
        self.last_heard = None
        self.rtt = None
        self.peer_version = None
        self.sent = self.received = 0
        self.meter = LinkMeter()
        self.partial = {}
        # Starts anywhere, so that the other side notices when this one starts
        # again.
        self.sequence = int.from_bytes(os.urandom(4), "big")
        self.lock = threading.Lock()

    @property
    def up(self):
        return (self.last_heard is not None
                and time.monotonic() - self.last_heard < LINK_TIMEOUT)

    def _send(self, kind, fragment, number, data, to=None):
        try:
            self.sock.sendto(
                self.HEADER.pack(self.MAGIC, kind, fragment, number) + data,
                to or self.peer)
        except OSError:
            pass  # Offline for a moment; the hello timeout reports it.

    def send_frame(self, frame):
        if not self.up:
            return
        with self.lock:
            self.sequence = number = (self.sequence + 1) & 0xFFFFFFFF
        chunks = [frame[i:i + self.CHUNK]
                  for i in range(0, len(frame), self.CHUNK)]
        if len(chunks) > 15:
            return
        for index, chunk in enumerate(chunks):
            self._send(self.FRAME, index << 4 | len(chunks), number, chunk)
        self.sent += len(frame)
        self.meter.sent(len(frame), time.monotonic())

    def hello(self):
        now = int(time.monotonic() * 1000) & 0xFFFFFFFF
        self._send(self.HELLO, 0, now, b"")

    def poll(self):
        """Handle one incoming datagram, or return after a short wait."""
        try:
            data, sender = self.sock.recvfrom(65535)
        except OSError:  # Timeout, or Windows reporting an unreachable peer.
            return
        if len(data) < self.HEADER.size:
            return
        magic, kind, fragment, number = self.HEADER.unpack_from(data)
        if magic != self.MAGIC or not self._accept(sender, kind):
            return
        if not self.up:
            self.meter = LinkMeter()
            self.rtt = None
        self.last_heard = time.monotonic()
        if kind == self.HELLO:
            self._send(self.HELLO_REPLY, 0, number, VERSION.encode())
        elif kind == self.HELLO_REPLY:
            now = int(time.monotonic() * 1000) & 0xFFFFFFFF
            self.rtt = (now - number) & 0xFFFFFFFF
            self.peer_version = (data[self.HEADER.size:].decode("ascii", "replace")
                                 or "1 or 2")
        elif kind == self.FRAME:
            frame = self._reassemble(fragment, number, data[self.HEADER.size:])
            if frame:
                self.received += len(frame)
                self.meter.received(number, len(frame), self.last_heard)
                self.on_frame(frame)

    def _accept(self, sender, kind):
        if self.allowed_ip and sender[0] != self.allowed_ip:
            return False
        if self.caller or (self.up and self.peer):
            return sender == self.peer
        if kind != self.HELLO or ipaddress.ip_address(sender[0]) not in TAILNET:
            return False
        self.peer = sender
        self.partial.clear()
        if self.on_session:
            self.on_session()
        return True

    def _reassemble(self, fragment, number, chunk):
        index, count = fragment >> 4, fragment & 0x0F
        if count == 1:
            return chunk
        parts = self.partial.setdefault(number, {})
        parts[index] = chunk
        if len(parts) == count:
            del self.partial[number]
            return b"".join(parts[i] for i in sorted(parts))
        while len(self.partial) > 64:  # Forget frames that lost a fragment.
            del self.partial[next(iter(self.partial))]
        return None


# --------------------------------------------------------------------------
# macOS network interfaces
# --------------------------------------------------------------------------

class BpfPort:
    """Reads and writes raw Ethernet frames on a macOS interface."""

    BIOCSBLEN, BIOCPROMISC, BIOCSETIF = 0xC0044266, 0x20004269, 0x8020426C
    BIOCIMMEDIATE, BIOCSHDRCMPLT, BIOCSSEESENT = (0x80044270, 0x80044275,
                                                  0x80044277)
    BUFFER = 1 << 18

    def __init__(self, interface):
        import fcntl
        self.interface = interface
        self.fd = self._open()
        size = fcntl.ioctl(self.fd, self.BIOCSBLEN,
                           struct.pack("I", self.BUFFER))
        self.size = struct.unpack("I", size)[0]
        fcntl.ioctl(self.fd, self.BIOCSETIF,
                    struct.pack("16s16x", interface.encode()))
        on, off = struct.pack("I", 1), struct.pack("I", 0)
        fcntl.ioctl(self.fd, self.BIOCIMMEDIATE, on)
        fcntl.ioctl(self.fd, self.BIOCSHDRCMPLT, on)  # Keep our source MACs.
        fcntl.ioctl(self.fd, self.BIOCSSEESENT, off)  # Don't read our writes.
        fcntl.ioctl(self.fd, self.BIOCPROMISC)

    @staticmethod
    def _open():
        for i in range(256):
            try:
                return os.open(f"/dev/bpf{i}", os.O_RDWR)
            except OSError as e:
                if e.errno != 16:  # EBUSY: in use, try the next one.
                    raise BridgeError(f"Can't open /dev/bpf{i}: {e.strerror}")
        raise BridgeError("All packet capture devices are in use.")

    def read(self):
        return list(split_bpf(os.read(self.fd, self.size)))

    def write(self, frame):
        os.write(self.fd, frame)


def split_bpf(data):
    """Split a BPF read buffer into the frames it holds."""
    offset = 0
    while offset + 18 <= len(data):
        captured, original, header = struct.unpack_from("=IIH", data,
                                                        offset + 8)
        if captured == original:
            yield data[offset + header:offset + header + captured]
        offset += (header + captured + 3) & ~3


class MacVirtualNic:
    """A pair of linked "fake Ethernet" interfaces built into macOS.

    rekordbox uses the first; the bridge reads and writes the second.
    rekordbox corrupts interface names longer than 7 characters, then thinks
    the network is down and never finishes joining.
    """

    name, inner = "feth73", "feth74"

    def __init__(self):
        self.mac = stable_mac("prolink-bridge-nic " + platform.node())
        self.close()  # Clear leftovers from a crash.
        try:
            run("ifconfig", self.name, "create")
            run("ifconfig", self.inner, "create")
            run("ifconfig", self.name, "lladdr", mac_text(self.mac))
            run("ifconfig", self.name, "peer", self.inner)
            run("ifconfig", self.inner, "up")
            run("ifconfig", self.name, "up")
            self.port = BpfPort(self.inner)
        except BaseException:
            self.close()
            raise
        self.read = self.port.read
        self.dhcp = DhcpClient(self.mac)

    def write(self, frame):
        if not self.dhcp.handle(frame):
            self.port.write(frame)

    def connect(self, send):
        threading.Thread(target=self._keep_address, args=(send,),
                         daemon=True).start()

    def _keep_address(self, send):
        current = None
        while True:
            lease = self.dhcp.acquire(send)
            if not lease:
                time.sleep(3)
                continue
            ip, netmask, seconds = lease
            if (ip, netmask) != current:
                try:
                    run("ifconfig", self.name, "inet", ip, "netmask", netmask)
                except BridgeError as e:
                    log(f"WARNING: {e}")
                    time.sleep(3)
                    continue
                current = ip, netmask
            time.sleep(max(60, seconds / 2))

    def close(self):
        for interface in (self.name, self.inner):
            run("ifconfig", interface, "destroy", check=False)


def parse_ifconfig(text):
    """{interface: {"mac": bytes|None, "ips": [(ip, prefix)], "active": bool}}"""
    interfaces, current = {}, None
    for line in text.splitlines():
        if line and not line[0].isspace():
            current = {"mac": None, "ips": [], "active": False}
            interfaces[line.split(":")[0]] = current
            continue
        words = line.split()
        if not words or current is None:
            continue
        if words[0] == "ether":
            current["mac"] = bytes.fromhex(words[1].replace(":", ""))
        elif words[0] == "inet":
            mask = int(words[words.index("netmask") + 1], 16)
            current["ips"].append((words[1], bin(mask).count("1")))
        elif words[:2] == ["status:", "active"]:
            current["active"] = True
    return interfaces


def mac_ethernet_ports():
    """{device: label} for wired ports, leaving out Wi-Fi and Thunderbolt."""
    text = run("networksetup", "-listallhardwareports")
    ports = re.findall(r"Hardware Port: (.+)\nDevice: (\S+)", text)
    return {device: label for label, device in ports
            if not re.search(r"wi-?fi|thunderbolt \d|bridge", label, re.I)}


def choose_deck_port(requested):
    ports = mac_ethernet_ports()
    if requested and requested not in ports:
        listing = ", ".join(f"{d} ({n})" for d, n in ports.items()) or "none"
        raise BridgeError(f"{requested} is not a wired Ethernet port. Wired "
                          f"ports: {listing}")
    candidates = [requested] if requested else list(ports)
    for device in candidates:
        run("ifconfig", device, "up", check=False)
    deadline = time.monotonic() + 10
    while True:
        state = parse_ifconfig(run("ifconfig", "-a"))
        active = [d for d in candidates if state.get(d, {}).get("active")]
        if len(active) == 1:
            return active[0], ports[active[0]]
        if len(active) > 1:
            raise BridgeError("More than one Ethernet port is connected: "
                              f"{', '.join(active)}. Pick one with "
                              "--interface.")
        if time.monotonic() > deadline:
            raise BridgeError("No Ethernet cable detected. Connect this Mac "
                              "to the decks' switch with a USB Ethernet "
                              "adapter.")
        time.sleep(0.5)


# --------------------------------------------------------------------------
# Windows network interface
# --------------------------------------------------------------------------

class WiredPort(collections.namedtuple("WiredPort", "name guid active")):
    @property
    def device(self):
        return rf"\Device\NPF_{self.guid}"


def windows_adapters():
    """Read all MACs, including virtual ones. Only offer physical Ethernet."""
    from pathlib import Path
    powershell = (Path(os.environ["SystemRoot"]) / "System32" /
                  "WindowsPowerShell" / "v1.0" / "powershell.exe")
    script = """
    $ErrorActionPreference = 'Stop'
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    $adapters = Get-NetAdapter -IncludeHidden | Select-Object Name, InterfaceGuid,
        HardwareInterface, Virtual, InterfaceType, Status, MacAddress
    ConvertTo-Json -InputObject @($adapters) -Compress
    """
    try:
        data = subprocess.run([str(powershell), "-NoProfile", "-NonInteractive",
                               "-Command", script], capture_output=True,
                              timeout=20, check=True,
                              creationflags=getattr(subprocess, 'CREATE_NO_WINDOW', 0))
        return parse_windows_adapters(json.loads(data.stdout))
    except (OSError, subprocess.SubprocessError, ValueError) as e:
        raise BridgeError("Can't list Ethernet adapters. Check that "
                          f"Get-NetAdapter works in Windows PowerShell. {e}")


def parse_windows_adapters(rows):
    import uuid
    ports, macs = [], set()
    for row in rows:
        raw = (row.get("MacAddress") or "").replace("-", "").replace(":", "")
        mac = bytes.fromhex(raw) if re.fullmatch("[0-9a-fA-F]{12}", raw) else None
        if mac:
            macs.add(mac)
        if (not row.get("HardwareInterface") or row.get("Virtual")
                or row.get("InterfaceType") != 6 or not row.get("Name")
                or row.get("Status") == "Not Present" or not mac):
            continue
        guid = "{" + str(uuid.UUID(str(row["InterfaceGuid"]))).upper() + "}"
        ports.append(WiredPort(row["Name"], guid, row["Status"] == "Up"))
    return sorted(ports, key=lambda p: p.name.casefold()), macs


def choose_windows_port(ports, requested):
    if requested:
        matches = [p for p in ports if requested.casefold() in
                   (p.name.casefold(), p.guid.casefold())]
        if len(matches) != 1:
            raise BridgeError(f'"{requested}" is not a unique wired Ethernet '
                              'port. Run decks --list-interfaces.')
        if not matches[0].active:
            raise BridgeError(f'"{matches[0].name}" is not connected. '
                              "Check the cable to the decks' switch.")
        return matches[0]
    active = [p for p in ports if p.active]
    if not active:
        raise BridgeError("No connected physical Ethernet port. Connect this "
                          "PC to the decks' switch and run decks --list-interfaces.")
    if len(active) > 1:
        raise BridgeError("More than one Ethernet port is connected: "
                          + ", ".join(p.name for p in active)
                          + '. Choose one with --interface "NAME".')
    return active[0]


class PcapHeader(ctypes.Structure):
    # Windows timeval uses two 32-bit longs, even in a 64-bit process.
    _fields_ = [("seconds", ctypes.c_int32), ("micros", ctypes.c_int32),
                ("captured", ctypes.c_uint32), ("length", ctypes.c_uint32)]


def load_npcap():
    """Only load the system Npcap installation, never a DLL from the checkout."""
    try:
        system = ctypes.create_unicode_buffer(32768)
        size = ctypes.windll.kernel32.GetSystemDirectoryW(system, len(system))
        if not 0 < size < len(system):
            raise OSError("Can't find the Windows system directory")
        path = os.path.join(system.value, "Npcap", "wpcap.dll")
        lib = ctypes.CDLL(path, winmode=0x100 | 0x800)  # DLL directory + System32
        handle, text, number = ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int
        pointer = ctypes.POINTER

        def bind(name, result, *args):
            fn = getattr(lib, name)
            fn.argtypes, fn.restype = args, result

        bind("pcap_open_live", handle, text, number, number, number, text)
        bind("pcap_datalink", number, handle)
        bind("pcap_setnonblock", number, handle, number, text)
        bind("pcap_next_ex", number, handle, pointer(pointer(PcapHeader)),
             pointer(ctypes.c_void_p))
        bind("pcap_sendpacket", number, handle, text, number)
        bind("pcap_geterr", text, handle)
        bind("pcap_close", None, handle)
        return lib
    except (OSError, AttributeError) as e:
        raise BridgeError("Can't load Npcap. Install Npcap from "
                          f"https://npcap.com/ on the decks PC. ({e})")


class NpcapPort:
    """One serialized handle, with bounded reads so writes and shutdown can run."""

    def __init__(self, device):
        self.lock = threading.Lock()
        self.lib = load_npcap()
        error = ctypes.create_string_buffer(256)
        # Promiscuous mode is needed for unicast to the remote rekordbox MAC.
        self.handle = self.lib.pcap_open_live(device.encode("ascii"), 65535,
                                             1, 1, error)
        if not self.handle:
            raise BridgeError("Can't open the Ethernet adapter with Npcap. "
                              + error.value.decode(errors="replace"))
        try:
            if self.lib.pcap_datalink(self.handle) != 1:  # DLT_EN10MB
                raise BridgeError("Npcap didn't open an Ethernet adapter.")
            if self.lib.pcap_setnonblock(self.handle, 1, error) != 0:
                raise BridgeError("Can't enable nonblocking Npcap reads. "
                                  + error.value.decode(errors="replace"))
        except BaseException:
            self.close()
            raise

    def failed(self, operation):
        detail = self.lib.pcap_geterr(self.handle) or b"unknown error"
        raise BridgeError(f"Npcap {operation} failed: "
                          + detail.decode(errors="replace"))

    def read(self):
        header = ctypes.POINTER(PcapHeader)()
        data = ctypes.c_void_p()
        frames = []
        with self.lock:
            if not self.handle:
                raise BridgeError("Ethernet adapter closed")
            for _ in range(32):
                result = self.lib.pcap_next_ex(self.handle, ctypes.byref(header),
                                               ctypes.byref(data))
                if result == 0:
                    break
                if result != 1:
                    self.failed("read")
                length = header.contents.captured
                if 14 <= length <= 65535 and length == header.contents.length:
                    # Npcap owns the buffer until the next call.
                    frames.append(ctypes.string_at(data, length))
        if not frames:
            time.sleep(0.002)
        return frames

    def write(self, frame):
        with self.lock:
            if not self.handle:
                raise BridgeError("Ethernet adapter closed")
            if self.lib.pcap_sendpacket(self.handle, frame, len(frame)) != 0:
                self.failed("send")

    def close(self):
        with self.lock:
            if self.handle:
                self.lib.pcap_close(self.handle)
                self.handle = None


class WindowsVirtualNic:
    """The TAP-Windows6 virtual network adapter that ships with OpenVPN."""

    NAME = "ProLink"
    CLASS = "{4D36E972-E325-11CE-BFC1-08002BE10318}"
    CONTROL = r"SYSTEM\CurrentControlSet\Control"
    SET_MEDIA_STATUS = 0x22 << 16 | 6 << 2
    RULE = "ProLink Bridge"

    def __init__(self):
        guid, self.name = self._find_or_create()
        self._load_kernel32()
        self.handle = self.k32.CreateFileW(
            rf"\\.\Global\{guid}.tap", 0xC0000000, 0, None, 3, 0x40000004, None)
        if self.handle == ctypes.c_void_p(-1).value:
            raise BridgeError(f'Can\'t open the "{self.name}" adapter (error '
                              f"{ctypes.get_last_error()}). Is another VPN or "
                              "bridge using it?")
        self.read_event = self.k32.CreateEventW(None, True, False, None)
        self.write_event = self.k32.CreateEventW(None, True, False, None)
        self.buffer = ctypes.create_string_buffer(65536)
        # Let the decks side reach us, from Tailscale addresses only.
        self._firewall("delete")
        self._firewall("add", "dir=in", "action=allow", "protocol=UDP",
                       f"localport={PORT}", f"remoteip={TAILNET}")

    def _firewall(self, verb, *settings, require_success=False):
        run("netsh", "advfirewall", "firewall", verb, "rule",
            f"name={self.RULE}", *settings, check=require_success or verb == "add")

    @classmethod
    def _adapters(cls):
        """[(guid, connection name)] for every TAP-Windows6 adapter."""
        import winreg
        found = []
        root = winreg.HKEY_LOCAL_MACHINE
        with winreg.OpenKey(root, rf"{cls.CONTROL}\Class\{cls.CLASS}") as key:
            for i in range(winreg.QueryInfoKey(key)[0]):
                try:
                    with winreg.OpenKey(key, winreg.EnumKey(key, i)) as nic:
                        kind = winreg.QueryValueEx(nic, "ComponentId")[0]
                        guid = winreg.QueryValueEx(nic, "NetCfgInstanceId")[0]
                    if not kind.lower().endswith("tap0901"):
                        continue
                    path = (rf"{cls.CONTROL}\Network\{cls.CLASS}"
                            rf"\{guid}\Connection")
                    with winreg.OpenKey(root, path) as connection:
                        name = winreg.QueryValueEx(connection, "Name")[0]
                    found.append((guid, name))
                except OSError:
                    continue
        return found

    @classmethod
    def _find_or_create(cls):
        def ours():
            return [a for a in cls._adapters() if a[1] == cls.NAME]

        if not ours():
            tapctl = os.path.join(
                os.environ.get("ProgramFiles", r"C:\Program Files"),
                "OpenVPN", "bin", "tapctl.exe")
            if not os.path.exists(tapctl):
                raise BridgeError(
                    "The TAP-Windows6 network driver is missing. Install "
                    "OpenVPN Community from https://openvpn.net/community/ "
                    "with the TAP-Windows6 driver selected, then try again.")
            log(f'Creating the "{cls.NAME}" network adapter')
            run(tapctl, "create", "--hwid", r"root\tap0901",
                "--name", cls.NAME)
        adapters = ours()
        if not adapters:
            raise BridgeError(f'The "{cls.NAME}" network adapter was not '
                              "created. Restart Windows and try again.")
        return adapters[0]

    def _load_kernel32(self):
        from ctypes import wintypes as w

        class Overlapped(ctypes.Structure):
            _fields_ = [("Internal", ctypes.c_size_t),
                        ("InternalHigh", ctypes.c_size_t),
                        ("Offset", w.DWORD), ("OffsetHigh", w.DWORD),
                        ("hEvent", w.HANDLE)]

        self.Overlapped = Overlapped
        k32 = self.k32 = ctypes.WinDLL("kernel32", use_last_error=True)
        dword_p, over_p = ctypes.POINTER(w.DWORD), ctypes.POINTER(Overlapped)
        k32.CreateFileW.restype = w.HANDLE
        k32.CreateFileW.argtypes = [w.LPCWSTR, w.DWORD, w.DWORD, w.LPVOID,
                                    w.DWORD, w.DWORD, w.HANDLE]
        k32.CreateEventW.restype = w.HANDLE
        k32.CreateEventW.argtypes = [w.LPVOID, w.BOOL, w.BOOL, w.LPCWSTR]
        k32.ReadFile.argtypes = [w.HANDLE, w.LPVOID, w.DWORD, dword_p, over_p]
        k32.WriteFile.argtypes = [w.HANDLE, w.LPCVOID, w.DWORD, dword_p, over_p]
        k32.DeviceIoControl.argtypes = [w.HANDLE, w.DWORD, w.LPVOID, w.DWORD,
                                        w.LPVOID, w.DWORD, dword_p, over_p]
        k32.GetOverlappedResult.argtypes = [w.HANDLE, over_p, dword_p, w.BOOL]
        k32.CloseHandle.argtypes = [w.HANDLE]

    def _overlapped(self, event, start):
        """Start an overlapped call, wait for it, return the byte count."""
        overlapped = self.Overlapped(hEvent=event)
        count = ctypes.c_ulong()
        if not start(ctypes.byref(overlapped)):
            error = ctypes.get_last_error()
            if error != 997:  # ERROR_IO_PENDING
                raise OSError(error, "TAP adapter I/O failed")
        if not self.k32.GetOverlappedResult(
                self.handle, ctypes.byref(overlapped), ctypes.byref(count),
                True):
            raise OSError(ctypes.get_last_error(), "TAP adapter I/O failed")
        return count.value

    def read(self):
        size = self._overlapped(self.read_event, lambda o: self.k32.ReadFile(
            self.handle, self.buffer, len(self.buffer), None, o))
        return [self.buffer.raw[:size]] if size else []

    def write(self, frame):
        self._overlapped(self.write_event, lambda o: self.k32.WriteFile(
            self.handle, frame, len(frame), None, o))

    def connect(self, send):
        """Plug in the virtual cable, which makes Windows ask for an address."""
        status = ctypes.c_ulong(1)
        self._overlapped(self.write_event, lambda o: self.k32.DeviceIoControl(
            self.handle, self.SET_MEDIA_STATUS, ctypes.byref(status), 4,
            ctypes.byref(status), 4, None, o))
        run("netsh", "interface", "ipv4", "set", "address",
            f"name={self.name}", "source=dhcp", check=False)

    def close(self):
        self._firewall("delete", require_success=tray is not None)
        # The handle closes with the process, which unplugs the adapter.


def local_addresses():
    """[(interface, ip, prefix)] for every IPv4 address on this computer."""
    if not WINDOWS:
        return [(name, ip, prefix)
                for name, info in parse_ifconfig(run("ifconfig", "-a")).items()
                for ip, prefix in info["ips"]]
    text = run("powershell", "-NoProfile", "-Command",
               "ConvertTo-Json @(Get-NetIPAddress -AddressFamily IPv4 | "
               "Select-Object InterfaceAlias, IPAddress, PrefixLength)")
    return [(a["InterfaceAlias"], a["IPAddress"], a["PrefixLength"])
            for a in json.loads(text or "[]")]


# --------------------------------------------------------------------------
# Tailscale
# --------------------------------------------------------------------------

def own_tailscale_ip():
    # Connecting a UDP socket sends nothing; it only picks the local address
    # that would be used to reach Tailscale's own service address.
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        try:
            s.connect(("100.100.100.100", 53))
            ip = s.getsockname()[0]
        except OSError:
            ip = None
    if not ip or ipaddress.ip_address(ip) not in TAILNET:
        raise BridgeError("Tailscale isn't connected. Open it, sign in, and "
                          "try again.")
    return ip


def tailscale_status():
    if WINDOWS:
        root = os.environ.get("ProgramW6432") or os.environ["ProgramFiles"]
        program = os.path.join(root, "Tailscale", "tailscale.exe")
        if not os.path.isfile(program):
            raise BridgeError("Cannot find Tailscale in Program Files. "
                              "Use decks --to with the library computer's Tailscale IP.")
        try:
            result = subprocess.run([program, "status", "--json"], capture_output=True,
                                    timeout=10, check=True)
            status = json.loads(result.stdout)
        except (OSError, subprocess.SubprocessError, ValueError):
            raise BridgeError("Cannot read Tailscale status. Open Tailscale and sign in.")
        if status.get("BackendState") != "Running":
            raise BridgeError("Tailscale is off. Open Tailscale and sign in.")
        return status
    program = shutil.which("tailscale") or next(
        (p for p in ("/opt/homebrew/bin/tailscale", "/usr/local/bin/tailscale",
                     "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
         if os.path.exists(p)), None)
    if not program:
        raise BridgeError("Can't find the tailscale command. Pass the other "
                          "computer's 100.x.y.z address to --to instead.")
    command = [program, "status", "--json"]
    if os.environ.get("SUDO_USER"):  # The Mac app only answers its own user.
        command = ["sudo", "-u", os.environ["SUDO_USER"]] + command
    return json.loads(run(*command))


def tailscale_peers():
    status = tailscale_status()
    return [{"name": (p.get("DNSName") or p.get("HostName", "")).rstrip("."),
             "ip": next((ip for ip in p.get("TailscaleIPs") or []
                         if ":" not in ip), None),
             "os": p.get("OS", ""), "online": p.get("Online", False)}
            for p in (status.get("Peer") or {}).values()]


def find_peer(wanted, peers):
    """The peer whose full or short name matches."""
    wanted = wanted.lower().rstrip(".")
    matches = [p for p in peers if p["ip"] and wanted in
               (p["name"].lower(), p["name"].lower().split(".")[0])]
    if len(matches) == 1:
        return matches[0]
    lines = [f"  {p['name']}  ({p['ip']})" for p in peers
             if p["online"] and p["os"] in ("macOS", "windows")]
    problem = "More than one computer is" if matches else "No computer is"
    raise BridgeError(f'{problem} called "{wanted}" on Tailscale. Online '
                      "computers:\n" + ("\n".join(lines) or "  none"))


def resolve_peer(wanted):
    try:
        ip = str(ipaddress.IPv4Address(wanted))
    except ValueError:
        peer = find_peer(wanted, tailscale_peers())
        if not peer["online"]:
            log(f"{peer['name']} is offline on Tailscale; waiting for it")
        ip = peer["ip"]
    if ipaddress.ip_address(ip) not in TAILNET:
        raise BridgeError(f"{ip} is not a Tailscale address.")
    return ip


# --------------------------------------------------------------------------
# The two ends
# --------------------------------------------------------------------------

class Recorder:
    """Saves frames to a file that tcpdump and Wireshark can read."""

    def __init__(self, path):
        self.lock = threading.Lock()
        self.file = open(path, "wb")
        self.file.write(struct.pack("=IHHiIII", 0xA1B2C3D4, 2, 4, 0, 0,
                                    65535, 1))
        self.file.flush()

    def close(self):
        with self.lock:
            self.file.close()

    def add(self, frame):
        now = time.time()
        with self.lock:
            if self.file.closed:
                return
            self.file.write(struct.pack("=IIII", int(now), int(now % 1 * 1e6),
                                        len(frame), len(frame)) + frame)
            self.file.flush()


Device = collections.namedtuple("Device", "name ip kind seen")


# --------------------------------------------------------------------------
# Player status and rekordbox database messages (see BridgeCore/PlayerWatch)
# --------------------------------------------------------------------------

def uint(data, offset, size=4):
    return int.from_bytes(data[offset:offset + size], "big")


class DatabaseStreams:
    """Reassemble menu items even when TCP splits or repeats a reply."""
    MAGIC = b"\x11\x87\x23\x49\xae"
    LIMIT = 1 << 20

    def __init__(self):
        self.streams = {}

    @classmethod
    def message(cls, data):
        # Caller keeps incomplete messages and resynchronizes on malformed ones.
        if len(data) < 32:
            return None
        if (data[5], data[10], data[13], data[15], uint(data, 16)) != (
                0x11, 0x10, 0x0f, 0x14, 12) or data[14] > 12:
            raise ValueError
        pos, fields = 32, []
        for field in data[20:20 + data[14]]:
            kind = data[pos] if pos < len(data) else None
            if field == 3 and kind != 0x14:  # Omitted empty blob.
                fields.append(None)
                continue
            if kind is None:
                return None
            pos += 1
            if kind in (15, 16, 17):
                size = 1 << (kind - 15)
                fields.append(uint(data, pos, size))
            elif kind in (0x14, 0x26):
                if pos + 4 > len(data):
                    return None
                size = uint(data, pos) * (2 if kind == 0x26 else 1)
                pos += 4
                if size > cls.LIMIT:
                    raise ValueError
                if pos + size > len(data):
                    return None
                text = None
                if kind == 0x26:
                    text = data[pos:pos + size].decode("utf-16-be", "replace").split("\0")[0]
                    text = "".join(c for c in text if c.isprintable())[:4096]
                fields.append(text)
            else:
                raise ValueError
            pos += size
            if pos > len(data):
                return None
        return pos, fields

    def items(self, frame):
        if (ethertype(frame) != IPV4 or len(frame) <= 54 or frame[23] != 6
                or uint(frame, 20, 2) & 0x3fff):
            return
        tcp, end = 14 + (frame[14] & 15) * 4, min(len(frame), 14 + uint(frame, 16, 2))
        if tcp < 34 or tcp + 20 > end:
            return
        start = tcp + (frame[tcp + 12] >> 4) * 4
        if start < tcp + 20 or start >= end:
            return
        key = frame[26:34] + frame[tcp:tcp + 4]
        seq, body = uint(frame, tcp + 4), frame[start:end]
        expected, data = self.streams.get(key, (seq, b""))
        gap = ((seq - expected + 2**31) % 2**32) - 2**31
        if key not in self.streams or abs(gap) >= self.LIMIT:
            if not body.startswith(self.MAGIC):
                return
            data = b""
        elif gap < 0:
            if len(body) <= -gap:
                return
            body, seq = body[-gap:], expected
        elif gap:
            data = b""
        data += body
        while data:
            found = data.find(self.MAGIC)
            if found < 0:
                data = data[-4:]
                break
            data = data[found:]
            try:
                message = self.message(data)
            except ValueError:
                data = data[5:]
                continue
            if not message:
                break
            length, fields = message
            if (uint(data, 11, 2) == 0x4101 and len(fields) >= 7
                    and isinstance(fields[1], int) and isinstance(fields[3], str)
                    and isinstance(fields[5], str) and isinstance(fields[6], int)):
                yield (key, uint(data, 6)), fields[1], fields[3], fields[5], fields[6] & 0xffff
            data = data[length:]
        if len(self.streams) >= 50 and key not in self.streams:
            del self.streams[next(iter(self.streams))]
        self.streams[key] = (seq + len(body)) % 2**32, data if len(data) <= self.LIMIT else b""


class PlayerWatch:
    def __init__(self):
        self.players, self.servers, self.tracks, self.subjects = {}, {}, {}, {}
        self.database = DatabaseStreams()

    def deck(self, frame, now):
        udp = parse_udp(frame)
        if not udp or udp[2] != 50002:
            return
        data = udp[3]
        if len(data) <= 0x9e or not data.startswith(PROLINK_MAGIC + b"\x0a"):
            return
        flags, pitch, bpm = data[0x89], uint(data, 0x8c), uint(data, 0x92, 2)
        playing = bool(flags & 64) if len(data) >= 0xd4 and flags else data[0x7b] in (3, 4)
        self.players[data[0x21]] = now, dict(
            Number=data[0x21], Track=uint(data, 0x2c), Source=data[0x28],
            Rekordbox=data[0x29] == 4, Playing=playing, OnAir=bool(flags & 8),
            Bpm=round(bpm * pitch / 104857600, 1) if pitch and bpm != 65535 else None)

    def library(self, frame, ahead=None):
        if prolink_name(frame):
            ip, _, _, payload = parse_udp(frame)
            if len(payload) > 0x24:
                self.servers[payload[0x24]] = ip
        for answer, number, text, second, kind in self.database.items(frame):
            ip = socket.inet_ntoa(frame[26:30])
            key = ip, number
            if kind & 255 == 4:
                if len(self.subjects) >= 100:
                    self.subjects.clear()
                self.subjects[answer] = key
                if text:
                    if len(self.tracks) >= 5000 and key not in self.tracks:
                        del self.tracks[next(iter(self.tracks))]
                    artist = second if kind >> 8 == 7 and second else self.tracks.get(key, ("", ""))[1]
                    self.tracks[key] = text, artist
            elif kind == 7 and text:
                subject = self.subjects.get(answer)
                if subject in self.tracks:
                    self.tracks[subject] = self.tracks[subject][0], text
            elif kind == 0 and ahead:
                ahead.location(frame, key, text)

    def current(self, now, ahead=None, multiple=False):
        players = []
        for _, (seen, player) in sorted(self.players.items()):
            if not player["Track"] or now - seen > DEVICE_TIMEOUT:
                continue
            server = self.servers.get(player["Source"])
            if not server and not multiple:
                known = set(self.servers.values()) or {ip for ip, _ in self.tracks}
                if len(known) == 1:
                    server = next(iter(known))
            key = (server, player["Track"]) if player["Rekordbox"] else None
            title, artist = self.tracks.get(key, (None, None))
            players.append(dict(player, Title=title, Artist=artist,
                                Fetched=ahead.progress(key) if ahead and key else None))
        return players


# --------------------------------------------------------------------------
# In-memory read-ahead. Only observe NFSv2 traffic between an admitted deck
# and its library. Unknown requests and cache misses still go to rekordbox.
# --------------------------------------------------------------------------

def udp_checksum(addresses, body):
    pseudo = addresses + struct.pack(">HH", 17, len(body))
    return checksum(pseudo + body + bytes(len(body) % 2))


def udp_fragments(route, sport, dport, payload, packet):
    """Split a locally answered read at an Ethernet MTU of 1500."""
    frame = build_udp(*route, sport, dport, payload)
    body = frame[34:]
    check = udp_checksum(frame[26:34], body) or 0xffff
    body = body[:6] + struct.pack(">H", check) + body[8:]
    for start in range(0, len(body), 1480):
        part = body[start:start + 1480]
        flags = start // 8 | (0x2000 if start + len(part) < len(body) else 0)
        ip = frame[14:16] + struct.pack(">HHH", 20 + len(part), packet, flags) + frame[22:24] + bytes(2) + frame[26:34]
        yield frame[:14] + ip[:10] + struct.pack(">H", checksum(ip)) + ip[12:] + part


class Fragments:
    """Only consume replies on our private port. Forward deck replies intact."""
    def __init__(self, deliver):
        self.deliver = deliver
        self.groups = {}

    def receive(self, frame, now):
        if ethertype(frame) != IPV4 or len(frame) < 34 or frame[23] != 17:
            self.deliver(frame)
            return
        flags = uint(frame, 20, 2)
        start = (flags & 8191) * 8
        header = (frame[14] & 15) * 4
        data = frame[14 + header:14 + uint(frame, 16, 2)]
        if header < 20 or not data or start + len(data) > 65535:
            self.deliver(frame)
            return
        key = frame[:12], frame[26:34], frame[18:20]
        private = data[:4] == struct.pack(">HH", 2049, ReadAhead.PORT)
        if not flags & 0x3fff:
            if not private:
                self.deliver(frame)
            body = data
        else:
            if len(self.groups) >= 128 and key not in self.groups:
                self.expire(now, oldest=True)
            parts, mode, since = self.groups.setdefault(key, ({}, None, now))
            if start in parts:
                if mode is False:
                    self.deliver(frame)
                return
            if not start:
                mode = private
                self.groups[key] = parts, mode, since
                if not private:
                    self.deliver(frame)
                    for _, pending in sorted(parts.values(), key=lambda part: uint(part[1], 20, 2) & 8191):
                        self.deliver(pending)
            elif mode is False:
                self.deliver(frame)
            parts[start] = data, frame
            if len(parts) > 64:
                del self.groups[key]
                return
            position, chunks = 0, []
            while position in parts:
                chunk, raw = parts[position]
                chunks.append(chunk)
                position += len(chunk)
                if not uint(raw, 20, 2) & 0x2000:
                    break
            else:
                return
            del self.groups[key]
            body = b"".join(chunks)
        if len(body) >= 8 and uint(body, 0, 2) == 2049 and uint(body, 4, 2) == len(body):
            # A reused IP ID could combine unrelated fragments. Never cache
            # an unchecked fragmented answer, even when it has the right XID.
            supplied = uint(body, 6, 2)
            if (flags & 0x3fff and not supplied) or (supplied and udp_checksum(frame[26:34], body)):
                return
            return uint(body, 2, 2), body[8:]

    def expire(self, now, oldest=False):
        while self.groups:
            key = next(iter(self.groups))
            parts, mode, since = self.groups[key]
            if not oldest and now - since < 2:
                break
            del self.groups[key]
            if mode is None:
                for _, frame in parts.values():
                    self.deliver(frame)
            oldest = False


def nfs_call(data):
    if len(data) < 24 or uint(data, 4) or uint(data, 8) != 2:
        return
    program, version, op = struct.unpack_from(">III", data, 12)
    if program == 100005 and op == 1:
        return "mount", None, None, None
    if (program, version) != (100003, 2) or op not in (4, 6):
        return
    pos = 24
    for _ in range(2):  # RPC credentials, verifier
        length = uint(data, pos + 4)
        if length > 400:
            return
        pos += 8 + ((length + 3) & ~3)
    header, handle = data[4:pos], data[pos:pos + 32]
    pos += 32
    if op == 6 and pos + 8 <= len(data):
        offset, count = struct.unpack_from(">II", data, pos)
        if 0 < count <= 8192:
            return "read", header, handle, (offset, count)
    if op == 4 and pos + 4 <= len(data):
        length = uint(data, pos)
        if length <= 1024 and pos + 4 + length <= len(data):
            return "lookup", header, handle, data[pos + 4:pos + 4 + length].decode("utf-16-le", "replace")


def nfs_result(data):
    if len(data) < 28 or uint(data, 4) != 1 or uint(data, 8) or uint(data, 16) > 400:
        return
    pos = 20 + ((uint(data, 16) + 3) & ~3)
    if data[pos:pos + 8] == bytes(8):
        return data[pos + 8:]


def identity(attrs):
    return attrs[20:24], attrs[40:44], attrs[52:60]


def remote_names(path):
    """Only NFS names. A playlist must never open a path on the decks computer."""
    if re.match(r"^/?[A-Za-z]:[/\\]", path):
        path = path.lstrip("/").replace("\\", "/")
        path = "/" + path[0].upper() + path[1:]
    names = tuple(name for name in path.split("/") if name)
    if (path.startswith("/") and 1 <= len(names) <= 64 and
            all(n not in (".", "..") and "\\" not in n and "\0" not in n
                and len(n.encode("utf-16-le", "replace")) <= 510 for n in names)):
        return names
    return ()


class TrackStore:
    """One background writer. Only complete files are published."""
    limit = 20 * 1024**3
    reserve = 512 << 20

    def __init__(self, folder):
        self.folder = folder
        self.worker = ThreadPoolExecutor(max_workers=1, thread_name_prefix="PreparedTracks")

    def files(self):
        if not self.folder.exists():
            return []
        if getattr(self.folder.lstat(), "st_file_attributes", 0) & 0x400:
            raise OSError("Unsafe cache directory")
        return [p for p in self.folder.iterdir()
                if re.fullmatch(r"[a-f0-9]{64}\.track", p.name)
                and not p.is_symlink() and p.is_file() and p.stat().st_nlink == 1]

    def clear(self):
        for path in self.files():
            path.unlink()
        for path in self.folder.glob("prepare-*.partial"):
            if path.is_file() and not path.is_symlink():
                path.unlink()

    def load(self, key, size):
        path = self.folder / key
        if not path.exists() or getattr(self.folder.lstat(), "st_file_attributes", 0) & 0x400:
            return
        if path.is_symlink() or path.stat().st_nlink != 1 or path.stat().st_size != size:
            return
        os.utime(path, None)
        return path

    def reserve_space(self, size, started):
        self.folder.mkdir(mode=0o700, exist_ok=True)
        files = sorted(self.files(), key=lambda p: p.stat().st_mtime)
        used = sum(p.stat().st_size for p in files)
        while used + size > self.limit or shutil.disk_usage(self.folder).free < self.reserve + size:
            if not files or files[0].stat().st_mtime >= started:
                raise OSError(errno.ENOSPC, "No space for this playlist")
            oldest = files.pop(0)
            used -= oldest.stat().st_size
            oldest.unlink()


class Staging:
    """Serialize writes and publication on the store queue. Never publish a partial track."""
    def __init__(self, store, file, started):
        self.store, self.size = store, file.size
        self.path = store.folder / file.disk_key
        self.present = set()
        self.writes = collections.deque()
        self.temp = None
        self.writes.append(store.worker.submit(self.open, started, file.blocks.copy()))
        self.present.update(file.blocks)

    def open(self, started, blocks):
        self.store.reserve_space(self.size, started)
        self.temp = tempfile.NamedTemporaryFile(dir=self.store.folder, prefix="prepare-", suffix=".partial", delete=False)
        for index, data in blocks.items():
            self.write(index, data)

    def write(self, index, data):
        if self.temp:
            self.temp.seek(index * 8192)
            if self.temp.write(data) != len(data):
                raise OSError("Short write")

    def add(self, index, data):
        if index not in self.present:
            self.present.add(index)
            self.writes.append(self.store.worker.submit(self.write, index, data))

    def flushed(self):
        while self.writes and self.writes[0].done():
            self.writes.popleft().result()
        return not self.writes

    def publish(self):
        self.temp.close()
        if os.stat(self.temp.name).st_size != self.size:
            raise OSError("Incomplete track")
        os.replace(self.temp.name, self.path)
        return self.path

    def discard(self):
        if self.temp:
            self.temp.close()
            Path(self.temp.name).unlink(missing_ok=True)


class Preparation:
    """One playlist search at a time. Reads use the existing read-ahead window."""
    def __init__(self, store, computer, count):
        self.store, self.computer, self.count = store, computer, count
        self.current = None
        self.clearing = None
        self.start([], 0)

    def cancel_stage(self):
        if self.current and self.current.stage:
            self.store.worker.submit(self.current.stage.discard)
            self.current.stage = None

    def start(self, paths, ident, remove=False):
        self.cancel_stage()
        self.ident, self.started = ident, time.time()
        self.pending = collections.deque(enumerate(paths))
        self.missing, self.ready, self.problem = [], 0, None
        self.search = self.current = self.saving = None
        self.state = "waiting"
        self.tried = {}
        self.blocked = self.offline_since = None
        if remove:
            self.clearing = self.store.worker.submit(self.store.clear)

    def status(self):
        return dict(Id=self.ident, Ready=self.ready, Missing=self.missing,
                    State=self.problem or self.state)

    def failed(self, token):
        if self.search is token:
            self.search = None
            self.tried.setdefault(token.index, set()).add(token.server)

    def found(self, token, file):
        if self.search is token:
            self.current = file
            file.background = not file.blocks and not file.pending

    def tick(self, ahead, now):
        try:
            if self.clearing:
                self.state = "removing"
                if not self.clearing.done():
                    return
                done, self.clearing = self.clearing, None
                done.result()
                self.state = "removed"
            if not self.pending or self.problem:
                return
            # Wait out brief dropouts. With two libraries let the other one
            # take a turn after 30 seconds, without calling the file missing.
            roots = {pair[0]: root for pair, root in ahead.roots.items() if ahead.reachable(root[0])}
            if self.search and not self.saving and self.search.server not in roots:
                self.state = "offline"
                if self.offline_since is None:
                    self.offline_since = now
                if not roots or now - self.offline_since < 30:
                    return
                self.cancel_stage()
                self.search = self.current = None
                self.pending.rotate(-1)
            self.offline_since = None
            if self.saving:
                if not self.saving.done():
                    return
                self.current.source = self.saving.result()
                self.current.stage = None
                self.complete()
            elif self.current:
                file = self.current
                if file not in ahead.files.values():
                    self.cancel_stage()
                    self.failed(self.search)
                    self.current = None
                elif file.loading:
                    return
                elif file.source:
                    self.complete()
                elif not file.stage:
                    file.stage = Staging(self.store, file, self.started)
                elif file.stage.flushed() and len(file.stage.present) == (file.size + 8191) // 8192:
                    self.state = "saving"
                    self.saving = self.store.worker.submit(file.stage.publish)
                else:
                    self.state = "fetching" if ahead.reachable(file.route) else "offline"
                return
            if self.search and not any(r[0] is None and r[3][1] is self.search for r in ahead.requests.values()):
                self.search = None
            if self.search or not self.pending:
                return
            if self.blocked == roots.keys():
                return
            self.blocked = None
            for _ in range(len(self.pending)):
                index, path = self.pending[0]
                names = remote_names(path)
                tried = self.tried.get(index, set())
                if len(tried) >= self.count or not names:
                    self.missing.append(index)
                    self.pending.popleft()
                    if not self.pending:
                        self.state = "done"
                    return
                for server, (route, header, parent) in roots.items():
                    if server in tried:
                        continue
                    token = Search(index, server, names)
                    if ahead.lookup(route, header, parent, ahead.components(route, names), token, now):
                        self.search = token
                        self.state = "fetching"
                    return
                self.pending.rotate(-1)
            self.blocked = set(roots)
            self.state = "waiting" if len(roots) < self.count else "offline"
        except OSError as exc:
            self.cancel_stage()
            self.problem = "full" if exc.errno == errno.ENOSPC else "error"

    def complete(self):
        self.pending.popleft()
        self.ready += 1
        self.current = self.saving = self.search = None
        self.state = "fetching" if self.pending else "done"


Search = collections.namedtuple("Search", "index server names")


class ReadFile:
    background = False
    disk_key = loading = source = stage = None

    def __init__(self, route, header, attrs, now):
        self.route, self.header, self.attrs = route, header, attrs
        self.size = uint(attrs, 20)
        self.last = now
        self.blocks = {}
        self.pending = set()
        self.cursor = 0
        self.cached = 0

    def read(self, offset, count):
        end = min(self.size, offset + count)
        if offset >= end:
            return
        if self.source:
            try:
                with self.source.open("rb") as source:
                    source.seek(offset)
                    data = source.read(end - offset)
                    if len(data) == end - offset:
                        return data
            except OSError:
                pass
            self.source = None  # Evicted or removed. Fall through to normal reads.
            self.disk_key = None
        chunks = []
        while offset < end:
            index, start = divmod(offset, 8192)
            if index not in self.blocks:
                return
            chunk = self.blocks[index][start:start + end - offset]
            if not chunk:
                return
            chunks.append(chunk)
            offset += len(chunk)
        return b"".join(chunks)


class ReadAhead:
    PORT = 20490
    CAPACITY = 512 << 20

    def __init__(self, send, deliver, reachable):
        self.send, self.deliver, self.reachable = send, deliver, reachable
        self.fragments = Fragments(deliver)
        self.files, self.forwarded, self.requests = {}, {}, {}
        self.roots, self.paths, self.ways, self.tracks = {}, {}, {}, {}
        self.waiting = {}
        self.window = {}
        self.serial = int.from_bytes(os.urandom(4), "big")
        self.reads = self.hits = self.cached = self.early = 0
        self.next_tick = 0
        self.plan = None
        self.drives = {}

    def components(self, route, names):
        drive, first = self.drives.get((route[3], route[2]), (None, None))
        if drive == names[0] and first != drive and len(names) > 1:
            return (first,) + names[1:] if first == drive[:1] else names[1:]
        return names

    def restore(self, file, names, recheck=False):
        if not self.plan or not names:
            return
        computer = self.plan.computer(file.route)
        if not computer:
            return
        key = hashlib.sha256(computer.encode() + b"\0" + "/".join(names).encode()
                             + b"\0" + b"".join(identity(file.attrs))).hexdigest() + ".track"
        if file.stage or (file.disk_key == key and (file.loading or (file.source and not recheck))):
            return
        file.source = None
        file.disk_key = key
        file.loading = self.plan.store.worker.submit(self.plan.store.load, key, file.size)

    def progress(self, track):
        file = self.files.get(self.tracks.get(track))
        if file:
            return 1.0 if file.source else file.cached / file.size

    def forget(self, key):
        file = self.files.pop(key, None)
        if file:
            self.cached -= file.cached
            for caller, pending in list(self.waiting.items()):
                if pending[0] is file:
                    del self.waiting[caller]
                    self.send(pending[2])
            # A pending observation must not keep an evicted file in memory.
            self.forwarded = {c: r for c, r in self.forwarded.items() if r[-1] is not file}
            self.requests = {i: r for i, r in self.requests.items() if r[0] is not file}
        self.tracks = {t: f for t, f in self.tracks.items() if f != key}

    def reset(self, server):
        for key in list(self.files):
            if key[0] == server:
                self.forget(key)
        for table in (self.roots, self.paths, self.ways, self.forwarded, self.tracks, self.drives):
            for key in list(table):
                if key[0] == server:
                    del table[key]
        self.requests = {i: r for i, r in self.requests.items() if r[1][3] != server}

    def location(self, frame, track, path):
        # Database paths are only NFS names. Never interpret them as local paths.
        names = remote_names(path)
        if not names:
            return
        pair = track[0], socket.inet_ntoa(frame[30:34])
        if len(self.paths) >= 128 and pair not in self.paths:
            del self.paths[next(iter(self.paths))]
        recent = self.paths.setdefault(pair, {})
        if recent.get(names) == track and (track in self.tracks or any(
                r[0] is None and r[3][1] == track for r in self.requests.values())):
            return
        recent[names] = track
        if len(recent) > 8:
            del recent[next(iter(recent))]
        if pair in self.roots:
            route, header, root = self.roots[pair]
            self.lookup(route, header, root, self.components(route, names), track, time.monotonic())

    def lookup(self, route, header, parent, names, track, now):
        name = names[0].encode("utf-16-le")
        args = parent + struct.pack(">I", len(name)) + name + bytes(-len(name) % 4)
        return self.ask(None, route, header + args, (names[1:], track, header), now)

    def ask(self, file, route, data, detail, now):
        if len(self.requests) >= 64 or not self.reachable(route):
            return False
        self.serial = (self.serial + 1) & 0xffffffff
        frame = build_udp(*route, self.PORT, 2049, struct.pack(">I", self.serial) + data)
        self.requests[self.serial] = file, route, frame, detail, now, 0
        self.send(frame)
        return True

    def answer(self, route, caller, file, args):
        data = file.read(*args)
        if data is None:
            return False
        self.hits += 1
        server, deck, port, xid = caller
        reply = struct.pack(">II", xid, 1) + bytes(20) + file.attrs
        reply += struct.pack(">I", len(data)) + data + bytes(-len(data) % 4)
        self.serial = (self.serial + 1) & 0xffffffff
        for part in udp_fragments((route[1], route[0], server, deck),
                                  2049, port, reply, self.serial & 65535):
            self.deliver(part)
        return True

    def deck(self, frame, now):
        udp = parse_udp(frame)
        call = nfs_call(udp[3]) if udp else None
        if not call:
            return self.send(frame)
        deck, port, destination, payload = udp
        server, xid = socket.inet_ntoa(frame[30:34]), uint(payload, 0)
        route = frame[6:12], frame[:6], deck, server
        op, header, handle, args = call
        if op == "mount":
            self.reset(server)
            return self.send(frame)
        if destination != 2049 or port == self.PORT:
            return self.send(frame)
        key = server, handle
        file = self.files.get(key)
        if op == "lookup":
            pair = server, deck
            paths = self.paths.get(pair, {})
            if pair not in self.roots:
                for names, track in reversed(paths.items()):
                    if re.fullmatch("[A-Za-z]:", names[0]) and len(names) > 1 and args in (names[0], names[0][:1], names[1]):
                        self.drives[pair] = names[0], args
                    elif names[0] != args:
                        continue
                    self.roots[pair] = route, header, handle
                    self.lookup(route, header, handle, self.components(route, names), track, now)
                    break
            args = self.ways.get(key, ()) + (args,)
        else:
            self.reads += 1
            offset, count = args
            if file and file.route[1] == route[1] and file.header == header:
                file.last = now
                file.background = False
                file.route = route
                block = offset // 8192
                if block not in file.blocks and block < (file.size + 8191) // 8192:
                    file.cursor = block
                caller = server, deck, port, xid
                retry = self.waiting.pop(caller, None)
                if self.answer(route, caller, file, args):
                    return
                # Avoid uploading the same block twice. A retransmission or
                # delayed prefetch always gives the original call a way through.
                last = (min(offset + count, file.size) - 1) // 8192
                if (not retry and not file.stage and len(self.waiting) < 128 and offset < file.size and
                        all(i in file.pending or i in file.blocks for i in range(block, last + 1))):
                    self.waiting[caller] = file, route, frame, args, now
                    return
        if len(self.forwarded) >= 2048:
            del self.forwarded[next(iter(self.forwarded))]
        self.forwarded[server, deck, port, xid] = now, route, op, header, key, args, file
        self.send(frame)

    def library(self, frame, now):
        datagram = self.fragments.receive(frame, now)
        if not datagram:
            return
        port, payload = datagram
        server, deck = socket.inet_ntoa(frame[26:30]), socket.inet_ntoa(frame[30:34])
        xid, result = uint(payload, 0), nfs_result(payload)
        route = frame[:6], frame[6:12], deck, server
        if port == self.PORT:
            request = self.requests.get(xid)
            if not request or request[1] != route:
                return
            file, _, _, detail, sent, attempt = self.requests.pop(xid)
            if file is None:
                names, track, header = detail
                planned = isinstance(track, Search)
                if planned and self.plan.search is not track:
                    return
                if result and len(result) == 100:
                    if names:
                        self.lookup(route, header, result[:32], names, track, now)
                        return
                    if uint(result, 32) == 1:
                        key = server, result[:32]
                        read = header[:16] + struct.pack(">I", 6) + header[20:]
                        file = self.open_file(key, route, read, result[32:], now)
                        if file:
                            if planned:
                                self.restore(file, track.names, recheck=True)
                                self.plan.found(track, file)
                            else:
                                self.tracks[track] = key
                                self.early += 1
                                paths = self.paths.get((server, deck), {})
                                self.restore(file, next((n for n, t in paths.items() if t == track), None))
                            return
                if planned:
                    self.plan.failed(track)
                return
            key, block = detail
            file.pending.discard(block)
            if not result or not self.store(file, block * 8192, result):
                self.forget(key)
                return
            if not attempt:
                limit = self.window.get(server, 4)
                self.window[server] = min(16, limit + 1 / limit)
            return

        caller = server, deck, port, xid
        observed = self.forwarded.pop(caller, None)
        # A late LOOKUP can reassign a handle even after our observation expired.
        if result and len(result) == 100 and (not observed or observed[2] == "lookup"):
            looked_up = server, result[:32]
            cached = self.files.get(looked_up)
            if cached and identity(cached.attrs) != identity(result[32:]):
                self.forget(looked_up)
            for old, call in list(self.forwarded.items()):
                if call[2] == "read" and call[4] == looked_up and call[-1] is None:
                    del self.forwarded[old]
        if not observed or observed[1] != route or not result:
            return
        _, _, op, header, key, args, previous = observed
        if op == "lookup" and len(result) == 100:
            key = server, result[:32]
            if len(self.ways) >= 5000:
                self.ways.clear()
            if len(args) <= 64:
                self.ways[key] = args
            track = self.paths.get((server, deck), {}).get(args)
            if track:
                self.tracks[track] = key
        elif op == "read" and len(result) >= 72:
            current = self.files.get(key)
            if previous and current is not previous:
                return
            if current and not previous and identity(current.attrs) != identity(result):
                self.forget(key)
                return
            file = self.open_file(key, route, header, result[:68], now)
            if file:
                self.store(file, args[0], result)

    def open_file(self, key, route, header, attrs, now):
        file = self.files.get(key)
        if file and (identity(file.attrs) != identity(attrs) or file.route[1] != route[1]
                     or file.header != header):
            self.forget(key)
            file = None
        if not uint(attrs, 20) or (uint(attrs, 20) > self.CAPACITY and not self.plan):
            return
        if file is None:
            if len(self.files) >= 128:
                self.forget(min(self.files, key=lambda k: self.files[k].last))
            file = self.files[key] = ReadFile(route, header, attrs, now)
        file.last = now
        return file

    def store(self, file, offset, result):
        if len(result) < 72 or identity(result) != identity(file.attrs):
            return False
        length = uint(result, 68)
        if (offset % 8192 or not length or length != min(8192, file.size - offset)
                or len(result) < 72 + length):
            return False
        block = offset // 8192
        if file.stage:
            file.stage.add(block, result[72:72 + length])
            # A deck may start playing this track while it is being saved.
            if file.background or file.size > self.CAPACITY:
                return True
        if file.size > self.CAPACITY:
            return False
        if block not in file.blocks:
            while self.cached + length > self.CAPACITY:
                others = [k for k, f in self.files.items() if f is not file]
                if not others:
                    return False
                self.forget(min(others, key=lambda k: self.files[k].last))
            file.blocks[block] = result[72:72 + length]
            self.cached += length
            file.cached += length
        return True

    def tick(self, now, players):
        if now < self.next_tick:
            return
        self.next_tick = now + 0.005
        self.fragments.expire(now)
        if self.plan:
            for file in list(self.files.values()):
                if not file.loading or not file.loading.done():
                    continue
                done, file.loading = file.loading, None
                try:
                    file.source = done.result()
                except OSError:
                    continue  # Normal network reads remain available.
            self.plan.tick(self, now)
        for caller, (file, route, frame, args, since) in list(self.waiting.items()):
            if self.answer(route, caller, file, args):
                del self.waiting[caller]
            elif now - since > .35:
                del self.waiting[caller]
                self.send(frame)
        for xid, (file, route, frame, detail, sent, attempt) in list(self.requests.items()):
            if now - sent < 1 or xid not in self.requests or not self.reachable(route):
                continue
            server = route[3]
            self.window[server] = max(2, self.window.get(server, 4) / 2)
            if attempt >= 3:
                del self.requests[xid]
                if file:
                    self.forget(detail[0])
                elif isinstance(detail[1], Search):
                    self.plan.failed(detail[1])
            else:
                self.requests[xid] = file, route, frame, detail, now, attempt + 1
                self.send(frame)
        while self.forwarded:
            key = next(iter(self.forwarded))
            if now - self.forwarded[key][0] < 30:
                break
            del self.forwarded[key]
        loaded = {self.tracks.get((players.servers.get(p["Source"]), p["Track"]))
                  for seen, p in players.players.values()
                  if now - seen <= DEVICE_TIMEOUT and p["Rekordbox"]}
        busy = collections.Counter(r[1][3] for r in self.requests.values())
        wanted = [(k, f) for k, f in self.files.items() if f.cached < f.size and not f.loading
                  and not f.source and not f.stage and f.size <= self.CAPACITY
                  and (k in loaded or (not f.background and now - f.last < 10)) and self.reachable(f.route)]
        if self.plan and self.plan.current:
            wanted.extend((k, f) for k, f in self.files.items() if f is self.plan.current
                          and f.stage and len(f.stage.writes) < 64 and self.reachable(f.route)
                          and (not wanted or k in loaded or not f.background))
        # Give each open file a turn before filling the rest of the window.
        while wanted:
            more = []
            for key, file in wanted:
                server, handle = key
                count = (file.size + 8191) // 8192
                have = file.stage.present if file.stage else file.blocks
                if busy[server] >= self.window.get(server, 4) or len(have) + len(file.pending) >= count:
                    continue
                while file.cursor in have or file.cursor in file.pending:
                    file.cursor = (file.cursor + 1) % count
                block = file.cursor
                data = file.header + handle + struct.pack(">III", block * 8192, 8192, 0)
                if self.ask(file, file.route, data, (key, block), now):
                    file.pending.add(block)
                    busy[server] += 1
                    more.append((key, file))
            wanted = more


class Bridge:
    """Shared run loop: a reader thread plus the tunnel."""

    def __init__(self):
        self.devices = {}  # MAC: Device, for everything that has joined
        self.port = None
        self.tunnel = self.second = self.ahead = None
        self.watch = PlayerWatch()
        self.state = threading.RLock()
        self.failure = None
        self.stopping = threading.Event()

    def start_reader(self):
        reader = threading.Thread(target=self._read_forever, daemon=True)
        reader.start()
        return reader

    def _read_forever(self):
        try:
            while not self.stopping.is_set():
                for frame in self.port.read():
                    if self.stopping.is_set():
                        return
                    with self.state:
                        self.from_port(frame)
        except Exception as e:
            if not self.stopping.is_set():
                self.failure = e

    def write_port(self, frame):
        try:
            self.port.write(frame)
        except OSError:
            pass  # Cable unplugged; Ethernet is allowed to drop frames.

    def announce(self, frame, kind, message):
        """Note a device, and report it if it's new or has a new address."""
        name = prolink_name(frame)
        if not name:
            return
        ip, now = parse_udp(frame)[0], time.monotonic()
        known = self.devices.get(frame[6:12])
        self.devices[frame[6:12]] = Device(name, ip, kind, now)
        if (not known or known[:2] != (name, ip)
                or now - known.seen > DEVICE_TIMEOUT):
            log(message.format(name=name, ip=ip))

    def present(self, kind=None):
        """Devices heard from recently. They all speak every 2 seconds."""
        now = time.monotonic()
        return [d for d in list(self.devices.values())
                if now - d.seen <= DEVICE_TIMEOUT and kind in (None, d.kind)]

    def problems(self):
        """What is stopping this from working, most important first."""
        return []

    @property
    def links(self):
        return [self.tunnel, self.second] if self.second else [self.tunnel]

    def loop(self, on_first_connect=lambda: None):
        connected_once = False
        active = set()
        links = self.links
        next_hello, next_report = 0, time.monotonic() + 30
        while not self.stopping.is_set():
            now = time.monotonic()
            with self.state:
                if tray and tray.poll(self, now):
                    return
                if self.ahead:
                    self.ahead.tick(now, self.watch)
            if self.failure:
                raise BridgeError(f"The network adapter stopped working: {self.failure}")
            if now >= next_hello:
                for link in links:
                    # Once a peer is admitted, the tray on the library side
                    # can measure its own RTT with the same hello exchange.
                    if link.caller or (tray and link.up):
                        link.hello()
                next_hello = now + 1
            if len(links) == 1 and not self.ahead:
                self.tunnel.poll()
            else:
                ready, _, _ = select.select([link.sock for link in links], [], [],
                                             0.01 if self.ahead else 0.25)
                for link in links:
                    if link.sock in ready:
                        link.poll()
            for index, link in enumerate(links):
                if link.up and index not in active:
                    active.add(index)
                    log(f"Connected to {link.peer[0]}")
                    if not connected_once:
                        connected_once = True
                        on_first_connect()
                elif not link.up and index in active:
                    active.remove(index)
                    log(f"Lost the connection to {link.peer[0]}; retrying")
            if active and now >= next_report:
                next_report = now + 30
                for index in sorted(active):
                    link = links[index]
                    log(f"{link.peer[0]}: sent {link.sent // 1024} KB, "
                        f"received {link.received // 1024} KB"
                        + (f", round trip {link.rtt} ms" if link.rtt is not None else ""))
                if self.ahead:
                    log(f"Read-ahead answered {self.ahead.hits} of {self.ahead.reads} reads, "
                        f"found {self.ahead.early} tracks early")
                for problem in self.problems():
                    log(f"WARNING: {problem}")


class RekordboxSide(Bridge):
    def __init__(self, allowed_ip=None):
        super().__init__()
        self.allowed_ip = allowed_ip
        self.address = None  # On the deck network
        self.address_problem = None

    def run(self):
        ip = own_tailscale_ip()
        self.tunnel = Tunnel((ip, PORT), self.from_tunnel,
                             on_session=self.reset_decks, allowed_ip=self.allowed_ip)
        self.port = WindowsVirtualNic() if WINDOWS else MacVirtualNic()
        try:
            log(f"Ready. Waiting for the decks side to connect to {ip}")
            self.loop(on_first_connect=self.connected)
        finally:
            self.port.close()

    def reset_decks(self):
        self.watch = PlayerWatch()
        # A new HELLO can arrive before either the UI or loop sees a drop.
        # Keep local announcements from the adapter reader.
        for mac, device in list(self.devices.items()):
            if device.kind == "deck":
                del self.devices[mac]

    def from_port(self, frame):
        # Multicast and IPv6 never reach the decks, so don't upload them.
        if ethertype(frame) in (IPV4, ARP) and (
                frame[:6] == BROADCAST or not frame[0] & 1):
            frame = fill_in_mac(frame)
            self.watch.library(frame)
            self.announce(frame, "rekordbox",
                          "{name} on this computer has joined the decks")
            self.tunnel.send_frame(frame)

    def from_tunnel(self, frame):
        with self.state:
            if not (prolink_name(frame) or "").lower().startswith("rekordbox"):
                self.watch.deck(frame, time.monotonic())
                self.announce(frame, "deck", "Found {name} at {ip}")
            self.write_port(frame)

    def connected(self):
        self.port.connect(self.tunnel.send_frame)
        self.start_reader()  # Windows refuses reads until it's connected.
        threading.Thread(target=self.report_address, daemon=True).start()

    def report_address(self):
        """Keep track of our address, and of anything wrong with it."""
        started = time.monotonic()
        while True:
            time.sleep(2 if not self.address else 30)
            addresses = local_addresses()
            mine = next((a for a in addresses if a[0] == self.port.name
                         and not a[1].startswith("169.254.")), None)
            if mine and mine[1] != self.address:
                log(f"This computer is {mine[1]} on the deck network")
            self.address = mine[1] if mine else None
            clash = mine and address_clash(mine, addresses)
            if clash:
                self.address_problem = (
                    f"{clash[0]} here uses the same address range "
                    f"({clash[1]}/{clash[2]}), so rekordbox may not reach the "
                    "decks. Unplug the router from the decks' switch and "
                    "restart the decks side with --dhcp")
            elif not mine and time.monotonic() - started > 20:
                self.address_problem = (
                    "no address from the deck network. If the decks' switch "
                    "has no router, restart the decks side with --dhcp")
            else:
                self.address_problem = None

    def problems(self):
        if self.address_problem:
            return [self.address_problem]
        if not self.present("deck"):
            return ["no decks found yet. Check that they're on and connected "
                    "to the other computer"]
        if not self.present("rekordbox"):
            return ["rekordbox hasn't joined. Open it in EXPORT mode, or "
                    "restart it"]
        return []


def address_clash(mine, addresses):
    network = ipaddress.ip_interface(f"{mine[1]}/{mine[2]}").network
    return next((a for a in addresses if a[0] != mine[0] and network.overlaps(
        ipaddress.ip_interface(f"{a[1]}/{a[2]}").network)), None)


class DecksSide(Bridge):
    """dhcp is "on" to hand out addresses to the decks, "auto" to do that only
    if no router does, or None."""

    def __init__(self, to, interface=None, dhcp=None, record=None, also=None, read_ahead=False):
        super().__init__()
        self.record_to, self.recorder = record, None
        self.to, self.interface, self.also = to, interface, also
        self.owners, self.servers, self.refused = {}, {}, set()
        if read_ahead:
            self.ahead = ReadAhead(self.send, self.write_port, self.reachable)
        self.dhcp_mode, self.dhcp = dhcp, None
        self.port_name = None
        self.filter = None
        self.other_dhcp = threading.Event()
        self.probe_id = int.from_bytes(os.urandom(4), "big")

    def run(self):
        if not WINDOWS and sys.platform != "darwin":
            raise BridgeError("The decks side runs on Windows or macOS.")
        ip, peer = own_tailscale_ip(), resolve_peer(self.to)
        second = resolve_peer(self.also) if self.also else None
        if second == peer:
            raise BridgeError("Choose two different rekordbox computers.")
        if ip in (peer, second):
            raise BridgeError("Choose a different computer for rekordbox.")
        if WINDOWS:
            ports, macs = windows_adapters()
            selected = choose_windows_port(ports, self.interface)
            device, label = selected.device, selected.name
            self.port_name = label
            if not self.setup_stage(f"Opening {label} for the decks…"):
                return
            # Npcap can return locally injected frames. Never mistake our
            # own DHCP probe or server for devices on the switch.
            macs.update([stable_mac("prolink-bridge-probe"),
                         stable_mac("prolink-bridge-dhcp")])
        else:
            device, label = choose_deck_port(self.interface)
            macs = {i["mac"] for i in parse_ifconfig(run("ifconfig", "-a")).values()
                    if i["mac"]}
        log(f"Using {label} ({device}) for the decks")
        self.filter = DeckFilter(macs)
        self.tunnel = Tunnel((ip, 0), self.from_tunnel, peer=(peer, PORT))
        reader = None
        try:
            if second:
                self.second = Tunnel((ip, 0), lambda f: self.from_tunnel(f, self.second),
                                     peer=(second, PORT))
            self.port = NpcapPort(device) if WINDOWS else BpfPort(device)
            if self.record_to:
                self.recorder = Recorder(self.record_to)
                log(f"Recording deck traffic to {self.record_to}")
            if self.ahead and tray and WINDOWS and tray.pipe is not None:
                store = TrackStore(Path(os.environ["LOCALAPPDATA"]) / "ProLinkPreparedTracks")
                self.ahead.plan = Preparation(store, lambda route: self.owners[route[1]][0].peer[0], len(self.links))
            reader = self.start_reader()
            self.check_dhcp()
            if self.stopping.is_set():
                return
            log(f"Connecting to {peer}")
            self.loop()
        finally:
            self.stopping.set()
            self.other_dhcp.set()
            if WINDOWS and self.port:
                self.port.close()
                if reader:
                    reader.join()
            for link in self.links:
                link.sock.close()
            if self.ahead and self.ahead.plan:
                self.ahead.plan.cancel_stage()
                self.ahead.plan.store.worker.shutdown(wait=True)
            if self.recorder:
                self.recorder.close()

    def setup_stage(self, message):
        # The normal heartbeat starts only after the DHCP probes. Notice a
        # closed tray before opening the adapter or starting a DHCP server.
        if tray:
            tray.send(Stage=message)
            if tray.stopped:
                self.stopping.set()
        return not self.stopping.is_set()

    def check_dhcp(self):
        """Look for a DHCP server on the wire, so there is exactly one."""
        log("Checking the deck network")
        router = False
        for _ in range(4):
            if not self.setup_stage("Checking the deck switch for a router…"):
                return
            router = self.router_answers()
            if router:
                break
        if not self.setup_stage("Setting up the deck network…"):
            return
        if router:
            if self.dhcp_mode == "on":
                raise BridgeError("A router is already handing out addresses "
                                  "on the deck network. Run without --dhcp.")
            log("A router hands out addresses on the deck network")
        elif self.dhcp_mode:
            self.dhcp = DhcpServer()
            threading.Thread(target=self.make_way_for_router,
                             daemon=True).start()
            log(f"Handing out {DhcpServer.NETWORK} addresses. Turn the decks "
                "off and on so they pick one up")
        else:
            tip = ("disconnect, select the deck Ethernet port and enable DHCP"
                   if tray else "stop and rerun with --dhcp")
            log("WARNING: nothing hands out addresses on the deck network. If "
                f"the switch has no router, {tip}")

    def router_answers(self):
        self.write_port(dhcp_query(stable_mac("prolink-bridge-probe"),
                                   self.probe_id, DISCOVER))
        answered = self.other_dhcp.wait(1.5)
        if self.failure:
            raise BridgeError(f"Cannot check the deck network: {self.failure}")
        return answered

    def make_way_for_router(self):
        """Stop handing out addresses if a router gets plugged in later."""
        try:
            while not self.stopping.is_set() and not self.router_answers():
                self.stopping.wait(30)
        except BridgeError as e:
            if not self.stopping.is_set():
                self.failure = e
            return
        if self.stopping.is_set():
            return
        self.dhcp = None
        log("A router was connected to the deck network, so it hands out the "
            "addresses now. Turn the decks off and on")

    def problems(self):
        theirs = next((link.peer_version for link in self.links if link and
                       link.peer_version and link.peer_version != VERSION), None)
        if theirs and theirs != VERSION:
            return [f"the other computer runs version {theirs} of the bridge, "
                    f"but this one runs version {VERSION}. Copy this "
                    "prolink_bridge.py there and restart it"]
        decks = self.present("deck")
        found = [f"{d.name} still has its old address ({d.ip}), so rekordbox "
                 "can't see it. Leave this running and turn it off and on"
                 for d in decks
                 if self.dhcp and ipaddress.ip_address(d.ip)
                 not in DhcpServer.NETWORK]
        if not decks:
            found.append("no decks found. Check the cable and that they're on")
        if not found and not self.present("rekordbox"):
            found.append("rekordbox hasn't joined. On the other computer, "
                         "open it in EXPORT mode, or restart it")
        return found

    def from_port(self, frame):
        if WINDOWS and (frame[6:12] in self.filter.host_macs
                        or frame[6:12] in self.filter.remotes):
            return  # Local Windows traffic or an echo of an injected frame.
        if self.recorder and not WINDOWS:
            self.recorder.add(frame)
        udp = parse_udp(frame)
        if (is_dhcp(udp, 67, 68)
                and udp[3][4:8] == self.probe_id.to_bytes(4, "big")):
            self.other_dhcp.set()
            return
        dhcp = self.dhcp  # Another thread may clear it.
        if dhcp and frame[6:12] not in self.filter.host_macs:
            reply = dhcp.answer(frame)
            if reply:
                self.write_port(reply)
                return
        frame = self.filter.from_wire(frame)
        if frame:
            if self.recorder and WINDOWS:
                self.recorder.add(frame)
            self.announce(frame, "deck", "Found {name} at {ip}")
            self.watch.deck(frame, time.monotonic())
            if self.ahead:
                self.ahead.deck(frame, time.monotonic())
            else:
                self.send(frame)

    def send(self, frame):
        dst = frame[:6]
        # Broadcast discovery to both. Never flood an unknown unicast.
        if dst == BROADCAST:
            udp = parse_udp(frame)
            if is_dhcp(udp, 67, 68):
                dst = udp[3][28:34]
        owner = self.owners.get(dst)
        for link in self.links:
            if dst == BROADCAST or not self.second or (owner and owner[0] is link):
                link.send_frame(frame)

    def reachable(self, route):
        owner = self.owners.get(route[1])
        return bool(owner and owner[0].up and self.servers.get(route[3], owner[0]) is owner[0])

    def from_tunnel(self, frame, link=None):
        with self.state:
            self.library_frame(frame, link or self.tunnel)

    def library_frame(self, frame, link):
        if self.recorder and not WINDOWS:
            self.recorder.add(frame)
        dst, src = frame[:6], frame[6:12]
        if len(frame) < 14:
            return
        now = time.monotonic()
        owner = self.owners.get(src)
        if owner and owner[0] is not link:
            if now - owner[1] <= DEVICE_TIMEOUT or owner[0].up:
                if src not in self.refused:
                    log("WARNING: the libraries use the same adapter address. Rename one computer and restart its bridge.")
                    self.refused.add(src)
                return
            self.refused.discard(src)
        udp = parse_udp(frame)
        claimed = (socket.inet_ntoa(frame[28:32]) if ethertype(frame) == ARP and len(frame) >= 32
                   else socket.inet_ntoa(frame[26:30]) if ethertype(frame) == IPV4 and len(frame) >= 34 else None)
        user = self.servers.get(claimed)
        if user and user is not link and user.up:
            return
        allowed = self.filter.from_tunnel(frame)
        if src not in self.filter.remotes or src in self.filter.decks:
            return
        self.owners[src] = link, now
        # The libraries need to agree on device numbers, never exchange files.
        if self.second and (dst == BROADCAST or dst in self.filter.remotes):
            discovery = udp and udp[2] in PROLINK_PORTS and udp[3].startswith(PROLINK_MAGIC)
            arp = (ethertype(frame) == ARP and len(frame) >= 42 and frame[22:28] == src
                   and claimed not in self.filter.deck_ips)
            if discovery or arp:
                for other in self.links:
                    if other is not link and (dst == BROADCAST or self.owners.get(dst, (None,))[0] is other):
                        other.send_frame(frame)
        if not allowed:
            return
        if self.recorder and WINDOWS:
            self.recorder.add(frame)
        dhcp = self.dhcp
        if dhcp and is_dhcp(udp, 68, 67):
            reply = dhcp.answer(frame)
            if reply:
                link.send_frame(reply)
            return
        if prolink_name(frame):
            if user is not None and user is not link and self.ahead:
                self.ahead.reset(claimed)
            self.servers[claimed] = link
        self.announce(frame, "rekordbox", "{name} is on the deck network at {ip}")
        self.watch.library(frame, self.ahead)
        if self.ahead:
            self.ahead.library(frame, now)
        else:
            self.write_port(frame)


# --------------------------------------------------------------------------
# Command line
# --------------------------------------------------------------------------

def is_admin():
    if WINDOWS:
        return bool(ctypes.windll.shell32.IsUserAnAdmin())
    return os.geteuid() == 0


def stay_awake():
    if WINDOWS:
        ctypes.windll.kernel32.SetThreadExecutionState(0x80000001)
    elif sys.platform == "darwin":
        subprocess.Popen(["caffeinate", "-i", "-w", str(os.getpid())])


def list_windows_ports():
    ports, _ = windows_adapters()
    if not ports:
        raise BridgeError("No physical Ethernet ports found.")
    for port in ports:
        state = "connected" if port.active else "disconnected"
        print(f"{port.name}  ({state})  {port.guid}")
    try:
        load_npcap()
        print("Npcap library available")
    except BridgeError as e:
        print(f"WARNING: {e}")


def setup_windows_decks(args):
    """Interactive launcher. Recheck link state by GUID when opening the port."""
    def choose(prompt, items, label):
        if not items:
            raise BridgeError(f"No choices for {prompt}. Check the Ethernet "
                              "cable and Tailscale connection.")
        print(prompt)
        for index, item in enumerate(items, 1):
            print(f"  {index}. {label(item)}")
        while True:
            answer = input("Number (Enter cancels): ").strip()
            if not answer:
                raise KeyboardInterrupt
            if answer.isdecimal() and len(answer) <= 6 and 1 <= int(answer) <= len(items):
                return items[int(answer) - 1]

    ports, _ = windows_adapters()
    port = choose("Ethernet port wired to the decks", [p for p in ports if p.active],
                  lambda p: p.name)
    args.interface = port.guid
    peers = [p for p in tailscale_peers()
             if p["online"] and p["ip"] and p["os"] in ("macOS", "windows")]
    peer = choose("Computer running rekordbox", peers,
                  lambda p: f"{p['name']}  ({p['ip']})")
    args.to = peer["ip"]
    print("Only give out addresses on a dedicated deck switch without a router.")
    enable = input("Use automatic DHCP on this switch? [y/N] ").strip().lower()
    args.dhcp = "auto" if enable in ("y", "yes") else None


def main():
    global tray
    parser = argparse.ArgumentParser(
        description="Use rekordbox on a remote computer with your decks, over "
                    "Tailscale.")
    roles = parser.add_subparsers(dest="role", required=True)
    rekordbox = roles.add_parser("rekordbox", help="run on the computer with rekordbox")
    if WINDOWS:
        rekordbox.add_argument("--tray", help=argparse.SUPPRESS)
        rekordbox.add_argument("--from-computer", type=ipaddress.IPv4Address,
                               help="only accept the decks computer at this Tailscale address")
        # Older tray builds use this spelling.
        rekordbox.add_argument("--from-mac", dest="from_computer",
                               type=ipaddress.IPv4Address, help=argparse.SUPPRESS)
    decks = roles.add_parser("decks", help="run on the computer wired to the decks")
    target = decks.add_mutually_exclusive_group(required=True)
    if WINDOWS:
        decks.add_argument("--tray", help=argparse.SUPPRESS)
        target.add_argument("--ports-json", action="store_true", help=argparse.SUPPRESS)
        target.add_argument("--list-interfaces", action="store_true",
                            help="list physical Ethernet ports and exit")
        target.add_argument("--setup", action="store_true",
                            help="choose the Ethernet port and library interactively")
    target.add_argument("--to", metavar="NAME",
                        help="Tailscale name or 100.x.y.z address of the "
                             "rekordbox computer")
    decks.add_argument("--also", metavar="NAME", help="second rekordbox computer (experimental)")
    decks.add_argument("--read-ahead", action="store_true", help="load tracks ahead in memory (experimental)")
    decks.add_argument("--interface", metavar="NAME",
                       help="Ethernet port the decks are on (default: the "
                            "connected one)")
    decks.add_argument("--dhcp", nargs="?", const="on", choices=["on", "auto"],
                       help="give the decks addresses; use when their switch "
                            "is not connected to a router (auto: only if no "
                            "router does it)")
    decks.add_argument("--record", metavar="FILE",
                       help="save the traffic to a file, for troubleshooting")
    args = parser.parse_args()
    allowed_ip = getattr(args, "from_computer", None)
    if allowed_ip and allowed_ip not in TAILNET:
        parser.error("--from-computer requires a Tailscale IPv4 address")

    if getattr(args, "tray", None) is not None:
        if args.role == "decks" and (not args.to or args.record or args.dhcp == "on"
                                     or (args.dhcp and not args.interface)):
            parser.error("Invalid decks tray options")
        if not re.fullmatch("[0-9a-f]{32}", args.tray):
            parser.error("Invalid tray session")
        try:
            tray = TrayChannel.open(args.tray)
        except OSError:
            sys.exit(TrayChannel.NO_READER)  # No adapter or rule opened yet.

    try:
        if getattr(args, "ports_json", False):
            ports, _ = windows_adapters()
            print(json.dumps([{"Name": p.name, "Id": p.guid.strip("{}"), "Active": p.active}
                              for p in ports]))
            return
        if getattr(args, "list_interfaces", False):
            return list_windows_ports()
        if not is_admin():
            raise BridgeError("Run this as administrator." if WINDOWS else
                              "Run this with sudo; it needs access to the "
                              "network adapter.")
        if getattr(args, "setup", False):
            if args.interface or args.dhcp:
                parser.error("--setup asks for the Ethernet port and DHCP mode")
            load_npcap()  # Report a missing driver before asking for choices.
            setup_windows_decks(args)
        log(f"ProLink bridge version {VERSION}")
        if tray and tray.stopped:
            return
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        stay_awake()
        if args.role == "rekordbox":
            RekordboxSide(str(allowed_ip) if allowed_ip else None).run()
        else:
            DecksSide(args.to, args.interface, args.dhcp,
                      args.record, args.also, args.read_ahead).run()
    except (KeyboardInterrupt, EOFError):
        print("\nStopped")
    except Exception as e:
        if tray:
            tray.send(Error=str(e))
            sys.exit(1)
        if isinstance(e, BridgeError):
            sys.exit(f"Error: {e}")
        raise
    finally:
        if tray:
            os.close(tray.pipe)
            tray = None


if __name__ == "__main__":
    main()
