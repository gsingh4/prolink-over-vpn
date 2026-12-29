# Prototype: answering the decks' database questions

Throwaway code on `prototype/database-ahead`. It isn't for `main`.

**Question:** can the bridge answer the decks' database questions itself, and how much sooner does a track load and artwork show?

**Answer so far:** yes against a recording of an XDJ-XZ, on a pretend link with an 18 ms trip each way. Not tried with real rekordbox or real decks.

| | Now | Ahead |
|---|---|---|
| Database part of a load, 10 Mbit/s upload | 0.97–1.54 s | 0.24–0.62 s |
| The same, 2 Mbit/s | 1.02–1.62 s | 0.27–0.68 s |
| Waiting for 207 pictures while browsing, 10 Mbit/s | 11.7 s | 3.1 s |
| The same, 2 Mbit/s | 12.9 s | 3.4 s |
| Sent over the link while browsing | 585 KB | 857 KB |

The first load after connecting is as slow as now, because there is nothing to learn from yet. Every answer that reached the deck was the same as in the recording, also with 1% of packets lost.

## How it works

- Each load asks the same questions about another track. The bridge remembers them, and asks them all at once when the next load starts. Those answers are kept for 10 seconds at most, so that edited cues and beat grids show up.
- A list of tracks says which artwork goes with each. The bridge asks for three at a time, before the deck does, and keeps them until it stops. New artwork in rekordbox doesn't show until then.
- This is over TCP, so the bridge ends the deck's connection itself, and rekordbox's too. That is most of the code, and most of the risk.

## What the recording says about rekordbox

The deck often sends a question before the last one is answered, up to four at once. rekordbox answered them in order. The prototype sends up to about 16 at once on a connection, which is more than the recording shows.

## Still unknown

- Whether rekordbox answers that many at once, and correctly.
- What a deck does when the bridge stops. Both ends then disagree about their connection, so it has to connect again. It may need LINK or a restart.
- Questions that rekordbox never answers. The bridge has no time limit for its own, so a deck would wait.
- Whether CDJ-3000s and others ask in the same way.

## Running it

Replay, with a recording at `PROLINK_RECORDING`:

    swift test --package-path app --filter PrototypeDatabaseTests

With real decks, after `./app/build.sh` on the Mac by the decks. The other computer needs no change:

    sudo env PROLINK_PROTOTYPE_DATABASE=1 "app/dist/ProLink Bridge.app/Contents/MacOS/prolink-bridge" decks --to NAME --dhcp auto --read-ahead

It logs how many questions it answered. Restart the decks' LINK after starting it, because it leaves connections alone that were there before.
