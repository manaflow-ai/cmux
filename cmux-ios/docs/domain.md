# CmuxDomain: entities and ports

`CmuxDomain` is what the app talks about (an account, a Mac, a Chief, a workspace) and the
questions it may ask about them (the ports). It imports Foundation and Observation only: no
SwiftUI, no networking, no storage. Everything else in the app is either above it (screens that
call the ports) or beside it (something that answers them).

```mermaid
flowchart LR
    subgraph Screens
        W[WelcomeScreen]
        C[ChiefsScreen]
        K[WorkspacesScreen]
        S[SettingsScreen]
    end
    subgraph CmuxDomain
        SS([SessionService])
        CR([ChiefRepository])
        WR([WorkspaceRepository])
        MD([MacDirectory])
        PR([PagedRepository])
        ENV[AppEnvironment<br/>AccountScope]
    end
    subgraph Answers
        F[CmuxFixtures<br/>in memory]
        L[CmuxLiveBridge<br/>live]
    end
    W --> SS
    C --> CR
    K --> WR & MD
    S --> SS & MD
    CR -. refines .-> PR
    WR -. hands out .-> PR
    F & L -. implement .-> SS & CR & WR & MD
    ENV --- SS
```

## The ports

| Port | Answers | Used by |
| --- | --- | --- |
| `SessionService` | Who is signed in, how to sign in and out, the teams. | Welcome, Settings, the shell's gate |
| `MacDirectory` | The account's Macs and the phone's link to each (`MacLink`). | Workspaces, Settings |
| `ChiefRepository` | The Chiefs, paged, newest activity first; create, rename, mute, delete. | Chiefs |
| `WorkspaceRepository` | A paged list per `WorkspaceQuery`; create, rename, close; the needs-you count. | Workspaces, the tab badge |
| `PagedRepository<Item>` | One page after a cursor, a stream of changes, a cached first page. | Every list, through `PagedFeed` |

## One account, one scope

```mermaid
sequenceDiagram
    participant Root as AppRoot
    participant Env as AppEnvironment
    participant Scope as AccountScope
    Root->>Env: session.state
    Env-->>Root: .signedIn(account A)
    Root->>Env: scope
    Env-->>Root: AccountScope(A): macs, chiefs, workspaces
    Note over Root: tabs built with .id(A)
    Root->>Env: session.state
    Env-->>Root: .signedIn(account B)
    Root->>Env: scope
    Env-->>Root: a NEW AccountScope(B)
    Note over Root: tabs rebuilt from scratch
```

`AccountScope` holds the ports of one signed-in account. A new one is made per account, and the
shell keys its tabs on the account's id, so no row, cache or navigation path of one account can
appear under another.

## Rules

- **Errors are words.** A port throws `UserFacingError` (a title, an optional message, whether a
  retry can help). An adapter turns transport and server failures into it; a screen never sees a
  status code and never shows one.
- **Lists page.** A port that returns many things returns a `PagedRepository`, never an array.
- **Writes are instant.** `create()` takes no form and returns the new thing; the screen opens it.
- **State is drawn, not guessed.** `LoadPhase` and `MacLink` name every state a screen must draw, so
  "empty" is never shown while loading and "offline" is never shown while connecting.
- **Entities are values.** `Sendable`, `Equatable`, `Codable`: they cross actors, diff cheaply, and
  spill to disk when a list's window is full.
