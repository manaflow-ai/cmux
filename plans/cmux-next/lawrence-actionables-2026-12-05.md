# Lawrence's actionables ledger (Nov 20 – Dec 5, 2026)

Made by Chief subagent a1499 for Lawrence's ask (Chief msg 62366, Dec 5 20:27 PT):
"is there a mega PR + mega dev build ... pls make sure to go through all my messages
with you and make sure the actionables are getting done with the mega dev build".

The mega PR is [cmux#75077](https://github.com/manaflow-ai/cmux/pull/75077)
(draft, DO NOT MERGE, branch `integ/mega-2026-12-05`, list file
`scripts/cmux-next/mega-integration.prs`, dev build tag `mega-1205`, owner a1485).

## How this was made

- **Sources read (measured):** all 305 messages Lawrence typed to the default
  Chief from 2026-11-20 00:03 to 2026-12-05 20:28 PT (Chief memory store,
  kind `user`, agent reports and system notices left out); 174 prompts in
  `~/.claude/history.jsonl` since Nov 20; and 277 human-style prompts typed
  into agent chats (`~/.claude/projects/*/*.jsonl`, Chief tells and notices
  left out). Only Lawrence's own words count.
- **Owner:** the agent Chief started or told right after the message.
- **PR state:** one GitHub GraphQL read of 131 PRs, 2026-12-05 ~21:30 PT.
- **Class:** the class in #75077's table; for a PR not in the build, hq
  `scripts/cmux_merge_queue.py classify` from
  [hq#49236](https://github.com/manaflow-ai/cmuxterm-hq/pull/49236).
- **In #75077:** a line (not commented) in `mega-integration.prs` at
  `integ/mega-2026-12-05` head `ce6b65c7`.
- **Scope:** cmux-next app, cmux.com and the infra Lawrence asked about.
  Pure questions ("how is X going", "what is rbx") are left out unless they
  asked for a change. The cmux-fp (cross-platform) and cmux.cloud Slack-bot
  coordinator chats are listed apart at the end: they do not ship in the
  cmux-next mega build.

Statuses, in sort order:

1. **dropped (no owner)**: asked, no agent works on it and no PR.
2. **PR not in build**: an open PR exists but #75077 does not have it.
3. **in progress, no PR**: an agent works on it; no PR yet.
4. **in mega build**: its PR is a line of `mega-integration.prs`.
5. **merged**: landed on feat-cmux-next, main or hq main (before Dec 3
   agents landed by plain push), or the change is done (settings, ops).
6. **closed by Lawrence**: he stopped it, or it was a question that got its answer.

## Counts

| Status | Asks |
|---|---|
| dropped (no owner) | 3 |
| PR not in build | 10 |
| in progress, no PR | 7 |
| in mega build | 53 |
| merged | 111 |
| closed by Lawrence | 10 |
| **Total** | **194** |

One row can hold several messages on the same ask (deduped).

## 1. Gaps

### 1a. Dropped (no owner): needs an agent

| Ask (his words) | Msg / date | Last owner | Status | 1-line task for a new agent |
|---|---|---|---|---|
| "when user runs a cli command like agy or claude or codex ... do a toast, asking them if they want to install agent startup hook ... user must be able to select no/never show again" | 56668, 56677 (Dec 2) | a1409 (stopped before steps 3-4, context full) | dropped (no owner) | Hook-install toast: when a terminal starts claude/codex/agy/gemini without the cmux startup hook, show a toast "Install agent startup hook" with Install / Not now / Never show again; settings key + daemon detector + Swift toast, red/green tests, PR into feat-cmux-next with dev build. |
| "do we have sentry for like out of memory issues" | 49896 (Nov 24) | a1342 (cut off by an acpmux restart, never resumed) | dropped (no owner) | OOM reports: find whether jetsam/out-of-memory kills of cmux NEXT reach Sentry; if not, send a memory-pressure / jetsam event on next launch with footprint numbers; PR with a test. |
| "our browser doesn't show like the autocomplete imessage thing for email codes" (filed as Linear [CMUX-1254](https://linear.app/cmux/issue/CMUX-1254)) | 59196 (Dec 4) | none (issue filed only, as asked) | dropped (no owner) | Email/SMS one-time-code autofill in cmux browser pages (Chrome parity: show the Messages/Mail code suggestion over `autocomplete=one-time-code` fields); PR with a test page. |

### 1b. PR not in build: lines for a1485 to add

Each PR answers one of Lawrence's asks and is open into feat-cmux-next, but
`mega-integration.prs` does not list it. All are BIG (they wait for his OK
in the build) unless marked.

| Ask (his words) | Msg / date | Owner | PR (state, class) | Status |
|---|---|---|---|---|
| "we need better logo for antigravity chats tabs" | 61982 (Dec 5) | a1492 | [#75311](https://github.com/manaflow-ai/cmux/pull/75311) open, BIG | PR not in build |
| "same glass tint for individual tabs + screens, same code as workspaces tint ... colored tabs/workspaces/screens inside [a group]" | 62147 (Dec 5) | a1482 | [#75354](https://github.com/manaflow-ai/cmux/pull/75354) open, BIG | PR not in build |
| "window with only chief, and presses cmd w or cmd shift w, we should close that window ... other similar edge cases" | 62172 (Dec 5) | a1494 | [#75366](https://github.com/manaflow-ai/cmux/pull/75366) (step A, Rust) + [#75361](https://github.com/manaflow-ai/cmux/pull/75361) (step B, app), open, BIG | PR not in build |
| "design a way for us to do custom plugins ... reuse cmux.cloud mcp ... typescript" | 62292 (Dec 5) | a1496 | [#75413](https://github.com/manaflow-ai/cmux/pull/75413) open, BIG (design + prototype) | PR not in build |
| "have neon xhigh subagents review and fixup chrome PQ actionables ... we need to match all chrome's moves" | 62252 (Dec 5) | a1490 + Neon reviewers | [#75407](https://github.com/manaflow-ai/cmux/pull/75407) iPhone↔Mac ML-KEM (stacked on #75225), [#75409](https://github.com/manaflow-ai/cmux/pull/75409) CEFShim switch guards, [#75410](https://github.com/manaflow-ai/cmux/pull/75410) Chromium GN security flags, [#75415](https://github.com/manaflow-ai/cmux/pull/75415) browser-host refused switches; all open, BIG (security) | PR not in build |
| "for ios chat gui are we doing compression? how else can we improve chat loading speed" | 60831 (Dec 4) | a1480 | [#75328](https://github.com/manaflow-ai/cmux/pull/75328) open (base: #75037's branch), BIG | PR not in build |
| "i'm typing 'o p u s' ... our search is super slow here, make it faster, in a non hacky way" | 58697 (Dec 3) | a1436 | [#74194](https://github.com/manaflow-ai/cmux/pull/74194) open, BIG; commented out (its 5 newer commits clash with #74904/#74976) | PR not in build (needs rebase by a1436) |
| "i dont want to rely on firegoat npm package ... reverse engineer the endpoints and call them directly" | 60840 (Dec 4) | agent chat `01a24405` | [#74830](https://github.com/manaflow-ai/cmux/pull/74830) open, BIG; commented out (clashes with base `cmux feedback` #74825); [#74914](https://github.com/manaflow-ai/cmux/pull/74914) open into main, SMALL | PR not in build (owner must fold #74830 into #74825) |
| "fix main cicd broken too" | 60727 (Dec 4) | a1478 | [#74865](https://github.com/manaflow-ai/cmux/pull/74865) open into main, SMALL (main track: needs no build line, merges on green) | PR not in build (main) |
| "file linear issues: ... intree window is not focused ... bitwarden ... fails to close" | 59196, 59207, 59208 (Dec 4) | a1464 | [#74610](https://github.com/manaflow-ai/cmux/pull/74610) merged; follow-up [#75243](https://github.com/manaflow-ai/cmux/pull/75243) open, SMALL | PR not in build (SMALL: merges on green, no build line needed) |

**Exact lines for a1485** (append to `scripts/cmux-next/mega-integration.prs`
in the named section; stacked PRs go after their base):

```text
# --- sidebar, tabs
75311  # Antigravity chats draw Antigravity's own logo (a1492)
75354  # one glass tint painter for workspace rows, tabs and screens (a1482)

# --- app shell, menus, palette
75366  # close_key rule, Cmd-W / Shift-Cmd-W (step A, Rust; a1494)
75361  # close a window left with only its Chief (step B, app; after #75366)

# --- browser
75409  # CEFShim command-line switch and feature guards (a1490)
75410  # Chromium GN security flags, patch lag, x86_64 drift (a1490)
75415  # browser-host refused Chromium switches and guarded features (a1490)

# --- CLI, vault, iOS Chief
75407  # iPhone-Mac link ML-KEM-1024 WireGuard PSK and PQ TLS (after #75225; a1490)
75328  # iOS Chief first page in the opening write, 3 trips -> 2 (after #75037; a1480)

# --- extensions / design (prototype; design-propose picks)
75413  # plugins: one tool definition for the Mac and Cloud (design + prototype; a1496)
```

`#74194` returns as a line only after a1436 rebases it on `#74904` + `#74976`
(replace its commented line with `74194  # model menu search speed (a1436)`).
`#74830` returns only after its owner folds it into the base `cmux feedback`
verb.

### 1c. In progress, no PR yet

| Ask (his words) | Msg / date | Owner | Status |
|---|---|---|---|
| "we need this to be better for chat trajectories as well; not just chief ... like if the agent sends me a video" | 62344, 62350 (Dec 5) | a1470 (stacks on #75384) | in progress, no PR |
| "we should have concept of 'new' bar for our chief; make prototypes ... manage scroll" | 62356 (Dec 5) | a1497 | in progress, no PR |
| "making it respond more like a human; so much shorter responses" | 62356 (Dec 5) | a1498 (earlier voice work: #75059 is in the build) | in progress, no PR |
| "we need better title for the tabs, for markdown viewer stuff" | 62376 (Dec 5) | a1500 | in progress, no PR |
| "come up with better icons for these [Computer Use / Browser Use] and show me" | 62292 (Dec 5) | a1492 | in progress, no PR (only the agy logo PR #75311 exists) |
| "git processes eating cpu ... do some git pack stuff" | 62259 (Dec 5) | a1495 | in progress; hq PRs open ([hq#49303](https://github.com/manaflow-ai/cmuxterm-hq/pull/49303), [hq#49292](https://github.com/manaflow-ai/cmuxterm-hq/pull/49292), [hq#49282](https://github.com/manaflow-ai/cmuxterm-hq/pull/49282)); not app code |
| "leo is tryna set up rex ... make sure tailscale is set up such that this is trivial" | 61026 (Dec 5) | a1475 | in progress (tailnet policy, not app code) |

## 2. In the mega build

All open into feat-cmux-next and listed in `mega-integration.prs`. SMALL
PRs merge on green CI by themselves; BIG and HOLD merge pinned once they add no red (cmux-next landing rule).

| Ask (his words) | Msg / date | Owner | PR(s), class | Status |
|---|---|---|---|---|
| "clicking open dev build does not work ... reproduce and fix" | 60515, 60569 (Dec 4) | a1466 | [#74669](https://github.com/manaflow-ai/cmux/pull/74669) BIG | in mega build |
| "improve frontmatter renderering, make variations ... choose one" | 59035 (Dec 4) | a1458 | [#74357](https://github.com/manaflow-ai/cmux/pull/74357) BIG | in mega build |
| "add cmd shift p restart cmux UI" | 58466 (Dec 3) | a1440 | [#74152](https://github.com/manaflow-ai/cmux/pull/74152) BIG | in mega build |
| "make search heuristic put bigger numbers first" / opus search | 58315, 58697 (Dec 3) | a1436 | [#74904](https://github.com/manaflow-ai/cmux/pull/74904) BIG, [#74976](https://github.com/manaflow-ai/cmux/pull/74976) BIG (sort itself landed earlier) | in mega build |
| "redo search from first principles ... extremely performant" (agent chat, Dec 4) and "lag in the new tab page ... also for the acpmux gui itself" (agent chat `6a7a8851`, Dec 5) | agent chats | `6a7a8851` | [#74976](https://github.com/manaflow-ai/cmux/pull/74976), [#75065](https://github.com/manaflow-ai/cmux/pull/75065) HOLD; draft test [#75411](https://github.com/manaflow-ai/cmux/pull/75411) HOLD (not in build, stacked on #74976) | in mega build |
| "takeover UI for when agents are doing browser use" | 57365, 60611 (Dec 2-4) | a1424 | [#74056](https://github.com/manaflow-ai/cmux/pull/74056) BIG | in mega build |
| "marking agent tabs in a group in a pane would be HUGE ... single big PR" (agent chat `01a24527`, Dec 5) | agent chat | a1484 | [#75041](https://github.com/manaflow-ai/cmux/pull/75041) BIG | in mega build |
| "improve cmd f color ... match ghostty colors" | 58625 (Dec 3) | a1443 | [#74155](https://github.com/manaflow-ai/cmux/pull/74155) SMALL; [#74320](https://github.com/manaflow-ai/cmux/pull/74320) merged | in mega build |
| "being able to resize columns so it takes up less than full width ... non ideal" | 58806 (Dec 3) | a1449 | [#74162](https://github.com/manaflow-ai/cmux/pull/74162) BIG | in mega build |
| "from now on, we can no longer push to feat-cmux-next, we must do PRs properly" | 58806 (Dec 3) | a1450 | [#74178](https://github.com/manaflow-ai/cmux/pull/74178) SMALL | in mega build |
| "get rid of this ... intention is usually always 'move to top'" | 58850 (Dec 3) | a1451 | [#74171](https://github.com/manaflow-ai/cmux/pull/74171) + [#74170](https://github.com/manaflow-ai/cmux/pull/74170) BIG | in mega build |
| "what is blocking cmux next nightlies? ... build system to make sure it doesnt happen" | 58674 (Dec 3) | a1445 | [#74146](https://github.com/manaflow-ai/cmux/pull/74146) SMALL, [#74618](https://github.com/manaflow-ai/cmux/pull/74618) SMALL, [#74623](https://github.com/manaflow-ai/cmux/pull/74623) BIG, [#74360](https://github.com/manaflow-ai/cmux/pull/74360) SMALL, [#74880](https://github.com/manaflow-ai/cmux/pull/74880) SMALL; [#74628](https://github.com/manaflow-ai/cmux/pull/74628) merged; main twins [#74620](https://github.com/manaflow-ai/cmux/pull/74620), [#74627](https://github.com/manaflow-ai/cmux/pull/74627) open (main) | in mega build |
| "search in settings feels laggy" | 56716 (Dec 2) | a1413 | [#74622](https://github.com/manaflow-ai/cmux/pull/74622) BIG | in mega build |
| "cmd opt u to mark as unread has bugs ... must be for tab" | 58990 (Dec 3) | a1455 | [#74323](https://github.com/manaflow-ai/cmux/pull/74323) HOLD | in mega build |
| "after sending a queued message, cmd enter needs to make it steer immediately" | 59108 (Dec 4) | a1462 | [#74358](https://github.com/manaflow-ai/cmux/pull/74358) HOLD | in mega build |
| "this dialog type needs to be sent to the agent too" | 59225 (Dec 4) | a1459 | [#74452](https://github.com/manaflow-ai/cmux/pull/74452) BIG, [#74472](https://github.com/manaflow-ai/cmux/pull/74472) HOLD; [#74406](https://github.com/manaflow-ai/cmux/pull/74406) merged | in mega build |
| "root cause file issue, and try to reproduce and fix" (browser REPL cannot reach Nightly) | 59059 (Dec 4) | a1459 | [#74406](https://github.com/manaflow-ai/cmux/pull/74406) merged, [#74472](https://github.com/manaflow-ai/cmux/pull/74472) HOLD | in mega build |
| "browser tab logo thing here does not look good ... every combination" | 59135 (Dec 4) | a1463 | [#74371](https://github.com/manaflow-ai/cmux/pull/74371) HOLD | in mega build |
| "can we redesign appearance of all of these menus? do not merge yet ... debug that lets me switch" + "redesign the toasts as well" | 58657, 58687, 59149 (Dec 3-4) | a1444 | [#74143](https://github.com/manaflow-ai/cmux/pull/74143) HOLD (draft; a1444 blocked: no route built its head) | in mega build |
| "get rid of right click point at element; simplify change background/theme/follow desktop wallpaper" + "get rid of ask chief about this" | 58529, 58651, 58984 (Dec 3) | a1441 | [#74148](https://github.com/manaflow-ai/cmux/pull/74148) BIG, [#74149](https://github.com/manaflow-ai/cmux/pull/74149) BIG (also removes "Ask Chief About This…") | in mega build |
| "get rid of message the chief from menubar" / "get rid of start agent as well" | 58949, 58957 (Dec 3) | a1441 | [#74271](https://github.com/manaflow-ai/cmux/pull/74271) SMALL | in mega build |
| "u see the issue here? ... animation when toggling switch off" | 58758 (Dec 3) | a1447 | [#74176](https://github.com/manaflow-ai/cmux/pull/74176) BIG | in mega build |
| "if i drag a chrome link, i want to be able to hold shift to then open it as a split" | 58728 (Dec 3) | a1446 | [#74140](https://github.com/manaflow-ai/cmux/pull/74140) BIG | in mega build |
| "integrate glisse ... in settings UI" | 59364 (Dec 4) | a1465 | [#74441](https://github.com/manaflow-ai/cmux/pull/74441) BIG | in mega build |
| "holding cmd should show ctrl hints ... focus history ... should not have ctrl +/- shortcuts" | 60594 (Dec 4) | a1468 | [#74767](https://github.com/manaflow-ai/cmux/pull/74767) BIG | in mega build |
| "every single tooltip and context menu ... render the proper keyboard shortcut ... custom keyboard shortcut too" | 60813 (Dec 4) | a1479 | [#74916](https://github.com/manaflow-ai/cmux/pull/74916) BIG | in mega build |
| "can we handle videos better" / "how to make it secure tho" | 60645, 60653 (Dec 4) | a1470 | [#74828](https://github.com/manaflow-ai/cmux/pull/74828) BIG, [#75384](https://github.com/manaflow-ai/cmux/pull/75384) BIG | in mega build |
| "are the aleksey gh issues for customization all fixed yet" | 60622 (Dec 4) | a1469 | [#74801](https://github.com/manaflow-ai/cmux/pull/74801) HOLD | in mega build |
| "address all feedback" (cmux-power-mode FEEDBACK.md) | 57481 (Dec 2) | a1428–a1431, a1469 | landed earlier; [#74801](https://github.com/manaflow-ai/cmux/pull/74801) HOLD | in mega build |
| "do research on recent post quantum stuff ... upgrade cmux vault azure thing" | 60674 (Dec 4) | a1473 | [#74948](https://github.com/manaflow-ai/cmux/pull/74948) BIG (vault repos: cmux-vault#48, platform#3455/#3456 outside this build) | in mega build |
| "how to make sure cmux gets all of these [Chrome PQ signing moves]" / "actionables" | 61824, 61831, 62235 (Dec 5) | a1490 | [#75207](https://github.com/manaflow-ai/cmux/pull/75207) + [#75225](https://github.com/manaflow-ai/cmux/pull/75225) BIG; main twin [#75205](https://github.com/manaflow-ai/cmux/pull/75205) open; tracker [hq#49299](https://github.com/manaflow-ai/cmuxterm-hq/pull/49299) merged; plan [hq#49080](https://github.com/manaflow-ai/cmuxterm-hq/pull/49080) open | in mega build |
| "we ran out of ptys ... fix 'failed to create PTY: device not configured' ASAP" | 60720, 60802 (Dec 4) | a1476 | [#74882](https://github.com/manaflow-ai/cmux/pull/74882) SMALL | in mega build |
| "ghostty shows this error ... cmux does not. read upstream ghostty repo and fix" | 60730 (Dec 4) | a1477 | [#74889](https://github.com/manaflow-ai/cmux/pull/74889) BIG | in mega build |
| "for ios chat gui are we doing compression?" | 60831 (Dec 4) | a1480 | [#74909](https://github.com/manaflow-ai/cmux/pull/74909) + [#75037](https://github.com/manaflow-ai/cmux/pull/75037) BIG (2-trip step #75328 is a gap above) | in mega build |
| "i feel like suggestion ordering could be better here" | 60987 (Dec 4) | a1483 | [#75005](https://github.com/manaflow-ai/cmux/pull/75005) BIG | in mega build |
| "get rid of the 'take a tour of this repo' thing on onboarding" | 60964 (Dec 4) | a1362 | [#74977](https://github.com/manaflow-ai/cmux/pull/74977) BIG | in mega build |
| "bug here, pls file it" (long-message thread opens blank; Linear CMUX-2276) | 61220 (Dec 5) | a1486 | [#75104](https://github.com/manaflow-ai/cmux/pull/75104) HOLD + [#75325](https://github.com/manaflow-ai/cmux/pull/75325) BIG | in mega build |
| "mac died ... investigate why mac died too and see if there's actionables in cmux-next" | 61353 (Dec 5) | a1489 | [#75100](https://github.com/manaflow-ai/cmux/pull/75100) BIG | in mega build |
| "mac died and all my agy sessions died ... recover all of them" | 61336 (Dec 5) | a1488 | sessions recovered; [#75088](https://github.com/manaflow-ai/cmux/pull/75088) HOLD | in mega build |
| "cmd or shift click to do bulk action on screens is broken ... reuse all code from tabbar tabs" | 62131 (Dec 5) | a1493 | [#75368](https://github.com/manaflow-ai/cmux/pull/75368) BIG | in mega build |
| "never send X-Subrouter-Priority: background ... for every single thing" | 60574, 60579 (Dec 4) | a1467 | [#74764](https://github.com/manaflow-ai/cmux/pull/74764) SMALL (+ hq side) | in mega build |
| "help me clean up not necessary hooks for all my coding agents" | 58999 (Dec 3) | a1456 | [#74327](https://github.com/manaflow-ai/cmux/pull/74327) SMALL (hq side merged) | in mega build |
| "did we fuzz through every single macos version to find all issues" | 57004, 59020 (Dec 2-3) | a1418, a1457 | [#74367](https://github.com/manaflow-ai/cmux/pull/74367) BIG (matrix landed earlier) | in mega build |
| "see if you can find crashes of cmux NEXT in sentry ... 26.6 Tahoe" | 58871 (Dec 3) | a1452 | [#74181](https://github.com/manaflow-ai/cmux/pull/74181) HOLD (privacy decision on [#13742](https://github.com/manaflow-ai/cmux/issues/13742)) | in mega build |
| "let's decouple spaces from windows. each window should have its own space" | 58459 (Dec 3) | a1439 | [#74284](https://github.com/manaflow-ai/cmux/pull/74284) BIG. **Flag:** he later said "stop working on spaces for now" (58755) | in mega build |
| "we should stop doing chief workspaces type stuff in general" (agent chat `01a23f2c`, Dec 5) | agent chat | `01a23f2c` | [#75045](https://github.com/manaflow-ai/cmux/pull/75045) BIG | in mega build |
| "sometimes im in a column in the right split and i do cmd ctrl l and it gets smaller" (agent chat, Dec 4) | agent chat | unknown | [#74432](https://github.com/manaflow-ai/cmux/pull/74432) BIG | in mega build |
| "after a 'cmd w' what pane should be focused ... focusing with cmd opt when there are multiple columns and rows" (agent chat `01a23e5a`, mocos, Dec 4) | agent chat | mocos session | [#74609](https://github.com/manaflow-ai/cmux/pull/74609) HOLD, [#75064](https://github.com/manaflow-ai/cmux/pull/75064) HOLD; [#74326](https://github.com/manaflow-ai/cmux/pull/74326) commented out (needs rebase) | in mega build |
| "our cpu is super high rn pls fix" (idle CPU follow-up) | 55993 (Dec 2) | a1212 | [#74713](https://github.com/manaflow-ai/cmux/pull/74713) BIG, [#75341](https://github.com/manaflow-ai/cmux/pull/75341) BIG; [#75393](https://github.com/manaflow-ai/cmux/pull/75393) open, not in build | in mega build |
| "make a mega PR with all the still open PRs from the prompts and lmk everything to verify in the one dev build" | 61193 (Dec 5) | a1485 | [#75077](https://github.com/manaflow-ai/cmux/pull/75077) HOLD (build `bld_b4f2fa162fd02ab1` queued) | in mega build |
| "for small changes it's ok for you to auto merge ... consolidate into big builds" | 61993 (Dec 5) | a1485 | [hq#49236](https://github.com/manaflow-ai/cmuxterm-hq/pull/49236) open | in mega build |
| Chief voice: "respond more like a human" (earlier pass) | 62356 (Dec 5) | voice work before a1498 | [#75059](https://github.com/manaflow-ai/cmux/pull/75059) BIG | in mega build |
| "potentially has to do with using chief? ... she's on sequoia" (memory pressure) | 50038 (Nov 24) | unknown | [#74230](https://github.com/manaflow-ai/cmux/pull/74230) BIG (Sequoia crash itself merged, below) | in mega build |

## 3. Merged or done

### Dec 3 – Dec 5 (PRs merged)

| Ask (his words) | Msg / date | Owner | PR(s) | Status |
|---|---|---|---|---|
| "shift enter in chat gui seems to be broken ... repro first" | 58921, 58936 (Dec 3) | a1454 | [#74302](https://github.com/manaflow-ai/cmux/pull/74302) merged | merged |
| "cmd shift v and cmd option shift V should both be paste as normal text" | 58880 (Dec 3) | a1453 | [#74188](https://github.com/manaflow-ai/cmux/pull/74188) merged | merged |
| "there's a bug here, edge case, maybe if i send two messages?" | 60912 (Dec 4) | a1481 | [#74960](https://github.com/manaflow-ai/cmux/pull/74960) merged | merged |
| "we need to come up with better designs for tab/workspace colors" / "let's go with glass tint and ship it" | 60969 (Dec 4), agent chat `01a245ed` (Dec 5) | a1482 | [#75022](https://github.com/manaflow-ai/cmux/pull/75022) merged | merged |
| "i want us to remove all profanity from our codebase ... both main as well as feat-cmux-next" | 59087 (Dec 4) | a1461 | [#74461](https://github.com/manaflow-ai/cmux/pull/74461) merged (next); [#74444](https://github.com/manaflow-ai/cmux/pull/74444) open into main, waits for "merge #74444 when CLA passes" | merged (next) / main PR open |
| "file linear issues: ... intree ... bitwarden ... 2 bitwarden popups" | 59196, 59207, 59208 (Dec 4) | a1464 | [#74610](https://github.com/manaflow-ai/cmux/pull/74610) merged; Linear CMUX-1254–1257, 1271, 1272 | merged |
| "disable cmd i to show quick chief, completely for now" | 62334 (Dec 5) | Chief | setting `shortcuts.bindings.home.openChiefDock = none` (rev 1106) | merged (setting) |
| "tell all agents to give me big button to open the dev build" | 60417 (Dec 4) | Chief | ~26 PR bodies edited | merged |
| "stop the tailnet apply thing completely" | 60290 (Dec 4) | Chief | LaunchAgent unloaded and disabled | merged |
| "invite cmuxmanababy@icloud.com to our apple team and every single testflight" | 59065 (Dec 4) | a1460 | accepted; 16 TestFlight groups | merged |
| "we have a lot more mac minis we need to add to our tailnet" / cmux35–39 | 60685, 60886 (Dec 4) | a1474 | hq main 805dde2d..806786838aa | merged |
| "my iphone can reach rex server ... cmux-lawrence-2 all ports ... cmuxs-macbook-pro-2-rex" | 60701, 60706, 60757, 60786 (Dec 4) | a1475 | [hq#48583](https://github.com/manaflow-ai/cmuxterm-hq/pull/48583) merged | merged |
| "make sure lucas@cmux.com tailscale can access all the mac minis" | 60936, 60976, 61041 (Dec 4-5) | a1475 | tailnet policy live | merged |
| "i think we should do tailscale ssh" | 61213 (Dec 5) | a1184 | [hq#49086](https://github.com/manaflow-ai/cmuxterm-hq/pull/49086) merged | merged |
| "for the top 40 workspaces, find all the trajectories ... send to lucas" | 61924 (Dec 5) | a1491 | 5 zips sent to Lucas's Slack DM | merged |
| "remove sr2 agy from lucas's macbook ... only if lucas types sr2 claude or sr2 agy" | 58614 (Dec 3) | a1442 | subrouter-internal opt-in landed | merged |
| "fix it ... default claude code should just work and point to latest fable" / "fable 5.2" | 58390, 58447 (Dec 3) | a1437 | aliases fixed (5 fleet minis need a gateway policy change: open, through the subrouter runbook) | merged |
| "make search heuristic put bigger numbers first" | 58315 (Dec 3) | a1436 | model sort landed | merged |
| "is sequoia expected to work? ... is sequoia fixed" | 58323, 58500, 59010 (Dec 3) | a1407 | 0c53a3e2..0286b39b on feat-cmux-next | merged |
| "find the agent doing the sudo thing and tell it to stop" | 58353 (Dec 3) | Chief | done | merged |
| "i have a lot of recent commits what prompts did i send that caused them" | 58408 (Dec 3) | a1438 | map sent | merged |
| "give austin access to azure" | 55913, 55922 (Dec 1) | a1402 | Owner role granted | merged |

### Nov 20 – Dec 2 (landed directly on feat-cmux-next or done)

| Ask (his words, short) | Msg / date | Owner | Status |
|---|---|---|---|
| "button that will let u switch from terminal to chat ui ... inside the 3 dots" | 42460 (Nov 20) | a1262 | merged |
| "fixed worktree management yet with symlinked node_modules or cargo deps" | 42468 | a1263 (605eac53..e8c36a3f) | merged |
| "scrollbar ... after i mousedown and drag, it fails to scroll" | 42498 | a1264 | merged |
| "move pinned workspace to top should not fail" | 42511 | a1265 | merged |
| "make video of new user on new mac opening cmux for first time" | 42520 | a1266 (video), a1267–a1270 fixes | merged |
| "roundness of this button ... size of plus button" | 43775 | a1271 | merged |
| "cloudflare passkeys broken" / "try google passkey too ... QR code" | 43784, 44635 | a1272, a1291 | merged (nightly 4489317235601) |
| "more/remove are not very visible" | 43795 | a1273 | merged |
| "ensure all border colors are the same" | 43803 | a1274 | merged |
| "audit of all surfaces ... proper contrasts in all themes" | 43812 | a1275 | merged |
| "cloud mode should default in bypass permissions/auto mode" / "auto mode for cloud mode for claude harness" | 43909, 44010 | a1276, a1280 | merged |
| "feels jank" (tab hover card) | 43930 | a1277 | merged |
| "two fingers to swipe on home chief imessage messages fails to reply" | 43949, 43958 | a1278 | merged |
| "weird flashes this is buggy" (browser zoom) | 43993 | a1279 | merged |
| "remove share screen with chief" | 44155, 44729 | a1281 | merged |
| "tooltips everywhere needs to be redesigned" | 44167, 44168 | a1282 | merged |
| "hide spaces by default, but people can still cmd shift p new space" | 44235, 55880 | a1283, a1400 | merged |
| "these colors look horrible by default" / "make many versions of colors" | 44236, 44618 | a1284 | merged |
| "get rid of this" (Mac+Cloud fork picker) | 44265 | a1285 | merged |
| "check for inefficient claude usage across everyone, sr2" / "get rid of the probes" | 44288, 44561 | a1286 | merged |
| "we need to fix this" (Mermaid chart) | 44545 | a1289 | merged |
| "resuming claude sessions needs to 'just work'" | 44572 | a1290 | merged |
| "start a ton of workspaces to fix every single issue david mentioned" | 44671, 44834 | a1292–a1311, a1315, a1317, a1320 | merged (loop david-beyer-feedback) |
| "replace home with chief ... hide app store by default" / "get rid of app store from default" | 44729, 48179 | a1307, a1303 | merged |
| "check all my browser profiles before asking me to enter the codes" | 44730 | rule in profile | merged |
| "very buggy, there is layout shift and the text overflows" (omnibar) | 44839 | a1308 | merged |
| "cmd l not working on my computer" | 44959 | a1313 | merged |
| "update all should be more prominent ... drastically simplify all parts of the UI" | 45053 | a1293, a1315 | merged |
| "cleanup diff viewer too" | 45066 | a1316 | merged |
| "prototype ... where we get rid of home ... stop using native macos for [3 dots]" | 45077 | a1307, a1317 | merged |
| "this preview thing is not very good" | 45090 | a1318 | merged |
| "go look at my slack ... everything leo li is asking me to do" | 47716, 48117 | a1321 | merged (12 Leo decisions open) |
| "gootta fix columns stuff" / bg issue / 2:47 video | 48100, 48127, 48138 | a1322, a1323 | merged |
| "make spacing here aligned (imessage sidebar + compose button)" | 48132 | a1324 | merged |
| "we have to drastically improve these UIs" (Chief info panel) | 48143 | a1325 | merged |
| "remove settings header, align things better" | 48149 | a1326 | merged |
| "plus button needs to be as tall as the tabs ... all buttons same derived size" | 48160 | a1330 | merged |
| "get rid of the crown" | 48175 | a590 | merged |
| "spacing here is bad ... too tall. this is what chrome looks like" (model menu) | 48182 | a1327 | merged |
| "revert the bottom left button thing" | 48219 | a1329 | merged |
| "we need better menu design ... match codex/chatgpt" | 48225 | a1331 | merged |
| "find frame where i type option backspace ... jank frame" | 48249 | a1308 | merged |
| "when i update cmux it focuses cloud chief instead of normal chief" | 48371 | a1332 | merged |
| "we animate width/height which is bad, should just fade in" | 48438 | a1175 | merged |
| "clicking some parts fails to close it" | 48470 | a1318, a1329 | merged |
| "why are they all stuck in loading state" | 48536 | a1333 | merged |
| "make it so we never check for [oh-my-zsh] updates ever again" | 48556 | a1365 (f261122f) | merged |
| "when changing tab, chief suddenly lights up?" | 48663 | a1363 (fab8cca..89ecc29) | merged |
| "tab X button ... match helium" | 48706 | a1364 (fe6785b4..d6cd0711) | merged |
| "show chief/show chief pet is not useful ... new workspace and new window shortcuts" | 48716 | a1365 | merged |
| "run grant.sh on aws-m4pro-5, -6, -8 and -9" / "4 down ... help me fix" | 50686, 55732 | a1184, AWS agent | merged (hosts back; Leo's own AWS access waits on the root passkey) |
| "what jobs are running on macos? ... historical data" | 52051, 52076 | a1354 | merged |
| "give leo enough AWS permissions ... make it happen" | 52115 | a1355, a1361 | merged (MFA step waits on Lawrence's AWS root passkey) |
| "M5 Pro minis (cmux25–34) ... onboard this properly" | 52124 | a1360 | merged (cmux32 root step left) |
| "git cow ... make it happen for everyone" / "apfs-dedupe for all our worktrees" | 52407, 52414 | a1358, a1359 | merged |
| "how about tailscale for leo?" / migration to leo@cmux.com / mirror ACLs | 52708, 55803, 55823, 55865, 55875 | a1356, a1398 | merged (7 of 8 Leo devices still on the old account) |
| acpmux register messages | 52954, 53050 | a1369, a1376 | merged |
| "we need move pane to workspace cmd shift p action" | 53303 | a1372 | merged |
| "this isnt even [even] ... do we have tests" / "space above/below the tabs" | 55353, 55363 | a1378 | merged |
| "pin animation is bad" | 55435 | a1379 | merged |
| "cmd click on links ... ideally it just opens it and doesn't focus" | 55468 | a1383 | merged |
| "there's a regression to chief" (empty report bubbles) | 55479 | a1380 | merged |
| "issues/72444 fix and lmk whose fault it is" | 55564 | a1381 | merged |
| "i think we unload websites way too fast" | 55576 | a1382 | merged |
| "get rid of this from our cmux.com homepage, enable posthog by default" / "layout shift on reload ... 'download'" | 55666, 55676 | a1392 | merged |
| "help me fix my local mcp servers setup" | 55690 | a1393 | merged |
| "markdown viewer is fully cooked" / "diff viewer is broken ... root cause" | 55720, 55749 | a1394, a1395 | merged |
| "is this a webview? if so we need to make it native swift" | 55758 | a1396 | merged |
| "browser use cursors uses same cursor as ... computer use" | 55828 | a1399 | merged |
| "get rid of 'send to chief'" | 55938 | a1403 | merged |
| "our cpu is super high rn pls fix, tell the agents to use cloud machines" | 55993 | a1404 (PATH guard) | merged |
| "cmux just crashed and all terminal sessions died" | 56458, 56466, 56475 | a1408 | merged |
| "support program-resume ... sessions that started / ended" | 56507, 56515 | a1409 (b63c3ff1) | merged (toast part is a gap, 1a) |
| "recover my antigravity sessions" / "claude sessions for each of the workspaces" / "top 20 workspaces" | 56547, 56562, 56635, 56668 | a1408, a1409 | merged |
| "recovered them not in their original tabs ... fix this default behavior for chief" | 56659 | rule + a1408 | merged |
| "discrepancy in behavior ... new tab urls" (Chrome parity) | 56612 | a1383 | merged |
| "make a linear board for cmux chief things" | 56687 | a1410 | merged (Linear project "cmux chief improvements") |
| "get rid of cmd[] shortcuts for navigating history" | 56709 | a1412 | merged |
| "why did my cmux-fp stuff land on feat-cmux-next" | 56840, 56869 | a1417 | merged |
| omnibar reverts ("is omnibar reverts all reverted yet") | 56941, 57095, 57218, 57332, 57372 | a1422, Aziz [#73292](https://github.com/manaflow-ai/cmux/pull/73292) | merged |
| "help me do this for cmux" (cmux.com Organization schema) / "why directories like alternativeto" | 57015, 57349 | a1419 | merged |
| "a bunch of antigravity stuff is using opus 5.5 instead of neon high" | 57036 | a1420 | merged |
| "how much cpu/ram/disk ... on freestyle" / "clean up" | 57060, 57086 | a1421, a1427 | merged |
| "ensure claude code and codex memory are disabled for me" | 57131 | Chief | merged |
| "why is the next nightly taking so long?" | 57384 | a1425 | merged |
| "do not allow leo's key on huge-blue or cmux16" | 58799 | a1437 | merged |
| "we can grant, iff they wont allow anyone to access my computer" | 55332 | a1360 | merged |
| Cloudflare token for Leo (`cmux-platform-vault-deploy`) | 58760 | a1448 | merged |
| "show me more, like how text input will look with liquid glass" | 44658 | a1235 | merged (shots sent) |

## 4. Closed by Lawrence

| Ask | Msg / date | Why closed |
|---|---|---|
| "i clicked and sent a message but the notif ring is still there" | 42479 (Nov 20) | Chief: "Stopped on the notification ring, as you asked." |
| "how are spaces going" / "stop working on spaces for now" | 58754, 58755 (Dec 3) | stopped; but #74284 is still in the build (flag below) |
| "what is a good keyboard shortcut for making new column?" | 58699 (Dec 3) | answered (default pick ⌘D = New Column Right, parked, no change asked) |
| "Compact ⋮ menu like Chrome" (from 48182) | 48182 (Nov 23) | a1328 stopped by the user |
| "Chief memory audit Sequoia" (from 50038) | 50038 (Nov 24) | a1343 stopped by the user; Sequoia crash fixed by a1407 |
| "https://github.com/vercel-labs/screen-relay ssh exe.dev and set this up" | 45030 (Nov 20) | a1314: tried, not kept |
| "check our yc hiring thing ... amazing designer backgrounds" | 44867 (Nov 20) | a1312: candidate list sent |
| "can u find the thing from circleback with david beyer" | 44520, 44591, 44606 | a1288: notes read, action items listed |
| "Retag agent lanes fs-agent-lane-19/21/23/26 ... solve this" | 51678 (Nov 25) | Lawrence stopped tailnet-apply (60290); a1351 not finished |
| "clone yab and let's talk about ideas we should borrow from yab" | 61006 (Dec 4) | a1484: talk done; its build work is #75041 |

## 5. Other chats (not in the cmux-next mega build)

Lawrence's prompts in these chats are owned by those chats, not by Chief, and
ship in other products. Listed so nothing is lost; not counted above.

- **cmux-fp coordinator** (Claude session `c0852186`, ~47 prompts, Nov 20 –
  Dec 5): web/WASM build, Ghostty renderer in WebGL2, Windows/Linux release on
  Azure, T3 chat (stopped Dec 1), Chrome-parity omnibar (changed Dec 5 to
  "match helium perfectly instead"), accessibility, keyboard shortcuts on
  Linux/Windows.
- **hq coordinator for cmux.cloud** (Claude sessions `3416e987` and
  `ab627c05`, ~120 prompts): Slack bot routing and decision model, session
  cost summaries, Daytona v2 only (no Freestyle), credits, browser-use per
  Chief, "cmux ship" button, Channels + Recents sidebar, Tinker, Modal.
- **multibash** (`63219fc9`): pack many agents per machine; bare-metal plan.
- **No LLM in CI** (`68ccc552`): "no LLM ever gets called ... in CI/CD at
  ALL"; remove Leo's merge policy tool; keep only the feat-cmux-next compile guard.

## Flags for a1485

- **#74284 (spaces per window) is in the build**, but on Dec 3 Lawrence said
  "stop working on spaces for now" (58755). Default picked here: leave it in
  the build as BIG (it merges pinned once it adds no red); a1485 should say so in the
  #75077 checks.
- **10 asks have an open PR outside the build** (1b): 6 of them get the 10 PR lines above; #75243 and #74865 are SMALL and merge on green; #74194 and #74830 need their owner to rebase or fold first.
- **3 asks have no owner** (1a). Each has a one-line task.
