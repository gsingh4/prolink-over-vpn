# ProLink Bridge for Windows 11

In General, set **This computer** to **Is wired to the decks** or **Runs rekordbox**. The decks computer starts the bridge connection to the library computer. The decks computer can connect to one or two libraries. Disconnect before changing roles.

Preview the Windows demo in [light](../docs/windows-light.png) or [dark](../docs/windows-dark.png) mode, or view [Activity](../docs/windows-activity.png).

## Build and try it

Install the .NET 10 SDK and Python 3 with the classic Windows launcher (py.exe and pyw.exe in the Windows directory). Run these commands from the repository root in a normal PowerShell window.

```powershell
py -3 -c "import sys; print(sys.executable)"
Get-Command pyw.exe
dotnet build windows/Tray -c Release
$tray = ".\windows\Tray\bin\Release\net10.0-windows\ProLinkTray.exe"
& $tray --demo
```

Right-click the two records in the notification area, possibly under hidden icons. Choose **Computers → Connect to Booth** in Demo to cycle through waiting, connected, linked, reconnecting and a sample failure. Demo never launches Python or contacts another device. Quit Demo before trying the live app.

## Windows wired to the decks

![Windows tray showing the decks role in Demo](../docs/windows-decks.png)

1. Install [Npcap](https://npcap.com/#download) on the decks PC. Connect its physical Ethernet port to the deck switch. Keep a separate route to Tailscale, for example over Wi-Fi.
2. Start the bridge on the **library** computer. Choose **Runs rekordbox**. If the app shows **Computers**, select the computer wired to the decks. Click **Connect**. Allow traffic from the decks PC to UDP 47800 on that computer.
3. On the **decks** PC run `& $tray`. In General choose **This computer → Is wired to the decks**. Select the online **rekordbox computer** and **Ethernet port**. Automatic requires exactly one connected physical Ethernet port. Check that it goes to the decks. Use **Refresh** after changing cables.
4. Leave DHCP off on a network with a router. Only on a dedicated switch without a router, select the specific port and check **Provide DHCP if no router answers**. This option resets after the session and when changing roles or ports. The app saves the role, library Tailscale IP and port ID locally.
5. Choose **Connect** and approve the launcher prompt. The worker probes for a router before connecting. If it starts providing addresses, power-cycle the decks. Check Activity for details. Open rekordbox in EXPORT mode on the library computer. Confirm LINK, browse and load a track before relying on the setup. See the [hardware checks](../docs/windows-decks.md).

This direction needs no Mac invitation support.

## Two libraries

Start the bridge in **Runs rekordbox** on each library computer. Use two different computer names and addresses. On the Windows PC wired to the decks, select both **rekordbox computer** and **Second computer**. Choose **Connect**, then click **LINK** in each copy of rekordbox. Check the connection status for each library in General. If one goes offline, the bridge continues serving the other and retries the missing one.

The tray’s **Computers** menu can start the pair or either library individually. The individual shortcuts leave the saved pair intact. Choose **None** under **Second computer** to return to a single library by default.

## Networking

Once a computer connects, **General → Networking** shows its last five minutes. Click the arrow to collapse the chart. The tray remembers this choice and keeps collecting samples while the window is closed. Disconnect freezes the chart. Quit clears the history.

![Networking with two libraries in the Windows demo](../docs/windows-networking.png)

Choose a computer when both libraries have connected. Hover over a three-second interval to see its time, peak speed, highest round-trip delay and worst incoming frame loss. The solid line shows speed and the dashed blue line shows delay. A shaded gap means the connection dropped. Empty space before a connection or between sessions is left blank.

The strip below the lines shows the worse of delay and loss. Green means up to 100 ms and 1% loss. Yellow means up to 200 ms and 3% loss. Red means higher values or a dropout. Low speed is normal when idle. These thresholds are estimates.

Speed on the chart uses the busier direction each second, averaged over five complete seconds. Loss estimates use incoming frame numbers over 30 seconds, extending to two minutes when needed to see at least 100 frames. Until then the loss reading shows **Measuring…**.

## Load tracks ahead

On the decks PC, turn on **Load tracks ahead** before connecting. The bridge uses the deck’s file requests and rekordbox metadata to fetch additional blocks into memory. The Set tab shows progress when a player can be matched to a file. General shows how many reads the bridge answered. The in-memory cache holds up to 512 MiB of track data per session and is discarded when the worker exits. Disconnect and turn the option off if playback or loading suffers.

Both options are experimental, off by default, and tested with synthetic traffic. Verify with [idle decks](../docs/windows-decks.md) before a set. The equivalent command from an elevated terminal is

```powershell
py -3 -I prolink_bridge.py decks --to Booth --also Studio --read-ahead --interface "Ethernet"
```

## Prepare

![Windows Prepare tab](../docs/windows-prepare.png)

[Prepare a playlist](../README.md#prepare-a-playlist) on the computer wired to the decks. This works with one or two libraries. M3U8 and M3U files can include drive paths, absolute Unix paths and file URLs. Split lists larger than 10,000 unique tracks or 9 MiB of encoded path data. Choose another playlist to retry missing tracks after correcting paths in rekordbox.

The 20 GB cache is separate from the session's 512 MiB read-ahead buffer. The worker streams tracks to temporary files, keeps 512 MiB free on disk and publishes a file only once all blocks are written. Cache keys include the library's Tailscale address, path and NFS file metadata. Demo never copies or deletes audio.

## Set history

In either role, open [**Set**](../docs/windows-set.png) for live players, tempo, and tracklists. The tray keeps listening with the panel closed. After 30 seconds of audible playback it records the track at its original start time. When no mixer has reported an on-air player in the past hour it uses playback instead. USB tracks and tracks whose metadata hasn't arrived may have placeholder names.

Select a set to **Copy**, **Export** a timestamped UTF-8 text file, or **Delete** it after confirmation. A gap longer than an hour starts another set. The latest 5,000 entries stay in `%LOCALAPPDATA%\ProLinkTray\history.json` under the signed-in user. Demo uses sample entries in memory. The Mac’s dropout simulation remains a separate feature.

## Online on Tailscale

Open General or right-click the tray icon and choose **Computers**. The app reads local `tailscale status --json` on opening, on Refresh and every 15 seconds while the window or menu is open or remote starts are enabled. Online computers are listed by name and Tailscale IPv4 address. Online means Tailscale can see the computer. It does not confirm the bridge is running.

In **Runs rekordbox**, select the computer wired to the decks under **Computers**, then click **Connect**. Only the selected address can join, including after a dropout. The tray requests a remote start where supported. Otherwise, click **Connect** on the decks computer too. The tray menu also offers a one-click connection to each computer.

**Any computer** accepts an incoming connection from any computer that can reach the bridge over Tailscale. Use this when you want to start from the decks and don’t have a specific computer selected. An offline selection never switches to this option automatically. Demo uses [sample computers](../docs/windows-hosts.png) without contacting Tailscale.

### Connect from either computer

1. Use the matching builds from `feature/windows-prepare` and `feature/mac-prepare`. On macOS, run `swift test --package-path app` and `bash app/build.sh` with Xcode installed. Replace the old app with `app/dist/ProLink Bridge.app` and enable **Connect without a password** or update the helper. On Windows, quit the tray and use **Run as administrator** so it can start the bridge unattended.
2. In General, choose **Is wired to the decks** on the computer with Ethernet to the decks and **Runs rekordbox** on the other. Select the other computer by name on each side. **Any computer** has no destination to invite.
3. On each computer, set **Allow starts from** to the other computer. This is off by default. Check it again after changing roles. Leave both apps open. Tailscale must allow TCP 47801 both ways and UDP 47800 from decks to library. One-way sharing may require starting both manually.
4. Click **Connect** on either computer. The other app checks the approved Tailscale node and its current address, uses its own settings and connects only to the requester. A busy app keeps its current session.

**Disconnect** on the initiating computer releases the session it started. Losing the control connection leaves playback running. Disconnect locally when idle if necessary. Choose **Off** to prevent future remote starts.

## Windows running rekordbox

1. Follow the [Windows prerequisites](../README.md#the-rekordbox-computer) for TAP-Windows6 and sign in to Tailscale. Stop any batch-launched bridge first.
2. Run `& $tray` without the demo flag. Select the decks computer, click **Connect** and approve the Python launcher prompt under the same Windows account. Declining returns to Disconnected. If you cancel while elevation is pending, Windows may still require you to dismiss its prompt.
3. Wait for **Connected**. If remote start is unavailable, connect manually from the decks computer. Open or restart rekordbox in EXPORT mode and click LINK when available.
4. **Linked** means the bridge recently heard both a deck and local rekordbox. Verify the decks can browse the library. If missing, check Activity, rekordbox firewall permissions and whether Windows has reserved UDP 50111 with `netsh int ipv4 show excludedportrange protocol=udp`.
5. Choose **Disconnect** and wait for Disconnected. Check that the owned Python process exited and the temporary rule is gone with `Get-NetFirewallRule -DisplayName 'ProLink Bridge' -ErrorAction SilentlyContinue`. Reconnect to verify TAP can reopen. Quit while connected and repeat the cleanup checks. Relaunch and test declining UAC. Compare with [the batch launcher](../start-rekordbox-side.bat) sequentially.

Left-click the tray icon for **General**. Right-click for quick actions. Closing the window returns to the tray. Use **Copy address** to share this computer’s Tailscale address with the decks computer. General lists devices while their announcements are current. For two libraries the Speed row combines incoming and outgoing frame bytes across both connections. Use Networking for each computer’s speed. Transfer totals cover the lifetime of the worker, including reconnects.

Use **Appearance** to cycle through System, Light and Dark. Appearance and notification changes save immediately. Demo keeps both in memory. **Ctrl+Tab** cycles through General, Set, Prepare and Activity. **Ctrl+F** filters Activity. **Copy All** copies all retained entries, including local addresses and device names, regardless of the filter. Only the latest 300 entries are kept in memory.

## How it works

The .NET 10 WinForms tray and WPF settings window run as the signed-in user. A single session owns an elevated `pyw -3 -I prolink_bridge.py` launcher. The tray passes `rekordbox` (with `--from-computer <address>` for a named computer) or `decks --to <address>` with the selected port and optional `--dhcp auto`, followed by `--tray <session>`. Port discovery uses a separate unelevated `decks --ports-json` query. The build copies the Python file beside the executable, so rebuild after changing the bridge. Only run a trusted checkout and build. Before redistribution, install the worker and interpreter in administrator-protected paths and sign the distribution.

The UI creates a current-user-only named pipe with a fresh random name. Python sends newline-delimited JSON logs, errors and snapshots. Only the decks worker with read-ahead enabled processes playlist selection, close and cache removal commands from the tray. Imported paths are remote NFS names. They never select local files to open or remove. Closing the reader signals cancellation or UI loss. The next heartbeat detects it, the polling loop returns and the adapter closes in finally. Startup operations and cleanup can take longer than a heartbeat. The UI waits for the launcher to exit before allowing another connection. A frozen external command can delay shutdown. There is no force-kill fallback.

## Offline tests

```powershell
py -3 -m unittest
dotnet run --project windows/Tests -c Release -- --ui
```

The console test runner checks controller transitions, simulated UAC refusal and real non-elevated pyw launches with a fake adapter and tunnel. The optional --ui flag opens the native window briefly and exercises the demo menu, settings, filter and quit path. Add `--render` to save PNG previews in the test output directory. The optional `--ports` flag also lists real Ethernet adapters without opening Npcap. Neither test performs live network setup. Use the [hardware checklist](../docs/test-checklist.md) for follow-up.
