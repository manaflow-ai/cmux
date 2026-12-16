# Instrument tokens: changelog

The versions of `schemas/instrument/instrument.json`, the one token file of Instrument, the cmux design
system (cmuxterm-hq RFD 0034). A version moves when a token's Instrument value or its value today moves.
`scripts/cmux-next/gen-instrument-tokens.py --check` fails when the file's version has no entry here.

Semver for a design system: a patch moves no pixel (a source, a note, a renamed path); a minor applies
pending values (a default moves, the pending list shrinks); a major changes a seed or a rule.

## 0.3.1 (2026-12-01)

`corner.composer` today reads 22 from its own CSS source, `--instrument-corner-composer` in
`webviews/src/agent-session/acpmux/composerLook.css` (the shipped look's corner, Leo's 22), not the design
scale's `--ds-radius-composer` 18, which RFD 0207 deleted because nothing drew it. No pixel moves.

## 0.3.0 (2026-11-29)

`corner.toast` today reads 12: RFD 0207 "One toast corner" set the toast role's `webRadius` in
`schemas/surface-roles/surface-roles.json` to 12, the native toast's corner, and dropped the stale 9 exception. A
minor: the role's value moves, but the default toast does not change, because only a stack toast on the App's toast glass
(`experiments.toastGlass` host arm, off by default) draws `--surface-toast-radius`; the page arm keeps
`--role-toast-radius`.

## 0.2.0 (2026-11-28)

`ink.pill` is gone with the surface it drew. The running turn's "Waiting for you" line no longer sits on a pill
tinted with the needs-you mark (`.cv-waiting__pill`): its words stand alone in the line's own tone, and the
needs-you mark is the question card's grey icon. A minor: pixels move (the tinted pill is no longer drawn).

## 0.1.4 (2026-11-26)

`ink.shortcut` follows the key hint to `webviews/src/ui/keyHint.css`. cmux#57918 drew every web shortcut through
`ui/KeyHint` and removed `.acpmux-permission-action-shortcut` from `acpmux/styles.css`, the token's old source;
the key hint's ink is `var(--instrument-ink-shortcut, 62%)`. A patch: no pixel moves (62% before and after).

## 0.1.3 (2026-11-24)

RFD 0116 section 9's space, elevation and ink tokens, each at the value the app draws today. A patch: no pixel
moves.

- `gap.turn` 32px, `gap.block` 24px and `gap.inner` 12px read layout-grid.json, the source of `--grid-gap-*`.
- `elevation.low.*` and `elevation.high.*` (geometry, light and dark shadow ink) read design-scale.json's
  `elevation`, the source of `--elevation-1` and `--elevation-2`.
- `ink.tool-row` 58%, `ink.pill` 16%, `ink.shortcut` 62% and `ink.effort-label` 88% read the stylesheets
  that draw them; each wired declaration is `var(--instrument-…, today's value)`.

## 0.1.2 (2026-11-24)

The second half of RFD 0116 section 9's type tokens, each at the value the app draws today. A patch: no pixel
moves.

- Faces: `type.chrome.family` (the system stack in `type-scale.json`, drawn as `--font-ui`) and
  `type.chat.family` (`var(--font-ui)`, the transcript's `--cv-font`).
- Tracking: `type.chat.tracking` 0px behind `--cv-tracking`; `type.<step>.tracking` for each chrome step as a
  rule, 0em, because `check-ui-font.py` pins `--text-<step>--letter-spacing` to 0em and a token there would
  change that pin.
- `type.numerals`: tabular numerals as a role (`tabular-nums`), read by the 26 declarations in
  `conversation.css` that draw them; the places that draw proportional numerals keep them.
- `link.underline`: `underline`, the transcript link's decoration.

## 0.1.1 (2026-11-24)

Type tokens from RFD 0116 section 9 ("What it cannot do yet"), each at the value the app draws today. A patch:
no pixel moves.

- A size and line height per chat voice, as a multiple of `prose.size` where the stylesheet draws one:
  `tool-row.size` now records today (1, the prose size) beside its pending Instrument value,
  `tool-row.line-height` 20px, `command.size` and `command.line-height` 12/14 and 18/14, `meta.size`
  12/14, `result.size` and `result.line-height` 12/14 and 18/14, `thinking.line-height` 20px,
  `heading-1` to `heading-4` (1.5 on 2, 1.25 on 24/14, 1.125 on 22/14, 1).
- Code: `code.line-height` 20px and `code.measure` 100% (of the prose column), apart from the prose tokens.
- The chrome type scale: `type.<step>.font-size` and `type.<step>.line-height` for caption, detail, body (its
  size is `seed.text`), field, title and heading, read from `schemas/type-scale/type-scale.json`, which the
  webviews already draw as `--text-<step>`.
- A token only a stylesheet sets names that stylesheet as its source: `today.path` is its own
  `--instrument-*` property, and `today.value` is the fallback every `var(--instrument-*, FALLBACK)` in the
  file carries. The generated sheet is not imported, so the fallback is what draws; `--check` fails when a
  fallback moves without this file. `conversation.css` now reads each chat voice through its token.

## 0.1.0 (2026-11-22)

First version: the token table of Instrument v0.1 as the 2026-11-22 debate adopted it, one row per token.

- Every token records Instrument's value and the value the app draws today, read from the file that sets
  it now (design-scale, type-scale, layout-grid, surface-roles, the settings schema).
- Nothing applied. The generated sheet, `webviews/src/ui/instrument.generated.css`, carries today's values;
  the Instrument value of a pending token is a comment beside it. No default and no pixel moves.
- Pending, by what each waits on:
  - Leo's four questions: two tones by default (`tone.step`); the corner values (`corner.pane` 8 to 12,
    `corner.card` 14 to 12, `corner.popup` 8 to 12, `corner.toast` 9 to 12, `corner.composer` 18 to 16,
    `corner.dialog` 14 to 20, `corner.chip` 6 to 4); the prose column (`prose.measure` 800 to 560-720,
    `prose.line-height` 1.625 to 1.4286, `tool-row.size`); the name (Instrument or Frame).
  - The skin: `selection.row` (accent to neutral), `join.curve`.
  - The skeleton, not drawn yet: `band.height` 32 to 36, `ink.hover` 6% to 8%, `ink.selected` 10% to 12%,
    `ink.text-muted` and `ink.text-dim` as solid mixes, `type.weights` without 700.
  - No token in the app yet: the fixed ink ladder hexes, `selection.tab`, `tone.seam`, `corner.rule`,
    `corner.capsule`, `ink.step`, `code.inline-break`.
- Already drawn: the three seeds (grid 4, control 28, text 13), the control heights, `corner.control` 8,
  `corner.tooltip` 8, `ink.frame` 4%, `ink.outline` 16%, the three status hues, `prose.size` 14, the spacing
  scale.
- Where a token's own scale is not what the surface draws, the token says so: `drawnOn` names only the
  surfaces that read the scale, and `offToken` lists (file, line, value) the ones that draw a raw value.
  `corner.card` lists 13: the transcript's cards draw 8px each, the permission ask the layout grid's 12,
  the panel's card 6, none of them `--ds-radius-card`. `corner.composer` lists 7: the composer box draws
  layout-grid's half a control plus the inset (22 at Default), not `--ds-radius-composer`'s 18. `--check` warns when
  an entry's line no longer holds its value; that list is the gap this file exists to close.
- What fails today on an off-token raw value in webviews CSS: `webviews/scripts/check-design-tokens.ts`
  (`bun run check:design-tokens`, in `check:pieces`; it gates a PR to `main` and warns on
  `feat-cmux-next`). Its baseline, `webviews/scripts/design-tokens-baseline.jsonl`, only shrinks; at this
  version it holds 985 rows, 2892 literals: spacing 1526, height 448, token-copy 413, radius 254 (83 rows),
  font-weight 134, color 59, duration 29, easing 28, opaque-glass 1. Font sizes are
  `scripts/cmux-next/check-type-scale.py`'s.
- Not covered yet (a raw value here fails nothing):
  - A radius on the scale (0/4/6/8/12/16) typed as px instead of its token: every 8px transcript card
    passes. Only the token-only files (`TOKEN_ONLY_FILES`) require a `var()`.
  - A radius set through a custom property: `--acpmux-composer-radius: 18px` is read as a token
    definition and skipped, as is a `--x: Npx` anywhere.
  - Ink percentages: a `color-mix()` over a `var()` is not a colour literal, so the selected row's
    accent 8% and any hover or line share pass whatever their percentage.
  - A `calc(Npx * scale)` copy of a token: the token-copy check drops arithmetic before it reads a value.
