# Windows decks hardware checks

Use an idle setup and have a USB backup. Stop other decks bridges on the same
switch. Windows runs the decks role for every check below.

## Before connecting

- [ ] Run `py -3 -m unittest`. The Windows driver tests use a simulated Npcap
      library, an in-memory Ethernet switch and local UDP sockets.
- [ ] Run `py -3 -I prolink_bridge.py decks --list-interfaces`. Check the
      intended wired port is listed and connected. Verify that Wi-Fi,
      Tailscale, TAP and virtual switches are absent.
- [ ] Check the Npcap library is available. If missing, install
      [Npcap](https://npcap.com/#download) on the decks PC. A successful DLL
      load alone doesn't verify access to the driver.
- [ ] For a dedicated switch, keep the PC's Internet connection on a separate
      adapter. Confirm the Ethernet cable goes to the decks' switch.
- [ ] Start a version 3 rekordbox listener on the other computer. Verify
      Tailscale connectivity in the direction from the decks PC to the library.

## Two libraries, read-ahead and history

- [ ] Start listeners on two different computers. Select both on Windows and confirm that both appear on the decks. Browse and load a different track from each, including tracks with the same library number if possible.
- [ ] Stop one listener while the other is in use. Confirm the remaining library still loads, restart the missing listener and confirm recovery. Try each tray shortcut and verify the saved pair is unchanged.
- [ ] Repeat with **Load tracks ahead** on. Check Set progress and the read counters. Seek across the track and compare with the option off. Remount a library and verify that no stale audio is served.
- [ ] Verify the title, artist, player number and BPM. Cue a track for under 30 seconds, then play another on air for over 30 seconds. Confirm only the latter enters history. Close the panel during playback, reopen, export and verify offsets. Relaunch the tray and check that the set persists.

## Verify each combination

Try the [Windows tray](../windows/README.md#windows-wired-to-the-decks)
with a Mac library and a Windows library. Repeat with the
[standalone launcher](../start-decks-side.bat). Enter cancels either launcher prompt.

- [ ] Select **Is wired to the decks**. Verify unplugged ports and offline
      libraries prevent connection. Connect a cable and refresh. Confirm the
      intended port and library are selected.
- [ ] Cancel during the router check. Verify the adapter can be reopened
      and no DHCP server is left running. Repeat with Quit during a session.
- [ ] Disconnect and switch to **Runs rekordbox**. Select the decks computer
      and click **Connect**. Verify that a different computer cannot join.
      Repeat with **Any computer** and initiate from the decks.

- [ ] The launcher lists only connected Ethernet ports and online
      library computers. Verify the name and address before choosing.
- [ ] On an isolated switch without a router, enable automatic DHCP and check
      the bridge reports handing out 10.77.83.0/24 addresses. Restart the
      decks. Verify the decks and remote library receive distinct addresses.
- [ ] On a switch with a router, leave DHCP off. Confirm the bridge reports
      an existing router and the remote library gets an address from it.
- [ ] Confirm `Connected`, then a player discovery line and a rekordbox
      announcement. Start LINK in rekordbox and browse tracks on each deck.
- [ ] Load and play an MP3 and a WAV from the remote library. Confirm artwork,
      waveform, seeking and playback. Record the result for each combination.
- [ ] After stopping playback, disconnect and restart the remote listener.
      Check the existing bridge reconnects and can browse again.
- [ ] Press Ctrl+C. Confirm the console stops, then reopen the same adapter.
      No TAP adapter or additional inbound firewall rule should be needed on
      the decks PC.

If the library connects but unicast traffic fails, check that the physical
adapter and switch pass frames addressed to the remote rekordbox MAC.
Try a different dedicated USB Ethernet adapter. If both locations use a
router, check that their subnets do not overlap. Do not commit traffic
recordings, library data or real network details.

## Starting from either computer

Follow the [setup](../windows/README.md#connect-from-either-computer).
Start from the library, verify Linked, then disconnect from the library.
Repeat from the decks. Swap roles, recheck approvals and repeat both tests.
Check that Off, a different node, a busy bridge and a mismatched role each
prevent a remote start. Verify a lost control socket leaves playback running.
