# Transcript & Loading Performance Baseline (and Native Rewrite Contract)

This document locks in the measured performance floors, visual stability invariants, and
architectural watch-outs for the agent chat transcript, non-agent pages, and native macOS pane
loading handoff.

Any future rewrite of the transcript (for example, to native Swift + Metal) or change to pane
boot/snapshot handoff **must match or beat** the numbers and invariants recorded here, and verify
them against the reproduction commands below.

Related references:
- [Bench coverage map](../benches/coverage-map.md) (scale fixtures: 1,100 workspaces, 10,789 sessions, 100k-row / 1 GB transcripts, 20 concurrent streaming chats)
- [Interactivity QoS](./interactivity-qos.md)
- [Network-conditions baseline](./network-conditions-baseline.md)

---

## 1. Hard Visual Stability & 120 Hz Frame Floor

Enforced by the 120 Hz UI-proof suites (`scripts/cmux-next/ui-proof-suites/transcript-scroll-120hz.json`,
`scripts/cmux-next/ui-proof-suites/thread-minimap-rail.json`, wired into CI in `#87352` / `#87378`)
and Playwright load harnesses:

| Metric | Hard Target / Floor | Latest Live Measurement | Source |
| --- | --- | --- | --- |
| Main-thread work per frame (`p95`) | **<= 8.33 ms** (120 Hz budget) | `0.53–0.63 ms/frame` (`thread-minimap-rail`) | `#87352`, `#87378` |
| Main-thread work per frame (`p99`) | **<= 11.5 ms** | — | `transcript-scroll-120hz.json` |
| Dropped frames (`max_dropped_pct`) | **<= 2.0%** (<= 3 frames) | `0` | `transcript-scroll-120hz.json` |
| Cumulative Layout Shift (`CLS`) | **0.0** | `0.0` | `#87352`, `#87462`, `#87464` |
| Forced synchronous layouts | **0** | `0` | `transcript-scroll-120hz.json` |
| `shiftFrames` / `blankAfterContent` | **0 / 0** | `0 / 0` | `#87464` |
| Post-swap prompt-rail flicker (`railFrames`) | **0 frames** | `0` (median over 3 runs) | `#87464` |
| Horizontal overflow | **0 px** | `0` | `transcript-scroll-120hz.json` |

---

## 2. Transcript Streaming & Hot-Path Baselines (200 Turns / 2,000 Rows)

Measured by `webviews/bench/transcript-hotpaths.bench.ts` and guarded by
`webviews/test/transcript-hotpaths-perf.test.tsx` (2,363 assertions across 47 parity/perf tests,
landed in `#86831`, commit `194e62402853`):

| Hot Path (200 turns / 2,000 rows) | Before | After (`194e62402853`) | Delta / Win |
| --- | --- | --- | --- |
| `sameList` unchanged (every `App` render / composer keystroke) | `2.37 µs` | **`0.013 µs`** | **182× faster** (`O(1)` reference fast path) |
| `sameList` streaming tail update | `5.77 µs` | **`0.41 µs`** | **14.1× faster** |
| `referenceScopes` streaming tail | `17.2 µs` | **`1.35 µs`** | **12.7× faster** (eliminated per-chunk Map clone) |
| `splitSilentTurns` streaming | `38.3 µs` | **`3.69 µs`** | **10.4× faster**; downstream prefix walks **`416,430 → 0`** |
| `withWaitingRows` streaming | `32.0 µs` | **`9.70 µs`** | **3.3× faster**; downstream prefix walks **`420,000 → 0`** |
| `markdown_parse` (200 replies) | `1.26 ms` | **`0.76 ms`** | **1.65× faster** (`−56%` p95) |
| `inline_render` (200 replies) | `5.73 ms` | **`2.28 ms`** | **2.51× faster** |

---

## 3. Agent Chat Cold Load, Relaunch Snapshot Swap & Wire Baselines

Measured in real headless Chromium 157 on the Linux CI fleet via
`webviews/bench/first-load-after-restart.bench.ts` (`CONTENT=rich`, `TURNS=60`, PR `#87464`):

| Metric (`CONTENT=rich`, `TURNS=60`) | Before (`49a942743db`) | After (`#87464`) | Delta |
| --- | --- | --- | --- |
| `reopen` `railFrames` (flicker frames after swap) | `10, 8, 9` (median `9`) | **`0, 0, 0`** (median `0`) | **−100%** |
| `reopen` `bytesDown` / `wireDown` | `154,951 B` | **`78,190 B`** | **−49.5%** |
| `reopen` `attachSent → attachAnswered` | `283 ms` | **`0–3 ms`** | **−99%** |
| `reopen-no-copy` `bytesDown` / `wireDown` | `155,224 B` | **`78,424 B`** | **−49.5%** |
| `down` (`HEIGHT_DELTA=28 px`) `railFrames` | `1` (`14 px` rail jump) | **`0`** (`railAt: []`) | **−100%** |
| `down` (`HEIGHT_DELTA=28 px`) `swapMs` | `2,669 / 2,337 ms` (`600 ms` stall) | **`742–1,425 ms`** (`0 ms` stall) | **−600 ms+ stall gone** |
| `down` (`HEIGHT_DELTA=28 px`) `settledMs` | `2,675 / 2,347 ms` | **`752–1,444 ms`** | **−46% to −72%** |
| `offscreenMotion` `mountAnimationSelector` in V8 load profile | `75.85 ms` mean (`107–120 ms` cold/reopen) | **`0.00 ms`** in first-content-to-settled | **Removed from hot path** |
| Concurrent `_acpmux/harness/health {}` RPCs on boot | `3` | **`1`** | **−67%** |
| `layoutShift` / `shiftFrames` / `blankAfterContent` | `0 / 0 / 0` | **`0 / 0 / 0`** | Preserved |

---

## 4. Non-Agent Pages First-Paint & Hydration CLS Baselines

Measured across 19 non-agent pages in real headless Chromium with
`PerformanceObserver({ type: "layout-shift" })` mirroring `PagePaintProbe.swift`
(`webviews/test/pages-first-paint-no-cls.test.ts`, PR `#87462`):

| Page | Before (`hold`, `busy@paint`, `nodes@paint → final`, `CLS`) | After (`#87462`) |
| --- | --- | --- |
| `home-channels` (Chief Home) | `hold=false`, `nodes=0 → 237` (blank), `CLS=0.0057` (1 shift on `.lg-list-rows`) | **`hold=true`**, `busy=false`, **`nodes=237 → 237`**, **`CLS=0`** |
| `apps` | `hold=false`, `busy=true` (skeleton), `nodes=54 → 104` | **`hold=true`**, `busy=false`, **`nodes=104 → 104`**, **`CLS=0`** |
| `history` | `hold=false`, `nodes=19 → 125` (empty shell) | **`hold=true`**, **`nodes=125 → 125`**, **`CLS=0`** |
| `stash` | `hold=false`, `nodes=6 → 80` (empty shell) | **`hold=true`**, **`nodes=80 → 80`**, **`CLS=0`** |
| `keybindings` | `hold=false`, `nodes=41 → 338`, `CLS=0.0001` (1 shift) | **`hold=true`**, **`nodes=338 → 338`**, **`CLS=0`** |
| `forum` | `hold=false`, `busy=true` (`"Loading the forum…"`), `nodes=2 → 97` | **`hold=true`**, `busy=false`, **`nodes=97 → 97`**, **`CLS=0`** |
| 10 other pages (`bookmarks`, `feed`, `files`, `tasks`, `cloud`, `passwords`, `artifacts`, `stats`, `chief-usage`, `chief-views`) | `hold=false` (empty/loading flash under real IPC latency) | **`hold=true`**, **`CLS=0`** |
| `diff`, `editor`, `terminal-history` | Revealed blank/loading shell prior to first render/attach | **`hold=true`** until first real render/attach (`PAINT_AFTER_LIMIT_MS = 400 ms` bound) |

Boot subscriptions & initial reads are parallelized (zero serial IPC waterfalls) across
`home-channels`, `apps`, `history`, `feed`, `keybindings`, and `chief-views`.

---

## 5. Native macOS Pane Cover & Relaunch Handoff Invariants

Guarded by `Packages/macOS/CmuxNext/Tests/CmuxNextAgentPaneTests/AgentPaneCoverHandoffTests.swift`
(PR `#87459`):

1. **Omnibar & split-prefetch move covers**: Moving or split-prefetching a pane must preserve the
   full omnibar-row picture and pane dimensions without cropping or collapsing the top chrome.
2. **Half-point geometry, backing scale & live theme sync**: Document covers must match half-point
   bounds, draw at the exact whole backing scale, and update live if the user switches themes while
   covered.
3. **Reload commit gating & consecutive reload reset**: Reload covers must wait for an actual
   committed document of the *new* navigation and reset settle state if a second reload starts
   before the first settles.
4. **Owed-frame hide gate with bounded deadline**: Hiding a moved page must wait for the pending
   rendered frame (never tearing away early to a blank frame) and clear cleanly on a hard deadline
   if the renderer stalls.

---

## 6. Swift / Metal Transcript Rewrite Contract — What to Watch Out For

Every failure mode below actually occurred in production on the webview transcript and cost real
frames, visible jumps, or multi-hundred-millisecond stalls. A native Swift/Metal rewrite **must**
design these out structurally from Day 1 rather than rediscovering them at scale:

### 6.1 Streaming & Large-Transcript Scaling (`2,000–100,000` rows)
1. **Strict `O(1)` settled-history invariance per token chunk** (`#86831`):
   - Every streaming chunk (`agent_message_chunk`, `agent_thought_chunk`, tool progress) must only
     touch the active tail turn/row.
   - Never re-walk, re-diff, or clone turn-level lookup maps across settled historical rows on
     render, keystroke, or streaming delta. Carry an explicit immutable prefix watermark
     (equivalent to `noteKeptPrefix` / persistent structural sharing) all the way from the data
     store into layout and Metal vertex/glyph buffer generation.
2. **Zero pre-first-frame global scans** (`#87464`):
   - `offscreenMotion.ts` scanning global CSSOM rules burned **107–120 ms** synchronously on every
     cold/reopen load (hotter than all of React rendering).
   - On Frame 1, do strictly `O(visible viewport)` work. Never synchronously scan global theme
     tables, animation registries, or offscreen row heights before presenting the first frame.
3. **Cheap pre-filters before rich text / regex / syntax passes** (`#86831`, `#86737`):
   - Plain prose must short-circuit via cheap byte/character-class scans before running Markdown,
     timestamp (`\d:\d` / `\d ?[ap]m`), commit-SHA, bare-filename, or soft-break passes.
   - The Markdown inline parser must be strictly linear-time on adversarial 32k+ unclosed
     delimiters, handle nested emphasis (`**... *(...)*:**`) and `<br>` inside table cells, and
     avoid flicker when streaming synthetic closing delimiters (e.g. trailing spaces inside bold
     like `**the **`).

### 6.2 Scroll Stability, Anchoring & Layout Shifts (`CLS = 0`)
4. **Shared transform layer for bottom-stack animations & overlays** (`#86737`):
   - When the composer grows/shrinks on newlines, the composer hat opens/closes, or a send glide
     translates the bottom-pinned transcript, **annotations, highlights, selection toolbars, and
     inline badges must share the exact same transform/layer** as the transcript content so they
     ride GPU translations with **0 px drift** and **0 per-frame CPU layout**.
5. **Scroll anchor stability across older-page prepends, flings & overscroll** (`#87156`):
   - Prepending older history pages must clamp the scroll anchor to the visible viewport row and
     **defer reserve/height-estimate adjustments while the user is actively flinging/scrolling**
     so momentum never teleports.
   - Preserve past-end overscroll anchors during live commits, and reset stale collapse/fold
     measurement caches on session switches.
6. **Zero implicit transitions on attach, session switch & cover swap** (`#87464`):
   - Explicitly disable implicit CoreAnimation / Metal interpolation (`CATransaction.setDisableActions(true)`)
     on initial mount, session switch, and cached-snapshot-to-live swap.
   - Draw auxiliary scroll-rail / minimap ticks synchronously on the swap commit frame so the rail
     never fades or jumps (`railFrames = 0`) after the cover lifts.

### 6.3 Relaunch, Cached-Cover Swap & Wire Efficiency
7. **Re-project centered overlays for viewport height deltas before cover swap** (`#87464`):
   - If a relaunched window opens with a slightly different height than its saved snapshot (e.g.
     a `28 px` tab/omnibar delta within height slack), re-project centered overlays (such as the
     scroll rail) to the new height *before* comparing live-vs-cover geometry. Skipping this causes
     both a visible jump (`14 px`) and a full swap-match timeout stall (`+600 ms`).
8. **Early-attach capability negotiation & boot RPC coalescing** (`#87464`, `#87462`):
   - Pre-opened early attach connections must negotiate protocol capabilities (e.g.
     `settled-attach-v1`) cleanly so the live consumer never rejects the prefetched frame and
     re-downloads the entire transcript (`2×` wire bytes, `+280 ms`).
   - Coalesce concurrent identical boot/status RPCs (e.g. harness health) and run independent boot
     subscriptions in parallel rather than serially.
9. **Bounded first-paint hold gate (zero blank/skeleton flashes)** (`#87462`, `#87459`):
   - Hold cover dismissal / first reveal until the initial data/rows have hydrated and committed a
     real frame (bounded at `<= 400 ms` fallback so a stalled backend never deadlocks visibility).
   - Never render empty-state copy above a list container while `loading == true` (that single
     pattern caused `CLS = 0.0057` on Chief Home when the empty banner unmounted).

---

## 7. Reproduction & Verification Commands

Run these to verify any change or native rewrite against the locked-in baselines above:

```sh
# 1. Transcript streaming & Markdown hot paths (200 turns / 2,000 rows)
cd webviews && bun run bench/transcript-hotpaths.bench.ts
cd webviews && bun test test/transcript-hotpaths-perf.test.tsx

# 2. Agent chat cold load, relaunch snapshot swap, rail flicker & wire bytes (real Chromium)
cd webviews && CONTENT=rich TURNS=60 bun run bench/first-load-after-restart.bench.ts
cd webviews && CMUX_BROWSER_TESTS=1 bun test test/agent-pane-chat-snapshot.test.ts test/chat-snapshot-handover-no-cap.test.ts

# 3. Non-agent pages first-paint hold & CLS = 0 (real Chromium)
cd webviews && CMUX_BROWSER_TESTS=1 bun test test/pages-first-paint-no-cls.test.ts

# 4. 120 Hz scroll, frame-time & minimap UI-proof suites
python3 scripts/cmux-next/ui_proof_suites.py --suite transcript-scroll-120hz
python3 scripts/cmux-next/ui_proof_suites.py --suite thread-minimap-rail

# 5. Native macOS pane cover & reload handoff invariants (on macOS / fleet)
cmux-ci run --class light --script scripts/ci/package-test-lane.sh -- \
  suite Packages/macOS/CmuxNext AgentPaneCoverHandoffTests
```
