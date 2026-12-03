# CmuxWorkspacesFeature: the Workspaces tab

The second tab: every workspace on the account's Macs, the ones that need the person first.

```mermaid
flowchart TD
    Screen["WorkspacesScreen<br/>title + 'N need you', bar items, search,<br/>which state to draw"]
    Toolbar["WorkspacesToolbar<br/>filter menu, New Workspace"]
    States["WorkspacesStates<br/>skeleton, failure, Connect your Mac, empty"]
    ListView["WorkspacesListView<br/>PagedList"]
    Plan["WorkspacesPlan<br/>rows in repository order → sections"]
    Heads["WorkspacesHeaders<br/>section titles, group and folder heads,<br/>fold line for a not-connected Mac"]
    Row["WorkspaceRow<br/>mark, icon, name, time,<br/>WorkspaceStatusLine"]
    Menu["WorkspaceMenu / WorkspacesActions<br/>rename, color, icon, pin, group, close"]
    Feed["PagedFeed&lt;Workspace&gt;"]
    Repo(["WorkspaceRepository"])
    Macs(["MacDirectory"])

    Screen --> Toolbar & States & ListView
    ListView --> Plan --> Heads
    ListView --> Row --> Menu
    ListView --> Feed --> Repo
    Menu --> Repo
    Toolbar --> Repo
    Screen --> Macs
```

## How sections work on a paged list

A paged list cannot sort or group rows it has not loaded. So the order is a contract on the port:
`WorkspaceRepository.list(_:)` serves needs-you rows, then pinned, then the rest (each group's
rows together), then each not-connected Mac's last known rows, and reports a row changing place
as a move. `WorkspacesPlan` only cuts that order into sections as pages arrive. Sections are
therefore right from the first page and stay right at any length.

```mermaid
flowchart LR
    A["page 1<br/>needs you ×3, pinned ×2, …"] --> P["WorkspacesPlan"]
    B["page 2<br/>… the rest …"] --> P
    C["last page<br/>… offline Mac's rows"] --> P
    P --> S1["Needs You"] & S2["Pinned"] & S3["Workspaces / Recent"] & S4["MacBook Pro · Last seen 2h ago"]
```

## Rules

- **A menu lists only what the Mac allows.** A row shows the actions in `Workspace.actions`; the
  New Workspace menu shows what `capabilities(on:)` returns.
- **Why the list is empty decides what it says**: no Mac at all, no Mac connected, or no
  workspaces. Loading never shows "empty".
- **A new query is a new list.** Changing the Mac filter or the search rebuilds the feed, with its
  own pages, window and scroll position.
- **Opening a workspace** calls the shell's `open` closure; the workspace screen (the Safari-style
  tab grid on `CmuxTabsKit`) lives in `Detail/` behind the `WorkspaceTabs` port.
