# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A layer 2 bridge that makes a remote computer running rekordbox appear to be on the same Ethernet switch as Pro DJ Link decks, by carrying Ethernet frames in UDP over Tailscale.

```
rekordbox computer ── Tailscale ── this Mac ── Ethernet ── switch ── decks
   RekordboxSide        Tunnel      DecksSide
```

There are two implementations that must stay compatible on the wire:

- **Swift** (`app/`): the menu bar app and the `prolink-bridge` command. macOS only. New features go here.
- **Python** (`prolink_bridge.py`, standard library only): the only version for Windows, and the only one confirmed with real decks. It supports `--also`, in-memory read-ahead and player reporting. The Windows tray owns set history. Dropout cover and playlist preparation are Swift-only.

## Commands

```bash
swift test --package-path app --parallel     # Swift tests; much faster than without --parallel
swift test --package-path app --filter BridgeCoreTests.PacketTests                    # one class
swift test --package-path app --filter BridgeCoreTests.GoldenTests/testMatchesPython  # one test
python3 -m unittest                          # Python tests, from the top of the repo
python3 -m unittest test_prolink_bridge.FilterTests.test_rest_of_lan_is_hidden        # one test
./app/build.sh                               # app/dist/ProLink Bridge.app and .zip, universal, ad hoc signed
swift run --package-path app ProLinkBridge --render-gallery docs   # redraw docs/*.png after changing a view
```

There is no linter.

Anything that touches a network adapter needs root. `sudo "app/dist/ProLink Bridge.app/Contents/MacOS/prolink-bridge" rehearse` tries the real virtual adapters with a simulated CDJ (`check_this_mac.py` does the same for Python). Real decks are covered by `docs/test-checklist.md`.

`RecordedLoadTests` replays loads and needs a recording of real deck traffic. It looks for `deck-traffic.pcap` at the top of the checkout, or at `PROLINK_RECORDING`, and is skipped without one, so in a worktree set `PROLINK_RECORDING` to the main checkout's copy. `PROLINK_FULL_REPLAY=1` compares whole loads at several upload speeds. Recordings contain music and network details; `*.pcap` is ignored by git and must stay out of it.

## Architecture

SwiftPM targets in `app/Package.swift`:

- `BridgeCore`: the bridge, and the types it shares with the app.
- `prolink-bridge` (`Sources/BridgeTool`): the command, which runs as root.
- `BridgeKit`: app logic without UI, including all status wording.
- `ProLinkBridge`: the AppKit and SwiftUI menu bar app.

### The bridge

`Sides.swift` is the centre. `BridgeSide` has the shared loop, and `RekordboxSide` and `DecksSide` override its hooks (`start`, `fromPort`, `fromTunnel`, `whileUp`, `problems`). A side is made with its `Surroundings` (clock, Tailscale lookups, tunnels, adapters), then used through `run` and `stop`; it does the wiring and ordering itself. Frames come in through a `FramePort`: `BPFPort` on the decks' Ethernet port, or `MacVirtualAdapter`, a `feth` pair that rekordbox sees.

**Threading:** all mutable state belongs to the serial `state` queue. Threads block outside it and enter it to handle what they got. Methods marked "On `state`" must be called there, and helpers such as `Conversation` and `StandIn` aren't thread-safe on their own. Time comes from `Surroundings.clock`.

On the decks side, a frame from the wire goes through `DHCPServer`, `DeckFilter`, `StandIn` and `Conversation`, then into the tunnel.

- `DeckFilter` is the privacy boundary: only devices that have sent a Pro DJ Link packet are visible to the remote computer.
- `Conversation` passes on what the decks and rekordbox say to each other, on both sides. It holds `LoadWatch`, `PlayerWatch` and `ReadAhead`, and the rules between them.
- `ReadAhead` answers the decks' 8 KB NFS reads from memory, and from `TrackStore` on disk for prepared playlists. Only on with `--read-ahead`.
- `StandIn` repeats the other end's regular messages while the link is down, so that devices don't drop each other.
- `LoadWatch` and `PlayerWatch` only observe, to explain failed loads and to show what is playing.
- `DecksSide` can have several `Link`s (`--also`), each with its own `Tunnel`. `owners` maps a remote MAC to its link. Track numbers and file handles are only unique per rekordbox, so key them by server too.

**Tests:** `SideFixtures.swift` has `Surroundings.fake` and `RunningBridge`, both ends running with only their surroundings faked. Tests that need to decide when things happen call `started(in:)`, which also ends the side after the test, then the hooks. `Rehearsal` uses the real adapters. It replaces the Tailscale lookups, the tunnels and the choice of the decks' port, and leaves `hostMACs` empty, because both ends are on this Mac and `DeckFilter` would drop its rekordbox.

### Tunnel compatibility

The decks side always calls the rekordbox side, because a machine shared into a tailnet can answer connections but not start them. `Tunnel.version` in Swift and `VERSION` in Python are the same number; raise both with every change that both computers need. `PythonTests` runs the Swift tunnel against `prolink_bridge.py`, and `GoldenTests` checks `golden.json`, which holds the Python bridge's answers for packets that the Swift parsing, filter and DHCP code must match.

### App and bridge

The app runs as the user and the bridge as root. They talk over a Unix socket in lines of JSON: `BridgeMessage` to the app, `BridgeCommand` to the bridge, both in `BridgeCore/Status.swift`. The bridge stops when the app closes the socket. It is started in one of two ways:

- `AdminLauncher` asks for the password through `osascript`, and passes `--status-socket`.
- `Helper` is a root-owned copy of the command that launchd runs (`serve`). `HelperServer` listens over XPC, only to the user who installed it and only to an app that meets its code signing requirement (`CodeIdentity`). For each connection the app hands over, it starts a bridge (`answer`) that uses it as the status socket. This is a root security boundary: `Options(request:)` refuses anything but starting a bridge, and any option that takes a path. It needs the hardened runtime, so it only works in an app built by `build.sh`.

A `BridgeError` with a `ProblemCode` is something the bridge can wait for when the app started it; in a terminal it stops with the message instead. Each `ProblemCode` has terminal wording where it is raised, and app wording in `BridgeKit/Status.swift`, which doesn't compile until every code has some.

## Things that aren't obvious

- rekordbox for Mac corrupts interface names longer than 7 characters and then never joins, hence `feth73`. It also sends an all-zero MAC for virtual adapters, which `ProLink.fillInMAC` repairs.
- Datagrams carry 1200 bytes of a frame, to stay under Tailscale's 1280-byte MTU.
- Follow `docs/design-system.md` for views and wording: use the tokens in `Design.swift`, not literal values, and keep terms like tunnel and DHCP to the Activity log.
- Say in the README, and in the app for a setting, when something is experimental or hasn't been tried with real decks. Such settings are off by default.
