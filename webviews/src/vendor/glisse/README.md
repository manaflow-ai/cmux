# Glisse (vendored)

Source of [Glisse](https://glisse.kelvinzhang.com), "a faithful implementation of Apple's Liquid Glass
for the web", by Kelvin Zhang ([@0kzh](https://github.com/0kzh)): <https://github.com/0kzh/glisse>.

- Copied from `src/` of 0kzh/glisse at commit
  [`91ea5e93`](https://github.com/0kzh/glisse/commit/91ea5e93786588b57c952ba28add1a4192caecc0)
  (version 1.0.2), not installed from npm.
- License: MIT, Copyright (c) 2026 Kelvin Zhang. The full text is in [LICENSE](./LICENSE) and must
  stay with this code. `THIRD_PARTY_LICENSES.md` (section "Glisse (Settings controls)") lists it for
  the app bundle.
- Every file starts with a two-line header naming the author, the upstream commit and the license.

## Local changes

Keep edits small and list each here, so a later sync from upstream stays easy.

1. The attribution header at the top of every file.
2. `internal/spring.ts` `prefersReducedMotion()`: also true when cmux's own Motion setting is Off or
   Reduced (`data-cmux-motion` or `data-reduce-motion` on the root), as the system's Reduce Motion.
3. `switch.tsx`: a toggle that is not a drag (a tap, Space, a value set from elsewhere) moves the
   knob (`translate`, split from the lift's `transform`) and fades the on color (`opacity`) as Web
   Animations with one duration and easing (`GLIDE`), which the engine runs off the main thread. A
   Settings write that holds the page's main thread right after a click then freezes neither (cmux
   #74176: the knob slid while the track stopped at a dim navy, then snapped). Drags still follow
   the springs frame by frame, as upstream.
4. `switch.tsx`: a press focuses the switch (its `preventDefault` skipped a button's focus), and a
   key press clears a click-guard that a swipe or a cancelled press left set, so Space still toggles.
5. `slider.tsx`: the lift also ends on `mouseup` and `change`; WebKit may end a range drag without a
   `pointerup`, which left the thumb lifted.
6. `internal/env.ts` (new): `mediaQuery()` and `sizeObserver()` stand in for `matchMedia` and
   `new ResizeObserver` in `internal/spring.ts`, `lens.ts`, `refraction.ts`, `optics.ts`, `drawn.ts`
   and `segments.tsx`. In a browser they are the browser's own; in a DOM that has neither (jsdom, where
   the Settings tests render the page) a query never matches and a size never changes, so a control
   mounts at rest instead of throwing and taking its page down.
7. `styles.css`: `cursor: pointer` is `cursor: default`, the arrow every cmux control shows
   (scripts/cmux-next/check-default-cursor.py), and the corners of parts cmux does not draw (menu,
   combobox, dialog, modal, sidebar tooltip, input `kbd`) carry a `concentric-allow` note for
   scripts/cmux-next/check-concentric-containers.py.
8. `internal/segments.tsx`: a tab is a link when its `localName` is `a`, not when it is an
   `instanceof HTMLAnchorElement`. That global is the page's own only in a browser; in a DOM that
   installs only some globals (the Settings tests' jsdom) it threw, so a click on a segment chose
   nothing.
9. `switch.tsx`, `slider.tsx`, `styles.css`: macOS Tahoe 44×20 switch dimensions (26×16 resting pill
   knob, 2 px inset, 14 px travel), drag and spring paint clamped strictly to `[0, 1]` so the knob
   never leaves the track, and `data-lifted` gates thumb `backdrop-filter` (with `rehearse()`
   setting `data-lifted` on its offscreen copy) so resting controls never punch through overlapping
   pop-up menus.

## Where cmux uses it

The Settings page (`pages/settings/glisseControls.tsx`, `pages/settings/glisse.css`): its switches,
sliders and segmented controls are Glisse's components, and its pop-up buttons and their menus wear
Glisse's field and menu glass.
