# ProLink Bridge for Windows 11

This development build runs on the rekordbox computer. Start from Windows by choosing a decks Mac or use Listen only for a Mac-initiated connection.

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

Right-click the two records in the notification area, possibly under hidden icons. Choose **Tailscale computers → Connect to studio-mac** in Demo to cycle through waiting, connected, linked, reconnecting and a sample failure. Demo never launches Python or contacts another device. Quit Demo before trying the live app.

## Online on Tailscale

Open General or right-click the tray icon and choose **Tailscale computers**. The app reads local `tailscale status --json` on opening, on Refresh and every 15 seconds while the window or menu is open. Only online Macs and Windows PCs with a Tailscale IPv4 address are listed. Online means Tailscale can see the computer. It does not confirm the bridge is running.

Click the Mac name or **Connect** beside it to start from Windows. Only that Mac’s Tailscale IP can join the session, including reconnects. Windows PCs are listed for reference because this app only runs the rekordbox side. Disconnect before choosing a different Mac. Demo uses [sample computers](../docs/windows-hosts.png) without contacting Tailscale.

### One-time Mac setup

1. Use the Mac source from `feature/mac-windows-requests` (or the matching Mac source archive). The Windows branch alone contains the original Mac app. On the decks Mac with Xcode installed, from the Mac source root run `swift test --package-path app`, then `bash app/build.sh`. Quit the previous Mac app when idle, replace it with `app/dist/ProLink Bridge.app` in Applications and open it.
2. In General choose **This Mac → Is wired to the decks** and the Ethernet port. Enable **Connect without a password** or update the helper if prompted. Then set **Allow connections from** to the Windows PC. This permission is off by default. Choose Off to revoke it.
3. Keep the Mac menu bar app open. **Open at login** is optional. The PC needs Tailscale access to TCP 47801 on the Mac. The Mac still needs UDP 47800 to the PC. One-way device sharing may allow only the original Mac-initiated workflow.

Only the approved Windows node's current Tailscale IPv4 address is accepted. Windows sends a fixed start request after its listener is ready. The Mac uses its own port and read-ahead settings, connects only to the requester and keeps saved computer choices intact. A busy Mac keeps its existing session. Disconnect sends a release on the same control connection. If that connection is lost the Mac keeps its bridge running to avoid interrupting playback, so disconnect it locally when idle. The original UDP protocol is unchanged.

## Connect when the decks are idle

1. Follow the [Windows prerequisites](../README.md#the-rekordbox-computer) for TAP-Windows6 and sign in to Tailscale. Stop any batch-launched bridge first.
2. Run `& $tray` without the demo flag. Select the Mac and approve the Python launcher prompt under the same Windows account. Declining returns to Disconnected. If you cancel while elevation is pending, Windows may still require you to dismiss its prompt.
3. Wait for **Connected**. If the Mac is older or remote start is unavailable, the PC stays ready for that Mac to connect manually. **Listen only** allows any eligible decks Mac to initiate as before. Open or restart rekordbox in EXPORT mode and click LINK when available.
4. **Linked** means the bridge recently heard both a deck and local rekordbox. Verify the Mac side can actually browse the Windows library. If missing, check Activity, rekordbox firewall permissions and whether Windows has reserved UDP 50111 with `netsh int ipv4 show excludedportrange protocol=udp`.
5. Choose **Disconnect** and wait for Disconnected. Check that the owned Python process exited and the temporary rule is gone with `Get-NetFirewallRule -DisplayName 'ProLink Bridge' -ErrorAction SilentlyContinue`. Reconnect to verify TAP can reopen. Quit while connected and repeat the cleanup checks. Relaunch and test declining UAC. Compare with [the batch launcher](../start-rekordbox-side.bat) sequentially.

Left-click the tray icon for **General**. Right-click for quick actions. Closing the window returns to the tray. Use **Copy PC address** to share the Windows Tailscale address with the decks Mac. General lists devices while their announcements are current. Speed combines incoming and outgoing frame bytes between samples. Transfer totals cover the lifetime of the worker, including reconnects.

Use **Appearance** to cycle through System, Light and Dark. Appearance and notification changes save immediately. Demo keeps both in memory. **Ctrl+Tab** switches between General and Activity. **Ctrl+F** filters Activity. **Copy All** copies all retained entries, including local addresses and device names, regardless of the filter. Only the latest 300 entries are kept in memory.

## How it works

The .NET 10 WinForms tray and WPF settings window run as the signed-in user. A single session owns an elevated `pyw -3 -I prolink_bridge.py rekordbox --tray <session>` launcher. The build copies the Python file beside the executable, so rebuild after changing the bridge. Only run a trusted checkout and build. Before redistribution, install the worker and interpreter in administrator-protected paths and sign the distribution.

The UI creates a current-user-only named pipe with a fresh random name. Python opens it for writing only and sends newline-delimited JSON logs, errors and snapshots. The pipe accepts no commands. Closing the reader signals cancellation or UI loss. The next heartbeat detects it, the polling loop returns and the adapter closes in finally. Startup operations and cleanup can take longer than a heartbeat. The UI waits for the launcher to exit before allowing another connection. A frozen external command can delay shutdown. There is no force-kill fallback.

## Offline tests

```powershell
py -3 -m unittest
dotnet run --project windows/Tests -c Release -- --ui
```

The console test runner checks controller transitions, simulated UAC refusal and real non-elevated pyw launches with a fake adapter and tunnel. The optional --ui flag opens the native window briefly and exercises the demo menu, settings, filter and quit path. Add --render to save light, dark and activity PNG previews in the test output directory. Neither test performs live network setup. Use the [hardware checklist](../docs/test-checklist.md) for follow-up.
