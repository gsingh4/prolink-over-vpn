# Pro DJ Link over Tailscale

Makes a computer running rekordbox somewhere else appear to be plugged into the
same switch as your decks, so you can load its tracks with LINK EXPORT.

```
rekordbox computer ── Tailscale ── decks computer ── Ethernet ── switch ── decks
```

![The app's settings window](docs/settings-light.png)

**Why not an exit node?** Exit nodes and subnet routers forward routed IP
traffic. Decks and rekordbox find each other with LAN broadcasts, which
Tailscale doesn't carry, and the decks can't run Tailscale. This app carries the
Ethernet frames itself, inside Tailscale's encrypted connection.

Both computers need Tailscale. The [Windows tray](windows/README.md) can run either role.
To [connect from either computer](windows/README.md#connect-from-either-computer),
use matching builds and allow TCP 47801 in both directions. For manual starts,
the library computer can share its device with the decks computer one way.

## Use the Mac app

ProLink Bridge lives in the menu bar and works on either end. Build it with
Xcode installed:

```bash
./app/build.sh
```

1. Move `app/dist/ProLink Bridge.app` to Applications on both Macs. For the
   other Mac, send it `app/dist/ProLink Bridge.zip`.
2. Open it. On the other Mac, macOS blocks it the first time, because it isn't
   notarized: go to System Settings > Privacy & Security and click **Open
   Anyway**.
3. In Settings, choose what each Mac does. On the one wired to the decks, also
   choose the rekordbox computer.
4. Click **Connect** on both. macOS asks for your password each time, because
   the bridge needs admin rights to use the network adapter.

On the Mac wired to the decks, the menu lists your computers that are online. Click one to
connect to it. To use another one, disconnect first. If the list is long, choose which ones
it shows with **Computers in the menu** in Settings.

To skip the password, turn on **Connect without a password** in Settings. macOS asks
for it once more, to install a helper that starts the bridge for you, and again after
an app update. The helper only starts the bridge, and only for your user account and
the copy of the app that installed it. If someone else on this Mac turns it on, it
becomes theirs. Turn the setting off to remove it, or use a terminal if the app is gone:

```bash
sudo /Library/PrivilegedHelperTools/com.gsingh4.prolink-bridge.helper remove-helper
```

The menu then says what to do next, until it says **Linked**. Disconnecting or
quitting the app stops the bridge.

It works with a computer that runs the bridge from a terminal. For Windows, see the
[tray app](windows/README.md) or the batch launcher below. How the app looks and speaks is
described in [docs/design-system.md](docs/design-system.md).

The app contains the bridge as a command, which takes the same options as
`prolink_bridge.py` for `--also` and `--read-ahead`.

```bash
sudo "app/dist/ProLink Bridge.app/Contents/MacOS/prolink-bridge" --help
```

This Swift bridge replaces the Python one on Macs. It gives the same results on
recorded deck traffic, and rekordbox joins it in the rehearsal below. It has not
been used with real decks yet, so the Python one is still here.

## Windows PC wired to the decks

**Experimental.** In the [Windows tray](windows/README.md#windows-wired-to-the-decks)
choose **This computer → Is wired to the decks**. You can also use the standalone
launcher below. Simulated decks and loopback UDP have been tested. Browsing
and playback with physical decks still need verification.

1. Connect the Windows PC to the decks' switch by Ethernet. Keep a separate
   internet connection for Tailscale, such as Wi-Fi.
2. On the PC install Python 3 with the `py` launcher, Tailscale and
   [Npcap](https://npcap.com/#download). Npcap supplies
   [Ethernet frame I/O](https://npcap.com/guide/npcap-tutorial.html).
   TAP-Windows6 is for the Windows **rekordbox** role only.
3. On the remote Mac or PC, start the [rekordbox side](#the-rekordbox-computer).
   On a Mac running the menu bar app choose **Runs rekordbox** and **Connect**.
   Tailscale must let the decks PC reach that computer on UDP 47800.
4. Double-click [start-decks-side.bat](start-decks-side.bat) on the decks PC.
   Approve elevation. Select the physical Ethernet port, then the online
   computer running rekordbox. Only answer **yes** for automatic DHCP if this
   is a dedicated switch without a router. Otherwise leave it off.
5. If the bridge starts handing out addresses, restart the decks. When the
   bridge says `Connected`, open or restart rekordbox in EXPORT mode on the
   remote computer. Click LINK and test browsing from the decks.
6. Press Ctrl+C to stop. See the [Windows hardware checks](docs/windows-decks.md)
   for troubleshooting and verification.

List ports and check the Npcap library without elevation, opening a capture
handle or sending frames. Run from the repository root.

```powershell
py -3 -I prolink_bridge.py decks --list-interfaces
```

For manual selection, run one of these commands in an administrator terminal.
Replace the sample name with the remote computer's Tailscale name or IPv4
address. Use the listed Ethernet name or GUID. Omit `--interface` only when
exactly one wired adapter is connected.

```powershell
# Dedicated, isolated deck switch
py -3 -I prolink_bridge.py decks --to Booth --interface "Ethernet 2" --dhcp auto

# Router already supplies addresses
py -3 -I prolink_bridge.py decks --to Studio --interface "Ethernet 2"
```

Automatic DHCP probes for an existing server before serving addresses and
yields if the router answers later. A missed reply is possible. Never enable
it on a shared network. Without `--dhcp` the bridge checks for a router but
does not offer leases. This mode supports a single library computer.

## Or use the terminal

### The rekordbox computer

**Windows**

1. Install Python 3 from python.org, including the `py` launcher.
2. Install OpenVPN Community from openvpn.net/community. Choose *Customize* and
   make sure the **TAP-Windows6** driver is selected. Only the driver is used.
3. Copy this folder over and double-click `start-rekordbox-side.bat`.
4. If Windows asks about rekordbox and the firewall, allow public networks too.

**macOS**

```bash
sudo /usr/bin/python3 prolink_bridge.py rekordbox
```

If macOS asks, allow rekordbox to find devices on the local network.

### The decks

For Windows use the [Windows decks launcher](#windows-pc-wired-to-the-decks).

**macOS**

Connect this Mac to the decks' switch with an Ethernet cable. Wi-Fi won't work.

If **only the decks and this Mac** are on the switch (recommended):

```bash
sudo /usr/bin/python3 prolink_bridge.py decks --to NAME --dhcp
```

Then turn the decks off and on, so they pick up an address.

If the switch is **also connected to a router**, leave out `--dhcp`. The two
locations must then use different address ranges (not both `192.168.1.x`); the
rekordbox side warns if they clash.

`NAME` is the rekordbox computer's Tailscale name. A wrong name lists the
computers that are online.

### Play

1. Start both sides, in either order. Wait for `Connected`.
2. Open rekordbox in EXPORT mode. Restart it if it was already open.
3. The decks side should print `rekordbox is on the deck network`.
4. In rekordbox, turn on LINK for the decks, then browse from a deck.

Ctrl-C stops either side.

Both computers must run the same version, which each prints as it starts. To
update, copy `prolink_bridge.py` over, stop the old bridge, and start it again.

Confirmed working on 26 December 2026: rekordbox for Mac to an XDJ-XZ, with a
36 ms round trip. The Windows batch launcher has also been confirmed to
share a rekordbox library with a decks-side Mac. Tray app parity and sustained
playback on Windows still need live testing.

## Two rekordbox computers

**Experimental.** Two people can share one set of decks, each with rekordbox on their
own computer. Run the rekordbox side of the bridge on both. On the computer wired to the
decks, pick the other one as **Second rekordbox computer** on Mac or
**Second computer** in [Windows General](windows/README.md#two-libraries), or add
`--also NAME` in a terminal. In rekordbox, both click **LINK**. The menu then lists the two
together, and each on its own. Connecting to just one leaves the two saved in Settings.

- The decks should list both, so you can choose which one to browse.
- The two computers only see that the other's rekordbox is there. They can't reach
  each other's files through the bridge.
- They need different names in System Settings > General > Sharing.
- The computer wired to the decks needs this version of the bridge. The others can connect
  with an older one, but it takes the other computer for a deck. That shows in its app,
  and the other computer stays visible for a minute if the link drops.
- To prepare a playlist from both, load a track from each on a deck first. A track only
  counts as missing once both have been asked.
- A prepared track only plays for the computer it came from, even if the other one has
  the same file.

It works in tests with simulated decks, but hasn't been tried with real ones.

## When the link drops

Decks and rekordbox normally forget each other after a few quiet seconds, which
stops the music. If the link goes quiet, each Mac now repeats the last regular
messages from the other end, so the devices there still look connected. That lasts
a minute, or 15 minutes on the decks side if part of a loaded track has been
fetched ahead. So after a minute, rekordbox may lose the decks even if they play on.

- Music only keeps playing as far as it's already here. Without **Load tracks ahead**,
  that's the little that the deck has read itself.
- Browsing and new tracks have to wait for the link.
- The Python bridge doesn't do this. If the other computer uses it, the decks still see
  rekordbox, but rekordbox loses the decks after a few seconds.

This has not been tried with real decks yet.

## Now playing and set history

The app's menu shows the track on each deck, and the Set tab in Settings adds the
tempo and a tracklist that you can copy or export. A track is added once the
crowd has heard it for 30 seconds, going by the mixer's faders. With a mixer
that hasn't reported those for an hour, playing is enough. An hour's pause starts a
new set.

- The bridge only knows the names of tracks from rekordbox, not from a USB stick or a
  streaming service.
- It only sees what happens while it's connected. A track that plays on through a
  dropout stays one entry.
- It keeps the last 5000 tracks.
- The history stays local. The Mac app uses
  `~/Library/Application Support/com.gsingh4.prolink-bridge/history.json`.
  The [Windows tray](windows/README.md#set-history) uses `%LOCALAPPDATA%\ProLinkTray\history.json`.

## Track loading speed

Tracks are read from the remote computer as you load them, so its **upload**
speed and the round-trip time (printed every 30 seconds) both matter. Prefer
MP3/AAC to WAV/AIFF, load early, and keep a USB stick ready for a real gig.

The app's Settings, and the log every 30 seconds, show how the link is doing:

- **Delay:** the round trip to the other computer.
- **Loss:** the share of network frames that got lost on the way to this Mac in the
  last half minute, or up to two minutes when little is being sent. A large frame
  travels in parts, and counts as lost if any of them is missing. The other computer
  measures its own direction.
- **Speed:** what is being sent or received now. In the log, the fastest second.
- **Route:** direct, or relayed by Tailscale, which may be slower. It often
  starts relayed and becomes direct after a few seconds. Activity in the app
  doesn't list this, but the terminal does when it changes.

**Experimental:** the bridge can load tracks ahead, before the decks ask for
them. Replaying a recorded session with a 10 Mbit/s upload, loads were 5 to 7
times faster. Tracks were also ready to play 1.6 to 1.9 seconds after rekordbox
said where they are, instead of 3.5 to 5, because the bridge starts fetching a
track while the deck is still asking for its artwork and waveform. For the
first load after connecting, the bridge can only start once the deck opens the first
folder, so that one gains less. It has not been tried with real decks yet.

Turn on **Load tracks ahead** in Settings on the Mac or Windows PC wired to the decks. The Set tab
then shows how much of each loaded track has arrived. If it stops showing that for a
track, the deck gets the rest from rekordbox, as it does without this. If tracks fail
to load, turn it off and reconnect. In a terminal, use `--read-ahead`:

```bash
./app/build.sh
sudo "app/dist/ProLink Bridge.app/Contents/MacOS/prolink-bridge" decks --to NAME --dhcp --read-ahead
```

Every 30 seconds the log says how many reads it answered, and how many tracks it
found before the decks opened them. The measurements above are for Swift.
The Windows implementation has been tested with simulated traffic only. It
keeps up to 512 MiB of track data in memory during a connection. Playlist
preparation on disk remains Mac-only.

## Prepare a playlist

**Experimental.** Use `feature/windows-prepare` for the Windows tray and
`feature/mac-prepare` for the Mac app. Either computer can run rekordbox.
The decks computer stores the audio. Browsing, artwork, waveforms and loading
a new track still need a live connection to rekordbox.

1. Export an M3U8 playlist in rekordbox. Copy the playlist to the computer wired
   to the decks. Keep the original paths, including any Windows drive letters.
2. On the decks computer, enable **Load tracks ahead** in General and connect.
3. In **Prepare**, click **Choose Playlist…** and pick the exported file.
4. Load any track from each connected library on a deck. This shows the bridge
   how to request files. Check progress and **Not found** before your set.

Playback requests take priority. The bridge keeps up to 20 GB of prepared tracks
across sessions, evicts older copies first and checks file metadata before reuse.
**Close Playlist** stops preparation and keeps completed copies. **Remove Tracks…**
deletes the cached copies while connected with **Load tracks ahead** enabled.
The originals stay on the library computer.

On Windows the cache is in `%LOCALAPPDATA%\ProLinkPreparedTracks`. On macOS
it is in `/var/root/Library/Caches/com.gsingh4.prolink-bridge/Tracks`.
Test with idle decks before relying on this for a set. Both library path formats
have synthetic test coverage. Live combinations still need hardware verification.

## What the remote computer can reach

Only devices that speak Pro DJ Link. The rest of your network stays hidden, and
its internet traffic doesn't go through you. Any computer your Tailscale access
rules allow to reach UDP port 47800 could connect in place of the decks side.

## Troubleshooting

| Message | Fix |
| --- | --- |
| Never says `Connected` | Check the other side is running and `tailscale ping NAME` works. |
| `no address from the deck network` | Restart the decks side with `--dhcp`. |
| `the other computer runs version …` | Copy `prolink_bridge.py` from this Mac to the other computer and restart it there. |
| `rekordbox hasn't joined` | Restart rekordbox. On Windows, check its firewall permission. |
| `the drive … isn't connected` | Connect it to the rekordbox computer, then load the track again. |
| `rekordbox can't find …` | The file was moved or deleted. Relocate it in rekordbox. On Windows, its drive may be disconnected instead. |
| `rekordbox can't open …` | Allow access if the rekordbox computer asks. On a Mac, you can also turn on Full Disk Access for rekordbox in System Settings > Privacy & Security. |
| Decks are never found | Check the cable, and turn the decks off and on. |

Only the Mac app and its command explain why a track didn't load. The Python bridge
doesn't, but the app at the other end of the link still does.

## Testing

To try everything with real decks, follow [docs/test-checklist.md](docs/test-checklist.md).

`swift test --package-path app` tests the app and the Swift bridge, including
that it can talk to the Python one. `python3 -m unittest` tests the Python one.

To rehearse on one Mac, with real virtual adapters and a simulated CDJ, and
check that rekordbox uses the bridge:

```bash
sudo "app/dist/ProLink Bridge.app/Contents/MacOS/prolink-bridge" rehearse
```
