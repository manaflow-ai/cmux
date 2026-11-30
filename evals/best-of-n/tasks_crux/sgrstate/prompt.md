Fix `apply_sgr` in `sgrstate.py`, the terminal's SGR (Select Graphic Rendition) handler.

Bug report: "`printf '\e[38;5;1mred\e[0m'` shows the text bold, in the default color, and the next line is
underlined as if 5 (blink) and 1 (bold) were applied. Truecolor `\e[38;2;10;20;30m` has the same problem."

Contract (`apply_sgr(state, params)` takes the `Attrs` state and the raw parameter string between `ESC[` and `m`,
and returns the new state; it never mutates its argument):
- Parameters are separated by `;`. An empty string, or an empty parameter, means 0. 0 resets every attribute.
- Extended colors: `38;5;N` / `48;5;N` set the fg/bg to palette index N (0-255), stored as `("idx", N)`; `38;2;R;G;B`
  / `48;2;R;G;B` set RGB, stored as `("rgb", R, G, B)`. All of a color's parameters are consumed: none of them is
  read as an attribute of its own. The colon form is also accepted as ONE parameter: `38:5:N`, `38:2:R:G:B` and
  `38:2::R:G:B` (empty color-space id). An extended color whose values are missing or out of range (a value above
  255) is ignored, and so are the parameters it consumed; the parameters after it still apply.
- Basic colors: 30-37 / 40-47 set `("idx", n)` with n = 0-7; bright 90-97 / 100-107 set `("idx", n + 8)`.
  39 / 49 restore the default fg/bg (`None`).
- Underline: 4 sets `underline = "single"`, 21 sets `"double"`, 24 clears it (`None`). Colon sub-parameters on 4
  pick the style: `4:0` clears, `4:1` single, `4:2` double, `4:3` curly, `4:4` dotted, `4:5` dashed; any other
  sub-value leaves the underline unchanged.
- 1 bold, 2 dim, 3 italic, 7 inverse, 9 strike; 22 clears BOTH bold and dim, 23 italic, 27 inverse, 29 strike.
- Any other parameter, including unknown colon forms, is ignored without affecting the others.
- Keep the public API (`Attrs`, its fields and defaults, `apply_sgr`) as it is.
