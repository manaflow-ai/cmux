# Plugins: one model for cmux on the Mac and cmux Cloud (design)

Status: design and thin prototype, 2026-12-05, branch `feat-cmux-next-plugins-design`. Ask (Lawrence,
2026-12-05): "we need to design a way for us to do custom plugins. cmux.cloud mcp already has a ton of
custom plugin stuff; how much of that can we reuse? ideally it's in typescript i think? not in rust? and
we can share code between cmux.cloud and what we have locally?"

Related: [app-platform.md](app-platform.md) (the app host), [extensibility-DESIGN.md](extensibility-DESIGN.md)
(the three UI places), [app-commands-codemode.md](app-commands-codemode.md) (ops as CLI, MCP and code
mode), [module-store-threat-model.md](module-store-threat-model.md), [chief-toolpacks-DESIGN.md](chief-toolpacks-DESIGN.md),
[first-party-apps.md](first-party-apps.md).

## 1. Answer in short

- **Do not build a second plugin system.** cmux on the Mac already has one: an extension is a manifest
  (`cmux-app.json` v2), a catalog of ops and a script. The daemon's supervisor runs each extension in its own
  sandboxed QuickJS process, and one op declaration is already a CLI verb, an MCP tool, a palette entry and a
  code-mode function. A plugin is an extension. The word "plugin" in this page means that.
- **TypeScript for plugins, Rust only for the host.** Plugin code is TypeScript, bundled to one classic
  script. It runs in QuickJS on the Mac (the app host) and in QuickJS in Cloud (the code-mode sandbox). No
  plugin needs Rust. The Rust host already exists; this design adds no Rust.
- **Shared code: one MIT package.** `cmux-extension-sdk` gets a host-neutral subpath,
  `cmux-extension-sdk/tools` ([tools.ts](../../cmux-tui/crates/cmux-extension-sdk/typescript/src/tools.ts)):
  `defineTool`, `definePlugin`, the catalog fragment, the Mac exports, the MCP tool list and a checked call.
  It uses no host globals, so the same file runs in QuickJS, Bun, Node and server JS runtimes. Cloud imports the same
  file (vendored with a digest check until the package is on npm).
- **Reuse:** about 78% of the Cloud service's extension-related code carries over to plugins unchanged or
  with small changes (section 3, by module). On the Mac, about 95% of what plugins need is built.
- **Prototype:** [examples/extensions/text-stats](../../examples/extensions/text-stats): one definition
  gives the agent tool `local_text_stats_count` on the Mac and in Cloud, the CLI verb
  `cmux text-stats count`, and the Mac palette action "Text Stats: Count Words in Workspace Titles".
  Cold start and memory per plugin: section 8.

## 2. What exists

### 2.1 On the Mac (this repository)

| Piece | Where | Language, runtime | Runs on the Mac as is | Runs in Cloud as is |
| --- | --- | --- | --- | --- |
| Extension manifest v2 and validator | [cmux-app.schema.json](../../cmux-tui/crates/cmux-app-host/schema/v2/cmux-app.schema.json), [cmux-app-manifest](../../cmux-tui/crates/cmux-app-manifest/src/lib.rs) | JSON Schema; Rust validator (also a TS validator in [validate-manifest.ts](../../cmux-tui/crates/cmux-app-host/tools/validate-manifest.ts)) | yes | the schema and TS validator yes; Cloud's registry already reads the manifest |
| Op catalog fragment (one op = CLI verb, MCP tool, palette entry, code-mode function) | [cmux-app-catalog.schema.json](../../cmux-tui/crates/cmux-app-host/schema/v2/cmux-app-catalog.schema.json) | JSON | yes | yes (data) |
| App host: one QuickJS-ng process per extension, OS sandbox, fd-3 JSON lines | [cmux-app-host](../../cmux-tui/crates/cmux-app-host/src/lib.rs), runtime [js/src](../../cmux-tui/crates/cmux-app-host/js/src/index.ts), ABI [ABI.md](../../cmux-tui/crates/cmux-app-host/js/ABI.md) | Rust host, TS runtime in QuickJS | yes | no: macOS/Linux process with a seatbelt or seccomp sandbox; Cloud uses its own QuickJS sandbox instead |
| Supervisor: activation, grants, budgets, egress, safe mode, rollback, git install, store trust | [cmux-tui-core/src/apps](../../cmux-tui/crates/cmux-tui-core/src/apps.rs) | Rust, in the daemon | yes | no (daemon) |
| Ops as MCP tools | [mcp_tools.rs](../../cmux-tui/crates/cmux-tui-core/src/apps/mcp_tools.rs), [app_op_tools.rs](../../cmux-tui/crates/cmux-tui/src/cli/mcp/app_op_tools.rs) | Rust | yes | the naming rule yes (now also in `tools.ts`) |
| Extension SDK (places, live data, events, scene DSL) | [cmux-extension-sdk](../../cmux-tui/crates/cmux-extension-sdk/README.md) | TS (MIT) + Rust | yes | the UI parts no (they need the scene renderer); `tools` yes |
| Signed store packages (`Verified` tier) | [store_trust.rs](../../cmux-tui/crates/cmux-tui-core/src/apps/store_trust.rs) over [cmux-signed-envelope](../../cmux-tui/crates/cmux-signed-envelope/src/lib.rs) | Rust | yes | no (Rust); needs a TS verifier |
| Git-distributed modules | [module_store](../../cmux-tui/crates/cmux-app-manifest/src/module_store) | Rust | yes | no |
| Integration import and policy (OpenAPI, GraphQL, MCP to tools; Allow, Ask, Block) | [libs/integrations-core](../../libs/integrations-core/README.md) | TS, no host globals | yes | yes (written to be shared) |
| Chief tool packs (CLIs, sign-ins, skills, MCP servers) | [toolpacks.rs](../../Native/OptChat/optchat-chief/src/toolpacks.rs), [toolpacks/](../../Native/OptChat/optchat-chief/toolpacks) | Rust core, TOML + Markdown packs | yes | the packs (data) yes, the core no |
| Skills | `SKILL.md` folders; manifest `contributes.skills` | Markdown | yes | yes (data) |
| Agent harness definitions | [acpmux/harnesses](../../cmux-tui/crates/acpmux/harnesses) | TOML | yes | yes where the harness CLI is installed |
| Settings, actions, commands, keymaps | `~/.config/cmux/cmux-next.json`, the `local/customize` app ([customization.md](customization.md)) | JSON | yes | no (per computer) |
| Webviews (React pages, web panes) | [webviews](../../webviews/README.md), `cmux-extension-sdk/web` | TS, React, in the browser engine | yes | the page code yes, the bridge no |
| Harness mods (themes, panels, hooks of one agent CLI) | the agent CLI's own mod format | that CLI's runtime | inside that CLI only | no |

### 2.2 In Cloud (private repositories)

The Cloud service's tool server and its control plane are closed source. The file-level inventory with
links is in the private design note of the Cloud prototype pull request (section 9). By module:

| Module | What it is | Language, runtime |
| --- | --- | --- |
| Extension registry | indexes listings from git hosts; reads the same `cmux-app.json` v2 manifest | TS, Cloud service |
| Code-mode sandbox | one QuickJS VM per script (64 MB, CPU budget), no network, every call goes back to the tool server as the signed-in person | TS, a sandbox service of its own |
| Code-mode functions | every tool and every integration tool as `cmux.<namespace>.<name>`, with search and describe | TS |
| Integration catalog and connections | one definition per service: kind (MCP, OpenAPI, GraphQL), auth, credential destinations, reach, pinned read and change tools | TS |
| Tool decisions and approvals | read, change or ask per call; approval cards for a person | TS |
| Secrets and vault | team secrets, destination pins, secret requests | TS |
| Skills and knowledge | team skills, suggested drafts a person accepts | TS |
| Automations and triggers | schedules, webhooks, conditions | TS |
| Remote MCP servers | connect, OAuth, rules | TS |
| Hosted apps | publish a sandbox at a URL | TS |
| Signing | HMAC tokens and webhook signatures | TS, WebCrypto |

## 3. Reuse by module

"Reuse" is the part of a module's code that the plugin model uses with no change or with a small change
(a new field, a new caller), measured in lines of non-test code on 2026-12-05.

| Module | Lines | Reused | How plugins use it |
| --- | ---: | ---: | --- |
| Extension registry | 3,513 | 90% | the store index for plugins as is; add the catalog's tool names to a listing's snapshot |
| Code-mode sandbox | 408 | 85% | runs a third-party plugin's `run` in Cloud: load the bundle into the VM, `ctx.call` is the existing call-back |
| Code-mode functions | 766 | 100% | plugin tools are functions like integration tools (the prototype uses them unchanged) |
| Integration catalog and import (Cloud + `integrations-core`) | 4,079 | 60% | `destinations`, `reach` and the pinned read and change lists become plugin manifest fields; the format importers are reused as is for a plugin that brings an MCP server |
| Tool decisions and approvals | 3,386 | 90% | an agent's call of a non-read plugin tool asks the same way |
| Secrets and vault | 2,539 | 80% | a plugin's secrets live in the vault with destination pins; plugins never see other secrets |
| Skills and knowledge | 2,842 | 100% | `contributes.skills` goes through the same accept step |
| Remote MCP servers | 3,392 | 70% | `contributes.mcpServers` connects through it |
| Automations and triggers | 6,554 | 50% | hooks on events in Cloud are triggers; the plugin side (`on(stream)`) is new there |
| Tool server registration | 9,003 | 100% | unchanged: plugin tools enter through code mode and the integration tool list |
| Hosted apps | 814 | 0% | a different thing (a published sandbox); a plugin with a server uses the Mac's `server` field first |
| Signing (HMAC) | 290 | 0% | plugin signatures are the hybrid envelope (section 6); Cloud needs a new verifier |
| **Total** | **37,586** | **~78%** | weighted by lines |

On the Mac, the plugin model is the extension platform as built: manifest, catalog, host, supervisor, MCP
tools, palette, CLI generation, store trust. The new code is `tools.ts` (about 280 lines of TS) and an
SDK subpath fallback in [pack.ts](../../cmux-tui/crates/cmux-app-host/tools/pack.ts).

## 4. The model

### 4.1 One package, one definition

```ts
import { definePlugin, defineTool } from "cmux-extension-sdk/tools"

export const count = defineTool<{ text: string }, Stats>({
  name: "count",
  title: "Count Words",
  docs: "Count the words, lines and characters of a text.",
  input: { type: "object", required: ["text"], properties: { text: { type: "string" } } },
  run: ({ text }) => textStats(text),            // risk "read": offered to agents, runs on the Mac and in Cloud
})

export const workspaceWords = defineTool({
  name: "workspace_words", title: "Text Stats: Count Words in Workspace Titles", docs: "…",
  input: { type: "object", properties: {} },
  risk: "mutate-own", palette: true, hosts: ["mac"],   // a palette action; Mac ops only
  run: async (_args, ctx) => { const ws = await ctx.call("workspace.list"); … },
})

export const plugin = definePlugin({ id: "local/text-stats", version: "0.1.0", tools: [count, workspaceWords] })
```

From that, `tools.ts` derives:

| Output | For | Function |
| --- | --- | --- |
| catalog fragment (`catalog.json`) | the daemon: CLI verb, MCP tool, palette entry, code mode | `catalogFragment(plugin)` |
| exports `tool_<name>` | the Mac's app host (`__cmuxAppRunCommand`) | `macExports(plugin)` |
| MCP tool definitions | any MCP server (Cloud) | `mcpTools(plugin, host)` |
| a checked call | any host | `callMcpTool(plugin, name, args, ctx)` |

Every host gives `run` the same context: `{host, app, gesture?, origin, call(op, args)}`. `call` reaches
the host's own ops, checked against the plugin's grant by the host (never by the plugin). A tool says
where it can run (`hosts`); a host never lists a tool that cannot run there, and refuses a call to it by any
name (`apps.op.not_offered`), the same code the daemon answers.

### 4.2 What a plugin can do

| Capability | Mac | Cloud |
| --- | --- | --- |
| Tools (agent MCP tools, CLI verbs, code-mode functions) | yes: catalog ops, `mcp.expose` | yes: `hosts: ["cloud"]` tools in code mode and the tool list |
| Commands and palette actions | yes: `palette: true`, keyboard shortcuts in the catalog | web dashboard commands later |
| UI: sidebar sections, panes, New Tab, widgets, chat widgets, composer items | yes: the scene DSL and web panes (`cmux-extension-sdk`) | no in v1 (the dashboard does not render scenes) |
| Hooks on agent and workspace events | yes: `on(stream)` over [events.json](../../cmux-tui/crates/cmux-app-host/schema/v2/events.json), activation `onEvent` | later: triggers call a plugin tool |
| Skills, agents, MCP servers, themes, automations (data) | yes: `contributes.*` | skills and MCP servers yes |

### 4.3 Where a plugin runs

- **Mac:** the app host, as today. The supervisor starts one `cmux-app-host` process per active plugin on
  first use (activation `onOp:<op>`, `onInterface:…`), applies the OS sandbox before the host reads a byte,
  limits it (32 MiB engine memory, 250 ms per entry, 2 s of VM time in any 10 s) and stops it when it
  misbehaves. A crash costs one plugin, never the daemon.
- **Cloud:** the code-mode sandbox. First-party plugins (reviewed code, pure functions) may run in the tool
  server itself, as the prototype does; any other plugin's `run` runs in the QuickJS sandbox, with `ctx.call`
  going back to the tool server as the signed-in person, so membership, policy and approvals apply per call.
  Nothing secret enters the VM.

### 4.4 Permissions

- **Scopes** are the existing ones (`workspace:read`, `notification:write`, …), derived from each op's catalog
  `risk` ([scopes.json](../../cmux-tui/crates/cmux-app-host/generated/scopes.json)). Requested scopes are
  asked at install; `optionalScopes` at first use. A host checks every `ctx.call` against the grant; the
  VM is untrusted.
- **Agents** get a tool only when its `mcp` is `default` (default for `read` tools), and a call runs with
  the intersection of the agent's grant and the plugin's grant (no confused deputy). Mutations get
  idempotency keys; `gesture: "required"` tools never run for an agent. A `destructive` tool is never
  offered to agents by default (the SDK refuses that definition).
- **Network:** a plugin has none unless its manifest names hosts (`net` destinations, the egress rules
  the supervisor already enforces); Cloud reads the same field as an integration's `destinations`.
- **Secrets:** through the host only (Mac keychain or Cloud vault, pinned to destinations).

### 4.5 Signing, install, update, versions

- **Signing:** a package is the files plus a signed envelope over their SHA-256 list (the `Verified` tier's
  format, [store_trust.rs](../../cmux-tui/crates/cmux-tui-core/src/apps/store_trust.rs)). With
  [#75207](https://github.com/manaflow-ai/cmux/pull/75207) the envelope is hybrid Ed25519 + ML-DSA-87 with a
  one-way ratchet; plugins use that unchanged: the registry signs `Verified` packages with the store key and
  its ML-DSA-87 partner, and a publisher may add a hybrid signature of its own. Cloud verifies the same
  envelope with a TS verifier (Ed25519 by WebCrypto, ML-DSA-87 by a FIPS 204 library), new code.
- **Install:** `cmux ext dev <dir>` (author loop, reload on save), `cmux ext add <git url>` pinned to a full
  commit SHA (module store), or the App Store listing from the registry. A Cloud team installs from the same
  listing; Cloud loads only signed packages and only their `cloud` tools.
- **Update:** the supervisor's git updates, with rollback to the last good version and safe mode on a crash
  loop (both built). Cloud follows the team's pinned version.
- **Versions:** `manifestVersion` (2), `engines.cmux` (semver), the runtime ABI (`__cmuxAppRuntimeVersion`),
  `TOOLS_API_VERSION` (1.0.0, in `tools.ts`) and each op's `since`. An op is never renamed: a new name is a
  new op.

### 4.6 The Rust boundary

The daemon hosts a plugin through two contracts that exist today and that this design does not change:

1. **Data:** the manifest v2 and the catalog fragment, checked by one validator (`cmux-app-manifest`).
2. **Process:** the fd-3 JSON-lines protocol of `cmux-app-host` (`init`, `run`, `call`, `done`, …), versioned
   by the runtime ABI.

`tools.ts` compiles a TS definition down to those two. No Rust changes per plugin, and none for this
prototype.

## 5. Recommendation

Adopt the extension platform as the one plugin model for the Mac and Cloud, with `cmux-extension-sdk/tools`
as the shared definition layer. Order of work:

1. Land `tools.ts`, the text-stats example and the Cloud adapter (this pull request and the private one).
2. Publish `cmux-extension-sdk` on npm (an outside action; until then Cloud vendors the file with a digest
   check). Default picked: vendor now.
3. Cloud: run third-party plugin `run` code in the code-mode sandbox; TS verifier for the hybrid envelope;
   team install from the registry listing.
4. Mac: generate the first-party apps' catalogs from `defineTool` where they are hand-written (notes: 11 ops),
   one app per pull request.
5. Hooks in Cloud: a trigger may call a plugin tool.

## 6. Alternatives rejected

| Alternative | Why not |
| --- | --- |
| A new plugin system next to the extension platform | two manifests, two permission models and two stores for one idea; the extension platform already does tools, palette, CLI and MCP from one declaration |
| Plugins in Rust (native or WebAssembly components) | authors write TS; a Rust plugin is a compile step and a toolchain per author. WebAssembly stays for daemon-internal hot modules ([acpmux-hot-modules-DESIGN.md](acpmux-hot-modules-DESIGN.md)), where the code is ours |
| One Bun (or Node) process per plugin | about 10 times the memory of a QuickJS host and a full runtime (files, network, processes) to sandbox from outside; section 8 has the numbers |
| A webview per plugin | a browser process per plugin; UI only; the browser engine's process cost |
| QuickJS inside the daemon process | one plugin's runaway loop or engine fault would stop the daemon; the process boundary is what makes a crash cost one plugin |
| Cloud-only plugins in a server-side isolate per plugin | not available on the Mac; two runtimes for one plugin |
| Converting Cloud integrations into plugins | they are data (an endpoint and a policy), not code; a plugin references an integration or brings an MCP server instead |

## 7. Migration

| What exists | Becomes | Steps |
| --- | --- | --- |
| Extensions and first-party apps | already plugins | optional: generate `catalog.json` from `defineTool` (text-stats shows how); nothing breaks |
| Harness mods (one agent CLI's themes, panels, hooks) | stay that CLI's feature; the matching cmux places are themes (`contributes.themes`), panes and sections, composer commands (`cmux.composer.command/1`) and events (`on("agent.*")`) | port a mod when it should work for every harness |
| Skills (`SKILL.md`, Chief tool pack skills, Cloud team skills) | `contributes.skills` of a plugin | a plugin's skills go through the same accept step in Cloud and the same install on the Mac |
| Chief tool packs (`pack.toml`) | a plugin with no code: skills, MCP servers and a CLI requirement block | add the pack fields to the manifest one by one; keep the `pack.toml` reader until each pack has moved |
| Cloud integrations | unchanged; a plugin can reference one by id or bring a remote MCP server | none |
| `cmux-next.json` actions and commands | the `local/customize` app (already an extension) | none |
| Agent harness TOMLs | `contributes.agents` | later |

## 8. Measurements

Prototype: [examples/extensions/text-stats](../../examples/extensions/text-stats) on dev build `TAG_TBD`.
Cold start is spawn to `ready` of one `cmux-app-host` process with the packed plugin; first call is `run`
to `done` for `tool_count`; memory is the host process's resident size after the call.

| Runtime | Cold start (median of N) | First call | Memory (RSS) |
| --- | ---: | ---: | ---: |
| cmux-app-host, QuickJS (chosen) | TBD | TBD | TBD |
| Bun process (rejected) | TBD | TBD | TBD |

## 9. Prototype

- Shared SDK: [tools.ts](../../cmux-tui/crates/cmux-extension-sdk/typescript/src/tools.ts), exported as
  `cmux-extension-sdk/tools`.
- Example: [examples/extensions/text-stats](../../examples/extensions/text-stats) (`src/plugin.ts` is the one
  definition; `catalog.json` is generated by `gen-catalog.ts`).
- Mac behavior test: [plugin-tools.test.ts](../../cmux-tui/crates/cmux-app-host/js/test/plugin-tools.test.ts)
  runs the packed plugin in the app runtime and the same module as a Cloud MCP tool.
- Cloud: a private pull request vendors `tools.ts` and the example with a digest check and offers
  `cmux.text_stats.count` in code mode (off unless its flag is on). Its design note has the file-level
  inventory of section 2.2.
