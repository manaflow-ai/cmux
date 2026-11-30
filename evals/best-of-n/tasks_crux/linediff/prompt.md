Fix `linediff.py`, which renders the unified diffs on cmux's file-change cards. Keep the public API as it is:
`ops(a, b)` (lists of lines) returns the edit script, `unified(a_text, b_text, a_name="a", b_name="b", context=3)`
returns the diff text. The output must be exactly as below, since `patch` and our hunk applier read it.

Bug report: two changes separated by exactly 6 unchanged lines (with the default context of 3) came out as two
hunks; they should be one hunk, as GNU diff prints.

Contract:
- `ops`: let L(i, j) be the length of the longest common subsequence of `a[i:]` and `b[j:]`. Walk from i = j = 0:
  if `a[i] == b[j]` keep the line (`(" ", line)`) and advance both; otherwise delete `a[i]` (`("-", line)`) when
  L(i+1, j) >= L(i, j+1), else insert `b[j]` (`("+", line)`). When one side runs out, delete the rest of `a`, then
  insert the rest of `b`.
- Texts are split on `"\n"` only (a `"\r"` stays part of its line). A final `"\n"` ends the last line rather than
  starting an empty one; `""` has no lines. If exactly one of the two texts ends without a `"\n"`, its last line is
  a change even when its text equals the other's: if the script would keep that pair of last lines, they become a
  `-` and then a `+` of that line.
- Identical texts give `""`. Otherwise the output is `--- A_NAME`, `+++ B_NAME`, then hunks, every line ending in
  `"\n"`.
- Hunks: each changed op (`-` or `+`) gets up to `context` kept ops on each side. Two changes go in the same hunk
  when the number of kept ops between them is at most `2 * context`.
- Header `@@ -S,C +S,C @@`: S is the 1-based number of the hunk's first line in that file and C the number of that
  file's lines in the hunk; a count of 1 is written as just `-S` (no `,1`); a count of 0 is written `-S,0` where S
  is the number of the line *before* the hunk (0 at the top of the file).
- Body: each op as its tag character followed by the line. After a line that is the last line of its file and has
  no final `"\n"` (a `-` or kept line of `a`, a `+` or kept line of `b`), print `\ No newline at end of file`.
