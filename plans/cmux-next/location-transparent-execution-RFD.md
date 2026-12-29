# RFD: Location-Transparent Agent Execution & Workspace Placement

> **Status:** Living Architecture & Brainstorming Doc (2026-12-28)
> **Scope:** `cmux` Desktop App (`Packages/macOS/CmuxNext/`), Agent Pane (`webviews/src/agent-session/acpmux/`), and `acpmux` placement (`cmux-tui/crates/acpmux/`)

---

## 1. Problem Statement: The Local-Start → Remote-Escape X–Y Loop

When working on large repositories from a laptop, agents often run into a recurring split-brain loop:

1. **New chats default to the local machine** — even when previous work in that repo happened on a connected SSH/acpmux devbox or in Cloud:
   - `agentPane.newChatsIn` only accepts `"local" | "cloud"`.
   - `folderRunLocation()` previously ignored SSH/acpmux peer chats (`placeOf()` returned `undefined` for non-Cloud peers).
   - `lastNewChatPlace` lives globally in webview `localStorage`, so any quick local chat in another folder clobbers a repo's preferred remote machine.
   - Auto placement (`_acpmux/place_chat`) checks local CPU/RAM pressure (`host_pressure`), without considering repo placement hints or devbox availability.
2. **Remote & peer chats had uneven tool routing** — pushing users back toward local chats:
   - Opening a Terminal from a peer chat in a local workspace previously spawned a local shell instead of opening a remote terminal on the chat's `peerDaemon` in its remote `cwd`.
   - Opening a Markdown or file link (`openMarkdownFile`, `file.open`, inline file tab clicks) from a peer chat checked `pane.daemon.isLocal` (which is `true` for a peer chat hosted inside a local workspace) and attempted to read the remote path off local disk.
   - Remote Diff remains read-only (`commit`, `stage`, `unstage`, `revert` throw `remoteUnsupported`), `branchList` returns empty, large diffs hit `patch_truncated`, remote `fs.stat` polls every 2 seconds, and remote image/PDF previews and folder pickers are disabled.
3. **Resulting failure mode:** A chat starts locally, hits local git/disk/build constraints, and falls back to ad-hoc SSH commands inside local shell calls — bypassing cmux's native worktree, diff, file viewer, checkpoint, and terminal integrations.

---

## 2. Target Model: Location-Transparent Workspaces

```mermaid
flowchart LR
    U["cmux Desktop App (UI)"] -->|"Single WorkspaceHost facade"| H["Execution Host (This Mac / SSH Peer / Cloud)"]
    H -->|"Agent + Terminal + Files + Diff + Browser proxy"| T["Uniform Tool Routing (fail closed when offline)"]
    P["Repo Hint (.cmux/) + Per-Folder History"] -->|"Turn-0 Smart Placement"| H
```

### Core Invariants
1. **Turn-0 placement matches the repo, not just global state:** A folder/repo remembers whether recent work ran locally, on an SSH/acpmux peer, or in Cloud, and respects repo-level placement hints without modal dialogs (`agent-start-folder.md`).
2. **Every tool inside a chat follows the chat's execution host:** Terminal, Files, Markdown links, Diff, and localhost Browser proxy all resolve through a single `MachineRegistry.toolMachine(for:listedOn:tabs:)` contract and **fail closed** (`machineNotConnected`) if a remote peer is offline — never silently falling back to local `~` or local disk.
3. **Remote parity removes the incentive to work locally on heavy repos:** Writable remote diffs (via person-gesture mutations), event-driven `fs.watch`, bounded remote image/PDF previews over `cmux-page://`, and remote folder/project pickers make remote workspaces indistinguishable from local ones.

---

## 3. Roadmap & Track Ledger

### Wave 1 (In Progress / Landed)
- **Peer-chat tool routing (`CmuxNextApp`)**: Unified `MachineRegistry.toolMachine(for:listedOn:tabs:)` and `remoteFileDaemon(...)` so peer chats in local workspaces route Terminal (`AgentTabs+Wiring.swift`, `RemoteTerminalService+NewTerminal.swift`), `openMarkdownFile` (`ViewerHandlers.swift`), `file.open` (`AgentHandlers.swift`), and inline file links (`AgentTabContent.swift`) to `peerDaemon`, failing closed when unresolved.
- **First-class SSH/acpmux peer folder history (`webviews/src/agent-session/acpmux/`)**: `runLocationDefault.ts` (`peer:<name>` `RunLocation`), `lastNewChatPlace.ts` (`pickedStartMachine`), and `App.tsx` now preserve SSH/acpmux peers in folder history when no explicit `lastPlace` overrides it.

### Wave 2 (Next Up)
1. **Per-project place memory & `agentPane.newChatsIn` expansion**: Move `lastNewChatPlace` out of global webview `localStorage` into per-project memory (`NewTabChoiceMemory` → daemon `projects.overlay`), and extend `agentPane.newChatsIn` to support `local | cloud | auto | peer:<name>`.
2. **Declarative repo placement hints + capability-aware `_acpmux/place_chat`**: Allow `.cmux/setup.json` (or `.cmux/environment.toml`) to express portable placement hints (e.g. `prefer: "cloud" | "devbox"`) paired with user-local host bindings, so Auto placement routes deterministically even when the local laptop is idle.
3. **Auto-matching `acpmux` peers to `MachineRegistry` daemons**: Match peers via `host_id` / `install_id` advertised by both daemons instead of requiring exact manual duplicate setup in `MachineRegistry`.
4. **Writable Remote Diff & Event-Driven Remote Files**: Lift the `isRemote` mutation refusal via person-gesture `AgentPaneGitLink.userMutate`, add `git.branches` + `git.blob` RPCs (fixing empty branch pickers and `patch_truncated`), replace 2s `fs.stat` polling with `fs.watch`, and serve bounded remote image/PDF previews via `cmux-page://`.

---

## 4. Addendum: Real-CEF Smoke Gate Lessons from `#90404` / `#90653`

Dropping `IDR_WEB_DISTILLER_TRIGGERING_JS` (GRIT ID `39136`) from `resources.pak` in `#90404` passed synthetic `.pak` unit tests (`test_cef_pak_drop.py`) and static checks because no real-CEF macOS browser test ran on `cef-pak-drop.py` / `embed-cef.sh` PRs. At runtime, Chromium 159's debounced `ReadAnythingOmniboxController::DebounceCheckSuggestion` → `ReaderModeServiceFactory` hit `CHECK(!script.empty())` → `SIGTRAP` 1–2 seconds after normal page navigations (fixed in `#90653`).

### CI Defenses to Add
1. **Real-CEF page-matrix smoke gate on pak/switch/shim PRs**: Route changes to `scripts/cmux-next/cef-pak-drop.py`, `scripts/cmux-next/embed-cef.sh`, `CEFSwitches.swift`, `CEFShim/**`, and `cef-manifest.json` to a macOS smoke job that loads deterministic local `127.0.0.1` pages — an `<article>` page (triggers readability heuristics), a `Product` JSON-LD page (triggers shopping metadata), and kept `chrome://` pages — waits 5 seconds past Chromium's 1–3s debounce timers, and asserts zero crashes and zero `FATAL` log lines.
2. **Pre-publish Nightly canary gate**: Run the same ~15-second smoke check against the built `.app` bundle before publishing to the Sparkle appcast.
3. **Native-resource ratchet in `cef-pak-drop.py`**: Document and enforce a `KEEP_NATIVE_RESOURCES` guard (`IDR_WEB_DISTILLER_*`, `IDR_QUERY_SHOPPING_META_JS`, `IDR_EXTRACT_PAGE_FEATURES_JS`, `IDR_*_SERIALIZED_MODEL`) in `test_cef_pak_drop.py`.

---

## 5. Open Questions for Future Iteration
1. **Repo hint portability**: Should `.cmux/setup.json` express abstract roles (`"prefer": "devbox" | "cloud"`) while user-local `projects.overlay` maps roles to concrete machine names/IDs so teammates never inherit each other's hostnames?
2. **Unified environment manifest**: Can `.cmux/setup.json`, `.cmux/machine.toml`, and Cloud environment snapshots converge onto one schema consumed by both local/SSH workspaces and Cloud workspaces?
3. **Remote Diff staging model**: Is signed person-gesture `AgentPaneGitLink.userMutate` sufficient for remote stage/commit/revert, or do high-latency links also need optimistic local patch staging?
