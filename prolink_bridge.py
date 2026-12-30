#!/usr/bin/env python3
"""Pro DJ Link over Tailscale.

Makes a remote computer running rekordbox appear to be plugged into the same
Ethernet switch as your decks, by carrying Ethernet frames over Tailscale.

    rekordbox computer (macOS/Windows):  prolink_bridge.py rekordbox
    computer wired to decks (macOS/Windows): prolink_bridge.py decks --to NAME

Windows decks require Npcap. No Python packages needed. See README.md.
"""

import argparse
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
    """Write-only session. A closed tray pipe means stop, including UI loss."""

    NO_READER = 125  # PythonWorker treats this as benign only on cancellation.

    @classmethod
    def open(cls, session):
        # The unelevated server only receives data. Explicitly request
        # SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS on the elevated client.
        import msvcrt
        from ctypes import wintypes as w

        create = ctypes.WinDLL("kernel32", use_last_error=True).CreateFileW
        create.argtypes = (w.LPCWSTR, w.DWORD, w.DWORD, w.LPVOID, w.DWORD,
                           w.DWORD, w.HANDLE)
        create.restype = w.HANDLE
        handle = create(r"\\.\pipe\ProLink-" + session, 0x40000000, 0, None,
                        3, 0x100000, None)
        if handle == ctypes.c_void_p(-1).value:
            raise ctypes.WinError(ctypes.get_last_error())
        return cls(msvcrt.open_osfhandle(handle, os.O_WRONLY | os.O_BINARY))

    def __init__(self, pipe):
        self.pipe = pipe
        self.lock = threading.Lock()
        self.stopped = False
        self.next_update = 0
        self.sample = None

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
        # Heartbeat even when nothing changes, to notice a lost reader.
        if now >= self.next_update:
            self.next_update = now + 0.5
            tunnel = bridge.tunnel
            status = {"Address": tunnel.sock.getsockname()[0]}
            if isinstance(bridge, DecksSide):
                status.update(Ethernet=bridge.port_name, Serving=bridge.dhcp is not None)
                if tunnel.up:
                    status["Delay"] = tunnel.rtt
            if tunnel.up:
                def devices(kind):
                    return [{"Name": d.name, "Address": d.ip}
                            for d in bridge.present(kind)]

                total = tunnel.sent + tunnel.received
                if self.sample and self.sample[0] == tunnel.peer:
                    _, previous, then = self.sample
                    status["Speed"] = round((total - previous) / (now - then))
                self.sample = tunnel.peer, total, now
                status.update(Peer=tunnel.peer[0],
                              Decks=devices("deck"), Local=devices("rekordbox"),
                              Sent=tunnel.sent, Received=tunnel.received,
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
    lines = [f"  {p['name']}  ({p['os']})" for p in peers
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


class Bridge:
    """Shared run loop: a reader thread plus the tunnel."""

    def __init__(self):
        self.devices = {}  # MAC: Device, for everything that has joined
        self.port = None
        self.tunnel = None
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

    def loop(self, on_first_connect=lambda: None):
        was_up = connected_once = False
        next_hello, next_report = 0, time.monotonic() + 30
        while not self.stopping.is_set():
            now = time.monotonic()
            if tray and tray.poll(self, now):
                return
            if self.failure:
                raise BridgeError(f"The network adapter stopped working: "
                                  f"{self.failure}")
            if self.tunnel.caller and now >= next_hello:
                self.tunnel.hello()
                next_hello = now + 1
            self.tunnel.poll()
            if self.tunnel.up != was_up:
                was_up = not was_up
                log(f"Connected to {self.tunnel.peer[0]}" if was_up
                    else "Lost the connection; retrying")
                if was_up and not connected_once:
                    connected_once = True
                    on_first_connect()
            if now >= next_report:
                next_report = now + 30
                if was_up:
                    rtt = self.tunnel.rtt
                    log((f"Round trip {rtt} ms, " if rtt is not None else "")
                        + f"sent {self.tunnel.sent // 1024} KB, "
                        f"received {self.tunnel.received // 1024} KB")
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
            self.announce(frame, "rekordbox",
                          "{name} on this computer has joined the decks")
            self.tunnel.send_frame(frame)

    def from_tunnel(self, frame):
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

    def __init__(self, to, interface=None, dhcp=None, record=None):
        super().__init__()
        self.record_to, self.recorder = record, None
        self.to, self.interface = to, interface
        self.dhcp_mode, self.dhcp = dhcp, None
        self.port_name = None
        self.filter = None
        self.other_dhcp = threading.Event()
        self.probe_id = int.from_bytes(os.urandom(4), "big")

    def run(self):
        if not WINDOWS and sys.platform != "darwin":
            raise BridgeError("The decks side runs on Windows or macOS.")
        ip, peer = own_tailscale_ip(), resolve_peer(self.to)
        if ip == peer:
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
            self.port = NpcapPort(device) if WINDOWS else BpfPort(device)
            if self.record_to:
                self.recorder = Recorder(self.record_to)
                log(f"Recording deck traffic to {self.record_to}")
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
            self.tunnel.sock.close()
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
        theirs = self.tunnel.peer_version if self.tunnel else None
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
            self.tunnel.send_frame(frame)

    def from_tunnel(self, frame):
        if self.recorder and not WINDOWS:
            self.recorder.add(frame)
        if not self.filter.from_tunnel(frame):
            return
        if self.recorder and WINDOWS:
            self.recorder.add(frame)
        dhcp = self.dhcp
        if dhcp and is_dhcp(parse_udp(frame), 68, 67):
            reply = dhcp.answer(frame)
            if reply:
                self.tunnel.send_frame(reply)
            return
        self.announce(frame, "rekordbox",
                      "{name} is on the deck network at {ip}")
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
        rekordbox.add_argument("--from-mac", type=ipaddress.IPv4Address,
                               help="only accept the decks Mac at this Tailscale address")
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
    allowed_ip = getattr(args, "from_mac", None)
    if allowed_ip and allowed_ip not in TAILNET:
        parser.error("--from-mac requires a Tailscale IPv4 address")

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
                      args.record).run()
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
