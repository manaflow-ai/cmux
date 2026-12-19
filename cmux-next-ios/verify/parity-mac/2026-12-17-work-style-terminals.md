# Work style: Terminals across workspace creation and empty-workspace entrypoints

- Section: Workspaces
- Mac sends: daemon `create-terminal` (via `create-terminal-workspace-v1` or `create-workspace` + `create-terminal`) instead of `new-conversation-tab` when `tabs.newTabTemplate` is `"terminal"`
- Phone: not yet implemented on iPhone
- State: missing
- Notes: Follow-up to cmux#86080 (macOS GUI workspace creation entrypoints, empty-workspace Cmd-T, and empty-workspace repair now share `WorkspaceSpawn` / `WorkspaceSpawner` work-style helpers); iPhone does not yet read `tabs.newTabTemplate` when creating workspaces.
