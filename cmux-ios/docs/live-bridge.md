# CmuxLiveBridge: the one adapter onto the data plane

`LiveBridge/` is its own package and the only code in `cmux-ios/` that may import the existing
data plane (`cmux-next-ios/CmuxMobileKit`: sign-in, the link to the Macs, sync). It implements the
ports of `CmuxDomain` over it. Nothing of the old code appears in its public API, so a piece of
the data plane can be replaced here without touching a screen.

```mermaid
flowchart LR
    subgraph New["cmux-ios/Modules"]
        Ports(["CmuxDomain ports"])
    end
    subgraph Bridge["cmux-ios/LiveBridge"]
        Env["LiveAppEnvironment<br/>one AccountScope per account"]
        Session["LiveSession"]
        MacsD["LiveMacDirectory"]
        WS["LiveWorkspaces<br/>WorkspaceMapping"]
        Chiefs["LiveChiefs"]
        List["LiveList<br/>a live array as pages + changes"]
        Track["Tracking / Watch<br/>observation → async streams"]
        Words["UserFacingWords<br/>old errors → plain words"]
    end
    subgraph Old["existing data plane"]
        Auth["sign-in model"]
        Coord["live coordinator<br/>(per account)"]
        Link["Mac link (Rust)"]
    end
    Env --> Session & MacsD & WS & Chiefs
    Session & MacsD & WS & Chiefs -. implement .-> Ports
    WS & Chiefs --> List --> Track
    Session --> Auth
    MacsD & WS & Chiefs --> Coord --> Link
    Session & MacsD & WS & Chiefs --> Words
```

## Tab content

A second target in the same package, `CmuxLiveTabContent`, gives the workspace screen what a tab
shows. It implements the feature's `TabContentProvider` seam over the existing terminal renderer,
so the shell and the features still never import the old code: the app target passes the provider
in. Kinds it does not show yet fall through to the stand-in that says so.

```mermaid
flowchart LR
    Screen["WorkspaceScreen<br/>(CmuxWorkspacesFeature)"] --> Seam(["TabContentProvider"])
    Seam --> Live["LiveTabContent<br/>picks by tab kind"]
    Live --> Term["terminal page, card,<br/>key bar"]
    Live --> Pending["stand-in<br/>(browser, agent chat)"]
    Term --> Access["TabContentAccess<br/>tab id → old terminal session"]
    Access --> Old[("existing terminal renderer<br/>and Mac link")]
```

## What each piece does

| File | Job |
| --- | --- |
| `LiveEnvironment` | Builds the session; when an account signs in, starts the old coordinator for it and makes a `LiveAccount` (the ports of that account). `LiveAppEnvironment` exposes that as `AppEnvironment`. |
| `LiveSession` | `SessionService` over the sign-in model: methods offered, email code, teams, sign-out. |
| `LiveMacDirectory` | The account's Macs with each link state mapped to `MacLink`. |
| `LiveWorkspaces`, `WorkspaceMapping` | Old workspace models → `Workspace`; ids are `macID/key`, because keys repeat across Macs. |
| `LiveChiefs` | The Mac's Chiefs and the open Cloud Chief → `Chief`. |
| `LiveList` | The old layer holds whole arrays. `LiveList` serves them as cursor pages and turns each array change into `ListChange`s, so screens page and stay windowed whatever the source does. |
| `Tracking`, `Watch` | Turn observation of old models into async streams, with a bounded wait for the first answer. |
| `UserFacingWords` | Every old error becomes a `UserFacingError` in plain words. No status code reaches a screen. |

## Known limits (from the data plane, not the ports)

- Chiefs cover the focused Mac and the open Cloud Chief; others have a name but no preview.
- Deleting a Chief is not available; rename and mute work for the Mac's own Chief.
- Creating a workspace returns when the Mac lists it.
- Push registration, terminal sizing peers and screen sharing are not started by this adapter yet.

## Dev sign-in

A tagged Debug build signs in from launch environment variables (`…_STACK_EMAIL`,
`…_STACK_PASSWORD`), prefixed `SIMCTL_CHILD_` for a simulator or `DEVICECTL_CHILD_` for a phone.
Later launches restore from the keychain. A tagged build sees only Macs running the same tag.
