# What to verify in the Settings controls follow-up dev build (2026-12-05, mega-1205-settings)

Broken out of `integ/mega-2026-12-05` ([#75077](https://github.com/manaflow-ai/cmux/pull/75077)) per Lawrence's request so the rest of mega can merge first.

Branch `integ/mega-2026-12-05-settings`. **Never merge this branch** — each source PR merges on its own after Lawrence's OK.

## PRs in this build

| PR | Class | Title | Head merged here |
|---|---|---|---|
| [#74176](https://github.com/manaflow-ai/cmux/pull/74176) | BIG | Settings switches: one composited toggle motion, no frozen dim colour | [`bb2bfe0738`](https://github.com/manaflow-ai/cmux/commit/bb2bfe073872154fe231aa2c5c653fd9f917345d) |
| [#74441](https://github.com/manaflow-ai/cmux/pull/74441) | BIG | Settings: Glisse Liquid Glass switches, sliders, segmented controls and pop-up menus (includes Lawrence's 6 polish fixes) | [`2af54a6f02`](https://github.com/manaflow-ai/cmux/commit/2af54a6f027a7827c009ef47b0846e3e4fcc4c39) |

## What to check (all 6 fixes in #74441 + toggle motion in #74176)

| Item | Steps | Prior-bad | Expected now |
|---|---|---|---|
| 1. Fully rounded controls | Open Settings > Appearance & General; inspect pop-up buttons (`System preference`, `Quit behavior`), comboboxes (`Match Terminal Theme`, Accent picker, Font picker), search input, text/number inputs, row action buttons, segmented controls, and menu/combobox rows | Comboboxes (`Match Terminal Theme`), buttons, inputs, and menu rows had 7 px corners | Every control, combobox trigger, input, button, segment, and menu/combobox row is fully pill-rounded |
| 2. Switch dimensions (44×20) | Inspect any switch in Settings > General or Appearance | Switches were oversized at 62×26 px | Every switch is 44×20 px with a centered 26×16 px pill knob (2 px inset) |
| 3. Pop-up menu & combobox layering | Open `Quit behavior` or `System preference` over switches/controls below; open `Match Terminal Theme` over rows below | Underlying switches and triggers punched sharp dark cutouts and crisp edges through the glass menu | Clean frosted menu glass (`isolation: isolate`, no nested `backdrop-filter` on resting switches/triggers/segmented tracks), zero bleed-through or dark cutouts |
| 4. Switch drag clamp | Press and drag a switch knob 250 px left or right past its track | Knob dragged far outside the track | Knob clamps strictly to the `[0, 1]` track (both target and spring paint) and never leaves the track |
| 5. Disabled state | Check a managed disabled switch and a dependent inactive row (e.g. a setting disabled by a parent switch) | Disabled switches inside inactive rows were double-dimmed (~0.16 opacity) and looked muddy/half-dimmed | Consistent 0.45 opacity on standalone disabled controls, no double-dimming inside `[data-inactive]` rows, clean shadow with no resting backdrop-filter |
| 6. Tasteful hover | Hover `System preference` pop-up button, `Match Terminal Theme` combobox, switches, and open menu/combobox rows in light and dark mode | Hovering pop-up buttons wiped out the specular rim shadow into a murky blob; comboboxes used flat sharp hover; loud hover highlights | Subtle fill shift that preserves the full multi-layer specular rim shadow on pop-up buttons and comboboxes, subtle brightness lift on switch tracks, soft neutral pill highlight on menu/combobox rows |
| 7. Toggle motion (#74176) | Click or toggle switches from Settings or CLI in light and dark mode | Two mismatched transitions / frozen dim color | Single composited toggle motion |
