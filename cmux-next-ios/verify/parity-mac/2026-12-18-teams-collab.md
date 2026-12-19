# Teams & Multiplayer Collaboration (off by default, `labs.teamsCollab`)

- Section: Cloud & Collaboration
- Mac sends: HTTPS `/v1/collab/*` and WebSocket `/v1/collab/workspaces/{id}/channels/{cid}/ws` (zero traffic when `labs.teamsCollab` is false)
- Phone: not built yet (Mac client isolated in `CmuxNextCollab` behind off-by-default `labs.teamsCollab` flag)
- State: missing
- Notes: Isolated, removable native macOS client matching `/v1/collab` contract; kept off by default with zero network traffic until opted in. iPhone parity follows once the experimental feature graduates from Labs.
