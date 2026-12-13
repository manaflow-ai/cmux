# Partial-Build Patching & Live-Code Coverage

How much of `feat-cmux-next` hot-patches without a full app rebuild, where the remaining rebuild wall sits, and the path to sub-5-second partial-module patching in DEV builds.

## Empirical Breakdown (500 Merged Commits on `feat-cmux-next`)

Measured across 500 consecutive first-parent commits ending at `37c597a20420` (2026-12-12) using `scripts/cmux-next/live_apply.py`:

| Class | Commits (of 500) | Share of Mac-app commits (152) | Delivery path |
|---|---:|---:|---|
| `no-app` | 322 | — | Docs, CI, scripts, tests, backend (no Mac build) |
| `ios-only` | 26 | — | iOS / `CmuxMobileFFI` / `CMUXMobileCore` (no Mac build) |
| `daemon` | 102 | **67.1%** | `hot-apply.py` / `cmux live start --rust` (terminals kept) |
| `web-live` | 17 | **11.2%** | `cmux live start` / Vite HMR / signed web OTA |
| `swift-live` | 13 | **8.6%** | `scripts/live-code/patch.py` + `CmuxLiveCode` |
| `rebuild` (before fixes) | 20 | **13.2%** | Full incremental app build |
| `rebuild` (after false-rebuild fixes) | 17 | **11.4%** (of 149) | True native structural / ABI changes |

- **Live-patchable share of Mac-app commits:** **86.8%** (132/152) before -> **88.6%** (132/149) after removing false rebuilds (`Packages/Shared/CMUXMobileCore/`, `agent-chat/`, `.claude/`).
- **100% of recent `swift-live` commits** touched modules outside `CmuxNextApp` (`CmuxNextAgentPane`, `CmuxNextSettings`, `CmuxNextHomeEngine`, `CmuxNextBridge`, `CmuxNextLayout`, `CmuxNextAccounts`, `CmuxNextSidebar`, `CmuxNextControl`, `CmuxNextDesign`), which is why single-pass all-module command caching in `patch.py` matters.

## What Drives the Remaining 11.4% Rebuild Wall

Breakdown of the 17 true `rebuild` commits in that 500-commit window:

1. **Swift structural edits (`16 / 17 = 94%`):**
   - `stored property`: **15 commits**
   - `signature`: **4 commits**
   - `enum case`: **2 commits**
   - `type or conformance`: **1 commit**
   - `outside live-code modules` (`CmuxAgentBrands`): **1 commit**
2. **Objective-C++ CEF shim (`1 / 17 = 6%`):** `CEFShim/src/shim_browsing_data.mm` (`libcmux_cef_shim.dylib`).

Two structural properties of those 16 Swift rebuilds unlock partial-build patching:

- **73% (11/15) of stored-property rebuilds** changed only `private` or `internal` stored properties — **zero public ABI change** to any other module.
- **50% (8/16) of Swift structural rebuilds** touched **only a single Swift module** (`CmuxNextSidebar`, `CmuxNextHomeEngine`, `CmuxNextAgentPane`, `CmuxNextActions`, `CmuxNextCompat`, `CmuxNextApp`).

## Measured Patch & Build Latencies (`cmux35`, Xcode 27.2, Swift 6.4.2)

| Layer / Path | Measured latency | State kept |
|---|---|---|
| Package resource hot-overlay (`scripts/live-code/patch-resources.py`) | **< 0.05 s** | App process, windows, sessions |
| Web UI HMR (`web-live`) | **0.7 – 2.8 s** | App process, windows, sessions |
| Prebuilt Rust daemon swap (`hot-apply.py`) | **2.4 – 5.1 s** (handoff 1.2–2.4 s) | App pid, terminals |
| Swift live-code patch (`patch.py` + `CmuxLiveCode`, incl. new files) | **1.9 – 4.5 s** (load 40–135 ms) | App process, windows, `@State`, sessions |
| Local incremental `cmux-tui-core` daemon build + swap | **28 – 42 s** | App pid, terminals |
| Warm incremental Debug `reload.sh` (quiet 30-core Mac) | **111 s** (build 82 s, relaunch 23 s) | Sessions (process restarts) |
| Warm slot incremental `rebuild` (`cmux35` `slot-a`, 14 runs) | **p50 1037 s** (min 753 s, max 1406 s) | Sessions (process restarts) |

## Next Steps Toward 95%+ Sub-5s Partial Patching

1. **Dev-only dynamic leaf feature `.dylib` modules (`CMUX_DEV_DYNAMIC_MODULES=1`):**
   Build the highest-churn leaf feature modules (`CmuxNextSidebar`, `CmuxNextHomeEngine`, `CmuxNextAgentPane`, `CmuxNextActions`, `CmuxNextTabs`, `CmuxNextBrowser`, `CmuxNextSettingsWindow`, `CmuxNextAccounts`) as dynamic libraries embedded in `Contents/Frameworks/` in Debug builds (leaving Release/NIGHTLY linking unchanged). Because 73% of stored-property edits are `private`/`internal`, changing a stored property, enum case, or internal signature inside one leaf module only recompiles that module's edited file and relinks one small `.dylib` (~2–4 s), then swaps it in `Contents/Frameworks/` across `cmux app quit --keep-sessions` (~1.5 s) — the same warm-swap UX `hot_apply_ffi.py` already uses for `libcmux_app_ffi.dylib`. Adding `-enable-library-evolution` to those dev dynamic targets extends the same 3–5 s swap even to `public` stored-property and enum-case additions.
2. **Pre-nightly combined `cmux app try` / `hot-apply` overlay:**
   Combine published web bundles + team-signed daemon + additive `libcmux_app_ffi.dylib` + `patch-resources.py` + `patch.py` (when a live-code build is active) into a single fast overlay so newly merged `feat-cmux-next` commits land on running dev/side copies in seconds before the next NIGHTLY finishes building.
3. **Break the `cmux-tui-core` `server`/`mux` cycle:**
   Cutting the crate cycle in `cmux-tui-core` (documented in [hot-reload.md](hot-reload.md#the-daemons-rust-live)) drops local incremental Rust daemon rebuilds from ~29 s toward <5 s.
