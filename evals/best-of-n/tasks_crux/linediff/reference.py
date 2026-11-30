"""Line diffs for cmux's file-change cards: ops(a, b) -> edit script, unified(a_text, b_text, ...) -> diff text.

The output must be exactly what the docstrings below say, since `patch` and our hunk applier read it.
"""
from __future__ import annotations


def ops(a: list[str], b: list[str]) -> list[tuple[str, str]]:
    """Edit script as (" ", line) kept, ("-", line) deleted, ("+", line) inserted. Let L(i, j) be the length of the
    longest common subsequence of a[i:] and b[j:]. Walk from i = j = 0: if a[i] == b[j] keep the line and advance
    both; otherwise delete a[i] when L(i+1, j) >= L(i, j+1), else insert b[j]. When one side runs out, delete the
    rest of a, then insert the rest of b."""
    n, m = len(a), len(b)
    L = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        for j in range(m - 1, -1, -1):
            L[i][j] = L[i + 1][j + 1] + 1 if a[i] == b[j] else max(L[i + 1][j], L[i][j + 1])
    out, i, j = [], 0, 0
    while i < n and j < m:
        if a[i] == b[j]:
            out.append((" ", a[i]))
            i, j = i + 1, j + 1
        elif L[i + 1][j] >= L[i][j + 1]:
            out.append(("-", a[i]))
            i += 1
        else:
            out.append(("+", b[j]))
            j += 1
    out += [("-", x) for x in a[i:]] + [("+", x) for x in b[j:]]
    return out


def _split(text: str) -> tuple[list[str], bool]:
    if text == "":
        return [], True
    lines = text.split("\n")
    if lines[-1] == "":
        return lines[:-1], True
    return lines, False


def _range(start: int, count: int) -> str:
    if count == 0:
        return f"{start - 1},0" if start > 0 else "0,0"
    return str(start) if count == 1 else f"{start},{count}"


def unified(a_text: str, b_text: str, a_name: str = "a", b_name: str = "b", context: int = 3,
            ignore_space: bool = False) -> str:
    """Unified diff text of A_TEXT -> B_TEXT; "" when the script has no change. Otherwise `--- A_NAME`, `+++ B_NAME`,
    then hunks, every line ending in "\n".

    Texts split on "\n" only (a "\r" stays part of its line); a final "\n" ends the last line rather than starting
    an empty one, and "" has no lines. With IGNORE_SPACE, two lines that are equal once trailing spaces and tabs are
    stripped count as equal for the script (only spaces and tabs: "a \r" and "a\r" still differ), and a kept line
    prints as its B_TEXT version. If exactly one of the two texts ends without a "\n", its last line is a change even
    when it equals the other's: if the script would keep that pair of last lines, they become a "-" of the A line and
    then a "+" of the B line.

    Hunks: each change ("-" or "+") gets up to CONTEXT kept lines on each side; two changes share a hunk when at most
    2 * CONTEXT kept lines lie between them. Header `@@ -S,C +S,C @@`: S is the 1-based number of the hunk's first
    line in that file and C the number of that file's lines in the hunk; a count of 1 is written as just `-S`, and a
    count of 0 as `-S,0` with S the number of the line *before* the hunk (0 at the top). Body: each op as its tag
    character and the line. After a line that is the last line of its file and has no final "\n" (a "-" or kept line
    of A, a "+" or kept line of B), print `\\ No newline at end of file`."""
    a, a_nl = _split(a_text)
    b, b_nl = _split(b_text)
    if ignore_space:
        keyed = ops([x.rstrip(" \t") for x in a], [x.rstrip(" \t") for x in b])
        script, ai, bi = [], 0, 0
        for t, _ in keyed:
            if t == "-":
                script.append(("-", a[ai]))
            elif t == "+":
                script.append(("+", b[bi]))
            else:
                script.append((" ", b[bi]))
            ai += t != "+"
            bi += t != "-"
    else:
        script = ops(a, b)
    if a_nl != b_nl and script:
        # the last line differs in its newline: it is a change even when its text is equal
        last_a = max((x for x in range(len(script)) if script[x][0] != "+"), default=None)
        last_b = max((x for x in range(len(script)) if script[x][0] != "-"), default=None)
        if last_a is not None and last_a == last_b:
            script[last_a:last_a + 1] = [("-", a[-1]), ("+", b[-1])]
    if all(t == " " for t, _ in script):
        return ""
    # positions: for each op, the a-index and b-index it is at
    pos, ai, bi = [], 0, 0
    for t, _ in script:
        pos.append((ai, bi))
        ai += t != "+"
        bi += t != "-"
    changed = [k for k, (t, _) in enumerate(script) if t != " "]
    groups, cur = [], [changed[0], changed[0]]
    for k in changed[1:]:
        if k - cur[1] - 1 <= 2 * context:
            cur[1] = k
        else:
            groups.append(cur)
            cur = [k, k]
    groups.append(cur)
    out = [f"--- {a_name}", f"+++ {b_name}"]
    for lo, hi in groups:
        lo, hi = max(0, lo - context), min(len(script) - 1, hi + context)
        seg = script[lo:hi + 1]
        a_cnt = sum(t != "+" for t, _ in seg)
        b_cnt = sum(t != "-" for t, _ in seg)
        a0, b0 = pos[lo]
        out.append(f"@@ -{_range(a0 + 1, a_cnt)} +{_range(b0 + 1, b_cnt)} @@")
        for k in range(lo, hi + 1):
            t, line = script[k]
            out.append(t + line)
            ia, ib = pos[k]
            if (t != "+" and ia == len(a) - 1 and not a_nl) or (t == "+" and ib == len(b) - 1 and not b_nl) or \
               (t == " " and ib == len(b) - 1 and not b_nl):
                out.append("\\ No newline at end of file")
    return "\n".join(out) + "\n"
