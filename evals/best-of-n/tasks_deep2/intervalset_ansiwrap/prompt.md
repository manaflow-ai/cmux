## `intervalset.py`

Fix the boundary handling in `intervalset.py`, the integer interval set behind our scheduler's busy time.

Bug report: I have a meeting booked 540-600 (9:00 to 10:00, in minutes) and tried to book 600-660 right after it.
The scheduler refused: `busy.overlaps(600, 660)` returned `True`. Back-to-back meetings are the most common booking
we have.

Contract: every interval in this module, whether stored, passed in or returned, is half-open: `(start, end)` means
the integers `x` with `start <= x < end`, and is empty when `start >= end`. Every method answers exactly as if the
set were the plain set of integers it covers: `contains`, `overlaps`, `covers`, `add`, `remove`, `complement`,
`intersection`, `union` and `total` are membership, intersection, subset, union, difference, the difference
`[lo, hi)` minus the set, intersection, union and size; `first_fit` is the smallest qualifying start its docstring
describes. What iteration yields is always the canonical form of that integer set: sorted, disjoint, non-empty
intervals with adjacent ones merged (`(0, 5)` and `(5, 9)` are stored as `(0, 9)`). Keep the public API as it is.

The scheduler keeps a year of bookings in one set: building a set from 50,000 `add` calls in random order, then
running 50,000 mixed `contains`, `overlaps`, `covers` and `remove` calls on it, must take under one second, and intersecting two sets of 3,000 intervals each must take well under one second.

## `ansiwrap.py`

Fix the width handling in `ansiwrap.py`, the text helpers behind the status bar and the agent transcript pane.

Bug report: "The right-hand column of the session list is ragged. Session names come in coloured
(`\x1b[32mmain\x1b[0m`) and `pad(name, 20)` gives back something that only takes 11 cells on screen, so everything
after it shifts left. Names in Japanese are off the other way."

Contract: every width this module takes or reports is in terminal cells, as `display_width` counts them: escape
sequences (as `ANSI_RE` matches them) take no cells, a character takes `char_width(ch)` cells (2 for East Asian wide
and fullwidth characters). No function may cut through an escape sequence or emit only part of a wide character, and
none drops an escape sequence of its input: shortening text removes visible characters only. Each function keeps its
documented behavior (alignment, ellipsis, greedy wrapping, the `ValueError`) with widths measured this way; a result
that is documented to fit `width` cells never takes more.

`wrap` and `truncate` take time linear in the length of their input. A pasted log line of 370,000 characters (a
240,000-character base64 blob with no spaces and a colour change every 40 characters, followed by 20,000 short
words) wraps at width 120 and truncates to 100 cells in under 1 s.
