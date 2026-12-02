---
goal: RFD 0167 row 12: one chat supervises 16 worktree children across local and cloud with no UI frame over 16 ms while all stream (now <= 7 ms)
why: RFD 0167 A2 row 12: Devin Bots, Cursor Projects, Amp Spaces, Conductor 0.95 and Replit Missions all shipped coordinator agents in 10 weeks; none spans local and cloud
done_when: NOW's competitive.orchestrator.p99_frame_ms_16_children is <= 7 ms.
check: metric competitive.orchestrator.p99_frame_ms_16_children
product_paths: [Packages/macOS/CmuxNext/Sources/CmuxNextAgentLanes, webviews/src/agent-session]
op: "<="
target: 7
unit: ms
ceiling: 1.2
ceiling_basis: "1.2 ms measured idle p99 for the same Chromium pane with 16 children and no streaming (301 frames, cmux#54205). The 7 ms target is 5.8 ms above that reference."
owner: fs-agent-lane-49/goal-competitive-orchestrator-16-a-1
appetite: 3d
replan_after: 30m
created: 2026-11-24T13:16:03Z
status: active
next: "next RFD 0167 row: the same 16-children p99 with the children on Cloud machines; the RFD 0167 decide lane assigns it"
---

Written by `goal new` from: "RFD 0167 row 12: one chat supervises 16 worktree children across local and cloud with no UI frame over 16 ms while all stream".

## Ceiling

- The measured reference for eliminating all stream work is **1.2 ms idle p99**. The original Chromium run
  measured the same pane with the parent and 16 children listed and no stream traffic. Its 301 idle frames had
  p50 0.2 ms, p95 0.8 ms and max 1.8 ms. The 7 ms target is 5.8 ms above that idle reference. Idle p99 varies by
  host and run, so a comparison carries its own paired idle sample. [Original benchmark](https://github.com/manaflow-ai/cmux/pull/54205)
- On December 2, NOW selected **80.3 ms**, 73.3 ms above the target. The selected ovh-1 run had 2.3 ms idle p99.
  The 78.0 ms difference between the two p99s describes the gap for that run. Its 970 dropped frames and
  10,494 ms of long tasks call for reproducing the stall before attributing the gap to routine row layout.
  [Published probe](https://github.com/manaflow-ai/cmuxterm-hq/actions/runs/46790390930)
- The largest measured opportunity in the two double-rate traces was the transcript's synchronous
  `queueDrawn` height read. It forced 10.83–12.80 ms/s of layout and 33.08–37.46 ms/s of style recalculation.
  The follow-up census found 803 cached assistant heights read again with an unchanged result across four
  windows. Every repeat combined a reply-room change with another frame input. The candidate defers the read
  for one CSS transition. Its first published-rate comparison reached 5.0 ms p99 with a 22.5 ms base. The
  twice-rate comparison still needs idle-qualified candidate windows. [Candidate verification](#reply-room-candidate-verification)
  [Trace](https://github.com/manaflow-ai/cmux/actions/runs/46825054715)
  [First census](https://github.com/manaflow-ai/cmux/actions/runs/46830469388)
  · Follow-up: `cmux-ci log 2269eba80c39a5b3b7b6200c --full`.
- The next named opportunity was the pinning read, which forced 6.11–6.94 ms/s of layout and 6.52–11.73 ms/s of
  style recalculation. The candidate removed that read and total forced layout rose in both passes, from 34.43
  to 37.16 ms/s and from 22.52 to 34.19 ms/s. Its selected p99 rose in both passes at both workloads.
  [Paired profile](https://github.com/manaflow-ai/cmux/actions/runs/46825054715)

## Preconditions

- The riskiest assumption is that routine stream work explains the overnight tail. Run the outlier commit, the
  candidate's base and its head on one runner at the goal rates. Compare paired idle and streaming p99, dropped
  frames and long tasks to see whether the outlier follows the commit.
- The height-read opportunity depends on repeated, unchanged measurements reaching a synchronous geometry read.
  Count those by row kind and observer guard at the goal rates and twice those rates before changing eligibility.
- The benchmark uses the shipped agent pane entry with a synthetic stream for one parent and 16 children split
  between local and Cloud. Re-measure idle p99 in each run and retain the Chromium frame, drop and long-task rows.

## Measured cuts

- Baseline session-list path: 6.3 ms p99, 1.2 ms idle p99, 0 dropped frames over 20 s at 203 events/s and 32 list changes/s (cmux#54205).
- Exact-head census run (cmux `9bf711e34b4476620d880362dda858f76c386bca`, 2026-11-25T12:52Z): 6.7 ms p99, 1.0 ms idle p99, 0 dropped frames, 1 frame over 16 ms, 0 long tasks, 203.85 events/s and 32.05 list changes/s over 1,200 frames. The render census counted 421 live thinking renders and 697 transcript renders across the 20-second window. The target is met by this run, with 9.3 ms of p99 budget remaining.
- Duress run at 2x parent and child rates and 2x list-change rate (10 s, same head): 21.1 ms p99, 7 dropped frames, 28 frames over 16 ms, 0 long tasks, 408.7 events/s and 64.5 list changes/s. This is outside the goal's default perf-cron workload and identifies the next scaling boundary.
- Candidate cut: no product cut is justified by the exact-head run. The remaining work is publishing this row through the perf cron so NOW's 24-hour aggregate can evaluate it.
- Current implementation reference: cmux#56665 head `3c95c93c11a55fe393b7ac071981b22729a69e1d`, with the settled-view identity fix and temporary diagnostics removed.

2026-11-25T06:02Z: blocked by https://github.com/manaflow-ai/cmux/pull/55651 — merged; perf cron run 45556727154 superseded stale tip b76703549 for 3dc4d2c2 (has web-ui-orchestrator) at 05:57Z; its Linux parts finish by ~07:57Z, then the orchestrator part runs first; competitive-beyond-dictator reads the row (`goal block`).

2026-11-25T11:36Z: blocked by https://github.com/manaflow-ai/cmux/actions/runs/45589776344 — perf cron requested part web-ui-orchestrator at 6c8931ce (09:56Z) on the Linux pool; its result run publishes the row; competitive-beyond-dictator waits (bg-0b08ade9db59) (`goal block`).

Adopted from dead competitive-beyond-dictator lane; measuring and cutting the 16-child frame hot path now.

2026-11-25T12:16Z: owner gcp-agent-lane-8/competitive-orchestrator-16 -> gcp-agent-lane-12/goal-competitive-orchestrator-16-a (`goal own`).

## Handoff

- 2026-11-25T16:52Z gcp-agent-lane-12/feed-why-can-t-warm-com-251618-8309: checkpoint: pushed manaflow-ai/cmux@lane/competitive-orchestrator-16-fastpath-wip 4940c04 (https://github.com/manaflow-ai/cmux/pull/56665)
- 2026-11-25T18:38Z gcp-agent-lane-12/goal-competitive-orchestrator-16-a: Merged manaflow-ai/cmux#56665 at exact head 3c95c93c11a55fe393b7ac071981b22729a69e1d with merge commit b841d74f17586a0cb1a2158322606a52aa39b41b. Exact-head SHIP review and focused stream/browser receipt 8fd28233774845598800f2a885b328e6 (run 45672234409) recorded. NOW metric remains null pending perf publication. done_when(brief/v1): merged=the PR(s) this lane opens for its brief, merged; in_nightly=in Leo's NIGHTLY when the change ships in the cmux app; otherwise n/a (tooling or docs); readback=gcp-agent-lane-12/goal-competitive-orchestrator-16-a

2026-11-25T19:14Z: unblocked, was https://github.com/manaflow-ai/cmux/actions/runs/45589776344 — perf cron requested part web-ui-orchestrator at 6c8931ce (09:56Z) on the Linux pool; its result run publishes the row; competitive-beyond-dictator waits (bg-0b08ade9db59) (`goal unblock`).

2026-11-25T19:39Z: met; next: Profile higher-rate 16-child stream scaling; owner goal-competitive-orchestrator-16-a (`goal done`).
- 2026-11-25T22:44Z gcp-agent-lane-12/goal-competitive-orchestrator-16-a: checkpoint: pushed manaflow-ai/cmuxterm-hq@lane/competitive-orchestrator-16-probe-wip 7aa9e04
- 2026-11-25T22:53Z gcp-agent-lane-12/goal-competitive-orchestrator-16-a: PR #27148 adds the immediate web-orchestrator probe publisher; local Chromium run at 2026-11-25T22:40Z measured webui.orchestrator.c16.frame_ms_p99 6.6 ms, 0 dropped frames, 0 frames over 16 ms; awaiting exact-head review and CI before merge. done_when(brief/v1): merged=manaflow-ai/cmuxterm-hq#27148 (open); in_nightly=in Leo's NIGHTLY when the change ships in the cmux app; otherwise n/a (tooling or docs); readback=gcp-agent-lane-12/goal-competitive-orchestrator-16-a

2026-11-26T20:15Z: reopened: status done but the check reads unmet on NOW 19:54Z (shadow-leo: no goal reads unmet; done). Owner was gcp-agent-lane-12/goal-competitive-orchestrator-16-a (not found); held by gcp-agent-lane-2/goal-dead-lanes-zero-a-1 until a restart places one.
- 2026-12-02T06:59Z fs-agent-lane-49/goal-competitive-orchestrator-16-a-1: checkpoint: pushed manaflow-ai/cmuxterm-hq@lane/competitive-orchestrator-16-profile-readback-wip 00ca916 (https://github.com/manaflow-ai/cmuxterm-hq/pull/46728)
- 2026-12-02T08:10Z fs-agent-lane-49/goal-competitive-orchestrator-16-a-1: checkpoint: pushed manaflow-ai/cmux@lane/competitive-orchestrator-16-prepaint-height-wip 67eeacf
- 2026-12-02T09:47Z fs-agent-lane-49/goal-competitive-orchestrator-16-a-1: checkpoint: pushed manaflow-ai/cmux@lane/competitive-orchestrator-phase-pressure-wip 150ab3f; manaflow-ai/cmuxterm-hq@lane/competitive-orchestrator-16-prepaint-readback-wip 4efd960 (https://github.com/manaflow-ai/cmuxterm-hq/pull/46992)
- 2026-12-02T10:21Z fs-agent-lane-49/goal-competitive-orchestrator-16-a-1: checkpoint: pushed manaflow-ai/cmux@lane/orchestrator-hot-verify-workspace-wip c1a4903

## Ratchet

- 2026-11-28T02:40Z ratchet: target <= 16 ms -> <= 7 ms (halfway from 13.1 to the ceiling 1.2; met since 2026-11-27T00:34Z) quote: ask-15fa1bc401

2026-11-28T21:15Z owner gcp-agent-lane-2/goal-dead-lanes-zero-a-1 (holder, not working it) -> gcp-codex-swarm-08/rfd0167-orchestrator-16, started by gcp-codex-lane-10/rfd-0167-decide

2026-11-30T08:02Z: met; next: next RFD 0167 row: the same 16-children p99 with the children on Cloud machines; the RFD 0167 decide lane assigns it (`goal done`).

2026-11-30T10:17Z: owner gcp-codex-swarm-08/rfd0167-orchestrator-16 -> cherry-chi-1/rfd0167-orchestrator-16 (`goal own`).

2026-11-30T12:07Z: owner cherry-chi-1/rfd0167-orchestrator-16 -> scw-1/goal-competitive-orchestrator-16-301206 (goal restart).

2026-11-30T13:44Z: owner scw-1/goal-competitive-orchestrator-16-301206 -> cherry-chi-2/goal-competitive-orchestrator-16-291007 (goal restart: live successor).

2026-11-30T16:16Z: owner cherry-chi-2/goal-competitive-orchestrator-16-291007 -> scw-1/goal-competitive-orchestrator-16-301206 (goal restart: live successor).

2026-11-30T18:24Z: owner scw-1/goal-competitive-orchestrator-16-301206 -> cherry-chi-2/goal-competitive-orchestrator-16-291007 (goal restart: recorded successor).

2026-11-30T19:34Z: owner cherry-chi-2/goal-competitive-orchestrator-16-291007 -> scw-1/goal-competitive-orchestrator-16-301206 (goal restart: live successor).

2026-11-30T22:01Z: owner scw-1/goal-competitive-orchestrator-16-301206 -> cherry-chi-2/goal-competitive-orchestrator-16-291007 (goal restart: recorded successor).

2026-11-30T23:12Z: owner cherry-chi-2/goal-competitive-orchestrator-16-291007 -> scw-1/goal-competitive-orchestrator-16-301206 (goal restart: recorded successor).

2026-12-01T00:10Z: owner scw-1/goal-competitive-orchestrator-16-301206 -> cherry-chi-2/goal-competitive-orchestrator-16-291007 (goal restart: recorded successor).

2026-12-01T02:10Z: owner -> fs-agent-lane-56/rfd-0167-decide (RFD 0167 decider): the restart loop flipped ownership between two idle lanes (cherry-chi-2 and scw-1) 8 times. The rescue cut is already in base via #66512, so a fresh profile is running at 55a3139a6c.

2026-12-01T06:37Z: owner fs-agent-lane-56/rfd-0167-decide -> cherry-chi-2/goal-competitive-orchestrator-16-291007 (goal restart: live successor).

2026-12-01T11:26Z: owner cherry-chi-2/goal-competitive-orchestrator-16-291007 -> cherry-chi-2/goal-competitive-orchestrator-16-011042 (goal restart: recorded successor).

2026-12-01T14:24Z: owner cherry-chi-2/goal-competitive-orchestrator-16-011042 -> cherry-chi-1/goal-competitive-orchestrator-16-011423 (goal restart).

2026-12-01T23:50Z: reopened by the owner cherry-chi-1/goal-competitive-orchestrator-16-011423: status done, NOW reads 15.9 ms.
Two causes, both worked now:
- Reader: the 15.9 ms is one 13:47Z run on an overflow VM, `ip-172-31-73-130` (cmux 8705670b1, idle p99 3.2 ms, 511
  dropped frames). A name per VM meant no later run could replace it for 48 h. This PR folds overflow VMs into
  `cmux-linux-overflow`, as the pool's were folded on 11-26.
- Product: the margin is gone. Fresh quiet-host rows read 6.8-7.1 ms (ovh-1 6.9, ovh-2 6.8, ovh-3 6.9, cherry-chi-2
  7.1) at idle 2.1-3.6 ms; the pool read 13.2 at idle 3.8; hetzner-2 8.3 at idle 3.5. The 11-29 post-cut probes read
  5.3-6.2. Next: a helper lane (lane/rfd0167-orch16-cut3) bisects 11-29..tip on a quiet Cloud machine and profiles
  for a >= 1.5 ms cut, so a quiet host reads <= 5.5 ms and a busy one stays under 7.

2026-12-02T05:43Z: owner cherry-chi-1/goal-competitive-orchestrator-16-011423 -> fs-agent-lane-49/goal-competitive-orchestrator-16-a-1 (`goal own`).

## December 2 probe readback

- ovh-1 recorded 80.3 ms streaming p99 and 2.3 ms idle p99 at cmux
  `a1d9efa8dff3da059066f03b546c2d7988afe1d9` (01:54:54Z), with 970 dropped frames, 132 frames over 16 ms and
  10,494 ms of long tasks. The paired idle measurement is below the existing 4 ms contention cutoff, so the
  result remains eligible. The gap to the 7 ms target was 73.3 ms and the gap to the 1.2 ms measured idle floor
  was 79.1 ms. Fresh reports also recorded 11.1 ms on ovh-2 and 14.4 ms on hetzner-2.
  [Probe run](https://github.com/manaflow-ai/cmuxterm-hq/actions/runs/46790390930)
- NOW displayed 3.6 ms idle next to the 80.3 ms frame result because it selected each field independently.
  Pairing the fields by host, measurement time, and commit gives 2.3 ms idle for the selected run. This also
  keeps an idle sample at a different commit from excluding a valid run.
- The layout-read candidate, cmux `6ba75432ae21c081a2cb5566647b4a1ee85b7231`, had one fleet result of
  4.9 ms streaming p99, 2.9 ms idle p99, and zero drops. Its earlier same-host trace found near-flat forced
  layout cost. The remaining product hypothesis is that a later geometry read forces the same layout after
  motion writes in the placement pass. Compare the old probe commit, the candidate's base, and its head on the
  same runner before assigning a gain to the cut.
  [Candidate](https://github.com/manaflow-ai/cmux/pull/72359)
  [Fleet result](https://github.com/manaflow-ai/cmux/actions/runs/46821026951)

- Same-runner 2x profile compared the candidate with its base
  `e1594e65a7ef36f871edfd57d5246d890d7613c9`. The candidate's selected rounds measured 12.5 and 15.9 ms
  streaming p99 versus 11.1 and 14.5 ms at base. Candidate idle p99 also ran higher (2.9 and 3.3 ms versus
  1.9 and 1.8 ms), so these two passes establish no frame-time gain. All picked rounds had zero long tasks,
  and the candidate dropped zero frames in both. The trace ran the source-mapped harness at about 410 events
  and 64 list changes per second. [Paired profile](https://github.com/manaflow-ai/cmux/actions/runs/46825054715)
- Ranked remaining cuts from the two base traces. The live transcript's `queueDrawn` read forced 10.83–12.80
  ms/s of layout and 33.08–37.46 ms/s of style recalculation, the largest named read in both. Next is the pinning
  read, with 6.11–6.94 ms/s of layout and 6.52–11.73 ms/s of style recalculation. The candidate removes that read
  from the trace, but total forced layout rose from 34.43 and 22.52 ms/s to 37.16 and 34.19 ms/s. A call site's
  removal cannot be counted as an end-to-end saving if a later read forces the same work. Test the measurement
  path first, preserving first layout, wrapped-line growth, and pinning.
- Moving a read has failed to improve the transcript before. The 11-26 chat-open experiment removed 21 ms of
  forced layout from the commit and moved that work to the frame. The useful falsifier here is a reduction in
  total style and layout time alongside p99, with first placement, wrapped-line growth, and disclosure motion
  intact. Ordinary same-height tokens already use ResizeObserver when the measured row, width, and footer
  still match. Inspect which commits miss that path before broadening it.
  [Chat-open experiment](../docs/research/2026-11-26-chat-perf-hn-databases.md#result)
- The 2x profile did not reproduce the overnight stall. The first comparison at goal rates exited before the
  benchmark because the runner had no `/proc/pressure/cpu`. The corrected fleet invocation treats that
  diagnostic as optional and measures the outlier commit, candidate base, and candidate head on the same
  runner, with two passes and three windows per ref.
  [First comparison receipt](https://github.com/manaflow-ai/cmux/actions/runs/46827859745)
  [Corrected comparison](https://github.com/manaflow-ai/cmux/actions/runs/46829503243)
- The published 06:32Z pool sample was 7.0 ms p99, 2.5 ms idle p99, one dropped frame and zero long tasks.
  That is one host at the target. The same census snapshot still held the older 80.3 ms sample from ovh-1
  and newer samples over the target from three other hosts.
  [Pool probe](https://github.com/manaflow-ai/cmuxterm-hq/actions/runs/46824848828)
- To locate the remaining forced read, the diagnostic counts the reason for each synchronous height measurement
  and whether it reports a new, changed or unchanged height. It keeps the existing ResizeObserver behavior and
  applies the counters only in the fleet checkout at the comparison base, at the goal rates and twice those
  rates. A first or structurally changed row can require placement before paint. A stable token that misses
  the observer for a different reason is a candidate for cutting a read.
  [Height measurement diagnostic](https://github.com/manaflow-ai/cmux/actions/runs/46830469388)

### Same-runner results

Each cell gives streaming p99 / paired idle p99 in ms for the selected window. Each pass ran three 20-second
windows per ref at the goal rates. All six selected windows had zero dropped frames, zero frames over 16 ms
and zero long-task time. The eight-CPU overflow runner had no CPU pressure file, so the results do not
attribute the original ovh-1 stall to host pressure. [Comparison receipt](https://github.com/manaflow-ai/cmux/actions/runs/46829503243)

| Ref | Pass 1 | Pass 2 |
| --- | ---: | ---: |
| Outlier commit `a1d9efa8dff3` | 3.9 / 2.2 | 4.6 / 2.8 |
| Candidate base `e1594e65a7ef` | 4.5 / 2.0 | 3.4 / 2.6 |
| Pinning candidate `6ba75432ae21` | 5.1 / 2.0 | 4.7 / 1.2 |

The outlier commit did not reproduce the stall on the comparison runner. The pinning candidate was 0.6 and
1.3 ms slower than its base at the goal rates, including both passes with equal or lower idle p99. Keep
cmux#72359 out of the release. [Candidate](https://github.com/manaflow-ai/cmux/pull/72359)

The separate height census ran at `e1594e65a7ef` and emitted all four requested rows. At the goal rates, the
two windows counted 214 and 137 unchanged visible assistant heights under the actions guard, with 214 and
137 first measurements. At twice the rates, they counted 326 and 145 unchanged actions reads, with 326 and
146 first measurements. The ordinary observer path already handled 100, 70, 168, and 87 assistant commits.
The action counts track first placement closely enough to test whether one row gets measured twice as its
footer reservation changes. The command receipt reported exit 0 and the diagnostic base as `head_after`.
The fast-check job failed after the diagnostic, so only the emitted census is evidence. A repeat must restore
the fast-check snapshot before the runner verifies it.
[Diagnostic log](https://github.com/manaflow-ai/cmux/actions/runs/46830469388/job/143286118829)

### Reply-room measurement follow-up

The four windows measured cmux `e1594e65a7ef36f871edfd57d5246d890d7613c9` on one Linux pool worker.
The command restored the measured files before recording the same source SHA and exit code 0 in
`CMUX_CI_FLEET_RECEIPT`. Read the full receipt with `cmux-ci log 2269eba80c39a5b3b7b6200c --full`.

| Workload and window | First assistant height | Unchanged cached height after reply-room and other frame input changes | Of those, content also changed | Cached content changes sent to observer |
| --- | ---: | ---: | ---: | ---: |
| Goal rates, 1 | 196 | 196 | 102 | 93 |
| Goal rates, 2 | 137 | 137 | 71 | 67 |
| Twice goal rates, 1 | 325 | 325 | 166 | 166 |
| Twice goal rates, 2 | 146 | 145 | 75 | 70 |

The 803 repeated reads were as frequent as first placement (804). The census found zero reply-room-only
transitions. Split `other-frame-inputs` into the individual row edges and class changes. The CSS zeroes the
reply-room padding, and the rule takes precedence over the status edge. Verify the two states' box heights
before treating a transition as geometry-neutral. In the experiment, retain pre-paint placement for mounts,
width and disclosure changes, and wrapped-line growth. Compare the candidate and current base on the same
runner at both rates and run transcript spacing, tail-following, and disclosure browser cases.

### Reply-room candidate verification

cmux#72702 defers a synchronous height read only for the before-footer to reply-room transition, where the
shipped CSS gives both states the same box. A border-box observer reports real growth before paint. The
candidate keeps first placement and structural changes on the pre-paint measurement path.
[Candidate](https://github.com/manaflow-ai/cmux/pull/72702)

- At head `1b26d82e91950cde7ad8703b7bbbe8afbf2aa09d`, fleet job `fdbab1b867d2a6727f9777d2` passed the
  three focused cases. Job `d82903feb995bd56ff27d1e9` showed the two new regression cases failing before
  the change. Read either receipt with `cmux-ci log JOB --full`.
- Browser jobs `7e8eaa5cd1c05a8d594a7a6b` (head) and `2bfc931de3fc0249ac93c913` (base
  `fe7bf07e701077f966b53a986498fbc95ee3cb24`) ran the same command with `CMUX_BROWSER_TESTS=1`
  (SHA-256 `e68b14ffb4c1626b13364c8d22ca9feaff76cc2ce7ec1816bf7fb307cbf88fa0`). Both passed
  spacing, fling, and tail scrolling. The same two disclosure-overlap cases and one queued upward-follow
  case failed on both, including retries.
- Fleet job `d1003d5aac95105c4437d13b` ran web lint at the candidate head. It exited 1 with TS2698 in
  `rows/adapter.test.ts` and TS2790 in `see-through-blur-follow.test.ts`. Both files have identical Git blobs
  at the base and candidate.

Fleet job `bed6771cc47b7d19dcc51ec6` compared the base and candidate on one worker in two untraced
20-second windows per ref and workload. Its source and restored head were both `1b26d82e91950cde7ad8703b7bbbe8afbf2aa09d`,
the command SHA-256 was `447be8a626ff00e14eccbaade91d2cf84beef74adfa801b635949900cb700afe`, and it exited 0.
Read the full receipt with `cmux-ci log bed6771cc47b7d19dcc51ec6 --full`.

| Selected window | Streaming p99 (ms) | Idle p99 (ms) | Dropped frames | Frames over 16 ms | Events/s |
| --- | ---: | ---: | ---: | ---: | ---: |
| Published rates, base | 22.5 | 1.6 | 64 | 23 | 203.15 |
| Published rates, candidate | 5.0 | 0.8 | 0 | 0 | 202.45 |
| Twice published rates, base | 22.2 | 3.2 | 47 | 134 | 410.55 |
| Twice published rates, candidate | 26.2 | 4.3 | 108 | 106 | 407.05 |

The second published-rate candidate window also read 5.0 ms p99 with 2.4 ms idle. Both twice-rate candidate
windows had idle p99 above the existing 4 ms cutoff. All four selected untraced windows reported zero long-task
time. The single-window traces recorded lower total layout and style cost for the candidate at both rates.
The candidate processed 16% and 15% fewer events per second in those traced windows, respectively, which
prevents attributing the full cost difference to the height change. The repeat uses the published 30-second
window length, three windows per invocation, and the sequence base, candidate, candidate, base. It also
samples CPU pressure and throttling before and after each invocation. The fleet request keys are
`lane-test-manaflow-ai-cmux-1b26d82e9195-48b6f10d` (published rates) and
`lane-test-manaflow-ai-cmux-1b26d82e9195-52c87a21` (twice published rates).

### Three-window repeat

Two 32-CPU Linux fleet workers ran base, candidate, candidate, base, one workload per worker. Each
invocation selected from three 30-second streaming windows. All 24 windows passed the paired 4 ms idle
cutoff. Both jobs exited 0 and reported the candidate SHA as both `source_sha` and `head_after`. The shell
restored the source patch and checked the tracked files against HEAD before exit. Read the receipts with
`cmux-ci log 1e29cb84abee4139444a120e --full` (published, command SHA-256
`4db4dcb60bd7feb9cce6432c8bf7ad3010562d9203fbd0ba269ae50e93f7c2dc`) and
`cmux-ci log 3f76e080820018f214e1f2fd --full` (twice published, command SHA-256
`bebb8b29b28fc855998d371caf95b709a286932bc85b3c88501713ab0ad7f00c`).

| Workload | Invocation | Streaming p99 (ms) | Idle p99 (ms) | Events/s | Drops | Frames over 16 ms |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| Published | Base 1 | 5.1 | 1.0 | 203.73 | 0 | 1 |
| Published | Candidate 1 | 4.7 | 2.2 | 204.07 | 0 | 1 |
| Published | Candidate 2 | 3.7 | 1.8 | 202.77 | 0 | 0 |
| Published | Base 2 | 3.9 | 1.4 | 204.63 | 0 | 0 |
| Twice published | Base 1 | 5.9 | 2.6 | 410.13 | 0 | 0 |
| Twice published | Candidate 1 | 5.8 | 2.5 | 408.63 | 0 | 0 |
| Twice published | Candidate 2 | 7.9 | 1.9 | 410.60 | 1 | 0 |
| Twice published | Base 2 | 10.2 | 2.4 | 409.20 | 0 | 1 |

The candidate was 0.4 and 0.2 ms faster in the adjacent published-rate pairs and 0.1 and 2.3 ms faster
in the twice-rate pairs. Every selected window had zero long-task time. The repeat did not reproduce the
initial 17.5 ms improvement. CPU PSI `some total` rose 6.20 s during the first published base invocation,
0.08 s during the first candidate, 0.93 s during the second candidate and 0.12 s during the second base.
At twice the rates the increases were 0.13–0.15 s and the throttling counters stayed at zero in both jobs.
These counters span the whole invocation, including setup, and cannot attribute a window's p99 to pressure.

Keep cmux#72702 open pending the Nightly transcript proof and exact-head check verdict. The first look at
Nightly `4683992994101` stopped before taking screenshots with `permissions_pending`. Replacement step
`a6e843de9b12faf3bea90e56` was cancelled because the pinned timing worker only admits measurements.
The permission-labelled replacement `e35a6482580ce4a4567f7a3f` restarted on another worker and exited
before capture because Nightly `4683992994101` was absent from its feed. `cmux-ci log e35a6482580ce4a4567f7a3f`
records the failure. Step `15f72ca149366cd773652f78` hot-applied the exact head to Nightly
`4684397173601` and passed the general web proof with New Tab and Settings steps. That receipt
does not exercise a streamed transcript or its turn footer.
[Exact-head web proof](https://github.com/manaflow-ai/cmux/pull/72702#issuecomment-7341230486)

The transcript-specific capture at exact head `1b26d82e91950cde7ad8703b7bbbe8afbf2aa09d` hot-applied to
Nightly `4684924319901` in fleet step `ca1a4ccb4ecba858dbe42c94`. The outer step exited 0. Its
`capture/receipt.json` records `ok: false` for both “Stream a tall reply and show its chat” and
“Read back the streamed reply.” The `capture/steps/settled-transcript.png` screenshot shows a Vite
resolution error for `web/services/upstreamError.ts` from `failureCopy.ts`. Both modules are tracked at
the tested head. The capture needs a complete workspace export and an exit verdict that honors failed
assertions before it can verify the transcript behavior.

NOW still read 80.3 ms. Record Linux CPU pressure and throttling at the idle and streaming boundaries of
each published window. That will test whether the worst host's pressure changed after its idle sample,
without changing which results count toward the goal.

### Per-window CPU diagnostic

The exact-head fleet run for cmux#72769 (`9b1334c84ef3ae3efd627875641f7be62bb7e7b8`) measured
three 30-second windows with eight local-worktree and eight Cloud children. Streaming p99 was 4.1, 4.1,
and 6.8 ms, with paired idle p99 of 1.9, 1.8, and 2.0 ms. The selected window recorded 204.03 stream
events/s, zero dropped frames, and zero long-task time. Cgroup throttling counters stayed at zero in
all six phase samples. The runner did not expose host CPU pressure, so this run cannot test whether
host-wide CPU contention accounts for the ovh-1 outlier. [Fleet run](https://github.com/manaflow-ai/cmux/actions/runs/46857624907)

The 01:54:54 UTC HQ probe on `ovh-1-el-w5` checked out cmux
`a1d9efa8dff3da059066f03b546c2d7988afe1d9`. The streaming and idle p99 pairs for its three 30-second
windows were 80.3/2.3, 83.0/4.3 and 71.0/4.3 ms. Only the first idle window qualified under the 4 ms
cutoff. NOW selected its 80.3 ms streaming p99, 970 frame drops and 10,494 ms across 154 long tasks.
That window had zero idle frame drops and delivered 193.5 events/s. The stall recurred in all three
streaming windows. The job collected no CPU counters during those phases, so the cause remains open.
[Original probe job](https://github.com/manaflow-ai/cmuxterm-hq/actions/runs/46790390930/job/143151050183)

Once the diagnostic reaches `feat-cmux-next`, the scheduled HQ probe will print an
`ORCHESTRATOR_ROUNDS` record for each batch. Match the log's checkout SHA and runner to the published
sample before using its frame drops, long tasks, CPU pressure and throttling to test for contention.
The HQ probe checks out the branch tip and has no host or ref input. Its historical rerun would
measure a different checkout. The fleet comparison used a separate pool and did not reproduce the stall.
[Diagnostic](https://github.com/manaflow-ai/cmux/pull/72769)
[Same-commit comparison](https://github.com/manaflow-ai/cmux/actions/runs/46829503243)

### Signed Nightly transcript baseline

Fleet step `9cd0c400bc79b34b3f023ccb` ran a fresh home on signed Nightly `4684924319901`
(`ebdb01a714e598fcdef728e6c994819a62f3fba5`). The fake Codex harness delivered the expected
initial words to `cmux agents chat read`, and both screenshot steps ran. The final-reply and
footer-hover assertions failed because the capture found no transcript. Both screenshots show
the selected chat on a spinner. The settled screenshot also shows “Update cmux on the machine
that runs this chat to send from here.” This is a failure of signed Nightly readback before the
reply-room change. A pass needs the rendered reply and the footer interaction in the same run.
Retrieve the receipt and images with `cmux-ci artifact 9cd0c400bc79b34b3f023ccb OUTPUT`.

The product branch merged `feat-cmux-next` into `b61a35faa02383f666eab4f469cc989c58a2cf4b`.
That base includes the row-store fallback fix from cmux#72730. The screenshot cannot tell
whether the fallback explains the baseline spinner. The old product land request was canceled.
The replacement transcript capture is bound to the new head and waits for the capture-tool fix.
[Product candidate](https://github.com/manaflow-ai/cmux/pull/72702) ·
[Capture-tool fix](https://github.com/manaflow-ai/cmux/pull/72799)
