"""What the emulator says and runs: deterministic text, commands, output and patches.

Everything is drawn from a seeded `Rng`, so one seed and one prompt give one transcript.
None of it touches the disk: commands are never run and patches are never applied.
"""
from __future__ import annotations

AREAS = ["Sidebar", "Feed", "AgentChat", "Workspaces", "Terminal", "Composer", "Notifications", "Sessions"]
VERBS = ["Inspecting", "Tracing", "Checking", "Reading", "Comparing", "Measuring", "Narrowing", "Confirming"]
NOUNS = ["the list diff", "row identity", "the reorder path", "the unread badge", "scroll anchoring",
         "the snapshot cache", "the paging cursor", "the live update merge", "cell reuse", "the status pill"]
LANGS = ["swift", "rust", "python", "typescript"]
EXT = {"swift": "swift", "rust": "rs", "python": "py", "typescript": "ts"}
CODE = {
    "swift": "struct Row: Identifiable, Hashable {\n    let id: String\n    var title: String\n    var unread: Int\n\n"
             "    func merged(with next: Row) -> Row {\n        Row(id: id, title: next.title, unread: max(unread, next.unread))\n    }\n}",
    "rust": "pub fn merge_rows(old: &[Row], new: &[Row]) -> Vec<Row> {\n    let mut seen = HashSet::new();\n"
            "    new.iter().chain(old).filter(|r| seen.insert(r.id.clone())).cloned().collect()\n}",
    "python": "def chunks(seq, n):\n    for i in range(0, len(seq), n):\n        yield seq[i:i + n]",
    "typescript": "export function stableOrder(rows: Row[]): Row[] {\n  return [...rows].sort((a, b) => b.updatedAt - a.updatedAt || a.id.localeCompare(b.id));\n}",
}
CLAUSES = ["the list keeps its order while rows update",
           "each row keeps one identity across pages so a reload never duplicates a chat",
           "unread counts merge by maximum", "the scroll position is anchored to the first visible row",
           "a page that arrives late is merged, never appended",
           "the sidebar and the phone read the same snapshot so both show one order",
           "a row that moves keeps its cell, so the list never flashes",
           "the cursor names the last row read, not a page number"]


def path(rng, lang=None):
    lang = lang or rng.choice(LANGS)
    area = rng.choice(AREAS)
    if lang == "swift":
        return "Packages/macOS/CmuxNext/Sources/CmuxNext%s/%sList%s.swift" % (area, area, rng.choice(["", "Model", "Row", "Store"]))
    if lang == "rust":
        return "cmux-tui/crates/cmux-%s/src/%s.rs" % (area.lower(), rng.choice(["list", "merge", "store", "diff"]))
    if lang == "python":
        return "scripts/cmux-next/%s_%s.py" % (area.lower(), rng.choice(["bench", "check", "probe"]))
    return "webviews/src/%s/%sList.tsx" % (area[0].lower() + area[1:], area)


def sentence(rng, words=14):
    """Whole clauses from a random one until about `words` words: a sentence that reads as one."""
    n = max(4, words + rng.randint(-3, 3))
    start = rng.randint(0, len(CLAUSES) - 1)
    out = []
    i = start
    while not out or (len(" ".join(out).split()) < n and len(out) < len(CLAUSES)):
        out.append(CLAUSES[i % len(CLAUSES)])
        i += 1
    text = "; ".join(out)
    return text[0].upper() + text[1:] + "."


def paragraph(rng, chars):
    out = []
    while sum(len(s) + 1 for s in out) < chars:
        out.append(sentence(rng))
    return " ".join(out)


def reasoning(rng):
    """One reasoning summary part as Codex writes them: a bold heading, then a line."""
    head = "%s %s" % (rng.choice(VERBS), rng.choice(NOUNS))
    return "**%s**\n\n%s" % (head, sentence(rng, 18))


def section(rng, k, chars=500):
    lang = LANGS[k % len(LANGS)]
    p = path(rng, lang)
    body = paragraph(rng, max(80, chars - 300))
    return (
        "## %d. %s\n\n%s\n\n- `%s` keeps the public API stable\n- merged rows: %d, duplicates: 0\n"
        "- [the design note](https://example.com/notes/%d)\n\n| Case | Before | After |\n|---|---|---|\n"
        "| 100 rows | %d ms | %d ms |\n| 500 rows | %d ms | %d ms |\n\n```%s\n%s\n```\n\n"
        % (k, rng.choice(AREAS) + " list", body, p, 100 + k * 7, k, 9 + k % 7, 4 + k % 3, 40 + k % 23, 11 + k % 5,
           lang, CODE[lang])
    )


# (command template, kind) as Codex parses them: a read, a search, a listing or a plain command.
def command(rng, cwd):
    """A command Codex would run, with its parsed actions, its output and its exit code."""
    roll = rng.randint(0, 9)
    p = path(rng)
    if roll <= 2:
        n = rng.randint(40, 160)
        cmd = "sed -n '%d,%dp' %s" % (n, n + 60, p)
        actions = [{"type": "read", "command": cmd, "name": p.rsplit("/", 1)[-1], "path": cwd + "/" + p}]
        out = "\n".join("%5d  %s" % (n + i, line) for i, line in enumerate(CODE[rng.choice(LANGS)].splitlines()))
        return cmd, actions, out + "\n", 0
    if roll <= 4:
        q = rng.choice(["mergeRows", "stableOrder", "unreadCount", "RowIdentity", "applySnapshot"])
        cmd = "rg -n \"%s\" %s" % (q, p.split("/")[0])
        actions = [{"type": "search", "command": cmd, "query": q, "path": p.split("/")[0]}]
        hits = ["%s:%d:    let next = %s(rows)" % (path(rng), rng.randint(10, 900), q) for _ in range(rng.randint(2, 7))]
        return cmd, actions, "\n".join(hits) + "\n", 0
    if roll == 5:
        d = p.rsplit("/", 1)[0]
        cmd = "ls %s" % d
        actions = [{"type": "listFiles", "command": cmd, "path": d}]
        files = sorted({path(rng).rsplit("/", 1)[-1] for _ in range(rng.randint(4, 9))})
        return cmd, actions, "\n".join(files) + "\n", 0
    if roll == 6:
        cmd = "git status --short"
        out = "\n".join(" M %s" % path(rng) for _ in range(rng.randint(1, 4)))
        return cmd, [{"type": "unknown", "command": cmd}], out + "\n", 0
    tests = rng.randint(12, 240)
    failed = 1 if rng.chance(0.12) else 0
    pick = rng.randint(0, 2)
    if pick == 0:
        cmd = "cargo test -p cmux-%s --locked" % rng.choice(AREAS).lower()
        lines = ["   Compiling cmux-%s v0.1.0" % rng.choice(AREAS).lower(), "    Finished test profile in %.2fs" % rng.uniform(1, 9),
                 "     Running unittests src/lib.rs"]
        lines += ["test %s::case_%d ... ok" % (rng.choice(["merge", "order", "page"]), i) for i in range(min(tests, 8))]
        lines.append("test result: %s. %d passed; %d failed; 0 ignored" % ("FAILED" if failed else "ok", tests - failed, failed))
    elif pick == 1:
        cmd = "swift test --filter %sListTests" % rng.choice(AREAS)
        lines = ["Building for debugging...", "[%d/%d] Compiling CmuxNext%s" % (rng.randint(3, 40), 41, rng.choice(AREAS))]
        lines += ["Test Case '-[%sListTests test%d]' passed (%.3f seconds)." % (rng.choice(AREAS), i, rng.uniform(0.001, 0.2)) for i in range(min(tests, 6))]
        lines.append("Executed %d tests, with %d failures (0 unexpected) in %.3f seconds" % (tests, failed, rng.uniform(0.5, 6)))
    else:
        cmd = "bun test webviews/test/%sList.test.ts" % rng.choice(AREAS).lower()
        lines = ["bun test v1.3.4"]
        lines += ["(pass) %s list > keeps order %d [%.2fms]" % (rng.choice(AREAS), i, rng.uniform(0.1, 9)) for i in range(min(tests, 6))]
        lines.append(" %d pass\n %d fail" % (tests - failed, failed))
    return cmd, [{"type": "unknown", "command": cmd}], "\n".join(lines) + "\n", 1 if failed else 0


def changes(rng, cwd, files):
    """apply_patch changes as Codex reports them: absolute paths, a kind, and a unified diff."""
    out = []
    for i in range(files):
        p = "%s/%s" % (cwd, path(rng))
        if i % 4 == 3:
            body = CODE[rng.choice(LANGS)].splitlines()
            diff = "@@ -0,0 +1,%d @@\n" % len(body) + "".join("+%s\n" % line for line in body)
            out.append({"path": p.rsplit(".", 1)[0] + "Tests." + p.rsplit(".", 1)[1], "kind": {"type": "add"}, "diff": diff})
            continue
        n = rng.randint(10, 400)
        old = "    let rows = page.rows"
        new = ["    let rows = page.rows.uniqued(by: \\.id)", "    assert(rows.count == Set(rows.map(\\.id)).count)"]
        diff = ("@@ -%d,3 +%d,4 @@\n     // %s\n-%s\n+%s\n+%s\n     return rows\n"
                % (n, n, sentence(rng, 6), old, new[0], new[1]))
        out.append({"path": p, "kind": {"type": "update", "move_path": None}, "diff": diff})
    return out


def plan_steps(rng, n):
    base = ["Reproduce the stall in %s with 500 workspaces", "Trace %s through the list store",
            "Fix row identity in %s", "Add a regression test for %s", "Measure frame times of %s on the phone",
            "Write up the findings on %s"]
    return [base[i % len(base)] % rng.choice(NOUNS) for i in range(n)]


def title_for(prompt):
    """A short title for a chat's first prompt, as Codex's title thread writes one."""
    words = [w for w in prompt.replace(":", " ").split() if w]
    if not words:
        return "Emulated Codex session"
    head = words[0].lower()
    named = {"busy": "Busy stress turn", "run": "Busy stress turn", "subagents": "Subagent fan-out",
             "pressure": "Pressure round", "tools": "Tool call burst", "md": "Long markdown answer",
             "ask": "Approval request", "plan": "Plan walkthrough", "patch": "Patch application",
             "usage-limit": "Usage limit check", "error": "Error check", "flood": "Stream flood",
             "seq": "Ordered stream check", "long": "Long running turn", "think": "Reasoning stream"}
    if head in named:
        rest = " ".join(words[1:4])
        return (named[head] + (" " + rest if rest else ""))[:60]
    text = " ".join(words[:7])
    return text[0].upper() + text[1:60]
