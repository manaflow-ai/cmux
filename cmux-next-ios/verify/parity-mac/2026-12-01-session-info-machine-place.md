# Session Info's machine row picks Local, AutoCloud or Cloud, with the move's state and the Cloud machine's card

- Section: Agent chats
- Mac sends: `pane.tabState` `place` (`modes`, `blocked`, `move`); picks run the app's `chatPlace.set`, `chatMove.cancel`, `chatMove.retry`
- Phone: missing: the phone's chat info has no place picker yet; the same daemon move (`_acpmux/auto_session/set`) is what it would call
- State: missing
- Notes: cmux Session Info machine place, on by default (Leo, 2026-12-01: "this is not an experiment. dont do off by default")
