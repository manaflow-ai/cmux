# A message sent mid-turn steers Antigravity, OpenCode and Gemini CLI chats (Send now, not Stop & send)

- Section: Agent chat
- Mac sends: nothing new; acpmux now steers these agents (`steering: true` in the summary, `hub/steer_handover.rs`), so the same `session/prompt` steer and `_acpmux/queue_edit` ops apply
- Phone: sending while a turn runs (the composer's steer), a queued prompt's Send now
- State: partial
- Notes: the decision is the daemon's, so the phone's sends take it unchanged; not verified on a phone yet (verified on the Mac with a live Antigravity Gemini 4 Neon chat)
