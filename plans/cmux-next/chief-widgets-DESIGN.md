# Chief widgets: generative cards in Chief's chat

Status: mocks for review (draft PR, DO NOT MERGE). Asked 2026-12-05: "think of a lot more widgets for chief
like generative UI type things, and options things, and we need them all to be more liquid glassy … do mocks
and take screenshots; dont merge anything related to this yet".

Where to look:

- Mac: Debug > Chief Widgets Gallery (`home.chiefWidgetsPlayground`, DEV builds), or
  `cmux action home-chief-widgets-playground --widget N --variant V [--dark true|false]`. Picker for the 34
  use cases, a variant switch, Both | Light | Dark. Cmd-[ and Cmd-] step, Cmd-1 to Cmd-3 pick a variant.
- iPhone: launch with `-cmux-mobile-chief-widgets [ID]` (no id: the index) or turn on the
  `chief.widgets` developer switch. `ChiefWidgetsGalleryUITests` captures the top ten, light and dark.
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

| Rank | Use case | Mentions | Value | Score | Primitives | Variants | iPhone |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | Agent report | 11,499 | 5 | 46.8 | rows | 2 | yes |
| 2 | Decision with a default | 3,069 | 5 | 40.1 | options | 3 | yes |
| 3 | Merge or hold | 2,900 | 5 | 39.9 | metrics, options, rows | 3 | yes |
| 4 | Agents at work | 2,642 | 5 | 39.4 | progress, timeline | 2 | yes |
| 5 | Approve with Touch ID | 1,859 | 5 | 37.6 | rows | 2 | yes |
| 6 | Needs you | 1,412 | 5 | 36.3 | rows, text | 2 | yes |
| 7 | CI run | 6,916 | 4 | 35.4 | progress, rows | 1 | yes |
| 8 | Money pick | 902 | 5 | 34.0 | metrics, options, slider | 2 | yes |
| 9 | Dev build to try | 707 | 5 | 32.8 | rows | 2 | yes |
| 10 | Before and after | 3,351 | 4 | 32.5 | images | 1 | yes |
| 11 | Nightly and release | 3,023 | 4 | 32.1 | timeline | 1 |  |
| 12 | Before/after numbers | 2,974 | 4 | 32.0 | metrics | 1 |  |
| 13 | Crash or hang | 2,106 | 4 | 30.6 | metrics, rows | 1 |  |
| 14 | Secret request | 2,073 | 4 | 30.5 | rows | 1 |  |
| 15 | Settings toggles | 2,009 | 4 | 30.4 | toggles | 1 |  |
| 16 | Sign-in step | 1,539 | 4 | 29.4 | rows | 1 |  |
| 17 | Deploy | 1,288 | 4 | 28.6 | rows | 1 |  |
| 18 | Cost and usage | 1,076 | 4 | 27.9 | metrics, table | 1 |  |
| 19 | Pick a design direction | 938 | 4 | 27.4 | images | 1 |  |
| 20 | Build queue | 6,580 | 3 | 26.4 | metrics, text | 1 |  |
| 21 | Machines | 5,890 | 3 | 26.0 | rows | 1 |  |
| 22 | Spend limit | 640 | 4 | 25.9 | slider, text | 1 |  |
| 23 | Diff summary | 3,702 | 3 | 24.7 | table, text | 1 |  |
| 24 | Deadline | 382 | 4 | 23.8 | metrics | 1 |  |
| 25 | Schedule | 257 | 4 | 22.2 | timeline | 1 |  |
| 26 | Model and effort | 1,484 | 3 | 21.9 | options, slider | 1 |  |
| 27 | Video to watch | 1,227 | 3 | 21.3 | images, rows | 1 |  |
| 28 | Checklist | 786 | 3 | 20.0 | progress, rows | 1 |  |
| 29 | Disk space | 762 | 3 | 19.9 | progress, table | 1 |  |
| 30 | Morning brief | 102 | 4 | 18.5 | metrics, rows | 1 |  |
| 31 | Connect a tool | 405 | 3 | 18.0 | options | 1 |  |
| 32 | Issues | 179 | 3 | 15.6 | rows | 1 |  |
| 33 | Invite someone | 285 | 2 | 11.3 | options | 1 |  |
| 34 | Workspace done | 41 | 2 | 7.5 | card + buttons | 1 |  |
Takeaways:

- The top six are all **the person deciding or checking agents' work**: reports, decisions, merge or hold,
  progress, approvals, "Needs you". They are 2 to 3 variants each in the gallery.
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
| button bar | quiet buttons, then **one** primary (or destructive) | Touch ID when it costs money or deletes |

Rules every card follows (from the review of the mocks):

1. **One primary action per card**, and its label says what happens ("Apply: merge 3, hold 2", "Add spot ·
   $9/day"), never "OK".
2. **Quiet by default**: grays; the accent only on the primary button and a picked option; status colors only
   on a dot, a tone glyph or a delta.
3. **The default is already picked** and marked, so one tap confirms Chief's pick (the person's rule: pick the
   sensible default, say which).
4. **Self-contained**: every option is written in full in the card; nothing points to text elsewhere.
5. **Touch ID** on the button for money, deletion and credentials. The app enforces it, not Chief.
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
  "actions": [{ "id": "primary", "label": "Apply: merge 3, hold 2", "role": "primary", "confirm": "none",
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
6. **Touch ID scope**: money, deletion and credentials only (not merges). Default as stated.
7. **Density**: one card per turn at most, and the card replaces the prose it covers (not both). Default: yes.
