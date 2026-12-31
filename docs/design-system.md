# ProLink Bridge design system

A small set of rules for the menu bar app. It uses standard macOS controls,
fonts and colours wherever one exists, and adds only what macOS doesn't have: a
way to show the state of the link.

The images are drawn by the app's own views. After changing one, refresh them:

```bash
swift run --package-path app ProLinkBridge --render-gallery docs
```

## Status

![Every status, light](status-light.png)
![Every status, dark](status-dark.png)

Every situation has one of four tones. The glyph shows two decks, and its shape
changes with the tone, so it works in the one-colour menu bar and without colour
vision.

| Tone | Glyph | Colour | Use when |
| --- | --- | --- | --- |
| `idle` | Two rings | Secondary | Nothing is running. |
| `working` | One record, one ring | Accent | It's under way, or waiting for an ordinary next step such as opening rekordbox. |
| `ready` | Two records, joined | Green | Everything is linked. |
| `attention` | Rings split by an exclamation mark | Orange | It won't work until the user fixes something. |

Waiting is not a fault. Decks that are off are `working`; decks that need a
restart are `attention`.

A track that won't load is `attention` even though everything is linked. It
clears when rekordbox finds that player's next track, or after a minute.

A dropped connection is `attention` too, even though it comes back by itself. Music
that isn't fully loaded may stop, so the DJ has to know.

## Tokens

Defined in [Design.swift](../app/Sources/ProLinkBridge/Design.swift). Views use
these, not literal values.

| Token | Value | Use for |
| --- | --- | --- |
| `Space.tight` | 2 | A title and its detail |
| `Space.small` | 6 | Inside a component |
| `Space.medium` | 12 | Between parts of a component |
| `Space.large` | 20 | Window margins |
| `Size.menuGlyph` | 18 | The menu bar icon |
| `Size.statusGlyph` | 36 | The glyph in a summary |
| `Size.menuComputers` | 6 | Computers in the menu before the rest move to a submenu |
| `Font.statusTitle` | Headline | What is happening |
| `Font.statusDetail` | Callout | What to do about it |
| `Font.log` | Caption, monospaced | Activity |
| `Space.betweenForms` | -30 | Forms stacked as if they were one |
| `Size.chart…` | 48, 6 | Heights in the link history: lines, strip |
| `Font.chart` | Caption | Text in the link history |
| `LinkHealth.color` | Muted green, yellow and red | The link history only |
| `Tone.color` | System colours | The status glyph only |

## Components

| Component | Use for | Notes |
| --- | --- | --- |
| `LinkGlyph` | Menu bar and app icon | Template image; carries a VoiceOver description. |
| `StatusGlyph` | The glyph in colour | Always beside text. |
| `StatusSummary` | The current state | The only place status is explained. Read by VoiceOver as one item. |
| `MenuHeader` | First item in the menu | A `StatusSummary` aligned with the menu's text. |
| `DeviceList` | Decks and rekordbox that have joined | Name and address. |
| `LinkDetails` | Route, speed, delay and loss, or a row for each of several computers | Plain facts, never a warning. Hidden until the computers are connected. |
| `LinkHistoryView` | Networking: speed and delay over the last five minutes | Speed is solid, in the colour of the link's health, never of a low speed. Delay is dashed, and always `Color.chartDelay`. The strip is taller where it's worse, so it reads without colour. Stays after disconnecting. A tooltip beside the pointer has the time and the numbers; the title never changes. |
| `PlayerRow` | What a player has loaded | Playing or paused, track, how much is here when loading ahead, and tempo. Read by VoiceOver as one item. |
| `ConnectButton` | The main action | Connect, Cancel or Disconnect. Return triggers Connect. |

## Menu

- On the Mac wired to the decks, each online computer is its own Connect, the last one
  used first. With a second rekordbox computer, the first row is both. A row connects to
  exactly the computers it names. Connecting to one leaves the saved two as they are.
- After six rows, the rest move to **More Computers**. Settings can leave computers out.
- While connected, **Disconnect** replaces the list, so nobody switches computers and
  stops the music by accident.
- The row for both computers needs both to be online and shown, like any other row.
- If there's nothing to list, say why in its place.
- The Mac that runs rekordbox has no computer to choose, so it has a plain **Connect**.

## Settings window

![Settings, light](settings-light.png)
![Settings, dark](settings-dark.png)
![Set, light](set-light.png)
![Set, dark](set-dark.png)
![Prepare, light](prepare-light.png)
![Prepare, dark](prepare-dark.png)

- **General** has the status and main action first, then the link history, then the choices. Hide
  choices that don't apply: only the Mac wired to the decks picks a computer.
  Anything experimental is off by default, and says so underneath. So does
  anything that makes this Mac less strict, such as connecting without a password.
- **Set** is what's playing, then the tracklists, newest first. The menu lists
  the players too, but without the tempo, which changes all the time.
- **Prepare** fetches a playlist before a set. It says what to do next, like the
  status summary, and shows a progress bar only while tracks are arriving.
- **Activity** is the full log, for working out a problem.
- Changes save at once. If the link is running, say that it needs reconnecting.

## Words

All status text is in [Status.swift](../app/Sources/BridgeKit/Status.swift).

- **Title:** the state, or the one thing to do, in a few words. "Plug in the
  decks", not "Error: no active interface".
- **Detail:** one or two short sentences saying how.
- Name the actual device or computer: "Restart XDJ-XZ".
- Show one problem at a time, the most important first.
- Say "decks", "the other computer" and "Ethernet port". Keep tunnels, DHCP and
  interfaces to Activity.

When the bridge gains a problem code, add its words there. The app doesn't
compile until every code has some.
