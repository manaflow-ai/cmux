# A sleeping workspace says so on its sidebar row

- Section: Workspaces
- Mac sends: nothing; it reads `run_state` (`running`, `asleep`, `waking`, `failed`) of `list-workspaces`
- Phone: none yet; its workspace list ignores the field
- State: missing
- Notes: Only a server that can put a whole workspace to sleep sends the field, and the bundled daemon does not. The phone can read the same field in `DaemonTree`.
