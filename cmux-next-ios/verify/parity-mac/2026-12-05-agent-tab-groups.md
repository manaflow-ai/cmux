# The tabs an agent opens stand in one tab group per agent and pane

- Section: Tabs
- Mac sends: `create-tab-group` / `add-tabs-to-group` (and `update-tab-group` for its symbol) when an agent's run opens a browser tab; the group is ordinary tab-group state in the daemon
- Phone: the group shows as any tab group (its name, gray color and tabs, `TabGroupPage`); the phone makes no agent group itself, because an agent's tabs are opened on the Mac
- State: works
- Notes: Lawrence, 2026-12-04: "marking agent tabs in a group in a pane would be HUGE". Setting `tabs.agentTabGroups` (on by default). A page whose renderer hangs is a Mac browser state; the phone has no browser pages, so the hung-page way out is Mac-only.
