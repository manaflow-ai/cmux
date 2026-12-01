# Cloud Team: the team new Cloud machines and chats are created for (`cloud.activeTeam`)

- Section: Cloud
- Mac sends: the Cloud relay's token and the create's team are the team the setting names (Rust `identity::cloud_team`); `personal`, the default, keeps the install's own team. Switch Active Team (the account menu, the palette, Settings > Accounts), `cmux settings set cloud.activeTeam <team>` and MCP all write the one setting
- Phone: creates and lists Cloud machines with the phone's own token, in its own team; it does not read the Mac's setting
- State: missing
- Notes: first-time user walkthrough 2026-12-01 (a person on two teams could only create for their personal team). The phone's lifecycle calls are its own (`CloudMachines.swift`); it gets the setting when they move onto the shared Rust path.
