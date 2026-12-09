# Cloud Space: a space's computer is cmux Cloud with an environment; each new workspace needs its own new machine

- Section: Spaces
- Mac sends: daemon `update-profile {defaults: {cwd?, env?, computer: {kind: "cloud", environment, label}}}`; reads `cloud.environment.list` through the cmux Cloud app
- Phone: none
- State: missing
- Notes: The Mac's Create a Space page picks the environment. The record is in the daemon's profile, so the phone reads the same space. New Workspace in a Cloud Space is refused on the Mac too until a workspace can attach to a new Cloud machine. Follow-up: the phone shows the space's computer and refuses New Workspace with the same reason.
