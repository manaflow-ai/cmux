# Chief widgets: generative cards in Chief's chat

Status: mocks for review (draft PR, DO NOT MERGE). Asked 2026-12-05: "think of a lot more widgets for chief
like generative UI type things, and options things, and we need them all to be more liquid glassy … do mocks
and take screenshots; dont merge anything related to this yet".

Where to look:

- Mac: Debug > Chief Widgets Gallery (`home.chiefWidgetsPlayground`, DEV builds), or
  `cmux action home-chief-widgets-playground --widget N --variant V [--dark true|false]`. Picker for the 57
  use cases, a variant switch, Both | Light | Dark. Cmd-[ and Cmd-] step, Cmd-1 to Cmd-3 pick a variant.
- iPhone: launch with `-cmux-mobile-chief-widgets [ID]` (no id: the index) or turn on the
  `chief.widgets` developer switch. `ChiefWidgetsGalleryUITests` captures the top twelve, light and dark.
- Code: the schema and catalog in `Packages/Shared/CmuxHomeCore/Sources/CmuxHomeCore/ChiefWidgets/` (both apps
  read it); the Mac renderer in `Packages/macOS/CmuxNext/Sources/CmuxNextHome/ChiefWidgets/` (AppKit, the app's
  `GlassPanelView`); the iPhone renderer in `cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileChief/ChiefWidgets/`
  (SwiftUI `glassEffect`). Everything is `#if DEBUG`.

## 1. What Chief can show today

Words first, with these richer pieces in the Home transcript (Mac) and the Chief chat (iPhone):

| Piece | Where it comes from | What it lacks |
| --- | --- | --- |
| Markdown text, lists, code | every answer | the default for everything below |
| Tables, with pictures in cells | `HomeTable`, `HomeTablePictures` | no picks, no actions |
| Before/after picture tables | `HomeCompareLayout` (Before/After Table Playground) | look only |
| Charts and diagrams | ```chart / vega-lite / mermaid fences (`HomeDiagramRowProvider`) | look only |
| Link chips and link previews | `HomeLinkChip`, `HomeLinkPreviews` | one link each |
| Subagent chips (aN) and status pills | `HomeAgentPills` | no progress, no state |
| Ask cards: options, many, "Other" | `CmuxAgentQuestion` (agent-questions.md) | text options only; no default mark, no values, no Touch ID |
| Approval rows (allow or deny a tool) | `HomeApprovalRowProvider` | one kind of question |
| Connect-a-tool card | mcp-connect-DESIGN.md | one use |
| Pictures, video, files, diffs | `HomePictureGallery`, `HomeVideo`, `HomeFileCard`, `HomeDiff` | separate rows, no grouping |
| Turn failure and notices | `HomeTurnFailure`, `HomeNoticeRows` | |

So the asks Chief makes most (merge or hold across many PRs, "Needs you", money picks, progress) are still
prose that ends in "reply `X` or `Y`".

## 2. When words were the wrong tool: the ranking

Method: every message of Chief's chat from 2026-10-07 to 2026-12-05 (57 days; 16,289 user and report
messages, 8,920 Chief sends) matched against one pattern per use case. **Mentions** is how many messages
matched; **Value** (1 to 5) is how much a card beats words for it; **Score** = value × ln(1 + mentions).
Patterns overlap (a report mentions CI), so mentions rank, they do not add up.

Round 2 (2026-12-06, asked: "come up with more real world use cases"): 23 more, found by mining the same
messages for moments the first pass missed (agents that stopped or stuck, review findings, rebase conflicts,
regressions, pasted issue links, flaky tests, drafts to send to people, meeting action items, crash rates by
OS, release notes, permissions only the person can grant, feedback themes, sign-ins found in another browser,
phone beta builds, web previews, review comments, plans before starting agents, rules Chief learned, moving
Chief to Cloud, combined dev builds, a busy Mac, upgrades and security advisories). Their patterns are
narrow (a failure line like `spawn harness process` is not "start agents"); the "New" column marks them.

| Rank | Use case | Mentions | Value | Score | Primitives | Variants | iPhone | New |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | Agent report | 11,499 | 5 | 46.8 | rows | 2 | yes |  |
| 2 | Decision with a default | 3,069 | 5 | 40.1 | options | 3 | yes |  |
| 3 | Merge or hold | 2,900 | 5 | 39.9 | metrics, options, rows | 3 | yes |  |
| 4 | Agents at work | 2,642 | 5 | 39.4 | progress, timeline | 2 | yes |  |
| 5 | Agent stopped or stuck | 2,428 | 5 | 39.0 | metrics, rows, text | 2 | yes | Dec 6 |
| 6 | Approve with Touch ID | 1,859 | 5 | 37.6 | rows | 2 | yes |  |
| 7 | Needs you | 1,412 | 5 | 36.3 | rows, text | 2 | yes |  |
| 8 | CI run | 6,916 | 4 | 35.4 | progress, rows | 1 | yes |  |
| 9 | Money pick | 902 | 5 | 34.0 | metrics, options, slider | 2 | yes |  |
| 10 | Review findings | 812 | 5 | 33.5 | rows | 2 | yes | Dec 6 |
| 11 | Dev build to try | 707 | 5 | 32.8 | rows | 2 | yes |  |
| 12 | Before and after | 3,351 | 4 | 32.5 | image grid | 1 | yes |  |
| 13 | Nightly and release | 3,023 | 4 | 32.1 | timeline | 1 |  |  |
| 14 | Before/after numbers | 2,974 | 4 | 32.0 | metrics | 1 |  |  |
| 15 | Crash or hang | 2,106 | 4 | 30.6 | metrics, rows | 1 |  |  |
| 16 | Secret request | 2,073 | 4 | 30.5 | rows | 1 |  |  |
| 17 | Settings toggles | 2,009 | 4 | 30.4 | toggles | 1 |  |  |
| 18 | Sign-in step | 1,539 | 4 | 29.4 | rows | 1 |  |  |
| 19 | Message to send | 318 | 5 | 28.8 | image grid, rows, text | 2 |  | Dec 6 |
| 20 | Deploy | 1,288 | 4 | 28.6 | rows | 1 |  |  |
| 21 | Cost and usage | 1,076 | 4 | 27.9 | metrics, table | 1 |  |  |
| 22 | Pick a design direction | 938 | 4 | 27.4 | image grid | 1 |  |  |
| 23 | Issue to fix | 223 | 5 | 27.1 | rows | 1 |  | Dec 6 |
| 24 | Build queue | 6,580 | 3 | 26.4 | metrics, text | 1 |  |  |
| 25 | Machines | 5,890 | 3 | 26.0 | rows | 1 |  |  |
| 26 | Spend limit | 640 | 4 | 25.9 | slider, text | 1 |  |  |
| 27 | Diff summary | 3,702 | 3 | 24.7 | table, text | 1 |  |  |
| 28 | Rebase conflict | 419 | 4 | 24.2 | rows | 1 |  | Dec 6 |
| 29 | Deadline | 382 | 4 | 23.8 | metrics | 1 |  |  |
| 30 | Agents to start | 102 | 5 | 23.2 | rows | 1 |  | Dec 6 |
| 31 | Who broke it | 320 | 4 | 23.1 | timeline | 1 |  | Dec 6 |
| 32 | Meeting action items | 275 | 4 | 22.5 | options | 1 |  | Dec 6 |
| 33 | Crash rate by version | 263 | 4 | 22.3 | metrics, table | 1 |  | Dec 6 |
| 34 | Schedule | 257 | 4 | 22.2 | timeline | 1 |  |  |
| 35 | Model and effort | 1,484 | 3 | 21.9 | options, slider | 1 |  |  |
| 36 | Flaky or real | 223 | 4 | 21.6 | metrics, text | 1 |  | Dec 6 |
| 37 | Release notes | 210 | 4 | 21.4 | toggles | 1 |  | Dec 6 |
| 38 | Video to watch | 1,227 | 3 | 21.3 | image grid, rows | 1 |  |  |
| 39 | Rule learned | 66 | 5 | 21.0 | rows, text | 1 |  | Dec 6 |
| 40 | Checklist | 786 | 3 | 20.0 | progress, rows | 1 |  |  |
| 41 | Disk space | 762 | 3 | 19.9 | progress, table | 1 |  |  |
| 42 | Permission only you can grant | 142 | 4 | 19.9 | rows | 1 |  | Dec 6 |
| 43 | User feedback | 111 | 4 | 18.9 | options | 1 |  | Dec 6 |
| 44 | Morning brief | 102 | 4 | 18.5 | metrics, rows | 1 |  |  |
| 45 | Connect a tool | 405 | 3 | 18.0 | options | 1 |  |  |
| 46 | Mac under load | 86 | 4 | 17.9 | table | 1 |  | Dec 6 |
| 47 | Sign-in found elsewhere | 81 | 4 | 17.6 | rows | 1 |  | Dec 6 |
| 48 | Move Chief to Cloud | 74 | 4 | 17.3 | timeline | 1 |  | Dec 6 |
| 49 | Issues | 179 | 3 | 15.6 | rows | 1 |  |  |
| 50 | Security advisory | 40 | 4 | 14.9 | rows | 1 |  | Dec 6 |
| 51 | Upgrade | 120 | 3 | 14.4 | metrics, rows | 1 |  | Dec 6 |
| 52 | Combined dev build | 30 | 4 | 13.7 | options | 1 |  | Dec 6 |
| 53 | Phone beta build | 78 | 3 | 13.1 | rows | 1 |  | Dec 6 |
| 54 | Web preview | 25 | 4 | 13.0 | image grid | 1 |  | Dec 6 |
| 55 | Invite someone | 285 | 2 | 11.3 | options | 1 |  |  |
| 56 | Reply to a review comment | 21 | 3 | 9.3 | options, text | 1 |  | Dec 6 |
| 57 | Workspace done | 41 | 2 | 7.5 | card + buttons | 1 |  |  |

- The top seven are all **the person deciding or checking agents' work**: reports, decisions, merge or hold,
  progress, stopped agents, approvals, "Needs you". They are 2 to 3 variants each in the gallery.
- Agents that stopped or went quiet (rank 5) is the biggest miss of the first pass: 2,428 messages, each an
  alert that today ends in "restart it" typed by hand.
- Agent reports dominate by count (11,499 report messages): one report card would replace the most text.
- Money, sign-ins and destructive steps are rarer but are exactly the steps the person must do: they get
  Touch ID on the button.

## 3. The primitive set

Chief never writes UI code. It composes a card from eleven primitives, and each app draws them natively:

| Primitive | Job | Notes |
| --- | --- | --- |
| card | title, quiet subtitle, symbol, tone | the one container; glass |
| row | status dot or glyph, title, detail, trailing value, inline choice, link | lists of PRs, machines, steps |
| option group | pick one or many: `list`, `segmented`, `chips`, `tiles` | the default is already picked and marked "Default" |
| toggle | a setting, already flipped | shows its shortcut |
| slider | a number in words (`${v}/day`) with end labels | budgets, effort |
| progress | label, percent or Queued, detail, tone | agents, checks, disk |
| table | columns, numeric columns right-aligned | costs, diff files |
| metric | big number, change, sparkline | perf, cost, queue |
| timeline | time, step, state (done, now, next, failed) | builds, deploys, schedules |
| image grid | pictures with headers, video poster, pick one | before/after, design directions |
| button bar | **one** main button, quiet ones beside or under it | the big button below; Touch ID when it costs money or deletes |

Rules every card follows (from the review of the mocks):

1. **One main button per card, and it looks like what it does.** Its label is a verb and the real object
   ("Open dev build", "Merge 3, hold 2", "Restart 3 agents", "Delete 38 old dev builds"), never "OK", "Open"
   or "Confirm" (a test holds this). When the step needs a fact to be trusted, the button is the **big
   button**, as a pull request's "▶ Open dev build": full width, the glyph, the label in bold, and a quiet
   second line saying exactly what it opens or touches ("cmd-enter-steer · 6a2e569 · built 4 min ago",
   "Frees 61 GB on mini-4", "Each resumes in its own tab, same task"). A button that goes somewhere
   (`target`: a dev build, a page, a workspace) ends in an arrow. Quiet buttons sit under a big one, also with
   a glyph and a real label ("View diff · +86 −12", "Open log", "Keep them"). The second line is phrases
   joined by " · " and breaks **only between phrases**, never inside one: the app shows the first of
   `ChiefWidgetPhrases.layouts` that fits (all on one line, then two lines split as late as possible, then
   the same without the last phrases), each line on one line that never wraps, and a number keeps the word
   after it ("4 min"). Only the first phrase alone may be cut at its end. SwiftUI picks with `ViewThatFits`,
   the Mac by measuring; `ChiefWidgetDetailLinesTests` measures the SwiftUI pick at many widths and records
   the dev-build card at iPhone widths.
2. **Quiet by default**: grays; the accent only on the primary button and a picked option; status colors only
   on a dot, a tone glyph or a delta.
3. **The default is already picked** and marked, so one tap confirms Chief's pick (the person's rule: pick the
   sensible default, say which).
4. **Self-contained**: every option is written in full in the card; nothing points to text elsewhere.
5. **Touch ID / Face ID** follows the action's typed `risk`: `money` (a budget, paid machines), `destructive`
   (deletes or stops something) or `secret` (a key, a sign-in, a certificate); `none` asks for nothing. The
   app enforces it, not Chief, and draws the glyph from the risk (Touch ID on the Mac, Face ID on the
   iPhone). A destructive button's risk is never `none`: the schema raises it, in code and from JSON.
6. **Glass, not solid**: the card is the app's glass (`GlassPanelView` at the popover level, tinted with the
   theme's glass tint; `glassEffect(.regular)` on the iPhone). Controls are small-radius rectangles, never
   capsules. Inner radii are derived (card 18, padding 14 on the Mac; 24 and 16 on the iPhone).
7. No product names of others, no internal names in copy.

## 4. What Chief emits

One JSON object per card, beside its words (a fenced ```cmux-card block, or a `show_card` tool call on
the daemon side; open question 1). The Swift types are `ChiefWidget` and friends; the wire form is their
Codable JSON:

```json
{
  "v": 1,
  "id": "merge-rows",
  "title": "5 pull requests wait on you",
  "symbol": "arrow.triangle.merge",
  "tone": "neutral",
  "blocks": [
    { "rows": [
      { "id": "74358", "status": "success", "title": "#74358 Cmd+Enter steers queued", "detail": "7/7 green · small",
        "link": "https://github.com/manaflow-ai/cmux/pull/74358",
        "choice": { "id": "74358", "style": "segmented", "mode": "one",
                    "options": [{ "id": "merge", "label": "Merge" }, { "id": "hold", "label": "Hold" }],
                    "picked": ["merge"], "recommended": "merge" } }
    ] }
  ],
  "actions": [{ "id": "primary", "label": "Merge 3, hold 2", "role": "primary", "risk": "none",
                "symbol": "arrow.triangle.merge", "detail": "#74358 · #74323 · #74889 merge now",
                "reply": "apply the merge and hold picks" }],
  "footnote": "Defaults: small and green merge; big or pending hold.",
  "fallback": "5 PRs wait on you. Reply `merge 74358 74323 74889, hold 75438 74444` or change any."
}
```

The answer comes back as the person's message, so Chief needs no new input path: the action's `reply` plus
every pick, e.g. `apply the merge and hold picks {"card":"merge-rows","picks":{"74358":"merge",…}}`, shown in
the chat as the plain words and the card collapsed to "Answered: merge 3, hold 2". A card is immutable once
answered; Chief sends a new card to change it. `fallback` is the words a client that cannot draw the card
shows (the watch, a notification, an old build), written by the same rules as today's text answers.

A button that opens something carries `target` (`http…`, `cmux://workspace/…`); the app opens it and still
sends the reply, so Chief knows it was opened:

```json
{ "id": "open", "label": "Open dev build", "role": "primary", "symbol": "play.fill",
  "detail": "cmd-enter-steer · 6a2e569 · built 4 min ago", "target": "<the dev build's Tag Opener link>",
  "reply": "open dev build" }
```

## 5. Variants in the gallery, and the pick to make

| Use case | Variants | Recommended |
| --- | --- | --- |
| Agent report | Report card · One line | Report card for done/blocked; One line for "still working" pings |
| Decision with a default | List · Segmented · Tiles | List (room for each option's fact and the Default mark) |
| Merge or hold | Rows with Merge \| Hold · Checklist · One at a time | Rows with Merge \| Hold (every PR visible, one Apply) |
| Agents at work | Bars · Timeline | Bars for many agents; Timeline for one long job |
| Approve with Touch ID | Card · Compact | Card when it deletes more than one thing |
| Needs you | Inline answers · One at a time | Inline answers (one card, everything answerable) |
| Money pick | Tiles · Budget slider | Tiles for a two-way pick; slider for a cap |
| Dev build to try | Try card · Button only | Try card (says what to try and what should be different) |
| Agent stopped or stuck | Stopped · Stuck | Stopped for several (one Restart); Stuck for one with its last output |
| Review findings | Fix or skip · Verdict | Fix or skip (each finding answered in place) |
| Message to send | Draft · Post | Draft for a person; Post for a public post with its picture |

## 6. Open questions (each with the default the mocks use)

1. **Transport**: a fenced ```cmux-card block in Chief's text, or a `show_card` tool on the daemon?
   Default: the tool (typed, validated in Rust before any app draws it; the text keeps only `fallback`).
2. **Live cards**: may Chief update a card in place (progress, CI) or only send a new one? Default: in place
   for progress, metric and timeline only, by card `id`; answers freeze the card.
3. **Where the schema lives**: Rust (validated once, sent to Mac, iPhone and web) with these Swift types
   generated from it. Default: yes; the Swift here is the mock's mirror.
4. **The React agent chat**: draw the same cards there too? Default: yes, from the same JSON, after the Mac and
   iPhone settle.
5. **Charts**: keep the existing chart fences for real charts; metrics with sparklines cover the small ones.
6. **Touch ID scope**: the typed `risk` (money, destructive, secret) only, not merges and not a production
   promote with rollback ready (the person approved production deploys). Default as stated; tests hold the
   type, not the button's words.
7. **Density**: one card per turn at most, and the card replaces the prose it covers (not both). Default: yes.
8. **Opening a target**: a button with `target` opens it at once and sends its reply after. Default: yes, and
   the big button's detail line names the target, so the person sees where it goes before the tap.
