# Test checklist

Everything here works in tests with recorded or simulated decks. This checks it with
real ones. Some steps can stop the music or play the wrong track, so don't do it during
a set, and keep a USB stick ready. Go in order: each part relies on the ones before. If
something fails, note the step and the time, then click **Copy All** in the Activity
tab before you disconnect.

## Set up

- [ ] If **Connect without a password** is on, disconnect and turn it off in Settings.
- [ ] Quit ProLink Bridge on the Mac wired to the decks ("this Mac"), then run
      `./app/build.sh` and open `app/dist/ProLink Bridge.app`.
- [ ] Send `app/dist/ProLink Bridge.zip` to the rekordbox computer and open it there,
      with **Open Anyway** if macOS blocks it. Use this build on both, and on a second
      rekordbox computer. An older one can connect, but rekordbox may drop the decks in
      part 4, and with two computers it takes the other one for a deck in part 7.
- [ ] Do the rest of the setup in the [README](../README.md#use-the-mac-app): Tailscale on
      both, an Ethernet cable from this Mac to the decks' switch, and what each Mac does.
- [ ] Pick a few MP3s and at least one WAV that you haven't prepared or loaded on
      this Mac before. Those stay here and load faster, which would spoil the comparison
      in part 3.

## 1. The basics

- [ ] Turn **Load tracks ahead** off in Settings on this Mac. If you were connected,
      reconnect.
- [ ] Connect both, then open rekordbox in EXPORT mode. Restart it if it was already open.
- [ ] Do what the menu says until it says **Linked**. It may ask you to turn a deck off
      and on.
- [ ] Click **LINK** in rekordbox. You can browse its tracks from a deck.
- [ ] General shows delay, loss, speed and route. Give it a minute or two: each appears once
      it's known, and loss says **Measuring…** until then.
- [ ] Load a track from rekordbox, not from a USB stick, on each player and play it. The
      menu and the Set tab name both. Note how long the loads take.
- [ ] After 30 seconds of playing with its fader up, the track is in the Set tab's
      tracklist. With a mixer that doesn't report its faders, playing is enough.
- [ ] Copy and Export give the same list.

## 2. A track that can't load

- [ ] Load a track whose file is on a drive that isn't connected to the rekordbox
      computer. The menu says **Connect** and the drive's name. For a file that was moved
      or deleted, it says **Track not found**.
- [ ] Load a good track. The warning goes away.

If the menu says **Can't open** a file or drive, macOS is keeping rekordbox from it. Click
**Allow** on the rekordbox computer if it asks, then load the track again.

## 3. Load tracks ahead

If tracks stop loading in this part, turn it off and reconnect.

- [ ] Turn it on in Settings and reconnect.
- [ ] Load an MP3, then the WAV. Both play to the end, with no wrong or broken audio.
- [ ] The Set tab counts up to **Fully loaded**.
- [ ] While player 1 plays, load on player 2. Player 1 doesn't stutter.
- [ ] Jump around in a track with hot cues, and scratch or loop.
- [ ] Do loads feel faster than in part 1? Don't count the first one after connecting,
      which gets little head start.
- [ ] Wait until a track says **Fully loaded**, then a few seconds more. Disconnect, connect
      and load a different track, then that one. It says **Fully loaded** at once, and plays
      to the end.

Leave it on for the next parts.

## 4. A dropped link

Turning Tailscale off also stops anything else this Mac uses it for.

- [ ] Play a track that says **Fully loaded**. Turn Tailscale off on this Mac for 10
      seconds, then on again. The menu says **Connection dropped**, and the music
      doesn't stop.
- [ ] It says **Linked** again by itself, and a new track loads.
- [ ] Try again for 2 minutes, still with a fully loaded track. The music doesn't stop.
      Browsing and new tracks don't work until the link is back. rekordbox only keeps the
      decks for a minute, so it may lose them.
- [ ] Turn Tailscale on again. The decks come back in rekordbox, and a new track loads.
- [ ] Try 10 seconds with a track that is only partly here. It may stop once it runs
      out; it should recover.

## 5. Prepare a playlist

Skip this if rekordbox isn't on a Mac.

- [ ] Export a playlist of 5 to 10 tracks from rekordbox as M3U8, and send it to this Mac.
- [ ] In the Prepare tab, click **Choose Playlist…** and pick it. Then load any track from
      rekordbox on a deck. The count goes up.
- [ ] Play something meanwhile. It doesn't stutter.
- [ ] When it's done, load a prepared track. It says **Fully loaded** at once.
- [ ] Disconnect, restart rekordbox and connect. The Prepare tab asks for a track again.
      Load any from rekordbox on a deck. The whole playlist is ready within seconds after
      that, without being copied again.
- [ ] While still connected, **Remove Tracks…** empties it, and tracks still load.

## 6. Connect without a password

This installs a helper that can start the bridge with admin rights. It only listens to
the copy of the app that installed it, so macOS asks once more after an update, and only
for your user account on this Mac. It's for one Mac at a time: the rekordbox computer
still asks, unless you turn it on there too.

- [ ] Disconnect, and turn it on in Settings on this Mac. macOS asks for the password once.
- [ ] Connect, disconnect and connect. macOS doesn't ask.
- [ ] Restart this Mac and connect. macOS doesn't ask.
- [ ] Disconnect and turn it off. Connecting asks again. Turn it back on if you want to
      keep it.

## 7. Two rekordbox computers

Skip this if there's no second one.

- [ ] Give the two computers different names in System Settings > General > Sharing.
- [ ] Set up the second one like the first, and connect it.
- [ ] On this Mac, choose it as **Second rekordbox computer** in Settings and reconnect.
- [ ] Open rekordbox in EXPORT mode on both, or restart it.
- [ ] Click **LINK** in rekordbox on both.
- [ ] The decks list both. Load a track from each, and play both.
- [ ] The Set tab names both tracks correctly. Give it a few seconds: until it knows which
      computer a track is from, it says **Unknown track**.
- [ ] If both are Macs, export a playlist from the second one as in part 5, and send it to
      this Mac. Then move one of its tracks to another folder on the second computer.
- [ ] In the Prepare tab, click **Choose Playlist…** and pick it. It starts by itself,
      because you've loaded a track from each computer. If it asks for that anyway, do it
      again.
- [ ] Only the track you moved ends up under **Not found**, once both computers have been
      asked. Load another one from that playlist: it says **Fully loaded** at once. Then
      move the file back.
- [ ] Eject a drive on the second computer and load a track from it. The menu says to connect
      the drive to that computer, and doesn't name the first one. Then connect it again.
- [ ] Quit the bridge on one of them. The track from the other keeps playing. The one from
      the computer you quit may stop.

### The same file on both

This needs two Macs. It checks that a track prepared from one computer never plays in
place of the other's, which the names in the Set tab can't show.

- [ ] Run this in Terminal on the first computer. Then run it on the second one with
      `$f = 880` instead of `$f = 220`. It makes a test file of two minutes, with the same
      place, size and date on both. But the first is a low tone, and the second a high one.

```bash
perl -e '$f = 220; $n = 44100 * 120; print "RIFF", pack("V", 36 + $n * 4), "WAVEfmt ",
  pack("VvvVVvv", 16, 1, 2, 44100, 176400, 4, 16), "data", pack("V", $n * 4);
  for (0 .. $n - 1) { $s = int(4000 * sin(6.2831853 * $f * $_ / 44100)); print pack("s<2", $s, $s) }' \
  > /Users/Shared/bridge-test.wav && TZ=UTC touch -t 202601011200 /Users/Shared/bridge-test.wav
```

- [ ] Add the file to rekordbox on both. On the first one, export a playlist with only
      this track, and send it to this Mac.
- [ ] Disconnect, and quit the bridge on the second computer. Connect with only the first
      one. In the Prepare tab, click **Choose Playlist…** and pick that playlist, then load
      any track from rekordbox on a deck. Wait until it says **1 of 1 track ready**.
- [ ] Don't click **Remove Tracks…** until the end of this part. Without the prepared copy,
      this check passes even if the app mixes the two up.
- [ ] Start the bridge on the second computer again, and restart rekordbox there. Turn the
      volume down, then load the test file from the second computer. You hear the high tone.
- [ ] Load it from the first one. You hear the low tone.
- [ ] Disconnect, but keep the prepared tracks. Quit the bridge on the first computer,
      connect with only the second one, then start the first one again. Load the file from
      the second computer, then from the first. They still sound different.
- [ ] Click **Remove Tracks…**. Delete the file on both, and take it out of rekordbox.
