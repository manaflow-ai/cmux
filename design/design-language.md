# cmux NEXT design language

Leo, 2026-11-22: "what's our design language?"

**In one line:** cmux NEXT is a native macOS 26 app. Native chrome is the system's glass. Web pages
draw plain translucency (a tint plus a blur) only on things that float. Everything sits on a 4 px
grid with five corner radii and two shadow levels, and every number lives in one file.

This page is the entry point. It decides nothing new: each rule below links the page that owns it.

## The rules, and where each one lives

| Rule | Owner |
|---|---|
| Which surfaces are native glass, host glass or page glass | [surface-materials.md](surface-materials.md), enforced by `scripts/cmux-next/check-surface-materials.py` |
| The five glass levels, one edge, the legibility floor, the perf budget | [glass-system.md](glass-system.md) |
| The shared native material for menus, toasts and popovers | [transient-material.md](transient-material.md), [transient-material-chat.md](transient-material-chat.md) |
| Every number: spacing, radii, control sizes, icons, glass, elevation, colors | `schemas/design-scale/design-scale.json`, written into `--ds-*` CSS by `webviews/scripts/pages/gen-design-scale.mjs` and read by the Swift materials |
| Icons | [icons/SPEC.md](icons/SPEC.md), one registry for native and web |
| Pressed and hover states | [pressed-state.md](pressed-state.md) |
| The room between a label and its chevron (menu triggers, picker chips, row folds) | [chevrons.md](chevrons.md), measured by `webviews/test/disclosure-chevron-gap.test.ts` |
| Sheets and dialogs that edit settings: shell, title, grouped rows, footer | [Sheets and settings lists](#sheets-and-settings-lists) below |
| Chat rows, the composer, motion | [chat-row-anatomy.md](chat-row-anatomy.md), [chat-surfaces.md](chat-surfaces.md), [chat-fold-motion.md](chat-fold-motion.md) |

## The numbers that set the look (from `design-scale.json`)

- **Grid:** 4 px base, scaled by the interface scale.
- **Radii:**
  - sm 4 for row highlights;
  - md 6 for fields and chips;
  - lg 8 for popups and small cards;
  - xl 12 for cards and the composer;
  - 2xl 16 for code blocks.
  - Buttons take the tab's corner (`--cmux-button-radius`, 8).
  - Two named exceptions are still to move to 12 after a gallery comparison: the card at 14 and the composer at 18.
- **Elevation:**
  - level 1 (0 1px 2px) for rows and cards;
  - level 2 (0 2px 6px) for popovers, menus, the palette, the composer and sheets.
- **Glass:** five levels, one saturation (1.6), one hairline edge plus one lit top hairline. Primary text keeps 4.5:1 and secondary text 3:1 over pure black and pure white.

## Sheets and settings lists

Leo, 2026-12-01, on the Cloud chat's Edit cloud environment sheet: "this is styled pretty uglily in teh
cloud chat im not sure if we already have guidance for other ui styling". This is that guidance for any
sheet or dialog that edits settings (the reference is `webviews/src/pages/cloud/EnvironmentSheet.tsx`):

- **Shell:** the shared `Dialog`/`Sheet` with `.ui-glass ui-glass-floats` (ui/popupSurface.css), padded
  at the dialog inset, 16 px for a settings sheet (`--ui-dialog-padding: var(--ds-space-4)`), so its corner
  is the button corner plus that inset (8 + 16 = 24), concentric. At most 520 px wide, never wider than
  the window less 32 px. The heading and footer stay put; only the body scrolls.
- **Title:** `--text-title` (15 px) at `--weight-emphasis`, one line, never `--text-heading`. Back and
  close are 24 px icon buttons (`--ds-control-compact`) with 14 px cmux-pack glyphs in secondary ink.
- **Grouped rows:** related settings sit in one container, a 1 px hairline border at the popup corner
  (`--ds-radius-lg`, 8), rows divided by hairlines, no gap between rows and no card per row (Settings'
  `.rows`, pages/settings/layout.css). A row is 32 px (`--ds-control-primary`) at `--text-body`: the title
  on the left, the current value on the right in secondary ink cut with an ellipsis (the whole value in the
  row's tooltip), and a 12 px chevron 8 px after it when the row opens a page.
- **Fields:** a field that belongs to the list is a row too: its label on the left, the value or a
  compact 24 px field on the right; read-only shows plain secondary text. Helper text goes under the
  group at `--text-detail`, inset to the rows' text.
- **Footer:** right-aligned shared buttons (`ui-button ui-btn`, `data-size="md"`; Cancel `subtle`, the
  action `solid`) through `DialogButton`, which shows each one's key (esc, return); a hairline above it
  only when the body scrolls under it.

## Open questions

- **The toast's shape.** Leo, 2026-11-22: "the toast is this awkward pill glass. im not sure if it
  should be that rounded." A toast is a popup, so by the scale above it takes lg (8), not a
  full pill. The fix is another lane's; this page records the rule it should meet.
- **The surface checklist.** Not every surface has been graded against the system design rules yet.
  The checklist and its passes live in the team's design notes.
- **Themes.** A theme overrides these numbers and never changes them. Themes ship as recipes in
  `cmux-tui/crates/cmux-customize-recipes`. Broad redesign themes in other design languages are
  in progress, each with a gallery of the sidebar, composer, toast and splits.
