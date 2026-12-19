# Teams & Multiplayer Collaboration (Isolated Opt-In Module, v2 Primary Sidebar)

Status: opt-in, off by default (`labs.teamsCollab = false`, `labs.teamsCollabStyle = "off"`), enabled and customized via `⌘⇧P → Teams & Channels…` (Off + Integrated Sidebar / Compact Sidebar / Quiet Channels), isolated for one-step removal.

## Architecture

- **Command Palette option picker (`⌘⇧P → Teams & Channels…`):**
  - Always searchable even while `Off` (`CollabPaletteProvider`), pushing a native radio submenu listing `Off` (default) and integrated sidebar variants only (`Integrated Sidebar`, `Compact Sidebar`, `Quiet Channels`) — no standalone 3-column page.
  - Shows a radio indicator (`circle.inset.filled` vs `circle`) and active checkmark (`✓`) on the current choice; supports keyboard/mouse navigation, Escape cancel with zero side effects while Off, atomic persistence across restart in `cmux-next.json`, and preservation of existing explicit `labs.teamsCollab = true` and `labs.teamsCollabURL` choices.
- **Primary sidebar integration (zero second rail, footer untouched):**
  - When `Off` (default), zero extra views mount (`SidebarView.headerAccessory` is hidden with height `0`), zero sidebar rows are prepended, Dock unread addition is `0`, and zero network requests or WebSockets run.
  - When enabled (`Integrated Sidebar`, `Compact Sidebar`, or `Quiet Channels`), `CollabSidebarTeamHeaderView` mounts directly under the sidebar titlebar row (leaving the sidebar footer / Spaces bar / Search button untouched for the separate plus-menu owner), and `CollabSidebarProjection` prepends one compact native tree of **Project Channels** into cmux's primary `SidebarListView` directly above private local workspaces.
  - Expanding a Project Channel reveals nested **Threads** and **Multiple Linked Shared Remote Workspaces**.
  - Clicking a **Project Channel** or **Thread** opens the single-stage `CollabChannelStageView` in the main content area with that channel's own isolated **Chief context** (`CollabChannelChiefBarView`) and timeline/composer.
  - Clicking a **Linked Remote Workspace** opens that workspace's existing cmux panes (`showWorkspace`).
  - Private local workspaces, Spaces, keyboard navigation, drag-and-drop, Dock unread badge, unread counts, and quiet presence remain preserved.
- **Module boundary:** All collaboration models, `/v1/collab` HTTP + WebSocket Section 9 & legacy v1 clients, privacy guard, observable store, `⌘⇧P` picker provider, primary-sidebar projection, Team Switcher header, and Channel/Chief stage live inside `Packages/macOS/CmuxNext/Sources/CmuxNextCollab/`.
- **Strict privacy & security:** Only explicitly shared remote workspaces are visible or linkable. Local workspaces stay private on this Mac, cannot be shared via `/v1/collab`, and never leak terminal I/O, filesystem paths, env vars, or secrets.

## One-Step Removal Checklist

1. Keep `labs.teamsCollab` default `false` and `labs.teamsCollabStyle` default `"off"` (already off by default).
2. Remove the isolated targets and files:
   - `Packages/macOS/CmuxNext/Sources/CmuxNextCollab/`
   - `Packages/macOS/CmuxNext/Tests/CmuxNextCollabTests/`
   - `Packages/macOS/CmuxNext/Tests/CmuxNextCollabLiveRouterTests/`
   - `plans/cmux-next/teams-collab.md`
   - `plans/cmux-next/sidebar-owner/2026-12-18-teams-primary-sidebar.md`
   - `cmux-next-ios/verify/parity-mac/2026-12-18-teams-collab.md`
3. Remove the thin app/sidebar hook lines in:
   - `Packages/macOS/CmuxNext/Package.swift` (remove `CmuxNextCollab`, `CmuxNextCollabTests`, `CmuxNextCollabLiveRouterTests` and `CmuxNextApp` dependency)
   - `plans/cmux-next/architecture-layers.json` (remove `"CmuxNextCollab"`)
   - `schemas/surface-materials/surface-materials.json` (remove `"CmuxNextCollab/Views/CollabShareSheetView.swift"`)
   - `Packages/macOS/CmuxNext/Sources/CmuxNextApp/RemoteView/RemoteViewDebugMethods.swift` (remove `CollabPageTab`, `collabHost`, `attachCollabSidebar`, `CollabHost` registration, `extraProviders.append`)
   - `Packages/macOS/CmuxNext/Sources/CmuxNextApp/SidebarRows.swift`
   - `Packages/macOS/CmuxNext/Sources/CmuxNextApp/SidebarBridge.swift`
   - `Packages/macOS/CmuxNext/Sources/CmuxNextApp/SidebarBridge+Sections.swift`
   - `Packages/macOS/CmuxNext/Sources/CmuxNextApp/SidebarBridge+Intents.swift`
   - `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Windows/WindowController+Sidebar.swift`
   - `Packages/macOS/CmuxNext/Sources/CmuxNextApp/Notifications/NotificationCenterService+Lookup.swift`
   - Optional revert of generic opt-in sidebar properties in `CmuxNextSidebar` (`SidebarHeaderAccessorySlot.swift`, `GroupHeaderChannelLook.swift`, `SidebarGroup.swift`, `SidebarItemInfo.swift`, `SidebarItemListRowView.swift`, `SidebarGroupKeys.swift`, `SidebarListView+Mouse.swift`, `SidebarListView+Reuse.swift`, `SidebarListView+GroupLines.swift`, `SidebarListView+Layout.swift`, `SidebarListView+Drag.swift`, `GroupHeaderRowView.swift`, `GroupHeaderRowView+Content.swift`, `SidebarView.swift`).
4. Remove `labs.teamsCollab`, `labs.teamsCollabStyle`, and `labs.teamsCollabURL` from `schemas/settings/source/labs.json`, `schemas/settings/source/agent-policy/labs.teamsCollab*.json`, `schemas/settings/published-keys.txt`, `schemas/settings/settings-schema.json`, and `CmuxNextSettings/Localizable.xcstrings.d/settings.{labs.teamsCollab,choice.teamsCollab}*.xcstrings`.
