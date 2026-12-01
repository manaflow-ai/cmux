# Linked surfaces update themselves (surface-versions: each shown surface's store version, pushed on change)

- Section: Connection
- Mac sends: hostd's `surface-versions` channel (capability `surface-versions-v1`): `{"v":[["c:<id>","<epoch>",<seq>],...]}`, on change for shown surfaces (at most one per surface per 250 ms, 1024 B/s) and every 5 s for the list, pinned chats and the 32 most recently active others
- Phone: the phone itself (this is the phone's side of the Mac link); an open chat behind the Mac re-attaches from its last record, the chat list follows from its cursor (`AcpmuxHub+Freshness.swift`, rules in Rust `surface_freshness`)
- State: partial
- Notes: behind `cmuxMobile.settings.surfaceFreshness` (off until Leo tries it on his phone); chats and the chat list only, terminals keep their own `daemon` stream; no on-screen live/saved badge yet. Off-screen catch-up covers at most 32 recent chats plus shown ones (Rust `BACKGROUND_CHATS`).
