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
        elif L[i + 1][j] > L[i][j + 1]:
            out.append(("-", a[i]))
            i += 1
        else:
            out.append(("+", b[j]))
            j += 1
    out += [("+", x) for x in b[j:]] + [("-", x) for x in a[i:]]
    return out


def unified(a_text: str, b_text: str, a_name: str = "a", b_name: str = "b", context: int = 3) -> str:
    a = a_text.splitlines()
    b = b_text.splitlines()
    script = ops(a, b)
    if all(t == " " for t, _ in script):
        return ""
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
        a0 = sum(t != "+" for t, _ in script[:lo])
        b0 = sum(t != "-" for t, _ in script[:lo])
        a_cnt = sum(t != "+" for t, _ in seg)
        b_cnt = sum(t != "-" for t, _ in seg)
        out.append(f"@@ -{a0 + 1},{a_cnt} +{b0 + 1},{b_cnt} @@")
        out += [t + line for t, line in seg]
    return "\n".join(out) + "\n"
