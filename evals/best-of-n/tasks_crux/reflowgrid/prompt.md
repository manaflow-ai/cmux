Fix `reflow` in `reflowgrid.py`, which rewraps the terminal's lines when the window width changes.

Bug report: "I narrowed the window from 10 to 4 columns and back to 10: a line that had been wrapped stayed in
pieces, and my cursor ended up on the wrong row. A CJK character got split across two rows."

Contract (`reflow(rows, width, cursor)`; `rows` is a list of `Row(cells, wrapped)`: `cells` is a list of strings,
one per column, and `wrapped=True` means the row continues on the next row (soft wrap). `cursor` is `(row, col)`.
Returns `(new_rows, new_cursor)` and never mutates its arguments):
- Logical lines: a row and the rows after it joined while `wrapped` is True form one logical line. Reflow rejoins
  each logical line and wraps it again at `width`; every row but the last of a logical line gets `wrapped=True`.
- Trailing blank cells (`" "`) of a logical line are dropped before rewrapping, except those at or before the
  cursor's position on the cursor's line (the cursor keeps its cell). A logical line that is empty after this is
  one row with no cells.
- A wide character is a cell holding the character followed by a cell holding `""` (its right half). The two
  cells never split across rows: when only one column is left, the row is padded with one `" "` cell and the
  pair moves to the next row. (The padding is not part of the line: reflowing again drops it.)
- The cursor follows its cell: it lands at the same offset within its logical line, counting cells, not counting
  wide-character padding. A cursor past the end of the line's cells stays that far past the end, on the line's
  last row if it fits, else continuing in new rows: column `offset - row_start`, where row_start is the offset
  of the cursor's row, and if that is >= `width` the line gets extra empty rows (wrapped) until it fits.
- Keep the public API as it is.
