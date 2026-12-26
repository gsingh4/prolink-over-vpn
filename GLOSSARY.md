# ProLink Bridge

What the app and the bridge call things, so that code, tests and wording agree.

## Language

**Connection**:
The time from pressing Connect until the bridge ends, whether by Disconnect, a cancelled password or a failure. It keeps the settings it was started with, and a short dropout doesn't end it.
_Avoid_: Session

**Choices**:
What the user has picked in Settings for the next connection. Changing them doesn't affect the current one.
_Avoid_: Current settings

**Link**:
The way to one other computer during a connection, whether or not it answers. The decks side has one for each rekordbox computer, so usually one. The rekordbox side always has one.
