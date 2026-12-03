# cmux for iPhone

The cmux iPhone app, rebuilt as small modules behind ports. Three tabs: **Chiefs**, **Workspaces**,
**Settings**.

```
cmux-ios/
  App/            the app target: the composition root and nothing else
  Modules/        package CmuxModules: design system, list, domain, features, shell
  LiveBridge/     package CmuxLiveBridge: the one adapter onto the existing data plane
  docs/           one page and one diagram per module
  scripts/        signing for device builds
  project.yml     xcodegen manifest (CmuxApp.xcodeproj is generated, never committed)
```

## The map

```mermaid
flowchart TD
    App["CmuxApp (app target)<br/>composition root"]
    Shell["CmuxAppShell<br/>session gate, tabs, routes"]
    Session["CmuxSessionFeature<br/>welcome, sign-in"]
    Chiefs["CmuxChiefsFeature<br/>list, conversation"]
    Workspaces["CmuxWorkspacesFeature<br/>list, tab grid"]
    Settings["CmuxSettingsFeature<br/>settings, Macs"]
    Kit["CmuxFeatureKit<br/>PagedFeed"]
    Fixtures["CmuxFixtures<br/>in-memory ports"]
    Paged["CmuxPagedList<br/>the infinite list"]
    Domain["CmuxDomain<br/>entities and ports"]
    DS["CmuxDesignSystem<br/>tokens, components"]
    Bridge["CmuxLiveBridge<br/>live ports"]
    Old[("existing data plane<br/>sign-in, Mac link, sync")]
    Conv[["CmuxConversation<br/>Messages-style chat"]]
    Tabs[["CmuxTabsKit<br/>Safari-style tabs"]]

    App --> Shell
    App --> Fixtures
    App --> Bridge
    Shell --> Session & Chiefs & Workspaces & Settings
    Session & Chiefs & Workspaces & Settings --> Kit
    Chiefs --> Conv
    Workspaces --> Tabs
    Kit --> Paged & Domain & DS
    Paged --> DS
    Fixtures --> Domain
    Bridge --> Domain
    Bridge --> Old
```

Three rules hold the shape:

1. **A module depends only on modules below it.** `Modules/Package.swift` lists the layers; the
   compiler enforces them.
2. **Screens know ports, never implementations.** A screen takes `any ChiefRepository`, not a
   store. Whether the port is live (`CmuxLiveBridge`) or made up (`CmuxFixtures`) is decided once, in
   `App/CmuxApp.swift`.
3. **Only `LiveBridge` may import the existing data plane** (`cmux-next-ios/CmuxMobileKit`). It is a
   separate package so that this is a fact of the build, not a convention: `Modules` cannot see it.

## Where things go

| You are adding | It goes in | Notes |
| --- | --- | --- |
| A color, font role, spacing step, spring | `CmuxDesignSystem/Tokens` | Then it shows in the catalog. No literal values in features. |
| A button, row, empty state, banner | `CmuxDesignSystem/Components` | Takes plain values, knows no domain type. |
| A list that can grow | `PagedFeed` + `PagedList` | Always. See [docs/paged-list.md](docs/paged-list.md). |
| Something the app reads or writes | A port in `CmuxDomain` | Plus a fixture in `CmuxFixtures` and the live side in `LiveBridge`. |
| A screen | Its feature module | Takes its ports in its initializer; pushes by calling a closure the shell gives it. |
| A new tab or a route | `CmuxAppShell` | Routes are data (`Route`), so a link or a notification can set a path. |

## Run it

The project is generated: `xcodegen generate` in this directory, then scheme `CmuxApp`.

| Launch argument | Effect |
| --- | --- |
| `-cmux-fixture populated` | The whole app on sample data. Also `empty`, `failing`, `slow`, `signedOut`, `large` (10,000 rows per list). |
| `-cmux-fixture-pins NO` | DEBUG, with `-cmux-fixture`: no Chief is pinned (the Chiefs list starts with a row, no tiles). |
| `-cmux-fixture-macs 1` | DEBUG, with `-cmux-fixture`: only the first N sample Macs (`1`: the connected one alone; `0`: none). |
| `-cmux-fixture-workspaces NO` | DEBUG, with `-cmux-fixture`: the Macs have no workspaces (with `-cmux-fixture-macs 1`: one Mac, no workspaces). |
| `-cmux-search-shown YES` | DEBUG. The lists' search field stays open at rest (it is tucked under the bar otherwise). |
| `-cmux-tab workspaces` | Opens on that tab (`chiefs`, `workspaces`, `settings`). |
| `-cmux-open chief` | DEBUG. Pushes a page at launch: `chief`, `workspace`, `macs`, `catalog`. |
| `-cmux-workspace ws-1` | DEBUG, with `-cmux-open workspace`: which workspace. |
| `-cmux-grid YES` | DEBUG. A workspace opens on its tab grid. |
| `-cmux-catalog buttons` | DEBUG, with `-cmux-open catalog`: one section of the design catalog. |
| `-cmux-drawer YES` | DEBUG. The team drawer is open at launch. |
| `-cmux-teams 1` | DEBUG, with `-cmux-fixture`: the sample account has that many teams. |
| `-cmux-email YES` | DEBUG, signed out: the email sheet is open at launch. With `-cmux-email-code ADDRESS`: its code step. |
| `-cmux-settings account` | DEBUG, with `-cmux-tab settings`: pushes `account` or `teams`. |

Without `-cmux-fixture` the app is live. Sample data is always labelled on screen.

A dev build is tagged: build setting `CMUX_TAG=.mytag` gives it its own bundle id
(`dev.cmux.mobile.mytag`), name and keychain, so tagged builds sit side by side on one phone.

## Tests

| What | Where | Run |
| --- | --- | --- |
| The list's rules (window, pages, anchors, edges) | `Modules/Tests/CmuxPagedListTests` | package scheme `CmuxModules-Package` |
| Tokens and components (contrast floors, gutters, metrics) | `Modules/Tests/CmuxDesignSystemTests` | same |
| Entities and ordering | `Modules/Tests/CmuxDomainTests` | same |
| The app's main paths on sample data (tabs, pushes, the tab bar rule, empty and signed-out) | `UITests/` | `xcodebuild test -scheme CmuxApp` on a simulator |

## Module pages

| Module | Page |
| --- | --- |
| CmuxPagedList | [docs/paged-list.md](docs/paged-list.md) |
| CmuxDesignSystem | [docs/design-system.md](docs/design-system.md) |
| CmuxDomain and the ports | [docs/domain.md](docs/domain.md) |
| CmuxAppShell and the app target | [docs/shell.md](docs/shell.md) |
| CmuxChiefsFeature (list and conversation) | [docs/chiefs.md](docs/chiefs.md) |
| CmuxWorkspacesFeature (list and tab grid) | [docs/workspaces.md](docs/workspaces.md) |
| CmuxSessionFeature and CmuxSettingsFeature | [docs/session-and-settings.md](docs/session-and-settings.md) |
| CmuxLiveBridge | [docs/live-bridge.md](docs/live-bridge.md) |
| The team drawer | [docs/team-drawer.md](docs/team-drawer.md) |
