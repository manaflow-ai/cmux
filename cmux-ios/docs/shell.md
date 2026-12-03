# The app target and CmuxAppShell

Two small pieces sit at the top of the app.

- **`App/CmuxApp.swift`** is the composition root. It is the only code that knows which
  implementation stands behind the ports, and it does nothing else.
- **`CmuxAppShell`** is the frame every screen lives in: the session gate, the three tabs, and
  navigation.

## Composition

```mermaid
flowchart TD
    Launch([launch]) --> Arg{"-cmux-fixture given?"}
    Arg -- yes --> Fix["FixtureEnvironment(scenario)<br/>sample data, labelled on screen"]
    Arg -- no --> Live["LiveAppEnvironment<br/>CmuxLiveBridge"]
    Fix --> Root["AppRoot(environment:)"]
    Live --> Root
```

Both are `AppEnvironment`. The shell and every feature compile and run without `CmuxLiveBridge`,
which is what lets UI tests, previews and screenshots run with no network, no Mac and no account.

## The gate and the tabs

```mermaid
stateDiagram-v2
    [*] --> Restoring: launch
    Restoring --> SignedOut: no saved session
    Restoring --> Tabs: saved session
    SignedOut --> Tabs: sign in
    Tabs --> SignedOut: sign out
    Tabs --> Tabs: account changed (tabs rebuilt)

    state Tabs {
        [*] --> Chiefs
        Chiefs --> Conversation: tap a Chief
        Workspaces --> Workspace: tap a workspace
        Workspaces --> Macs: connect a Mac
        Settings --> Macs
    }
```

- `Restoring` draws the launch screen's own mark, so the hand-off from the launch screen shows no
  change.
- Each tab owns a `NavigationStack` whose path is `[Route]`. Routes are data, so a notification or a
  link opens a screen by setting a path; a push in one tab never moves another; swipe-back is the
  system's.
- The tab bar never shrinks on scroll, the Workspaces tab carries the needs-you count, and the tint
  is the neutral accent.
- **The team drawer sits under the tabs.** `MainTabs` hosts it (`TeamDrawer/`): the menu button on
  each root opens it, as does a swipe from the left edge. Its content is a small screen of its own
  ([team-drawer.md](team-drawer.md)).
- **One value decides the tab bar.** A route says whether its page takes the whole screen
  (`Route.hidesTabBar`: a conversation, a workspace). `TabBarVisibility`, applied outside each
  tab's stack, sets that value on SwiftUI and on the tab bar controller, because SwiftUI alone
  drops the hide when a tab is selected and pushed on in one update (a link, a notification, a
  restored launch).

```mermaid
flowchart LR
    Path["tab's path<br/>[Route]"] --> Rule["contains a route<br/>with hidesTabBar"]
    Rule --> Mod["TabBarVisibility"]
    Mod --> SUI[".toolbar(for: .tabBar)"]
    Mod --> UIK["UITabBarController<br/>hidden, no touches,<br/>out of VoiceOver"]
```
- A feature never pushes another feature's screen. It calls a closure the shell gave it
  (`open(chief)`), and the shell decides what that means.
