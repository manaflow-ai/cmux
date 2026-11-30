"""Line diffs for cmux's file-change cards: ops(a, b) -> edit script, unified(a_text, b_text, ...) -> diff text."""
from __future__ import annotations


def ops(a: list[str], b: list[str]) -> list[tuple[str, str]]:
    """Edit script as (" ", line) kept, ("-", line) deleted, ("+", line) inserted."""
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


def unified(a_text: str, b_text: str, a_name: str = "a", b_name: str = "b", context: int = 3) -> str:
    a, a_nl = _split(a_text)
    b, b_nl = _split(b_text)
    script = ops(a, b)
    if a_nl != b_nl and script:
        # the last line differs in its newline: it is a change even when its text is equal
        k = len(script) - 1
        while k >= 0 and script[k][0] == "+":
            k -= 1
        last_a = max((x for x in range(len(script)) if script[x][0] != "+"), default=None)
        last_b = max((x for x in range(len(script)) if script[x][0] != "-"), default=None)
        if last_a is not None and last_a == last_b:
            line = script[last_a][1]
            script[last_a:last_a + 1] = [("-", line), ("+", line)]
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
