# cmux NEXT UI gallery: the app's UI, just the UI

Leo, 2026-12-08: "i feel like we need to be able to have swift playgrounds that are literaly just our app, but the
ui. just the ui. then we can just built against that and whatnot instead of needing every single bit of fanfare."

## Decision

`cmux-ui-gallery` (Prototypes/UiLayerHost, target UiGallery) is one Debug app that shows every UI shell scene in
every named state, by host, in a sidebar, with window-size presets and a light/dark switch. It links the real
CmuxNext view modules over fixed models and nothing else: no daemon, acpmux, Ghostty, Chromium, network, signing or
web bundle build. UI work iterates there by default; the app build is for what the gallery cannot draw.

```sh
Prototypes/UiLayerHost/gallery.sh                          # build and open; comes back on the last state
Prototypes/UiLayerHost/gallery.sh --select sidebar/expanded --size 1512x982 --appearance dark
Prototypes/UiLayerHost/gallery.sh --list                   # every scene and its variants: [{id, variants, ...}]
Prototypes/UiLayerHost/gallery.sh --shoot /tmp/shots       # every state, light and dark, PNGs + gallery.json
Prototypes/UiLayerHost/gallery.sh --tour /tmp/tour         # the gallery clicking through every state: tour.mp4
```

## Why this shape (the seams)

The seams already exist: every module the shell draws has a DEBUG scene type (`LayoutUiScene`, `BrowserUiScene`,
`AgentPaneUiScene`, `MacScreenUiScene`, `ActionsUiScene`, `MenuBarUiScene`, `AccountsUiScene`, the playground windows)
over its public model, and products `CmuxNextUiShellModules` and `CmuxNextUi*Modules` link a module with what it
needs and never CmuxNextApp. The smallest change that puts them all in one app was to move each host's scene list out
of its executable into a library (`UiShellScenes`, `UiHomeScenes`, ... `UiAccountsScenes`), which the single-host
executables and the gallery both depend on. The hosts keep their one-module incremental builds for the UI preview
worker; the gallery relinks once per change.

New screens join by giving their module a public model init or a DEBUG `*UiScene.show` and adding a
`UiShellScene(name:)` to the module's `Ui*Scenes` library. `scripts/cmux-next/check-ui-shell-scenes.py` fails a
gallery that leaves a host's scene out. Views that only render inside CmuxNextApp are moved into leaf modules by the
ui-modules lane; protocols for service seams go in those leaves' small protocol targets.

## IDs shared with `cmux ui goto`

A state is `SCENE[/VARIANT]` (a variant is a fixture state), the same grammar and names as ui-goto's routes
(`cmux-tui/crates/cmux-tui/src/cli/ui_goto/routes.json`); an in-app route names the gallery scenes that show the same
piece in its `gallery` field, and ui-goto's test reads `cmux-ui-gallery --list`.

## CI

`ui shells build` (`.github/workflows/cmux-next-ui-shells.yml`): `build-fleet` builds every host and the gallery;
`gallery-shots-fleet` shoots every state in light and dark on a display Mac (`scripts/ci/ui-shell-shoot.sh --gallery`). A
push to feat-cmux-next keeps its shots as the `ui-gallery-shots` artifact; a pull request diffs its shots against the
newest base shots (`scripts/ci/ui-gallery-diff.py`) and lists each changed state in the job summary, with head, base
and diff PNGs in the `ui-gallery-diff` artifact. The same job records the gallery cycling through every state (`tour.mp4` in `ui-gallery-shots`). A visual change is not a red; a gallery that draws nothing is. One
state from a fleet Mac:

```sh
cmux-ci run --class light --display --script scripts/ci/ui-shell-shoot.sh --ref SHA --arg=--gallery \
  --arg=--scene --arg=sidebar --artifact Prototypes/UiLayerHost/.build/ui-shell-shoot.tar
```

## Numbers

Paired fleet run (Packages/macOS/AGENTS.md): one-file edit, UI shell host rebuild median 14.0 s (p90 23.3 s) plus
about 1.2 s to shoot, against 52.4 s (p90 72.8 s) for the app. Edit-to-visible in place (live code, no relaunch) is
the ui-hot-reload lane's.
