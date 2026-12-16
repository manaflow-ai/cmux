# Settings on every surface

Status: plan, 2026-10-03, updated the same day (see "Update: Rust owner" first). Owner: catalog lane. Lane 20 owns the Settings pane UI and the transparency keys; this plan does not change the pane.

Goal (Lawrence): every setting is settable from every surface: the palette, the `cmux` CLI, MCP and the control socket. A test fails when a setting lacks a surface.

## Update: Rust owner (2026-10-03)

Lawrence moved settings ownership: React page -> Rust daemon -> Swift projection. plans/cmux-next/settings-react.md (settings lead) is the authority where it differs from this file.

- Owner: the config actor in the daemon (`cmux-config`) is the one writer of cmux.json. Its v2 ops are `settings.schema`, `settings.list`, `settings.get`, `settings.snapshot`, `settings.set`, `settings.reset` and `settings.reset_all`. The op shapes, kinds, choices, ranges and the managed and refusal errors below move onto those ops unchanged. The Swift `SettingsController` becomes a projection: it reads the actor's snapshot and sends every write as a v2 op.
- Landed as a stopgap: c9cb3b51eea (red test) and 1f08a54bc4c (fix). The app socket's `settings.set`, `settings.reset` and `settings.unset` refuse schema-invalid values (`invalid_params`) and managed keys (`managed`), and write schema keys through `SettingsController.setSetting`. The settings lead's slice b deletes these raw socket writers. `SocketSettingsWriteTests` then moves to the actor.
- Single schema source (settings lead, 306bb4e0858): `schemas/settings/settings-schema.json`. Each row has kind, choices, range, default, samples it accepts and refuses, validation, `agent_settable` / `agent_refusal` and `schema_hash`. There is no `settings-surfaces.json`; the "Generated artifacts" section below is superseded by that file. Five keys are refused to agents: `history.terminalCommands`, `feed.mirrorNotifications.agents`, `feed.mirrorNotifications.terminal`, `browser.remoteLocalhost`, `app.quitBehavior`.
- Still this lane's work, rebased on the v2 ops: the palette "Set Setting…" page, which calls the v2 ops and never writes cmux.json; the schema export; and the parity test, which iterates the schema and fails when a key lacks a palette editor, a CLI round trip, an MCP decision or an op.
- `agentSettable` (coordinator decision): every descriptor sets the flag explicitly, with no default. MCP set and reset only keys marked true. Security-class keys are false: agent approval and confirmation, app permissions, feed mirroring, enterprise and managed policy, network and egress. The schema moves to Rust, so the flag goes on the Rust schema. The settings lead puts it there; the parity test checks that every key has an explicit value.
- Handoff, phase 3: the CLI owner (ad349e7b1284e56a5) owns the `cmux settings list|get|set|reset` verbs and the MCP tools, in a cmux-tui window. Both call the daemon ops directly, with no app round trip.

## Schema source

`SettingsSchema.all` (CmuxNextSettings) is the only list. Each `SettingDescriptor` has the dotted key, section, title, help, `SettingKind`, default and keywords. Nothing below keeps its own list of keys. A new descriptor appears on every surface with no other edit.

Not in scope: keys outside the schema (custom actions, tab bar buttons, shortcut bindings). They keep their current editors. Ghostty settings stay in the Ghostty config (cmux points at them and does not copy them).

## One writer

Every write goes through `SettingsController.setSetting(_:to:)`, which checks the managed-preferences guard and `descriptor.accepts(value)`. A nil value removes the key, so the default applies.

Gap today: the socket's `settings.set` and `settings.unset` write cmux.json through the raw `ControlSettingsStore`. They skip schema validation and the managed guard. Fix: the control router gets a `ControlSettingsWriter` (implemented by `SettingsController`). Schema keys go through `setSetting`. Non-schema paths keep the raw write, but a managed key is refused on every path.

## Op shapes (socket, generated rows)

- `settings.list` (new) returns `{"settings": [row]}`. Each row has: `key` (dotted), `section`, `title`, `help`, `kind` (`toggle`, `choice`, `choice_or_number`, `number`, `color`, `sound`, `url`, `host_list`, `time_range`, `theme`, `font_family`), `choices` (`[{value, title}]`), `range` (`{min, max, step}`), `default` (or null with `default_label`), `value` (the current value or null), `managed` (the managed source or null).
- `settings.get {path}` stays as it is (any path, raw JSON).
- `settings.set {path, value}` validates schema keys through the writer. A refusal returns `invalid_params` with the accepted kinds and values.
- `settings.reset {path}` (new name) removes the key through the writer. `settings.unset` stays as an alias.

## Value pickers (palette)

"Set Setting…" (`palette.setSetting`, Cmd-Shift-P) opens one page with a row per descriptor. The row shows the title and the current value. The keywords are the descriptor keywords plus the section. Choosing a row opens an editor that fits its kind:

- toggle: flips in place (the Toggle Setting behavior).
- choice: a nested list of the choices; the current choice is checked.
- choice or number: the choices plus "Custom…", which opens a number input.
- number: a text input, checked against the range; the refusal names the range.
- color: a text input for `#RRGGBB` or `#RRGGBBAA`, plus "Use Theme Color" (reset).
- theme, font, sound: a text input with the known names as suggestions.
- url, host list, time range: a text input (host list: comma-separated; time range: `HH:MM-HH:MM`).

Every page also has "Reset to Default". Writes go through the palette settings source and then `setSetting`. Toggle Setting… stays as an alias that filters the page to toggles.

## CLI grammar (Rust `cmux`, cmux-tui window, the CLI owner)

`cmux settings list [--json] [--section <s>]`, `cmux settings get <key>`, `cmux settings set <key> <value>` (the value is parsed as JSON, then as a bare string), `cmux settings reset <key>`. `unset` stays as an alias. The verbs map one-to-one to the socket ops. Request file: `.cmux-scratch/nx-worker/cli-requests/settings-surfaces.md`.

## MCP

The tools are `settings_list`, `settings_get`, `settings_set` and `settings_reset`, restricted to schema keys. Today MCP excludes all settings methods because cmux.json can hold credentials and holds `mcp.enabled`. Schema keys hold no credentials, and `mcp.*` is not a schema key, so restricting MCP to schema keys keeps both safeguards.

## Generated artifacts

- `plans/cmux-next/settings-surfaces.json`: every schema row (the `settings.list` shape without `value` and `managed`), plus `surfaces: {palette, cli, mcp, socket}`. The Rust CLI and MCP parity tests read it. `SettingsSurfaceParityTests.exportIsFresh` keeps it current. `CMUX_UPDATE_ACTION_SURFACES=1` rewrites it with the action exports.
- `SettingsSurfaceParityTests` (Swift) checks each descriptor: (1) it has a palette row and an editor for its kind; (2) `settings.list` has a row for it; (3) `settings.set` with its default (or a sample value of its kind) goes through the writer, and a value of the wrong kind is refused; (4) the export lists it with every surface offered. A descriptor that fails any check names itself.
- Rust (later, in the window): a parity test reads the export and checks that every key round-trips through `cmux settings set/get/reset` against a fake socket and is offered as an MCP tool argument.

## Order

1. This plan.
2. Swift: writer routing for socket writes, `settings.list` and `settings.reset`, the export with its freshness test, the palette Set Setting page, and the parity test. All in one push with the regenerated files.
3. Rust CLI verbs and MCP tools, through the CLI owner in a cmux-tui window.

DECISION: MCP gets settings set and reset for schema keys only (`mcp.*` and non-schema paths stay out). RECOMMEND: yes. An agent that changes the look or behavior on request is the point of the change, and the credential risk is only in non-schema keys.

## Agent checklist

Moved here unchanged from CLAUDE.md on 2026-11-08; CLAUDE.md keeps each rule as one sentence and links here.

The existing settings reach every surface through one schema, so do it like this:


- Declare the setting as a `SettingDescriptor` reached from `SettingsSchema.all`
  (`Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Schema/SettingsSchema.swift`): a row in a section JSON,
  `schemas/settings/source/<section>.json`, then `python3 scripts/cmux-next/gen-settings-sources.py`, or a
  `*SettingsSchema` / `SettingsSchema+<Area>.swift` group in that folder. A new section JSON also needs its
  file `schemas/settings/generator/<section>.json` (copy a neighbour's), and its generated type added to
  `SettingsSchema.all`.
  Never keep a setting in `UserDefaults`, a side file or a private key list: the surfaces read only the schema.
- Palette: `SettingsPaletteSource` (CmuxNextApp) and `SettingsPaletteProvider` (CmuxNextPalette) give every
  `isPaletteExposed` descriptor a row with an editor for its `SettingKind`. Keep `palette = .exposed`;
  `.hidden("<why>")` needs a real reason. A new `SettingKind` needs its palette editor
  (`SettingDescriptor+Palette.swift`) in the same change.
- CLI: `cmux settings` (`cmux-tui/crates/cmux-tui/src/cli/app/settings.rs`). `list`, `schema` and `validate`
  read the embedded `schemas/settings/settings-schema.json` through `cmux-config`
  (`cmux-tui/crates/cmux-config/src/schema/`); `get`, `set`, `reset` and `unset` call the app's `settings.*`
  socket methods (`CmuxNextControl/Routing/ControlRouter+Settings.swift`), which write through
  `SettingsController.setSetting`. `settings-schema.json` is generated by `SettingsSchemaExport`
  (`SettingsSchemaExportTests`; base autofix regenerates it, never hand-edit it). A new kind, validation or
  value shape also goes into `cmux-config`'s schema module.
- MCP: `settings_list|get|set|reset|unset` (`cmux-tui/crates/cmux-tui/src/cli/mcp/settings_tools.rs`) read the
  same schema and write only keys marked `agent_settable`. Put every new key in exactly one group of
  `schemas/settings/source/agent-policy.json`: `settable` (agents may set it; looks and layout usually) or a
  refusal reason (privacy, network, destructive, userOnly), then run `scripts/cmux-next/gen-settings-sources.py`.
  `SettingsSchemaExportTests` fails on a key in neither or both.
- A setting edited by a dedicated control instead of a schema row (keybindings, custom actions) gets the
  surfaces through its `ActionCatalog` action's `ActionSurfacePlan`: `palette`, and `cli: .offered` for a
  `cmux` verb, which MCP follows as an `app_*` tool (`action_tools.rs`) unless `mcpExemption` says why not.
  Exempt a surface only with a stated reason. `EXCLUDED` in `cli/mcp/v2_tools.rs` is for daemon wire ops only.
- Exempt, with the reason: server-backed account cards that are no cmux.json value. Settings > Chief > Phone Number
  (`chiefPhone`, `SettingsChiefPhone`) is a number the mobile service holds for the account, tied to the person's
  phone: no `SettingDescriptor`, no palette row, `cmux settings` verb or MCP tool, and its `cmux.settings.chiefPhone.run`
  refuses any call without the person's click in Settings (`PageCallContext.userGesture`), so agents and MCP cannot
  change it (security class, as `agentSettable` false).
- Renaming or removing a key: list a rename in `RenamedSettingKeys.swift`, so existing cmux.json values keep
  applying under the new key, or a removal in `schemas/settings/retired-keys.json`, so the CLI and socket
  refuse a new value for the old key as `removed`. MCP refuses an old key; the CLI only sets it as raw
  file text. Say so in the PR.
- Verify all three on a tagged build: the palette row, `cmux settings get|set <key>`, and MCP `settings_get` /
  `settings_set` (or its refusal for a refused key). Say in the PR which ones you checked.
