# Send while the Mac is away: a chat prompt typed on the phone is held, encrypted, by our server and delivered when the Mac is back

- Section: Agent chat
- Mac sends: none. The Mac is where the prompt goes: hostd drains its mailbox (`mailbox-send-v1`, PROTOCOL.md "Store and forward") and applies each `send` once, in the phone's order
- Phone: the chat composer's Send with the link down; the prompt shows as waiting for the Mac, then sent once the Mac's signed outcome comes back
- State: partial
- Notes: the outbox logic is Rust (`cmux-composer-send` `PromptOutbox::next_handoff`, `held_settled`), off until the app calls `set_mailbox(true)`; the app's path is `PromptMailbox` and `AcpmuxSessionSource+HeldPrompts` behind Settings > Composer > Send While Mac Is Away (off by default until tried on a real phone). Limits: text only; Stop on a held message cannot pull the server's copy back yet. The Mac app needs no change: its own composer talks to its own acpmux. Design: `cmux-next-ios/verify/send-via-server.md`
