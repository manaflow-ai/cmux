#!/usr/bin/env python3
"""The CmuxMobileKit simulator tests that measure the process, run after the rest, alone.

Swift Testing runs the kit's suites side by side in one test process, and every @MainActor suite shares the main
thread. A test that reads the main thread's CPU time per frame then reads its neighbours' work too: beside the other
Feed suites, FeedWebEngineBoundTests.aRowThatScrollsInAndMeasuresCostsTheMovingFeedNoFrame saw moving-frame CPU p50
7.90 ms and 12 frames past its 16.7 ms budget, against 0.85 ms and none alone on the same Mac (T43). Such a test is
gated on CMUX_KIT_MEASURED_ALONE=1, as the macOS footprint test is (ci/steps.toml's serial `swift test`), and every
simulator run of the kit runs it once more after its main run, in a run of its own: this script.

  ios_kit_measured_alone.py ids [FILTER...]
      The measured tests a run with these xcodebuild filters (-only-testing:ID, -skip-testing:ID) selects, one
      -only-testing id per line; with no -only-testing filter, every one the skips leave.
  ios_kit_measured_alone.py run --result BUNDLE [--tests-json PATH] [--summary PATH] [--timeout S] [FILTER...] \\
      -- xcodebuild ARGS...
      Runs them: ARGS plus -only-testing for each and -resultBundlePath BUNDLE, with
      TEST_RUNNER_CMUX_KIT_MEASURED_ALONE=1 and a Swift Testing width of 1 (one test in flight). ARGS name the
      destination and products only, never the main run's own -only-testing. Prints the counts and every failure
      (also to --summary), keeps the result tree at --tests-json, and exits 0 when none is selected or each ran and
      passed; 1 when one failed or did not run (skipped: the variable never reached the test process); xcodebuild's
      own code when it failed without a result; 124 past --timeout (default 900 s).

The list comes from the sources, not a copy: an @Test or @Suite whose attribute names CMUX_KIT_MEASURED_ALONE, in a
kit test file that is iOS only (its first line of code `#if os(iOS)`, past a leading comment). A test so gated that also builds for macOS (no such
guard) is the macOS serial pass's, not this one's.

Guard: tests/test_ci_ios_kit_measured_alone.py.
"""

from __future__ import annotations

import json
import os
import re
import signal
import subprocess
import sys
from pathlib import Path
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))  # this script's siblings, under `python3 -I` too
from ci_process_tree import terminate as terminate_tree  # noqa: E402
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "cmux-next-ios" / "CmuxMobileKit" / "Tests"
GATE = "CMUX_KIT_MEASURED_ALONE"
ONLY = "-only-testing:"
SKIP = "-skip-testing:"
ENV = {
    "TEST_RUNNER_CMUX_KIT_MEASURED_ALONE": "1",
    "TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH": "1",
}

TYPE_LINE = re.compile(
    r"^\s*(?:@[A-Za-z_][\w.]*(?:\([^()]*(?:\([^()]*\)[^()]*)*\))?\s+)*"
    r"(?:(?:public|internal|private|fileprivate|final|nonisolated|open)\s+)*"
    r"(?:struct|class|enum|actor|extension)\s+([A-Za-z_][\w.]*)"
)
DECL = re.compile(r"\bfunc\s+([A-Za-z_]\w*)\s*\(|\b(?:struct|class|enum|actor|extension)\s+([A-Za-z_][\w.]*)")
STRING = re.compile(r'"(?:\\.|[^"\\])*"')


def code_of(line: str) -> str:
    """The line without its string literals and its trailing comment."""
    return STRING.sub('""', line).split("//", 1)[0]


def selector(name: str, text: str) -> str:
    """`name()` or `name(label:...)` from the parameter list that follows `func name(` in text."""
    start = text.index("(", text.index("func " + name)) + 1
    depth, i = 1, start
    while i < len(text) and depth:
        depth += {"(": 1, ")": -1}.get(text[i], 0)
        i += 1
    labels, depth, part = [], 0, ""
    for ch in text[start : i - 1] + ",":
        if ch in "([<":
            depth += 1
        elif ch in ")]>":
            depth -= 1
        if ch == "," and depth == 0:
            head = part.split(":", 1)[0].split()
            if head:
                labels.append(head[0] + ":")
            part = ""
        else:
            part += ch
    return f"{name}({''.join(labels)})"


def ios_only(text: str) -> bool:
    """Whether the file is iOS only: its first line of code (past blank and `//` comment lines) is `#if os(iOS)`."""
    first = next((line.strip() for line in text.splitlines() if line.strip() and not line.strip().startswith("//")), "")
    return first == "#if os(iOS)"


def file_ids(target: str, text: str) -> list[str]:
    """The measured ids in one test file of `target`: none unless the file is iOS only."""
    lines = text.splitlines()
    if not ios_only(text):
        return []
    ids: list[str] = []
    stack: list[tuple[int, str]] = []  # (indent, name) of the type declarations seen, innermost last
    pending: tuple[int, str] | None = None  # an @Test or @Suite attribute waiting for its declaration
    for number, line in enumerate(lines):
        code = code_of(line)
        indent = len(line) - len(line.lstrip())
        if pending is None and line.lstrip().startswith("@") and re.search(r"@(Test|Suite)\b", code):
            pending = (indent, "")
        if pending is not None:
            at, gathered = pending[0], pending[1] + line + "\n"
            decl = DECL.search(code)
            if not decl:
                pending = (at, gathered)
                continue
            pending = None
            enclosing = [name for level, name in stack if level < at]
            if decl.group(1):
                if GATE in gathered:
                    body = "\n".join(code_of(rest) for rest in lines[number : number + 12])
                    ids.append("/".join([target, *enclosing, selector(decl.group(1), body)]))
                continue
            while stack and stack[-1][0] >= at:
                stack.pop()
            stack.append((at, decl.group(2)))
            if GATE in gathered:
                ids.append("/".join([target, *enclosing, decl.group(2)]))
            continue
        decl = TYPE_LINE.match(code)
        if decl:
            while stack and stack[-1][0] >= indent:
                stack.pop()
            stack.append((indent, decl.group(1)))
    return ids


def measured_ids(tests: Path = TESTS) -> list[str]:
    """Every iOS-only kit test gated on CMUX_KIT_MEASURED_ALONE, as TARGET/SUITE.../test() ids, sorted."""
    ids: list[str] = []
    for path in sorted(tests.glob("*/**/*.swift")):
        target = path.relative_to(tests).parts[0]
        text = path.read_text(encoding="utf-8", errors="replace")
        if GATE in text:
            ids.extend(file_ids(target, text))
    return sorted(set(ids))


def parts(item: str) -> list[str]:
    return [p.split("(", 1)[0] for p in item.strip("/").split("/") if p]


def under(test_id: str, item: str) -> bool:
    """The filter item (TARGET, TARGET/SUITE, ..., a test) selects the test id."""
    want = parts(item)
    return bool(want) and parts(test_id)[: len(want)] == want


def select(ids: list[str], filters: list[str]) -> list[str]:
    only = [f[len(ONLY):] for f in filters if f.startswith(ONLY)]
    skip = [f[len(SKIP):] for f in filters if f.startswith(SKIP)]
    return [t for t in ids if (not only or any(under(t, o) for o in only)) and not any(under(t, s) for s in skip)]


def report(tree: dict | None) -> tuple[dict, list[str], set[str]]:
    """(counts, failure lines, ids that ran) from an xcresulttool test tree."""
    counts: dict = {}
    lines: list[str] = []
    ran: set[str] = set()

    def walk(node: dict, path: list[str], target: str) -> None:
        kind = node.get("nodeType")
        if kind in ("Unit test bundle", "UI test bundle"):
            target = node.get("name", "")
        if kind == "Test Case":
            result = node.get("result")
            counts[result] = counts.get(result, 0) + 1
            ident = node.get("nodeIdentifier") or node.get("name", "")
            if result in ("Passed", "Failed", "Expected Failure"):
                ran.add(f"{target}/{ident}")
            if result == "Failed":
                lines.append("FAILED: " + " / ".join(path))
                for child in node.get("children") or []:
                    if child.get("nodeType") == "Failure Message":
                        lines.append("    " + child.get("name", ""))
            return
        for child in node.get("children") or []:
            walk(child, path + [child.get("name", "")], target)

    for root in (tree or {}).get("testNodes") or []:
        walk(root, [root.get("name", "")], "")
    return counts, lines, ran


def run(argv: list[str]) -> int:
    if "--" not in argv:
        safe_print("ios_kit_measured_alone.py run: give the xcodebuild command after --", file=sys.stderr)
        return 2
    split = argv.index("--")
    opts, command = argv[:split], argv[split + 1 :]
    result = tests_json = summary = None
    timeout = 900
    filters: list[str] = []
    i = 0
    while i < len(opts):
        opt = opts[i]
        if opt in ("--result", "--tests-json", "--summary", "--timeout") and i + 1 < len(opts):
            value = opts[i + 1]
            if opt == "--result":
                result = value
            elif opt == "--tests-json":
                tests_json = value
            elif opt == "--summary":
                summary = value
            else:
                timeout = int(value)
            i += 2
            continue
        if opt.startswith((ONLY, SKIP)):
            filters.append(opt)
        else:
            safe_print(f"ios_kit_measured_alone.py run: unknown option {opt}", file=sys.stderr)
            return 2
        i += 1
    if not result or not command:
        safe_print("ios_kit_measured_alone.py run: --result BUNDLE and an xcodebuild command are required", file=sys.stderr)
        return 2
    if any(arg.startswith((ONLY, SKIP)) for arg in command):
        safe_print("ios_kit_measured_alone.py run: the command takes no filter of its own (the measured ids are added)",
                   file=sys.stderr)
        return 2

    def say(line: str) -> None:
        print(line, flush=True)
        if summary:
            with open(summary, "a", encoding="utf-8") as out:
                out.write(line + "\n")

    chosen = select(measured_ids(), filters)
    if not chosen:
        say("- kit tests measured alone: none selected by this run's filter")
        return 0
    say(f"- kit tests measured alone ({len(chosen)}): {' '.join(chosen)}")
    subprocess.run(["rm", "-rf", result], check=False)
    env = dict(os.environ, **ENV)
    full = command + [ONLY + t for t in chosen] + ["-resultBundlePath", result]
    proc = subprocess.Popen(full, env=env, start_new_session=True)
    try:
        code = proc.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        # SIGINT first: xcodebuild then closes the result bundle, so the report still names what ran.
        proc.send_signal(signal.SIGINT)
        try:
            proc.wait(timeout=60)
        except subprocess.TimeoutExpired:
            terminate_tree(proc)
            proc.wait()
        say(f"- kit tests measured alone: still running after {timeout} s, interrupted")
        code = 124
    tree = None
    got = subprocess.run(["xcrun", "xcresulttool", "get", "test-results", "tests", "--path", result, "--compact"],
                         capture_output=True, text=True, check=False)
    if got.returncode == 0:
        try:
            tree = json.loads(got.stdout)
        except ValueError:
            tree = None
    if tests_json and tree is not None:
        Path(tests_json).write_text(json.dumps(tree), encoding="utf-8")
    counts, failures, ran = report(tree)
    for line in failures:
        say(line)
    missing = [t for t in chosen if not any(under(r, t) for r in ran)]
    for t in missing:
        say(f"- kit tests measured alone: {t} did not run (skipped or missing: was {GATE} passed to the test process?)")
    say("- kit tests measured alone: exit %d, %s" % (code, ", ".join(f"{k} {v}" for k, v in sorted(counts.items()))
                                                     or "no result bundle"))
    if code == 124:
        return 124
    if tree is None:
        return code or 1
    if failures or missing:
        return 1
    return code


def main(argv: list[str]) -> int:
    if len(argv) >= 2 and argv[1] == "ids":
        for test_id in select(measured_ids(), argv[2:]):
            print(ONLY + test_id)
        return 0
    if len(argv) >= 2 and argv[1] == "run":
        return run(argv[2:])
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
