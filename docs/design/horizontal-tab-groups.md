# Tab groups on the horizontal tab bar (user groups and agent groups)

Status: draft design, no code yet. Branch `lane/agent-tab-groups`, base `origin/main` 5e63c02b955.

## Leo's words (verbatim, from the leo-asks log)

- ask-19154153e8, 2026-11-30T01:32:44Z: "oh. you cant group horizontal tabs. this seems like a miss. we can just do this"
- Follow-up relayed by claude-sr2-coord, Leo 01:4xZ on 2026-11-30 (ask id not recorded here): "ok dont do of by default here we can just... think about how much logic we can just reuse from the sidebar of workspaces"
- ask-2c49067dbe, 2026-11-30T01:06:10Z: "also for computer use do we do tab groups or anything? it's very hard to tell which tabs agents are actively looking at/dealt with stuff in"

Leo's later message says tab groups ship on (no default-off flag), built on the sidebar's workspace group logic.

## What exists today (verified on origin/main 5e63c02b955)

Horizontal tab bar lives in the vendored Bonsplit package, `vendor/bonsplit` (submodule pinned at 58b73fde506e):
- `vendor/bonsplit/Sources/Bonsplit/Public/Types/Tab.swift`: `Tab` value (id, title, kind, isPinned, presence, ...). No group field.
- `vendor/bonsplit/Sources/Bonsplit/Internal/Views/TabItemView.swift:1439-1700`: `TabContextMenuBuilder.makeMenu`. Items: pin, close, close-to-left/right, move to new workspace, move to pane. No "Add Tabs to New Group", no "New Tab to the Right" grouping.
- `vendor/bonsplit/Sources/Bonsplit/Internal/Views/TabBarView.swift:761`: `TabContextMenuState` (the menu's enable/disable inputs). No group state.
- `vendor/bonsplit/Sources/Bonsplit/Internal/Views/TabContextMenuPresenter.swift`: the NSMenu presenter.

Sidebar workspace groups live in the cmux app, not in Bonsplit:
- `Packages/macOS/CmuxWorkspaces/Sources/CmuxWorkspaces/Values/WorkspaceGroup.swift:16`: the model. Fields: id, name, isCollapsed, isPinned, anchor, customColor, iconSymbol, externalID. Membership lives on `Workspace.groupId`.
- `Sources/TabManager.swift:2318` `createWorkspaceGroup`, `:2398` `addWorkspaceToGroup`, `:2457` `setWorkspaceGroupCollapsed`, `:2483` `setWorkspaceGroupColor`, `:2497` `moveWorkspaceGroup`, plus remove/ungroup.
- `Sources/VerticalTabsSidebar+WorkspaceGroups.swift:413` `makeWorkspaceGroupHeaderActions` (header actions), `Sources/TabItemView+WorkspaceGroups.swift:5` `workspaceGroupContextMenuSection` (the "New Group" / "Move to Group" menu section), `Sources/SidebarWorkspaceGroupHeaderView.swift`, `Sources/SidebarWorkspaceGroupDialogs.swift`.
- `Sources/Sidebar/SidebarState.swift` and `Sources/Sidebar/AppKitList/*` hold the collapse and row state.

## Design

1. Model: reuse `WorkspaceGroup` for the group identity, name, color, collapse and pin state. A tab group is a `WorkspaceGroup`-shaped record scoped to one Bonsplit pane. Membership lives on the tab (`groupId` on the tab's record), mirroring `Workspace.groupId`.
2. Bonsplit (vendor PR, `manaflow-ai/bonsplit`): add `groupId: UUID?` to the tab record, add `New Tab to the Right` / `Add Tabs to New Group` / `Add Tabs to Group...` items to `TabContextMenuBuilder.makeMenu`, add group header rendering to the tab bar, and a collapse action that hides member tabs.
3. cmux app (this repo): `TabManager` gets the tab-group calls, mirroring the workspace calls at `TabManager.swift:2318-2497`. Context-menu wiring goes next to `TabItemView+WorkspaceGroups.swift`.
4. Agent tab groups: when an agent opens a browser tab (`cmux browser ... --agent NAME`), its tab is placed in a group named for the agent. Live tab (the one the agent is acting on now) gets a live marker. A tab the agent is done with gets a done marker. The group collapses when the session ends. The `--agent` open path is not yet traced; this is the first thing to verify.
5. Logic goes in Swift, following the sidebar it reuses. The rulebook says new logic goes in Rust. This is a conflict to settle before code lands. This design follows the reuse ask, so the group logic is Swift, and the PR body flags it.

## Not verified yet (premises)

- P1: Bonsplit's pane tab model is what the horizontal bar renders. Checked by reading `TabBarView.swift` and `TabItemView.swift`; the render path is not traced end to end.
- P2: The `--agent` browser open path puts an agent id on the tab. Not checked. Settle with `rg -n "agent" CLI/Commands/SurfaceCommands.swift` and the browser open handler in Sources.
- P3: A Mac build of the vendored Bonsplit change. Needs `cmux-ci compile-check --ref SHA --app` (Linux pool) and a fleet Mac GUI run for the screenshot and video.

## Test plan

- Offline: unit tests for the group model and membership (Swift package tests where possible).
- Live: `cmux app try` on a fleet Mac, a long agent session, screenshot of the three menu items and the live/done markers.
- Duress: chat-sim with a long session, number of tabs and groups per window, recorded in the PR body as `Duress:`.

## Open decisions (agents decide; recorded here so the PR shows them)

- Group storage: on the tab record (chosen) versus a separate table keyed by pane. The tab-record choice keeps group membership with the tab through pane moves.
- Ship default-on, per Leo's later message. No flag.
