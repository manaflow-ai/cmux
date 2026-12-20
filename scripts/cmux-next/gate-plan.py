#!/usr/bin/env python3
"""Print the smallest landing-gate steps file for a feat-cmux-next lane.

Agents wrote gate steps by hand and picked the heavy ones by habit: in the 5
days to 2026-10-18, 1,259 gate receipts spent 189 step-hours, mostly on the
Release compile (about 12 min, 78 runs), the full cmux-tui suite (about 70 min,
9 runs) and whole-package CmuxNext builds. This script picks the steps from the
change instead, with the same rules CI uses:

  CmuxNext Swift  scripts/ci/cmux_next_route.py (the SwiftPM target graph): only
                  the test targets the change reaches, as one cmux-ci
                  package-test-lane `suite` step (one build, one filter each);
                  more steps only when the filters pass cmux-ci's arg limits.
  Release compile only when the route's native tier runs and the change is not
                  a small Sources-only diff (CI's canary rule). The push to
                  feat-cmux-next still runs every tier as the backstop.
  Rust, webviews, other Swift packages
                  $HQ_ROOT/scripts/cmux-next-affected.py selects the units and
                  $HQ_ROOT/scripts/cmux-next-receipts.py drops the ones with a
                  green receipt for the same inputs; its `plan` lines are the
                  steps (rbx, Freestyle, cmux-ci).
  Web bundles     the verified Freestyle build when a bundle input changed.

Every chosen step and every heavy step it leaves out is printed with its reason.
It runs nothing remote: it reads git, the target graph and the receipt store.

Usage: scripts/cmux-next/gate-plan.py [--base REF] [--lane NAME] [--out FILE]
Then:  $HQ_ROOT/.cmux-scratch/nx-worker/gate-run.sh --head $(git rev-parse HEAD) \\
         --out /tmp/gates/<lane>-<sha8>.json --steps FILE
Commit first: the plan is for HEAD, and gate-run refuses a dirty tree. When it
prints `first:` (a cmux-ci step needs the SHA on origin), run that side push
before gate-run: a cmux-ci --ref step waits for a commit origin does not have.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import cmux_next_route as route_mod  # noqa: E402
import swift_static_suites as static_suites  # noqa: E402

CMUX_CI = "~/.local/bin/cmux-ci"  # unquoted in the step line, so bash expands ~


def _pinned_xcode_app(pins: Path = ROOT / "scripts" / "ci" / "xcode-pins.txt") -> str:
    """The Xcode the newest macOS row of scripts/ci/xcode-pins.txt names (27.2 fleet-wide since 2026-11-27), as an app
    path. A literal version here once held every gate step on workers that no longer carry it."""
    rows = []
    for line in pins.read_text().splitlines() if pins.is_file() else []:
        parts = line.split("#", 1)[0].split()
        if len(parts) == 2 and parts[0].isdigit():
            rows.append((int(parts[0]), parts[1]))
    return f"/Applications/Xcode_{max(rows)[1]}.app" if rows else "/Applications/Xcode_27.2.app"


XCODE_APP = _pinned_xcode_app()
CMUXNEXT_DIR = "Packages/macOS/CmuxNext"
RUST_WORKSPACE_FILES = ("cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml")
# The cmux-ci controller's ci-step limits (hq build-fleet/cmd/controller/ci_step.go): at most
# ciStepMaxArgs args per step and ciStepMaxArgLen bytes per arg. A longer arg is refused with
# HTTP 400 before anything runs (a 1,275-suite list was one 26 KB arg on 2026-10-22).
CI_STEP_MAX_ARGS = 16
CI_STEP_MAX_ARG_LEN = 2048


def suite_args(names: list[str]) -> list[list[str]]:
    """The suite filters as package-test-lane `suite` steps the controller accepts: each step's
    args are "suite", the package dir and comma lists of at most CI_STEP_MAX_ARG_LEN bytes, at
    most CI_STEP_MAX_ARGS in all. Order is kept; a name is never split."""
    per_step = CI_STEP_MAX_ARGS - 2
    lists: list[str] = []
    for name in dict.fromkeys(names):
        if len(name) > CI_STEP_MAX_ARG_LEN:
            raise SystemExit(f"gate-plan: suite name longer than {CI_STEP_MAX_ARG_LEN} bytes: {name[:80]}...")
        if lists and len(lists[-1]) + 1 + len(name) <= CI_STEP_MAX_ARG_LEN:
            lists[-1] += "," + name
        else:
            lists.append(name)
    return [["suite", CMUXNEXT_DIR, *lists[i:i + per_step]] for i in range(0, len(lists), per_step)]


def suite_steps(names: list[str], head: str, lane: str) -> list[str]:
    """One cmux-ci step per suite_args() group; a second group gets its own idempotency key."""
    groups = suite_args(names)
    steps = []
    for index, group in enumerate(groups):
        key = f"{lane}-gate-{head[:12]}" if len(groups) == 1 else f"{lane}-gate{index}-{head[:12]}"
        steps.append(CMUX_CI + " " + shlex.join(["run", "--class", "light", "--script", "scripts/ci/package-test-lane.sh",
                                                 "--ref", head, "--key", key, *[f"--arg={a}" for a in group],
                                                 "--env", f"CMUX_CI_XCODE_APP={XCODE_APP}"]))
    return steps


def git(*args: str) -> str:
    return subprocess.run(["git", "-C", str(ROOT), *args], check=True, capture_output=True, text=True).stdout.strip()


def refresh_base(root, ref: str) -> str:
    """Fetch REF (origin/feat-cmux-next) before this branch's own change is measured from where HEAD meets it: a clone's
    copy older than a base the branch merged counts that base's files as the branch's own. One shared fetch
    (scripts/cmux-next/push_range.py refresh_base, the pre-push gate's); a failed fetch is said on stderr."""
    import importlib.util
    push_range = Path(__file__).resolve().parent / "push_range.py"
    spec = importlib.util.spec_from_file_location("cmux_next_push_range_fresh", push_range)
    module = sys.modules.get(spec.name)
    if module is None:
        module = importlib.util.module_from_spec(spec)
        sys.modules[spec.name] = module
        spec.loader.exec_module(module)
    note = module.refresh_base(Path(root), ref)
    if note:
        print(f"gate-plan: {note.lstrip('; ')}", file=sys.stderr)
    return note


# A test target with more test files than this runs only the suites the change names: a whole
# CmuxNextAppTests run (271 files) passed the 900 s per-filter limit of package-test-lane.sh.
BIG_TARGET_FILES = 40
DECLARED = re.compile(r"^\s*(?:(?:@\w+(?:\([^)\n]*\))?|public|package|internal|private|fileprivate|final|nonisolated|open|indirect)\s+)*"
                      r"(?:struct|class|enum|actor|protocol|extension)\s+([A-Z]\w+)", re.M)
TOP_TYPE = re.compile(r"^\s*(?:\S.*?[\s)])?(?:struct|class|enum|actor) +(\w+)")


_EXT_TOP = re.compile(r"(?:@\w+\s+)*extension\s+(\w+)")
_AT_TEST = re.compile(r"@Test\b")
_FUNC_TEST = re.compile(r"func test\w*\(")


def suites_in(text: str) -> set[str]:
    """Test types, nested ones too (a filter matches a nested suite's name): named *Test(s), or
    marked @Suite on their line or the line above. Helper types match neither."""
    found = set()
    previous = ""
    extension = None  # the top-level `extension X` block this line is in
    for line in text.splitlines():
        match = TOP_TYPE.match(line)
        if match and (match.group(1).endswith(("Test", "Tests")) or "@Suite" in line
                      or (previous.lstrip().startswith("@Suite") and not TOP_TYPE.match(previous))):
            found.add(match.group(1))
        top = _EXT_TOP.match(line) if "extension" in line else None
        if top:
            extension = top.group(1)
        elif line[:1] not in ("", " ", "\t", "}", "/"):
            extension = None
        if extension and (("@Test" in line and _AT_TEST.search(line))
                          or (extension.endswith("Tests") and "func test" in line and _FUNC_TEST.search(line))):
            # Tests of a suite declared in another file (extension ThemeFileSaveTests { @Test ... }).
            found.add(extension)
        previous = line
    return found


CAMEL = re.compile(r"[A-Z][a-z0-9]+|[A-Z]+(?![a-z])")

# A suite whose every test needs an environment variable the gate step never sets (`.enabled(if:
# ProcessInfo.processInfo.environment["CMUX_TEST_REQUIRE_GUI"] == "1")`: galleries, benches) or is
# `.disabled("...")` runs nothing on a step host. package-test-lane.sh reads a named suite that ran none
# of its tests as "no result" and fails the step, so naming one made every gate that reached it red
# (lane C's 4f799fa8 gate, 2026-12-02: 52 of 81 suites). Such a suite is SKIPPED in the plan, never a gate unit.
TOP_DECL = re.compile(r"\b(struct|class|enum|actor|extension)\s+([A-Za-z_]\w*)")
HELPER = re.compile(r"\bstatic\s+(?:var|let)\s+(\w+)\s*(?::\s*Bool)?\s*(?:=\s*(.*)|\{(.*))$")
ENV_ALIAS = re.compile(r"\blet\s+(\w+)\s*=\s*ProcessInfo\.processInfo\.environment\s*$", re.M)
ENV = r"(?:ProcessInfo\.processInfo\.environment{aliases})"
# The only forms that are false while the variable is unset: `env["X"] == "1"`, `env["X"] != nil`,
# `env["X"]?.contains("Y") == true`, `["X", "Y"].contains { env[$0] == "1" }`. Anything else can pass.
ENV_TERMS = (r"{env}\[[^\]]+\]\s*(?:==\s*\"[^\"]+\"|!=\s*nil)",
             r"{env}\[[^\]]+\]\?\.\w+\([^()]*\)\s*==\s*true",
             r"\[[^\]]*\]\.contains\s*\{\s*{env}\[\$0\]\s*==\s*\"[^\"]+\"\s*\}")


def _swift_code(text: str) -> str:
    """`text` with comments blanked and string contents replaced by `x`, same length and lines, so braces and
    parentheses count only code (a `@Test("opens (a window")` name no longer unbalances its attribute)."""
    out, i, n = list(text), 0, len(text)
    while i < n:
        if text.startswith("//", i):
            while i < n and text[i] != "\n":
                out[i] = " "
                i += 1
        elif text.startswith("/*", i):
            end = text.find("*/", i + 2)
            end = n if end < 0 else end + 2
            for j in range(i, end):
                out[j] = out[j] if text[j] == "\n" else " "
            i = end
        elif text[i] == '"' or (text[i] == "#" and re.match(r'#+"', text[i:])):
            hashes = len(text[i:]) - len(text[i:].lstrip("#"))
            i += hashes
            quote = ('"""' if text.startswith('"""', i) else '"') + "#" * hashes
            j = i + len(quote) - hashes
            while j < n and not text.startswith(quote, j):
                if text[j] == "\\" and not hashes:
                    out[j] = "x"
                    j += 1
                if j < n and text[j] != "\n":
                    out[j] = "x"
                j += 1
                if quote.rstrip("#") == '"' and j < n and text[j] == "\n":
                    break
            i = j + len(quote)
        else:
            i += 1
    return "".join(out)


def _balanced(text: str, start: int) -> str:
    """text[start:] up to the parenthesis that closes the first one opened at or after start."""
    depth = 0
    for i in range(start, len(text)):
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
            if depth == 0:
                return text[start:i + 1]
    return text[start:]


def _split_top(text: str, separator: str) -> list[str]:
    parts, depth, last, i = [], 0, 0, 0
    while i < len(text):
        if text[i] in "([{":
            depth += 1
        elif text[i] in ")]}":
            depth -= 1
        elif depth == 0 and text.startswith(separator, i):
            parts.append(text[last:i])
            last = i + len(separator)
            i += len(separator) - 1
        i += 1
    return parts + [text[last:]]


def _needs_env(condition: str, helpers: dict[str, str], aliases: set[str], depth: int = 0) -> bool:
    """True when `condition` is false whenever the variables it reads are unset: each `||` branch has an
    `&&` term of an ENV_TERMS form, or names a helper of this file that does. A branch with anything else
    (`!NSScreen.screens.isEmpty`, `env["X"] == nil`, `env["X"] != "1"`) can pass on a step host."""
    env = ENV.format(aliases="".join(f"|{re.escape(a)}" for a in sorted(aliases)))
    forms = [re.compile(form.replace("{env}", env)) for form in ENV_TERMS]
    for branch in _split_top(condition, "||"):
        needed = False
        for term in _split_top(branch, "&&"):
            term = term.strip()
            while term.startswith("(") and _balanced(term, 0) == term:
                term = term[1:-1].strip()
            name = term.rsplit(".", 1)[-1]
            if re.fullmatch(r"[A-Za-z_][\w.]*", term) and name in helpers and depth < 2:
                needed = needed or _needs_env(helpers[name], helpers, aliases, depth + 1)
            elif any(form.fullmatch(term) for form in forms):
                needed = True
        if not needed:
            return False
    return True


_DISABLED_RE = re.compile(r"\.disabled\(\s*\"")
_ENABLED_RE = re.compile(r"\.enabled\(\s*if:")
_RET_EXPR = re.compile(r"\breturn\s+(.*)")
_INNER_TYPE = re.compile(r"^\s*(?:@\S+\s+|\w+\s+)*(?:struct|class|enum|actor)\s+([A-Za-z_]\w*)")
_XCTEST_FUNC = re.compile(r"^\s*(?:override\s+)?func\s+test\w*\(")


def _gates_every_run(attribute: str, raw: str, helpers: dict[str, str], aliases: set[str]) -> bool:
    """An @Test/@Suite attribute whose trait keeps it from running on a step host. `attribute` is the code
    form (strings blanked, for the brackets); `raw` the same span as written (for the string literals)."""
    if _DISABLED_RE.search(attribute):
        return True
    for match in _ENABLED_RE.finditer(attribute):
        start = match.start() + len(".enabled")
        call = raw[start:start + len(_balanced(attribute, start))][1:-1]
        condition = _split_top(call.split(":", 1)[1], ",")[0]
        if _needs_env(condition, helpers, aliases):
            return True
    return False


def _decl_outside_parens(header: str):
    """The first TOP_DECL match in `header` that is not inside an attribute's parentheses."""
    for match in TOP_DECL.finditer(header):
        before = header[:match.start()]
        if before.count("(") == before.count(")"):
            return match
    return None


def _scan_skip_only_file(raw: str, gated: dict[str, bool], tests: dict[str, list[bool]],
                         nested: dict[str, set[str]]) -> None:
    code = _swift_code(raw)
    lines, raw_lines = code.splitlines(), raw.splitlines()
    aliases = set(ENV_ALIAS.findall(code))
    xctest = "XCTestCase" in code
    helpers: dict[str, str] = {}
    for i, line in enumerate(lines):
        match = HELPER.search(line)
        if match:
            if match.group(2) is not None:
                body = raw_lines[i][match.start(2):]
            elif "}" in match.group(3):
                body = raw_lines[i][match.start(3):].rsplit("}", 1)[0]
            else:
                body = "\n".join(raw_lines[i + 1:i + 8])
            ret = _RET_EXPR.search(body)
            expression = (ret.group(1) if ret else body).split("\n")
            continued = len(expression) > 1 and expression[1].strip().startswith(("||", "&&", "?", ":"))
            if match.group(2) is not None and i + 1 < len(lines):
                continued = continued or lines[i + 1].strip().startswith(("||", "&&", "?", ":"))
            name = match.group(1)
            # A helper defined twice in the file, or whose expression goes on past its line, may run: no gate.
            helpers[name] = "" if name in helpers or continued else expression[0].strip()
    current, header, raw_header, depth = None, "", "", 0
    for i, line in enumerate(lines):
        at_depth = depth
        depth += line.count("{") - line.count("}")
        if not line.strip():
            continue
        if at_depth == 0:
            # A declaration's header: its attribute lines (one may span lines) and the line that names it.
            continuation = header.count("(") > header.count(")")  # inside an attribute's parentheses
            header += line + "\n"
            raw_header += raw_lines[i] + "\n"
            decl = _decl_outside_parens(header)
            if decl:
                current = decl.group(2)
                tests.setdefault(current, [])
                attributes = header[:decl.start()]
                if decl.group(1) != "extension" and "@Suite" in attributes and _gates_every_run(
                        attributes, raw_header[:decl.start()], helpers, aliases):
                    gated[current] = True
                header = raw_header = ""
            elif not (line.lstrip().startswith("@") or continuation or header.count("(") > header.count(")")):
                current, header, raw_header = None, "", ""
            continue
        if current is None:
            continue
        if at_depth == 1:
            inner = _INNER_TYPE.match(line)
            if inner:
                nested.setdefault(current, set()).add(inner.group(1))
        found = _AT_TEST.search(line) if "@Test" in line else None
        at = found.start() if found else -1
        if found:
            code_span, raw_span = "\n".join(lines[i:i + 12]), "\n".join(raw_lines[i:i + 12])
            attribute = _balanced(code_span, at) if line[at + 5:at + 6] == "(" else "@Test"
            tests[current].append(_gates_every_run(attribute, raw_span[at:at + len(attribute)], helpers, aliases))
        elif xctest and _XCTEST_FUNC.match(line):
            tests[current].append(False)


def skip_only_suites(files: list[Path], _texts: dict[Path, str] | None = None) -> set[str]:
    """The suites of `files` none of whose tests can run on a step host (see TOP_DECL above): the suite's own
    @Suite trait needs an unset variable, or it has tests and every one's @Test trait does (an XCTest
    `func test...` always runs). A type declared directly in a skip-only top-level type is skip-only too."""
    gated: dict[str, bool] = {}
    tests: dict[str, list[bool]] = {}
    nested: dict[str, set[str]] = {}
    rest: list[str] = []
    # _gates_every_run can only return True when _swift_code(raw) contains `.disabled(` or `.enabled(`; since
    # _swift_code only blanks comments with spaces and replaces strings with `x`, those substrings must appear
    # verbatim in `raw`. Scan gated files first, then only remaining files that mention a candidate suite name
    # (which could add ungated extension tests or nested types for that candidate).
    for file in files:
        raw = _texts[file] if (_texts is not None and file in _texts) else file.read_text(encoding="utf-8", errors="replace")
        if ".disabled(" in raw or ".enabled(" in raw:
            _scan_skip_only_file(raw, gated, tests, nested)
        else:
            rest.append(raw)
    candidates = set(gated) | {name for name, runs in tests.items() if runs and all(runs)}
    if not candidates:
        return set()
    if rest:
        cand_re = re.compile(r"\b(?:" + "|".join(re.escape(n) for n in sorted(candidates)) + r")\b")
        for raw in rest:
            if cand_re.search(raw):
                _scan_skip_only_file(raw, gated, tests, nested)
    skip = {name for name, runs in tests.items() if gated.get(name) or (runs and all(runs))}
    for parent in list(skip):
        skip |= nested.get(parent, set())
    return skip


def drop_skip_only(suites: list[str], files: list[Path],
                   _texts: dict[Path, str] | None = None) -> tuple[list[str], list[str]]:
    """(suites a step host can run, suites it skips whole), each sorted. A name that holds no test the Debug
    build compiles (a helper type named *Tests, a suite inside an #if the build leaves out, a suite in a string
    literal) is dropped too: package-test-lane.sh would fail its shard on it after the build (2026-12-03,
    AddMachineShotsTests and BlockingCheckCostTests: two shards, about 1 h 45 min of gate time)."""
    skip = skip_only_suites(files, _texts=_texts)
    compiled, _ = static_suites.runnable(suites, files, static_suites.package_defines(ROOT / CMUXNEXT_DIR, "debug"))
    compiled = set(compiled)
    return (sorted(s for s in suites if s not in skip and s in compiled),
            sorted(s for s in suites if s in skip or s not in compiled))


def skipped_note(skipped: list[str]) -> str:
    if not skipped:
        return ""
    return (f"; SKIPPED {len(skipped)} suites whose every test needs a variable the step does not set or is disabled,"
            f" or that hold no test the Debug build compiles"
            f" (a gallery or bench; run it with its variable, e.g. CMUX_TEST_REQUIRE_GUI=1 on a display step):"
            f" {', '.join(skipped)}")


def suite_filters(graph: dict, target: str, changed: list[str], every: bool = False) -> tuple[list[str], str]:
    """Suites (test type names) of a big test target that the change names, and why.

    A test file is picked when it changed, when it uses a type a changed source declares,
    or when its name starts with the first two words of a changed source file's name
    (SidebarDocDrag.swift -> SidebarDocMoveToTopTests.swift). No pick: the whole target."""
    files = sorted(Path(ROOT, graph["targets"][target]["path"]).rglob("*.swift"))
    if len(files) <= BIG_TARGET_FILES:
        return [target], "whole target"
    if every:
        # A change every test reads (Package.swift, the graph): each suite is its own filter, under the limit.
        texts = {f: f.read_text(encoding="utf-8", errors="replace") for f in files}
        suites = sorted(set().union(*(suites_in(text) for text in texts.values())))
        suites, skipped = drop_skip_only(suites, files, _texts=texts)
        return suites, f"every suite ({len(suites)}), each its own filter" + skipped_note(skipped)
    names: set[str] = set()
    prefixes: set[str] = set()
    for path in changed:
        if path.endswith(".swift") and (ROOT / path).is_file() and "/Tests/" not in path:
            names |= set(DECLARED.findall((ROOT / path).read_text(encoding="utf-8", errors="replace")))
            words = CAMEL.findall(Path(path).stem.split("+")[0])
            if len(words) >= 2:
                prefixes.add("".join(words[:2]))
    prefix_tuple = tuple(prefixes)
    name_re = re.compile(r"\b(" + "|".join(map(re.escape, sorted(names))) + r")\b") if names else None
    texts: dict[Path, str] = {}
    picked = []
    for file in files:
        rel = file.relative_to(ROOT).as_posix()
        text = file.read_text(encoding="utf-8", errors="replace")
        texts[file] = text
        if rel in changed or file.name.startswith(prefix_tuple) or (name_re and name_re.search(text)):
            picked.append(text)
    # Only suites: a filter that runs no test fails the step, so helper types are never filters.
    suites = sorted(set().union(*(suites_in(text) for text in picked)))
    if not suites:
        return [target], f"whole target: no test file of its {len(files)} names the change (may pass the 900 s limit)"
    suites, skipped = drop_skip_only(suites, files, _texts=texts)
    total = len(set().union(*(suites_in(text) for text in texts.values())))
    return suites, (f"{len(picked)} of {len(files)} test files name the change: {len(suites)} of {total} suites;"
                    " the other suites run in the feat-cmux-next push's CI" + skipped_note(skipped))


def pushed(head: str) -> bool:
    """HEAD is in the lane's upstream, its gate side branch or feat-cmux-next (local refs; no network)."""
    refs = ["origin/feat-cmux-next", f"origin/cmux-next-gate-{head[:12]}"]
    upstream = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--abbrev-ref", "@{upstream}"],
                              capture_output=True, text=True).stdout.strip()
    if upstream:
        refs.append(upstream)
    # A ref that does not exist (no gate side branch yet) is not an error.
    return any(subprocess.run(["git", "-C", str(ROOT), "merge-base", "--is-ancestor", head, ref],
                              stderr=subprocess.DEVNULL).returncode == 0
               for ref in refs)


def own_change(base_ref: str) -> tuple[str, list[str]]:
    """(where HEAD meets BASE_REF, the paths HEAD changes since), BASE_REF fetched first (refresh_base)."""
    refresh_base(ROOT, base_ref)
    base = git("merge-base", base_ref, "HEAD")
    return base, [p for p in git("diff", "--name-only", "--no-renames", base, "HEAD").splitlines() if p]


def hq_root() -> Path:
    if os.environ.get("HQ_ROOT"):
        return Path(os.environ["HQ_ROOT"])
    # A task worktree lives at $HQ_ROOT/worktrees/<slug>.
    for parent in ROOT.parents:
        if (parent / "scripts" / "cmux-next-receipts.py").is_file():
            return parent
    raise SystemExit("gate-plan: set HQ_ROOT (the hq checkout with scripts/cmux-next-receipts.py)")


def nx_worker(hq: Path, name: str) -> Path:
    """A lane tool in .cmux-scratch/nx-worker/, which exists only in the primary hq checkout."""
    for base in (hq, *ROOT.parents):
        if (base / ".cmux-scratch" / "nx-worker" / name).is_file():
            return base / ".cmux-scratch" / "nx-worker" / name
    return hq / ".cmux-scratch" / "nx-worker" / name


def declared_webviews_bun() -> str:
    """The bun webviews/package.json declares (scripts/webviews_bun_version.py, the one reader); "" when none."""
    done = subprocess.run([sys.executable, "-I", str(ROOT / "scripts" / "webviews_bun_version.py"),
                           str(ROOT / "webviews" / "package.json")], capture_output=True, text=True)
    return done.stdout.strip() if done.returncode == 0 else ""


def _version(text: str) -> tuple[int, ...]:
    return tuple(int(n) for n in re.findall(r"\d+", text)[:3])


def webviews_bun_problem(tool: Path, want: str) -> str | None:
    """Why `tool` (a freestyle-run.sh) would run the web bundle build with a bun older than `want`, or None.
    Its webviews snapshot carries WEBVIEWS_BUN (freestyle-run/main.ts); a tool that installs the bun the
    checkout declares (declaredBun + bunStep, hq#36436) is fine whatever its snapshot has."""
    try:
        source = (tool.parent / "freestyle-run" / "main.ts").read_text(encoding="utf-8", errors="replace")
    except OSError:
        return f"{tool}: no freestyle-run/main.ts beside it"
    if "function declaredBun" in source and "function bunStep" in source:
        return None
    baked = re.search(r'WEBVIEWS_BUN\s*=\s*"([^"]+)"', source)
    if not want or (baked and _version(baked.group(1)) >= _version(want)):
        return None
    return (f"{tool}: its webviews snapshot has bun {baked.group(1) if baked else '(unknown)'} and it does not"
            f" install the bun webviews/package.json declares ({want}); build-web-bundles.sh would refuse on the VM")


def freestyle_run_tool(hq: Path, want: str) -> Path:
    """The freestyle-run.sh a gate step names: the installed copy of hq main ($CMUX_HQ_TOOLS_HOME/current, which
    hq_installed.py keeps at main) before the hq checkout's own, which can be months behind (2026-12-03: the
    primary checkout was 32,818 commits behind and its webviews snapshot had bun 1.4.2, so every web bundle step
    of the omnibar gate failed). The first whose webviews VM gets the declared bun; none stops the plan."""
    home = Path(os.environ.get("CMUX_HQ_TOOLS_HOME") or Path.home() / ".local" / "share" / "cmux" / "hq-tools")
    problems = []
    for tool in (home / "current" / "scripts" / "freestyle-run.sh", hq / "scripts" / "freestyle-run.sh"):
        if not tool.is_file():
            continue
        problem = webviews_bun_problem(tool, want)
        if problem is None:
            return tool
        problems.append(problem)
    raise SystemExit("gate-plan: no freestyle-run.sh fits the web bundle step: " + ("; ".join(problems) or "none found")
                     + ". Update hq main's installed tools (any hq entrypoint, e.g. scripts/new-cmux-worktree.sh) or set HQ_ROOT"
                     " to a current hq checkout.")


# A tool path in an installed release (hq_installed.py: $CMUX_HQ_TOOLS_HOME/versions/<main sha>/...). Pruning keeps only
# the newest releases, so a gate step written now names the `current` link, which always holds hq main's tools.
RELEASE_PATH = re.compile(r"(/hq-tools)/versions/[0-9a-f]{40}/")


def stable_release_paths(line: str) -> str:
    return RELEASE_PATH.sub(r"\1/current/", line)


def hq_tool(hq: Path, name: str, *args: str) -> subprocess.CompletedProcess:
    """Run an hq tool as installed hq main: hq's scripts/lib/hq_installed.py fetches main and runs the tool from
    its release, never the checkout's files (a shared primary checkout can be months behind; 2026-11-28 its
    receipts.py called a keyer function cmux had removed). CMUX_HQ_RUN_CHECKOUT_CODE=1 runs the checkout's
    file, as hq's own entrypoints do; a directory that is not a checkout is a release already."""
    installer = hq / "scripts" / "lib" / "hq_installed.py"
    if (hq / ".git").exists() and installer.is_file() and os.environ.get("CMUX_HQ_RUN_CHECKOUT_CODE") != "1":
        argv = [sys.executable, "-I", "-B", str(installer), "exec", f"scripts/{name}", str(hq), *args]
    else:
        argv = [sys.executable, "-I", str(hq / "scripts" / name), *args]
    return subprocess.run(argv, cwd=ROOT, capture_output=True, text=True)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--base", default="origin/feat-cmux-next", help="branch the lane lands on (default: %(default)s)")
    parser.add_argument("--lane", default=ROOT.name, help="lane label for rbx and Freestyle (default: worktree name)")
    parser.add_argument("--out", help="write the steps file here (default: stdout)")
    args = parser.parse_args(argv)

    if git("status", "--porcelain", "--untracked-files=no"):
        print("gate-plan: tracked changes are not committed; the plan covers HEAD only", file=sys.stderr)
    head = git("rev-parse", "HEAD")
    base, changed = own_change(args.base)
    if not changed:
        raise SystemExit(f"gate-plan: HEAD has no change against {args.base}")

    hq = hq_root()  # affected.py and receipts.py run as installed hq main (hq_tool)
    # The steps gate-plan writes itself still name the checkout's rbx and freestyle-run.sh.
    for tool in ("build-fleet/rust-builder/rbx", "scripts/freestyle-run.sh"):
        stale = subprocess.run(["git", "-C", str(hq), "diff", "--quiet", "HEAD", "origin/main", "--", tool]).returncode
        if stale == 1:
            print(f"gate-plan: {hq}/{tool} differs from hq origin/main (stale checkout?); set HQ_ROOT to a current hq"
                  " checkout if its step fails", file=sys.stderr)
    steps: list[str] = []      # parallel members, each run as "& <step>"
    after: list[str] = []      # plain lines, run alone after the group
    notes: list[str] = [f"# gate plan for {head} ({len(changed)} files against {args.base} {base[:12]})"]
    left_out: list[str] = []

    result = route_mod.route(ROOT, "pull_request", changed, set())
    for reason in dict.fromkeys(result.reasons):
        notes.append(f"#   route: {reason}")

    # Units for Rust, webviews and the other Swift packages (CmuxNext goes by test target below).
    with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as handle:
        handle.write("\n".join(changed) + "\n")
        files = handle.name
    affected = hq_tool(hq, "cmux-next-affected.py", "--root", str(ROOT), "--files", files, "--json")
    os.unlink(files)
    if affected.returncode != 0:
        raise SystemExit(f"gate-plan: cmux-next-affected.py failed:\n{affected.stderr}")
    plan = json.loads(affected.stdout)
    packages = [p["name"] for p in plan["swift"]["packages"]]
    other_packages = [name for name in packages if name != "CmuxNext"]
    crates = plan["rust"]["crates"]
    web = plan["webviews"]
    unit_args: list[str] = []
    for name in other_packages:
        unit_args += ["--package", name]
    rust_wide = plan["rust"]["workspace_wide"] or any(p in RUST_WORKSPACE_FILES or p.startswith("cmux-tui/spec/") for p in changed)
    for crate in [] if rust_wide else crates:  # the whole-workspace check below covers every crate
        unit_args += ["--crate", crate]
    for test_file in web["tests"]:
        unit_args += ["--webview", test_file]
    if web["widen_to_full_suite"]:
        notes.append("#   webviews: " + ", ".join(web["broad"]) + " reach every test file: run the full suite once at"
                     " handoff with scripts/ci/run-webviews-tests.sh on Freestyle (not in this gate)")

    if unit_args:
        receipts = hq_tool(hq, "cmux-next-receipts.py", "plan", "--root", str(ROOT), *unit_args)
        if receipts.returncode != 0:
            raise SystemExit(f"gate-plan: cmux-next-receipts.py plan failed:\n{receipts.stderr}")
        for line in receipts.stderr.splitlines():
            if line.startswith("# skip"):
                notes.append(f"#   green receipt, skipped: {line[len('# skip '):]}")
        for line in receipts.stdout.splitlines():
            if not line or line.startswith("#"):
                continue
            # The side-branch push is written below, with the primary checkout's safe-push.sh.
            if not line.startswith("SAFE_PUSH_NEW_BRANCH_BASE="):
                steps.append(stable_release_paths(line))
        if crates and not rust_wide and not any("cargo test" in s for s in steps):
            # Every crate is green, but safe-push wants a Rust compile step for a push with Rust files.
            steps.append(shlex.join([str(hq / "build-fleet" / "rust-builder" / "rbx"), "--lane", args.lane, "--", "cargo", "check", "--locked", "--all-targets",
                                     *[a for c in crates for a in ("-p", c)]]))
            notes.append("#   every crate has a green receipt: one cargo check stands in for safe-push's compile rule")

    if rust_wide:
        steps.append(CMUX_CI + " " + shlex.join(["run", "--class", "isolated", "--script", "scripts/ci/cmux-tui-rust-check.sh",
                                                 "--ref", head, "--os", "linux", "--arg", "all",
                                                 "--key", f"{args.lane}-rust-{head[:12]}"]))
        notes.append("#   Rust workspace file or spec changed: the whole-workspace check (bindings and SDK tests too)")
    else:
        left_out.append("full cmux-tui suite (verify-cmux-tui-hosted.sh --full, cmux-tui-rust-check.sh): no Cargo.toml,"
                        " Cargo.lock, toolchain or spec change; the affected crates and their dependents cover it")

    # CmuxNext: the test targets the route reaches, one build, one filter each.
    graph = route_mod.load_graph(ROOT)
    every_test = sorted(n for n, t in graph["targets"].items() if t["kind"] == "test")
    targets: list[str] = []
    if "CmuxNext" in packages or result.tests or result.full or result.swift:
        if result.full or (result.swift and not result.tests):
            # CI's swift tier with an empty filter runs every target (a swift job script changed).
            targets = every_test
            notes.append("#   CmuxNext: the route selects every test target")
        else:
            targets = sorted(result.tests)
        if targets:
            # The controller allows no regex characters in an arg: plain target or suite names, matched by substring.
            names: list[str] = []
            for target in targets:
                picked, why = suite_filters(graph, target, changed, every=result.full)
                names += picked
                notes.append(f"#   {target}: {why}")
            if not names:
                # Every suite the change names is SKIPPED: still compile its test targets, so a gallery-only edit
                # has its compile step (safe-push wants one) and a compile error is not hidden.
                steps.append(CMUX_CI + " " + shlex.join(["run", "--class", "light", "--script", "scripts/ci/package-test-lane.sh",
                                                         "--ref", head, "--key", f"{args.lane}-ct-{head[:12]}",
                                                         "--arg=compile-tests", f"--arg={base}",
                                                         "--env", f"CMUX_CI_XCODE_APP={XCODE_APP}"]))
                notes.append("#   CmuxNext: every suite the change names is SKIPPED; the step compiles the test targets"
                             " the change reaches (package-test-lane.sh compile-tests) and runs none")
            # One step while the filters fit the controller's arg limits; more steps (each its own build) past them.
            suite_group = suite_steps(names, head, args.lane)
            steps += suite_group
            if len(suite_group) > 1:
                notes.append(f"#   CmuxNext suites: {len(dict.fromkeys(names))} filters in {len(suite_group)} steps"
                             f" (cmux-ci allows {CI_STEP_MAX_ARGS} args of {CI_STEP_MAX_ARG_LEN} bytes per step)")
            notes.append(f"#   CmuxNext test targets: {' '.join(targets)}")

    if result.daemon:
        left_out.append("live-daemon suites with the same-tree cmux-tui (CI's daemon tier): the feat-cmux-next push runs"
                        " them; the crates above cover the Rust side")
    # A Release build compiles no test target, so CmuxNext Tests/ files do not change its result, and the
    # suite step compiles every target its tests depend on. A changed target outside that closure keeps Release.
    covered = route_mod.closure(graph, set(targets)) if targets else set()
    changed_targets = {route_mod.owning_target(graph, p) for p in changed if p.startswith(CMUXNEXT_DIR + "/")} - {None}
    release_neutral = not (changed_targets - covered) and all(route_mod.canary_swift_path(p) or (p.startswith(CMUXNEXT_DIR + "/Tests/") and p.endswith(".swift"))
                          for p in changed)
    # Files no app build reads: CI scripts, repo tests, docs and web-only sources (the route's fast classes).
    native_inputs = [p for p in changed if not (p.startswith(("tests/", "docs/")) or route_mod.ci_only(p) or route_mod.web_fast(p))
                     or p in route_mod.CI_SELF]
    if result.native and not result.full and not native_inputs:
        left_out.append("Release compile: only CI scripts, repo tests, docs or web sources changed")
    elif result.native and not result.full and release_neutral:
        left_out.append("Release compile: only CmuxNext Sources/ and Tests/ Swift files changed; the suite step"
                        " compiles them and the feat-cmux-next push runs Release")
    elif result.native:
        steps.append(CMUX_CI + " " + shlex.join(["run", "--class", "isolated", "--script", "scripts/cmux-next/check-release-compile.sh",
                                 "--ref", head, "--key", f"{args.lane}-rc-{head[:12]}"]))
        notes.append("#   Release compile: the route's native tier runs and a changed file is outside CmuxNext Sources/ and Tests/")
    else:
        left_out.append("Release compile: the change reaches no native tier")

    if any(fnmatch.fnmatch(p, pattern) for p in changed for pattern in route_mod.BUNDLE_INPUTS):
        steps.append(shlex.join([str(freestyle_run_tool(hq, declared_webviews_bun())), "--label", args.lane, "--snapshot", "webviews", "--sync", ".",
                                 "--", "./scripts/cmux-next/build-web-bundles.sh", "--force"]))
        notes.append("#   web bundles: a bundle input changed (safe-push needs this build in the receipt)")

    side_push = None
    if any("--ref" in s for s in steps) and not pushed(head):
        # A cmux-ci step checks out the SHA from origin: push it to a side branch first. A comment, so
        # gate-run never runs it (as a plain line it would run after the parallel group, too late).
        side_push = (f"SAFE_PUSH_NEW_BRANCH_BASE=feat-cmux-next {shlex.quote(str(nx_worker(hq, 'safe-push.sh')))}"
                     f" cmux-next-gate-{head[:12]}")
        notes.append(f"#   push first: {side_push}")
    for test in sorted(p for p in changed if p.startswith("tests/") and Path(p).name.startswith("test_") and p.endswith(".py")
                       and (ROOT / p).is_file()):
        after.append(f"python3 {shlex.quote(test)}")
        notes.append(f"#   repo test changed: {test} (a short local check)")
    # The god-file check of the changed files only, against the base: the whole scan took 22 min on the
    # laptop (2026-10-19) and fails on other lanes' files whenever the base is red.
    code = [p for p in changed if p.endswith((".swift", ".rs")) and (ROOT / p).is_file()]
    if code:
        after.append(shlex.join(["bash", "scripts/cmux-next/check-no-godfiles.sh", "--base", base,
                                 *[a for p in code for a in ("--file", p)]]))
    if not steps and not after:
        # gate-run refuses a steps file without steps. A docs-only push needs no receipt; anything else
        # still needs a compile step that fits it (safe-push names it).
        after.append(shlex.join(["git", "diff", "--check", base, "HEAD"]))
    # A syntax check of the changed scripts (also the compile step safe-push wants when nothing else runs).
    for path in reversed(changed):
        if (ROOT / path).is_file() and path.endswith(".py"):
            after.insert(0, f"python3 -m py_compile {shlex.quote(path)}")
        elif (ROOT / path).is_file() and path.endswith(".sh"):
            after.insert(0, f"bash -n {shlex.quote(path)}")
    if not steps:
        notes.append("#   no build or test unit: the change reaches only the Linux checks (CI covers them)")

    lines = notes + [f"# not selected: {item}" for item in left_out] + [""] + [f"& {s}" for s in steps] + after
    text = "\n".join(lines) + "\n"
    if args.out:
        Path(args.out).write_text(text, encoding="utf-8")
        print(f"wrote {args.out}: {len(steps)} parallel steps + {len(after)} after", file=sys.stderr)
        if side_push:
            print(f"first: {side_push}", file=sys.stderr)
        print(f"next: {nx_worker(hq, 'gate-run.sh')} --head {head} --out /tmp/gates/{args.lane}-{head[:8]}.json"
              f" --steps {args.out}", file=sys.stderr)
    else:
        sys.stdout.write(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
