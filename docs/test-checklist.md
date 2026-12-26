# Test checklist

Everything here works in tests with recorded or simulated decks. This checks it with
real ones. Don't do it during a set. Go in order: each part relies on the ones before.
If something fails, note the step and the time, then click **Copy All** in the
Activity tab before you disconnect.

## Set up

- [ ] Quit ProLink Bridge on the Mac wired to the decks ("this Mac"), then run
      `./app/build.sh` and open `app/dist/ProLink Bridge.app`.
- [ ] Send `app/dist/ProLink Bridge.zip` to the rekordbox computer and open it there.
      An older version works too, but then rekordbox may drop the decks in part 4.
- [ ] Use a few MP3s and at least one WAV that you haven't loaded today.

## 1. The basics, with Load tracks ahead off

- [ ] Connect both. The menu says **Linked**, and LINK works in rekordbox.
- [ ] General shows delay, loss, speed and route.
- [ ] Load and play a track on each player. The menu and the Set tab name both.
- [ ] After 30 seconds of playing, the track is in the Set tab's tracklist.
- [ ] Copy and Export give the same list.

## 2. A track that can't load

- [ ] Load a track whose file is on a drive that isn't connected to the rekordbox
      computer, or that was moved. The menu says which drive or file is missing.
- [ ] Load a good track. The warning goes away.

## 3. Load tracks ahead

- [ ] Turn it on in Settings and reconnect.
- [ ] Load an MP3, then the WAV. Both play to the end, with no wrong or broken audio.
- [ ] The Set tab counts up to **Fully loaded**.
- [ ] While player 1 plays, load on player 2. Player 1 doesn't stutter.
- [ ] Jump around in a track with hot cues, and scratch or loop.
- [ ] Do loads feel faster than in part 1?

## 4. A dropped link

- [ ] Play a track that says **Fully loaded**. Turn Tailscale off on this Mac for 10
      seconds, then on again. The menu says **Connection dropped**, and the music
      doesn't stop.
- [ ] It says **Linked** again by itself, and a new track loads.
- [ ] Try again for 2 minutes, still with a fully loaded track.
- [ ] Try 10 seconds with a track that is only partly here. It may stop once it runs
      out; it should recover.

## 5. Prepare a playlist

- [ ] Export a playlist of 5 to 10 tracks from rekordbox as M3U8, and send it to this Mac.
- [ ] Choose it in the Prepare tab, then load any track on a deck. The count goes up.
- [ ] Play something meanwhile. It doesn't stutter.
- [ ] When it's done, load a prepared track. It says **Fully loaded** at once.
- [ ] Disconnect, restart rekordbox, connect and choose the playlist again. It's ready
      within seconds.
- [ ] **Remove Tracks** empties it, and tracks still load.

## 6. Connect without a password

- [ ] Disconnect, and turn it on in Settings. macOS asks for the password once.
- [ ] Connect, disconnect and connect. macOS doesn't ask.
- [ ] Restart this Mac and connect. macOS doesn't ask.
- [ ] Turn it off. Connecting asks again.

## 7. Two rekordbox computers

Skip this if there's no second one.

- [ ] Run the rekordbox side on both. On this Mac, pick the second one and reconnect.
- [ ] The decks list both. Load a track from each, and play both.
- [ ] The Set tab names both tracks correctly.
- [ ] Quit the bridge on one of them. The track from the other keeps playing.
