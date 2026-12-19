# Webviews style roles

Leo, 2026-12-12: "you guys need to just review against the style guidelines, and if there aren't any, go make some and make them fast and performant so that we can establish blazingly fast style ui guidelines/warnings at least when things clash".

A token lint proves a value is a token. This guide says which token a thing of a given role consumes. `bun run check:style-roles` flags a clash (under 1 s on the whole tree); the token lint stays `check:design-tokens`. Values live in `schemas/design-scale`, `schemas/design-roles`, `schemas/surface-roles`, `schemas/type-scale`; this page only maps role to consumer.

| Role                                | Consume                                                                                                                  | Never                                                                     |
| ----------------------------------- | ------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------- |
| surface (page, card)                | `--ds-color-surface`, `.ui-surface` card                                                                                 | own fill or border                                                        |
| popover, menu, tooltip, editor card | `<Surface role=...>` (`ui/surface`), `--surface-<role>-*`                                                                | literal fill, shadow or ring on a popover-like class                      |
| control (button, submit, save)      | `Button` (`ui/Button.tsx`), `.ui-btn`, `--ds-radius-control`                                                             | `color-mix` of the text colour as a private fill                          |
| input                               | `Input` (`ui/Input.tsx`), `.ui-input` / `.ui-field`; the composer's field in the chat                                    | a bare `<input>` or `<textarea>`, a private height or corner              |
| badge, chip, count, marker          | `--ds-radius-full` or `--ds-radius-sm/md`, `--text-caption`, accent fill `--ds-color-accent` with `--ds-color-on-accent` | a fixed hue (the annotation marker's `#0285ff`)                           |
| accent                              | `--ds-color-accent`, `--cmux-accent`, `--agent-accent`                                                                   | any literal blue or hue in a property named blue/accent/info/brand        |
| radius                              | `--ds-radius-{sm,md,lg,xl,control,popup,card,full}`, `--grid-composer-corner`, `--cmux-menu-*`                           | a literal or private `--x-radius` on an input/popover/badge/control class |
| spacing                             | `--ds-space-*` (4/8/12/16/24/32/...)                                                                                     | off-scale literals (`check:design-tokens`)                                |
| type                                | `--text-body`, `--text-caption`, `--text-content` (type-scale)                                                           | literal font sizes (`check:type-scale`)                                   |

An exception states why in a comment inside the rule or tag: `style-role-allow: why`.

## Lint

`scripts/cmux-next/check-style-roles.py`: rules `private-radius`, `fixed-accent`, `private-surface`, `private-control-fill`, `bare-input`. Existing debt is `webviews/scripts/style-roles-baseline.json`, per file and rule, shrink-only: over its row is a warning, a file with no row is an error (new code). `--update-baseline` after a migration lowers the row; `--list` prints every finding. Runs in pre-push and ci-web next to `check:design-tokens`.
