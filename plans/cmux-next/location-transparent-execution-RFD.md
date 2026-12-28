# RFD: Location-Transparent Agent Execution — Killing the "Laptop → SSH → Pet Mac" X–Y Problem

> **Status:** Living Architecture & Brainstorming Doc (2026-12-28)  
> **Scope:** `manaflow-ai/cmux` (Desktop App & `acpmux`), `manaflow-ai/cmux-platform` (Cloud v3 & `cmux-vmd`), `manaflow-ai/prism`, `manaflow-ai/cmuxterm-hq` / `leo-workspace` (`wt`, `lane-gh`, `cmux-gh`)  
> **Triggering Case Study:** Fixing `manaflow-ai/cmux#90653` (a 3-file Python/shell fix) from `cosmic-gray` required hitting a local `git fetch` refusal hook, SSHing to `cmux26`, burning 1 of 8 scarce worktree slots on a full 86k-file checkout despite a 0.02s Prism view existing, and killing a hung `gh pr create` caused by an unlinked `broker.sock` + 11–24 min silent broker timeout before re-running `gh pr create` back on `cosmic-gray`.

---

## 1. The X–Y Problem (Grounded in Measured Reality)

```mermaid
flowchart LR
    subgraph Today["Today (Split-Brain Y)"]
        A["Agent Brain on cosmic-gray"] -->|"git fetch refused (6.6 GB packs)"| B["Improvised SSH to cmux26"]
        B -->|"wt new forces full 86k-file worktree"| C["cmux26 (22 cmux checkouts, 85% disk)"]
        C -->|"unlinked broker.sock + 660s silent timeout"| D["gh pr create hangs"]
        D -->|"kill & bounce back"| A
    end
    subgraph Target["Target (Location-Transparent X)"]
        U["cmux Desktop App (UI only on Mac)"] -->|"Location-transparent WorkspaceHost"| W["Colocated Agent + Durable Workspace"]
        W -->|"24 KB / 0.02s Prism View"| P["Zero-Checkout diff / commit / push / pr"]
        W -->|"Heavy compile/test (Prism tree hash)"| R["Pooled Elastic Compute (Linux + macOS)"]
        W -->|"Single Capability Manifest"| G["Unified Auth / Hook / PR Broker"]
    end
```

### What we're *actually* looking for (X)
1. **Zero-cost reads & search** at latest `origin/<branch>` without touching a 6.6 GB local `.git` store (already **0.02s / 24 KB / 7 inodes** via Prism!).
2. **Zero-checkout writes, commits, pushes, PRs, and pooled tests** for lightweight changes — never burning a full 86k-file worktree slot on a shared Mac.
3. **Colocated agent + durable workspace** where every tool (`read_file`, `edit_file`, `git`, terminals, diffs) executes in one coherent host with no SSH tunnel gymnastics.
4. **Elastic, stateless build/test compute** (both Linux and macOS) dispatched by Prism tree hash — no pet Macs (`cmux26`), no 8-checkout caps, no stale mirrors.
5. **One consistent auth/hook/broker plane** across laptops, fleet Macs, and Cloud VMs.

---

## 2. Grounded Audit Across All 4 Layers (2026-12-28)

### Layer 1: Prism & `wt` (`cmuxterm-hq` / `leo-workspace` / `manaflow-ai/prism`)
**What already works:**
- Prism views (`RFD 0270`, formerly `0265`) take **24 KB / 7 inodes / 0.02s** vs **1,224 MB / 86,712 inodes / 26s** for a full `feat-cmux-next` checkout (or **37 MB / 31s** for an APFS `clonefile` clone).
- `prism-bench export STORE BASE HEAD DEST` already exports only changed files in <10ms.
- `tools/repo-tools` already implements O(depth × changed_files) bare-mirror `set_path` + `apply_by_mktree` + `commit-tree` + hook-checked bare-mirror `git push` (supported by `tools/git-hooks/pre-push` and `tools/push_tree_lint.py`), plus lease-checked `push_api()` fallback.
- `lane_fleet_test.py` (`cmux-ci test`) already builds deterministic 48 MiB tree-part packs + delta packs and dispatches tests straight to the GCP Linux pool (`cmux-next-linux`) with no PR required.

**Exact gaps found today:**
1. **`wt new` bypassed writable Prism views (`wt_cli.py:22512`)**: `direct_prism = True` forces every fresh `wt new` (even `--prism-view`) into a full linked worktree. Live result on `cmux26`: **22 `cmux` checkouts (48 total, 85% disk full)** despite `checkout_cap = 8` and 486 CAS fills cloning 103.6 GB.
2. **No zero-checkout commit/push/PR/test path in `wt_prism.py`**: `wt prism` stops at `materialize`, forcing any edit back into a full worktree.
3. **`cmux26`'s installed `prism-bench` is stale (`Dec 11 e4173ecabf60`)**: Lacks `ingest-commit` and `export-review` from `prism` HEAD (`832e727498f7`), forcing cold ingests onto slow locked `git archive | tar` (46/56 ingest errors were `.ingest.lock` held >30s).
4. **Blobless-mirror quick-ingest miss**: `prism_delta.stage` hit `ValueError: could not establish blob size` on `cmux26`, falling back to full locked ingest.

---

### Layer 2: Cloud v3 Durable Workspaces & Pooled Compute (`manaflow-ai/cmux-platform`)
**What already works (at `84fba4fd9243`, Wave 319):**
- **Tier 0 (`< 1 ms`):** Zero-wake Prism reads, list, stat, Blackbird trigram grep (`homeOffload.ts`, `prismWorkspaceClient.ts`).
- **Tier 1 (`21–80 µs` thaw):** Persistent KVM microVM Home per `(user, team, build_space)` via `cmux-vmd` + `cmux-vmm` + `cmux-vmm-jailer`, freezing at 0 ms turn boundaries (`cgroup.freeze`).
- **Host-local `cacheproxy` (port 7072):** Singleflight public registry proxy (crates/npm/pypi/apt), team CAS, and BLAKE3 read-through to R2 `prism-blobs`.
- **Host-terminated `cmux-acpmux-v3-mux` (`127.0.0.1:9464`):** Multi-device attach while guest microVM stays frozen.
- **Atomic `workspace_bootstrap.rs`:** Scoped `cmux_ghcap_*` GitHub broker + `cmux_cachecap_*` cache grant with rollback.
- **1-click Move to Cloud / Move to Local** landed in `cmux#90249`.

**Exact gaps found today:**
1. **Split Home API surfaces (`src/worker.ts:1648–1659`)**: Public `/v1/homes/*` (`HomesRoutes.ts`) omits `runtime`, so `POST /v1/homes` returns `noMachine(...)` while live `cmux-vmd` routing lives separately on `/v1/cloud/v3/*`.
2. **Not yet flipped on for internal `*@cmux.com` dogfooding in prod**: `CLOUD_V3_HOMES` isn't set in prod `wrangler.jsonc`; Wave 299–319 `cmux-vmd`/`cmux-vmm` + dev-complete rootfs (`#5423`) aren't rolled onto the live Genoa cell yet; `acpmux_mux_wire` defaults OFF.
3. **~130 merged library crates not wired into the hot path**: Including `shared_daemon_pool.rs` (shared LSP/compiler daemons) and `zero_config_rbe.rs`.
4. **No Mac FSEvents ↔ `homeSyncProxy.ts` client bridge yet (Wave 245B)**.
5. **Linux-only Homes + 64 KB `homeOffload.ts` cap**: No transparent stateless macOS build/test RPC (via Prism tree digest) yet for `xcodebuild` / SwiftUI tests, and ACP adapters aren't pre-baked in rootfs.
6. **Single bare-metal cell**: Needs a 2nd live cell for HA/teleport and hosted Vault to unblock `cloud-environments-DESIGN.md` secrets.

---

### Layer 3: cmux Desktop App (`manaflow-ai/cmux`, `feat-cmux-next`)
**What already works:**
- Remote Markdown/Code editing over `fs-v1`, read-only Remote Diff over `AgentPaneGitLink`, `loopback-forward-v1` localhost browser proxy, `CloudChatFocus` routing for Cloud v2 chats, and `NewTabChoiceMemory`.

**Exact gaps causing the `cosmic-gray` → `ssh cmux26` loop:**
1. **Default placement aggressively biases to local `cosmic-gray`**:
   - `runLocationDefault.ts` previously ignored SSH/acpmux peers (`placeOf()` returned `undefined` for non-cloud peers) — **fixed in Wave 1 T3**.
   - `lastNewChatPlace` lives globally in webview `localStorage` (any quick local chat clobbers your repo's remote host).
   - `agentPane.newChatsIn` (`AgentPaneComposerSetting.swift`) only accepts `"local" | "cloud"` (no `peer:<name>` or `auto`).
   - `_acpmux/place_chat` (`place.rs`) only checks local CPU/RAM pressure (`host_pressure`), ignoring repo policy and devbox availability.
   - No repo-level placement hint in `.cmux/` (`.cmux/setup.json`, `.cmux/machine.toml`, `.cmux/harnesses/` are scattered with no host-preference contract).
2. **Peer-chat tool routing bugs push users back to local chats**:
   - **`AgentTabs+Wiring.swift` (`openToolScoped`)**: Opened a **local** terminal on this Mac (in `~`) instead of routing to `peerDaemon` for SSH/acpmux peer chats — **fixed in Wave 1 T3**.
   - **`ViewerHandlers.swift` (`openMarkdownFile`) & `AgentHandlers.swift` (`file.open`)**: Checked `pane.daemon.isLocal` (which is `true` for a peer chat in a local workspace) and looked up the remote file path on local disk instead of `peerDaemon` — **fixed in Wave 1 T3**.
   - **`MachineRegistry+Peers.swift` (`canonicalPeerMachineID`)**: Fails closed when an acpmux peer isn't identically matched in `MachineRegistry`, requiring exact route/machine identity for remote Files, Diff, Terminal, and File Opens.
3. **Remote Diff & Files parity gaps**: Remote Diff is strictly read-only (`commit`/`stage`/`revert` throw `remoteUnsupported`), `branchList` returns empty, large files hit `patch_truncated`, PR badge is hidden, `RemoteFileChangeWatch` polls every 2s, and remote image/PDF previews + folder pickers are disabled.

---

### Layer 4: Auth / Hook / Broker Plane (`lane-git-guard`, `gh-quota-shim`, `lane-gh`, `cmux-gh`)
**Exact root causes of today's split-brain & `cmux26` `gh pr create` hang:**
1. **Unlinked `broker.sock` on `cmux26`**: `/Users/cmux/.cache/lane-gh/broker.sock` was deleted from disk while LaunchAgent PID `68826` (`acpmux machine broker-forward`) still held the unlinked FD → `fleet_git_carrier.py` in a continuous `ConnectionRefusedError` storm, and `lane-gh` fell through to a flapping `datapacket-1` relay.
2. **11–24 minute silent write timeouts (`lane-gh` L5597–5743, `lane_gh_deadline.py`)**: Writes (`lease_acquire`, `pr_create`) have `may_fail_over() == False`, `CALL_S = 660s`, `DEFAULT_S = 1440s`, and **zero stderr progress output** after `session-footer` (including silent `lease_client.write_lock()` polling every 20ms up to 1440s, and unbounded `base_red_dup_why` / `same_fix_note` calls with no 20s timeout thread).
3. **`gh_login_write_gate.py:245` split-brain trap**: For `manaflow-ai/cmux` (`author_checked_repos`), it returns `(0, "")` *before* checking `broker_client(env)` at L264 — dropping loginless fleet Macs (`cmux26`) onto an unauthenticated local `gh` or a dead rate-limit latch. Also `broker_client()` checks only `broker.sock`, not `carrier.sock` / `carrier_primary()`.
4. **4-way independent host detection & double-running hooks**: `lane-git-guard`, `gh-quota-shim`, `lane-gh`, and `cmux-gh` each compute host class differently and run overlapping preflight hooks with different timeout rules.

---

## 3. Execution Roadmap & Live Track Ledger

### Wave 1 — Shipping Now (Parallel Helpers)
| Track | Target Repo | Scope | Impact |
|---|---|---|---|
| **T1: Prism Zero-Checkout Write/Commit/Push/PR** | `cmuxterm-hq` / `leo-workspace` (`tools/wt_prism.py`, `tools/wt_cli.py`) | Add `wt prism diff`, `wt prism commit`, `wt prism push`, `wt prism pr` using `prism-bench export` + `repo-tools` O(depth) bare-mirror `mktree` + `commit-tree` + hook-checked bare-mirror `git push`, plus `--view-only` opt-in in `wt new` | Zero worktrees & zero `checkout_cap` slots for lightweight fixes (~100 ms vs 31s / 86k inodes) |
| **T2: Kill `cmux26` `gh pr create` Hangs & Auth Split-Brain** | `cmuxterm-hq` / `leo-workspace` (`tools/gh_login_write_gate.py`, `tools/lane-gh`, `tools/lease_client.py`, `tools/mac_lane_agents.py`) | Fix `author_checked_repos` loginless-Mac trap + `carrier_primary` check; add >2s lock-wait stderr progress & bounded 20s `base_red`/`same_fix` timeout & interactive `pr_create` deadline; detect unlinked `broker.sock` in carrier watch | Eliminates silent 11–24 min hangs and `ConnectionRefusedError` storms on fleet Macs |
| **T3: cmux App Peer-Chat Tool Routing & Smart Placement** | `manaflow-ai/cmux` (`feat-cmux-next`) | Fix `AgentTabs+Wiring.swift` (peer-chat Terminal → `peerDaemon`), `ViewerHandlers.swift` / `AgentHandlers.swift` / `AgentTabContent.swift` (peer-chat Markdown & file opens → `peerDaemon`), and `runLocationDefault.ts` / `lastNewChatPlace.ts` (treat SSH/acpmux peers as first-class folder history) + commit this RFD | Peer chats stop dropping users into local `~` / local disk; repo folders remember their devbox |
| **T4: Unify `/v1/homes/*` Runtime Wiring** | `manaflow-ai/cmux-platform` (`main`) | Wire `HomesRuntime` in `src/worker.ts` onto the live `cmux-vmd` Home runtime (eliminating `noMachine(...)` split-brain between `/v1/homes/*` and `/v1/cloud/v3/*`) | One canonical Cloud v3 Home API for CLI, SDK, and App |

### Wave 2 — Next Up (Ready to Spec & Dispatch)
- **`wt prism test`**: Dispatch `wt prism` tree snapshots straight to `lane_fleet_test.py` (`cmux-ci test`) without requiring a git working tree, + pass `--clone` / `--path` in `wt prism run`, + roll `prism-bench` HEAD (`ingest-commit`) to `cmux26`.
- **Repo Placement Manifest (`.cmux/environment.toml` / `cmux.setup/v2`) + `_acpmux/place_chat` v2**: Repo-level placement hints (`prefer: "cloud" | "devbox"`, `localGitFetchRestricted: true`) + capability-aware Auto routing + per-project `NewTabChoiceMemory` (`UserDefaults` → daemon `projects.overlay`).
- **Cloud v3 `*@cmux.com` Phase 1 Dogfood Flip**: Roll Wave 299–319 `cmux-vmd`/`cmux-vmm` + dev-complete rootfs (`#5423` + pre-baked ACP adapters), enable `--acpmux-mux-url` + `--cache-proxy-dir`, bind prod secrets, flip `CLOUD_V3_COHORT_EMAIL_DOMAINS="cmux.com"`.
- **Writable Remote Diff + Event-Driven Remote Files**: Lift `isRemote` guard via `AgentPaneGitLink.userMutate`, add `git.branches` + `git.blob` RPCs, replace 2s `fs.stat` polling with `fs.watch`, serve remote image/PDF previews over `cmux-page://`.

### Wave 3 — Bigger Bets (Brainstorm & Iterate)
- **Stateless Pooled macOS Build/Test RPC**: Send a Prism tree hash from a Linux Cloud v3 Home (or laptop) to a pooled Apple Silicon runner (`xcodebuild` / `swift test` via `fleet-cas`), streaming stdout/artifacts back — retiring pet Macs (`cmux26`) completely.
- **Single Host Capability Manifest**: Replace 4-way host detection (`lane-git-guard`, `gh-quota-shim`, `lane-gh`, `cmux-gh`) with one enrolled capability file + single preflight hook pipeline.
- **Thin Local Mode on `cosmic-gray`**: Default local agents on `cosmic-gray` to Prism views pulling from remote CAS (`PRISM_REMOTE_URL` / R2) with `prism-attach` on demand — zero 6.6 GB local `.git` packs, zero swap storms, and local Mac FSEvents ↔ `homeSyncProxy.ts` Merkle sync (Wave 245B) when editing locally in an IDE.
- **Cloud Chief DO Brain (`pi-durable`) + Cloud v3 Home Hands**: `$0`-idle always-on orchestration with `21–80 µs` microVM thaw on tool execution.

---

## 4. Open Questions for Future Us to Brainstorm
1. **Default execution target for `manaflow-ai/cmux` once Cloud v3 Phase 1 flips**: Should new chats in `cmux` default to **Cloud v3 Linux Home + pooled Mac build RPC**, or **Prism view on `cosmic-gray` + remote test dispatch**? (Can both share the exact same Prism tree-hash contract so switching mid-chat is instant?)
2. **Should `wt prism commit/push` ever materialize on pre-push hook failure, or run `push_tree_lint` / fast-tier checks directly in `prism-attach --path`?** Running hooks in a partial `prism-attach` scratch dir keeps even heavy hook runs zero-worktree.
3. **Where should per-repo host preference live?** Portable repo hint in `.cmux/setup.json` (`prefer: "devbox" | "cloud"`) + personal binding in daemon `projects.overlay` (`devbox -> cmux26` or `cloud -> env_id`), so teammates don't inherit each other's hostnames.
4. **Remote Diff mutation trust boundary**: Is `AgentPaneGitLink.userMutate` (signed person-gesture) sufficient to unlock stage/commit/revert on remote diffs, or should Cloud v3 Homes also support optimistic local patch staging?
5. **When do we retire pet Macs (`cmux26`) as interactive agent hosts altogether?** Once (a) Cloud v3 `*@cmux.com` is live, (b) `wt prism commit/push/pr/test` is default, and (c) pooled macOS `xcodebuild` RPC exists, `cmux26` becomes just another stateless Apple Silicon runner in the pool.
