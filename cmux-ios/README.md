# cmux for iPhone

The iPhone app, rebuilt from an empty directory. It replaces `cmux-next-ios/` screen by screen;
until it does, that directory stays as it is and nothing here imports from it.

## Layout

| Path | What it is | May import |
|---|---|---|
| `App/` | The app target: picks the dependencies, shows the root. No logic. | `AppShell`, `CmuxCore` |
| `Packages/CmuxDesignSystem` | Tokens (color, type, metrics, motion, haptics) and components, plus a gallery of all of them. | SwiftUI only |
| `Packages/CmuxCore` | Domain models and the service clients features depend on. No UI. | Foundation only |
| `Packages/CmuxFeatures` | One target per screen area, and `AppShell`, which composes them. | `CmuxCore`, `CmuxDesignSystem`, `FeatureSupport` |

The rules that keep it composable:

- **A feature never imports another feature.** `AppShell` is the only target that knows them all. A feature asks
  the shell for something through `ShellActions` in the environment.
- **A feature takes its services as values.** Each client in `CmuxCore/Services` is a struct of closures, so a
  screen runs against the live link, the sample data or a test's closures without a change.
- **A view never writes a color, a size or a font.** It reads `@Environment(\.theme)` and composes components.
  A new look is a new token or component in `CmuxDesignSystem`, shown in `DesignSystemGallery`.
- **Every fetched list is a `Loadable`** drawn by `LoadableList`: skeleton, failure with Retry, empty, rows.
- **State lives in an `@Observable` model per feature**, with the arranging logic in a `nonisolated static`
  function that a test calls directly.

## Build

```bash
cd cmux-ios && xcodegen generate
xcodebuild -project CmuxApp.xcodeproj -scheme CmuxApp -destination 'generic/platform=iOS Simulator' build
swift test --package-path Packages/CmuxCore      # models and clients; runs on macOS
```

`scripts/device-build.sh --tag TAG` builds the unsigned device app; `scripts/sign_and_install.py APP` signs it
with this Mac's development identity and installs it on every connected iPhone.

## Status

Runs on sample data (`Dependencies.sample`): Welcome and email sign-in, the four tabs, the team switcher,
Settings with appearance and the design system gallery. The live link to a Mac is the next layer and plugs in
as another `Dependencies` value.
