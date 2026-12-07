# Example extensions

Each sample below is built only on the public SDK (`cmux-extension-sdk`). Install one with the
single command next to it, run from the root of this repository with cmux open. Accept the install
card once; after that, every save to its `src/main.ts` reloads it. Ctrl-C stops the reload loop,
and the sample stays installed. `cmux ext remove ID` uninstalls it.

| Sample | What it shows | Install |
| --- | --- | --- |
| [Widgets](widgets) | Clock, weather, calendar and to-do cards in small, medium and large sizes, each added on its own | `examples/extensions/widgets/install.sh` |
| [Weather](weather) | The current conditions for a place you choose | `cmux ext dev examples/extensions/weather` |
| [World clock](world-clock) | The time in the places you work with | `cmux ext dev examples/extensions/world-clock` |
| [Media player](media-player) | Album artwork, live progress and playback controls in a compact sidebar, album card or pane | `cmux ext dev examples/extensions/media-player` |
| [New Tab launcher](newtab-launcher) | A live clock, recent chats, workspaces and quick actions on a whole New Tab page | `cmux ext dev examples/extensions/newtab-launcher` |
| [Changes](changes) | A live pull request list: lines added and removed, checks, review; your branch, yours, mentions or a saved search | `cmux ext dev examples/extensions/changes` |
| [New Tab clock](newtab-clock) | The time and date on every new tab (set `tabs.newTabApp` to `local/showcase-newtab-clock`) | `cmux ext dev examples/extensions/newtab-clock` |
| [Recent PRs](recent-prs) | Your pull requests from the last 72 hours, in the sidebar | `cmux ext dev examples/extensions/recent-prs` |
| [Power mode](power-mode) | Sparks at your cursor while you type in a terminal, and a window nudge on a long streak (hears key counts, never keys) | `cmux ext dev examples/extensions/power-mode` |
| [Agent pet](agent-pet) | A cat that reacts as your agents work, wait or fail | `cmux ext dev examples/extensions/agent-pet` |
| [Standup](agent-standup) | What your agents did since yesterday, by project | `cmux ext dev examples/extensions/agent-standup` |
| [Workspace notes](workspace-notes) | A short to-do list for each workspace | `cmux ext dev examples/extensions/workspace-notes` |
| [json-render widgets](json-render) | A widget an agent writes as a json-render spec from a fixed catalog, drawn with the kit in the sidebar and in chat | `cmux ext dev examples/extensions/json-render` |
| [Design system](design-system) | A design system of your own on top of cmux's, and a pane that shows its type, spacing, colors and components | `cmux ext dev examples/extensions/design-system` |
| [The Leo collection](leo-collection) | Clock, weather, gacha and usage, riced up, with a look that ties them together | `examples/extensions/leo-collection/install.sh` |

`cmux ext dev` packs `src/main.ts` with `bun`, so `bun` must be on your PATH. `bun
examples/extensions/build.ts --check` packs every sample and validates its manifest.

Without a checkout, add a sample from its folder on the `extension-examples` branch, for example
`cmux ext add https://github.com/manaflow-ai/cmux/tree/extension-examples/examples/extensions/weather`.
An added extension is never built, and a sample's built `dist/main.js` is not committed here, so
its folder on this branch cannot install. A workflow (`publish-extension-examples.yml`) builds the
samples after each change and publishes them with their built scripts to that branch
(`publish.ts`); the app platform gate checks that every sample's script is in that tree.
