#!/usr/bin/env python3
"""The webviews checks that fail a feat-cmux-next pull request, compared with its base per error.

    fast_gate_webviews_checks.py [--base BASE] [--repo PATH] [--no-install] [--only CHECK]... [--skip CHECK]... [--advisory-out FILE]

Installs webviews' node_modules (bun install --frozen-lockfile; --no-install when the job already did) and runs, in
webviews/, every check in CHECKS, each on its own: a red never stops the next. ci-web's "Check webviews" step runs
this on a pull request (BASE the merge parent) and on a push (no BASE), and the fast gates run it on a dispatch
and on a pull request that changes its inputs.

Only findings the pull request adds fail: a check that fails on the merge runs again on BASE (a worktree of it,
sharing the merge's node_modules), and the gate fails only on findings BASE does not have as often. A finding is
one diagnostic of the type check (Oxlint's report: `path: code: message`), or else one output line (with the
checkout root, `path:line` numbers and timings ignored, since the pull request may move lines; a check's own
counts still compare). The base's findings are warnings, never charged to the pull request. Without BASE (a push)
every red is the commit's. Exits 1 when any check adds a finding.

--only and --skip pick from CHECKS: ci-web runs the type check (`--only typecheck`) in its own job,
webviews-typecheck, and the rest (`--skip typecheck`) in react-apps-check (1), so a type error is a red check of
its own and never the test shard's (Leo, 2026-11-19: "the CI doesn't necessarily have to fail and like give up ...
just as if it were like a follow-up"). The bundles, the gallery and the tests build transpile-only (Vite, bun), so
they run on a tree with a type error.

#23763 (2026-10-21) merged a TS2339 in test/composer-row-layout.test.ts: the base was red, so its own red read as
"the same base red". Compared per error, it is the one new finding (tests/test_cmux_next_fast_gates.py replays it).

cmux_next_fast_gates.py runs this on a dispatch (pr=N, against the current tip) and on a pull request that changes one
of its inputs (CHECK_INPUTS there: webviews/, a string catalog, the protocol spec). ci-web runs it on the same merge
commit too, but inside the webview suite's first shard, which land-judge's merged-tree carry does not wait for on a
base merge: cmux-next/fast-gates is the status it does wait for (cmux#49052's `foldsPrompt`, cmuxterm-hq#19108). A merger dispatches when a check path
(scripts/ci/check-paths.txt) changed on the base after the pull request's last fast-gates base, so a check that
landed after the pull request's CI runs on it before it merges (2026-10-21: #22967, #22975 and #23094 merged past
the new check:fixed-waits; replayed, #22975 merged with 01ea78b3 adds
"test/agent-pane-queued-images.test.ts: 2 fixed waits, baseline 0" to the two findings the base already had).

The nightly passes --advisory-out FILE and runs only the `blocks` checks (CHECK_CLASSES): a lint-class check is
PR-time (the fast gates, ci-web's push loop), so the nightly leaves it out unless --only names it. A failed check of
class `lint` named by --only, or a type error only in files the app never ships, is a warning written to FILE
(JSON, {"failed": [{"check", "findings"}]}) for nightly_fix_forward_issue.py, and only a `blocks` check fails the
step. Leo, 2026-11-20, after check:design-tokens held the NEXT nightly for 15 h: "aren't these a bit bad to halt the
nightly on? what about the fixit/ignoring and fixing forward for things?" Without the flag every check counts.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import contextlib
import hashlib
import http.client
import json
import os
import platform
from collections import Counter
import re
import signal
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
from pathlib import Path
from typing import Callable

try:
    import fcntl
except ImportError:  # Windows
    fcntl = None
try:
    import pwd
except ImportError:  # Windows
    pwd = None

sys.path.insert(0, str(Path(__file__).resolve().parent))
import ci_scratch  # noqa: E402
sys.path.append(os.path.join(os.path.dirname(os.path.abspath(__file__)), '../cmux-next'))
try:
    from safe_log import safe_print  # noqa: E402  (a line in a cleanup path never skips the kill)
except ImportError:  # a copy of this script outside scripts/: the same helper (scripts/cmux-next/safe_log.py)
    def safe_print(*args, **kwargs):
        try:
            print(*args, **kwargs)
        except (BrokenPipeError, OSError, ValueError):
            pass
try:
    from ci_process_tree import usable_cpus  # noqa: E402  (the slot's CPUs, not the host's)
except ImportError:  # a sparse checkout without it
    def usable_cpus() -> int:
        return os.cpu_count() or 2

CHECKS = (
    "check:effect-cleanup",
    "check:browser-lanes",
    "check:fixed-waits",
    "check:whole-list-rows",
    "check:unbounded-list-maps",
    "check:design-tokens",
    "check:ui-review",
    "typecheck",
    "check:catalog-keys",
    "check:catalog-unused",
    "check:popup-hover-reveals",
    "check:surface-bypass",
    "check:status-outside-dot",
    "check:bundle-matrix",
    "check:refresh-exports",
    "check:stable-ref-reads",
    # Generated-block drift (GENERATED_DRIFT): the generator rewrites its block from its schema on every build.
    "check:design-scale",
    "check:motion-scale",
    "check:instrument-tokens",
    "check:status-glyphs",
)
# A hand edit inside a generated block (desktop.css's design-scale block, a *.generated.* file) passes every other
# check and is undone by the next build. #66644 hand-wrote --ds-color-accent-text into desktop.css's design-scale
# block; build-web-bundles.sh regenerated it, moved the source key mid-build, and every `cmux-next web bundle
# publish` run failed "the build changed a bundle input" from 13:20Z on 2026-11-29 (40 of 60 push runs). These ran
# only in ci-web's warn-only loop on the base's pushes, never on a pull request. Each takes under 4 s.
# check:layout-grid stays in ci-web's warn-only loop: it is red on the base (LayoutGrid.swift lacks 40-odd values),
# and a push run, compared with no base, would turn red on it.
GENERATED_DRIFT = ("check:design-scale", "check:motion-scale", "check:instrument-tokens", "check:status-glyphs")
# Per check: ("lint", "") reports and is fixed forward on the nightly (--advisory-out); ("blocks", why) still fails it.
LINT = ("lint", "")
CHECK_CLASSES = {
    "check:effect-cleanup": LINT,
    "check:browser-lanes": LINT,
    "check:fixed-waits": LINT,
    "check:whole-list-rows": LINT,
    "check:unbounded-list-maps": LINT,
    "check:design-tokens": LINT,
    "check:ui-review": LINT,
    "typecheck": ("blocks", "#32056's TS2448 broke every agent pane and was published 2026-11-02"),
    "check:catalog-keys": LINT,
    "check:catalog-unused": LINT,
    "check:popup-hover-reveals": LINT,
    "check:surface-bypass": LINT,
    "check:status-outside-dot": LINT,
    "check:bundle-matrix": ("blocks", "two pull requests each imported layoutGeometry into VirtualTranscript.tsx: green alone, red merged, 2026-11-27"),
    "check:refresh-exports": LINT,
    "check:stable-ref-reads": LINT,
    **{check: ("blocks", "#66644 hand-edited desktop.css's design-scale block; every web bundle publish failed 13:20-18:35Z, 2026-11-29") for check in GENERATED_DRIFT},
}
# Ratchets introduced together with their baseline and package script: a base without the script cannot run them.
NEW_CHECK_SCRIPTS = {
    "check:design-tokens": "scripts/check-design-tokens.ts",
    "check:ui-review": "scripts/check-ui-review.ts",
    "check:surface-bypass": "scripts/check-surface-bypass.ts",
    "check:status-outside-dot": "scripts/check-status-outside-dot.ts",
    "check:bundle-matrix": "../scripts/ci/web-bundle-matrix.sh",
    "check:refresh-exports": "scripts/check-refresh-exports.mjs",
    "check:stable-ref-reads": "scripts/check-stable-ref-reads.mjs",
}
ADVISORY_EXCERPT = 40  # findings per check in the advisory report; the run log holds them all
# A typecheck red only in files the app never ships (benches, tests, galleries, the dev server, scripts) says
# nothing about whether the app works, so on the nightly it is fixed forward like a lint. Leo, 2026-11-20, after
# a TS2367 in bench/composer-typing.bench.ts held the NEXT nightly (run 44661110467): "failed on a webview check i
# thought we didnt panic for these types of things? ... where's our fixit type things". A red in app source blocks.
# Build-time code under dev-server/ and scripts/ (Vite plugins) is read by the build, but a type error there does not
# change the emitted JS, so it is still outside what the app runs.
NOT_SHIPPED = re.compile(r"^(?:webviews/)?(?:bench|test|tests|e2e|dev-server|scripts)/"
                         r"|\.(?:test|spec|gallery|bench)\.[cm]?[jt]sx?:")
# bun's own lines around a check's output, never a finding: the script it ran and its exit (job 136040412192).
BUN_RUN_LINE = re.compile(r'^(?:\$ .*|error: script "[^"]+" exited with code \d+)$')


def outside_the_app(lines: list[str]) -> bool:
    """Whether every finding names a file the app never ships (NOT_SHIPPED); a finding with no path counts as app."""
    found = [line for line in lines if not BUN_RUN_LINE.match(line.strip())]
    return bool(found) and all(NOT_SHIPPED.search(line.split(" ", 1)[0]) for line in found)


def advisory_class(check: str, lines: list[str]) -> bool:
    """Whether a failed CHECK is reported and fixed forward on the nightly instead of failing it."""
    return CHECK_CLASSES[check][0] == "lint" or (check == "typecheck" and outside_the_app(lines))
LINE_REF = re.compile(r"(\S):\d+(?::\d+)?\b")
# A ratchet names a file's findings by count and then by place: `conversation.css: 2 raw z-index, baseline 0 (lines
# 2748, 9015)`. cmux#89103 deleted 32 lines above the base's own two and was charged with them. The count stays.
LINE_LIST = re.compile(r"\(lines? \d+(?:, \d+)*\)")
TIMING = re.compile(r"\b\d+(?:\.\d+)?\s?(?:ms|s)\b")
# Vite bundles its config to `node_modules/.vite-temp/vite.config.ts.timestamp-<ms>-<hash>.mjs` on every run, so a
# config that fails to load prints stack frames that differ between the base's run and the merge's (#46890's fast
# gate read the base's own `Resources/markdown-viewer` ENOENT as five new findings). The name is kept, the stamp dropped.
VITE_TEMP = re.compile(r"\.timestamp-\d+-[0-9a-f]+\.(m?js)\b")
# A Node error object a crashed tool prints (`{ errno: -110, code: 'ETIMEDOUT', pid: 1276995, ... }`) names its own
# process id, which differs between the base's run and the merge's, so the base's crash read as the merge's new
# finding `pid: 1276995,` (lane/tmm-list-flip's web lint, 11-27). The field is kept, the number dropped.
PID = re.compile(r"\b(pid['\"]?\s*[:=]\s*)\d+")
# A check that writes its logs to a fresh `mktemp -d` dir names that dir (`log: /tmp/web-bundle-matrix.QNX9SC/logs/
# bundle-pages.log`), whose random suffix differs between the base's run and the merge's, so the base's own bundle red
# read as the merge's one new finding (cmux#54186's fast gates, run 46043766720, 11-27). The dir's name is kept, its
# suffix dropped; a dir under a temp root, macOS's /var/folders/../T included.
TEMP_ROOT = r"(?:/private)?(?:/tmp|/var/tmp|/var/folders/[^/\s]+/[^/\s]+/T|/home/runner/work/_temp)"
TEMP_DIR = re.compile(rf"({TEMP_ROOT}/[\w-]+)\.[A-Za-z0-9]{{6,}}(?=/|\s|$)")
# Two more temp names carry a random part into that comparison: Python's tempfile dirs (`tmp` and 8 of [a-z0-9_],
# `/tmp/tmpk3j_x9ab`) and a GitHub-hosted runner's `$RUNNER_TEMP/<uuid>` dirs. Only directly under a temp root, so a
# real directory that happens to look like one keeps its name.
PY_TEMP = re.compile(rf"({TEMP_ROOT}/tmp)[a-z0-9_]{{8}}(?=[/\s'\":]|$)")
UUID_TEMP = re.compile(rf"({TEMP_ROOT}/)[0-9a-f]{{8}}(?:-[0-9a-f]{{4}}){{3}}-[0-9a-f]{{12}}(?=[/\s'\":]|$)")


def untemp(text: str) -> str:
    """A temp dir's random part (mktemp suffix, Python tempfile name, runner uuid) as <tmp>."""
    return UUID_TEMP.sub(r"\1<tmp>", PY_TEMP.sub(r"\1<tmp>", TEMP_DIR.sub(r"\1.<tmp>", text)))
ANSI = re.compile(r"\x1b\[[0-9;]*m")
# Oxlint's graphical report (the type check, `vp lint`): `  x typescript(TS2339): message`, wrapped lines of the
# message, `   ,-[path:line:col]`, a code frame and `help:` lines. One finding per diagnostic, its whole message.
# Oxlint draws the frame in ASCII or Unicode (`╭─[`, `│`, `·`, `╰`) depending on the terminal; both are read.
DIAGNOSTIC = re.compile(r"^\s*[x!×⚠]\s+(?P<code>[\w/@-]+\([^)]*\)):\s*(?P<message>.*?)\s*$")
LOCATION = re.compile(r"^\s*(?:,-|╭─)\[(?P<path>[^\]]+?)(?::\d+:\d+)?\]\s*$")
FRAME = re.compile(r"^\s*(?:\d+\s*[|│]|[:·]|`-+|╰─+)")
HELP = re.compile(r"^\s*help:")
# Lines that describe a run, not a finding: `vp fmt`'s closing `Finished in 528ms on 2481 files using 4 threads.`
# (`vp lint`'s adds `with 162 rules`), whose file count moves whenever the change adds or removes a file (#24274's
# and #24524's fast gates read it as the one finding the merge added), and `vp fmt`'s `Format issues found in above
# N files.`, whose count falls when the change fixes one of the base's files.
NOISE = re.compile(r"^(?:error: (?:Type errors|Formatting issues|Lint issues) found$"
                   r"|Finished in \S+ on \d+ files?(?: with \d+ rules?)? using \d+ threads?\.$|note: You are running"
                   r"|Format issues found in above \d+ files?\. Run without `--check` to fix\.$)")
# A finding as a GitHub workflow command, which `vp lint` (Oxlint) prints in GitHub Actions:
# `::warning file=PATH,line=N,endLine=N,col=C,endColumn=C,title=eslint(rule)::MESSAGE`. GitHub turns the line into an
# annotation and its log keeps only `##[warning]MESSAGE`, so a finding shown as that raw line names no file (#44638's
# web lint printed `Expected expression to be used` and nothing else). Keyed by level, path, title and message; shown
# as `PATH:LINE:COL: MESSAGE [level title]`, which starts with no `::`.
ANNOTATION = re.compile(r"^::(?P<level>error|warning|notice)(?:\s+(?P<props>[^:]*))?::(?P<message>.*)$")


def unescape(value: str, prop: bool = False) -> str:
    """A workflow command's escaped text: %25, %0D and %0A everywhere, %3A and %2C in a property."""
    pairs = (("%0D", " "), ("%0A", " ")) + ((("%3A", ":"), ("%2C", ",")) if prop else ())
    for coded, plain in pairs:
        value = value.replace(coded, plain).replace(coded.lower(), plain)
    return value.replace("%25", "%")


def annotation(line: str, root: str = "") -> tuple[str, str] | None:
    """(key, shown) for one workflow-command finding, or None for any other line."""
    match = ANNOTATION.match(line.strip())
    if not match:
        return None
    props = {}
    for part in (match["props"] or "").split(","):
        name, _, value = part.partition("=")
        if name.strip():
            props[name.strip()] = unescape(value, prop=True)
    message = unescape(match["message"]).strip()
    path, title, level = props.get("file", ""), props.get("title", ""), match["level"]
    where = ":".join(part for part in (path, props.get("line", ""), props.get("col", "")) if part)
    tag = f" [{level} {title}]" if title else f" [{level}]"
    shown = f"{where}: {message}{tag}" if where else f"{message}{tag}"
    # The key drops a temp dir's random part (untemp) like a plain line's: a finding in a mktemp dir is the base's too.
    return untemp(f"{level} {unroot(path, root)}: {title}: {message}"), shown


# The run's count, a line that falls when the change fixes one of the base's errors: the type check's `Found 1 error
# and 0 warnings in 9 files (1.0s)`, `vp lint`'s `Found 0 warnings and 1 error.` (#24538's web lint read the second
# as the one finding the merge added after it fixed 3 of the base's 4 errors). Only the whole line, with only a timing
# in parentheses, so a crash after it (`...: panic`, `... (panic)`) stays a finding; and never the next line of an
# unframed diagnostic's message, which wraps with no blank line between (Oxlint ends each diagnostic with one).
SUMMARY = re.compile(r"^Found \d+ (?:errors? and \d+ warnings?|warnings? and \d+ errors?)(?: in \d+ files?)?"
                     r"(?: \(\d+(?:\.\d+)?m?s(?:, \d+ threads?)?\))?\.?$")

# check:ui-review's own counts, which fall when the change fixes one of the base's findings (cmux#82011 fixed 3 of the
# base's 9 hand-set-role roles and was charged `scanned 74`, `hand-set-role: 44` and `6 failing finding(s)`). Each of
# its findings is a `::error file=...` line of its own, so the counts are the run's. A `  rule: N` line is a count only
# right under the scanned line or another count.
UI_REVIEW_COUNT = re.compile(r"^ui-review: (?:scanned \d+ finding\(s\)(?: \(scoped: \d+ file\(s\)\))?; \d+ new; \d+ stale baseline"
                             r"|\d+ failing finding\(s\) in [a-z, -]+\. Use the src/ui/ component, or drop fixed"
                             r" entries with --shrink-allowlist\.)$")
UI_REVIEW_RULE_COUNT = re.compile(r"^  [a-z][a-z-]*: \d+$")
UI_REVIEW_SCANNED = re.compile(r"^ui-review: scanned \d+ finding\(s\)(?: \(scoped: \d+ file\(s\)\))?;")


def ui_review_count(lines: list[str], i: int) -> bool:
    """Whether lines[i] is one of check:ui-review's count lines (UI_REVIEW_COUNT, or a rule count under its scan)."""
    if UI_REVIEW_COUNT.match(lines[i].strip()):
        return True
    j = i
    while j >= 0 and UI_REVIEW_RULE_COUNT.match(lines[j].rstrip()):
        j -= 1
    return j < i and j >= 0 and bool(UI_REVIEW_SCANNED.match(lines[j].strip()))


# The type check of the tree under test runs inside fixit-compile (ci-oops 0a): when every type error has one safe
# language-service fix it writes the fixup patch for fixit-compile-push, and still exits with the check's status.
FIXIT_COMPILE = Path(__file__).resolve().parent / "oops" / "fixit_compile.py"


# The fast-gates job's critical path is the bundle matrix's agent-pane build (105 s alone, ~200 s when the
# other checks and gates share the runner's cores, 2026-11-28). It starts first and keeps full priority; the
# shorter checks run at a lower priority so they take the cores it leaves idle. WEBVIEWS_CHECKS_NICE=0 turns it off.
CRITICAL_CHECKS = ("check:bundle-matrix", "typecheck")
WEBVIEWS_CHECK_TIMEOUT_SECONDS = 300


def webviews_check_timeout() -> int:
    """The maximum time one webviews check may run before its process group is terminated."""
    try:
        return max(1, int(os.environ.get("WEBVIEWS_CHECK_TIMEOUT_SECONDS", WEBVIEWS_CHECK_TIMEOUT_SECONDS)))
    except ValueError:
        return WEBVIEWS_CHECK_TIMEOUT_SECONDS


def niced(argv: list[str], check: str) -> list[str]:
    level = os.environ.get("WEBVIEWS_CHECKS_NICE", "10")
    if check in CRITICAL_CHECKS or level in ("", "0") or not shutil.which("nice"):
        return argv
    return ["nice", "-n", level, *argv]


def submit_order(checks: list[str] | tuple[str, ...]) -> list[str]:
    """The critical checks first, then the rest in CHECKS order: a pool slot for the longest check at once."""
    return [c for c in CRITICAL_CHECKS if c in checks] + [c for c in checks if c not in CRITICAL_CHECKS]


def lint_module():
    """scripts/web_lint_prepush.py: the shared heavy pool and the crash test (heavy_pool_slot(), tool_crashed())."""
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import web_lint_prepush  # noqa: PLC0415

    return web_lint_prepush


_SUBPROCESS_ENV_DROP = threading.local()


def _is_stopped_check(check: str, code: int, output: str) -> bool:
    if code == 0:
        return False
    if timed_out(check, code, output):
        return True
    try:
        return bool(lint_module().tool_crashed(output))
    except ImportError:
        return False


def run_bounded(argv: list[str], cwd: Path, check: str) -> tuple[int, str]:
    """Run a check with a process-group timeout so a child cannot hold the job until its outer deadline."""
    drop = getattr(_SUBPROCESS_ENV_DROP, "keys", None)
    env = {k: v for k, v in os.environ.items() if k not in drop} if drop else None
    process = subprocess.Popen(argv, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                               env=env, start_new_session=(os.name == "posix"))
    timeout = webviews_check_timeout()
    try:
        stdout, stderr = process.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        if os.name == "posix":
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        else:
            process.terminate()
        try:
            stdout, stderr = process.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            if os.name == "posix":
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            else:
                process.kill()
            stdout, stderr = process.communicate()
        output = (stdout or "") + (stderr or "")
        output += f"\nwebviews {check} timed out after {timeout}s; terminated its process group\n"
        return 124, output
    return process.returncode, (stdout or "") + (stderr or "")


def run_check(webviews: Path, check: str, fixit: bool = False) -> tuple[int, str]:
    """CHECK's exit and output. The critical checks (the type check's tsgolint, the bundle matrix's esbuild and Vite
    builds) take a slot of the heavy pool web lint's weighty checks share first: the fast gates run both gates side
    by side under one cgroup limit (web_lint_prepush.heavy_pool_slot())."""
    if check not in CRITICAL_CHECKS:
        return run_check_now(webviews, check, fixit)
    with lint_module().heavy_pool_slot(f"webviews {check}"):
        return run_check_now(webviews, check, fixit)


def timed_out(check: str, code: int, output: str) -> bool:
    """Whether run_bounded() stopped CHECK at its timeout (exit 124 and its own line), not the check's own red."""
    return code == 124 and f"webviews {check} timed out after " in (output or "")


def crash_retried(webviews: Path, check: str, code: int, output: str, fixit: bool = False) -> tuple[int, str, bool]:
    """A red that is a killed tool (web_lint_prepush.tool_crashed()) or a check run_bounded() stopped at its timeout
    runs once more, after the side-by-side checks are done; (exit, output, still killed).

    A timeout is the runner's load, not a finding: cmux#85492's land gates (2026-12-16, jobs 22b3f9fc, b286b98b,
    eb3d2d85) ran check:stable-ref-reads and then check:ui-review six side by side under nice, past 300 s, while the
    base ran each alone and passed; the timeout line was charged as "adds, over the base" to a pull request that
    changes no webviews file. Its second run has the cores the others held; stopped again, it is an infra red."""
    lint = lint_module()

    def stopped(code: int, output: str) -> bool:
        return code != 0 and (lint.tool_crashed(output) or timed_out(check, code, output))

    if not stopped(code, output):
        return code, output, False
    how = "timed out" if timed_out(check, code, output) else "was killed"
    print(f"::warning title=webviews {check} (crashed)::{check} {how} in {webviews.parent}; it runs again",
          flush=True)
    code, output = run_check(webviews, check, fixit)
    return code, output, stopped(code, output)


def run_check_now(webviews: Path, check: str, fixit: bool = False) -> tuple[int, str]:
    argv = ["bun", "run", check]
    if check == "check:bundle-matrix":
        # Both trees have prepared dependencies. The matrix still generates strings and protocol code.
        argv.append("--no-install")
    argv = niced(argv, check)
    if not (fixit and check == "typecheck" and FIXIT_COMPILE.is_file()):
        return run_bounded(argv, webviews, check)
    # Its own lines go to a report printed apart, so the findings compared with the base are the check's alone.
    with tempfile.NamedTemporaryFile("r", suffix=".log") as report:
        code, output = run_bounded([sys.executable, "-I", str(FIXIT_COMPILE), "run", "--kind", "tsc", "--report",
                                    report.name, "--", *argv], webviews, check)
        print(report.read(), end="", flush=True)
    return code, output


def key(line: str, root: str = "") -> str:
    """A line as a finding: stripped, its checkout root, `path:line[:col]` numbers, a `(lines N, M)` list, timings,
    process ids, Vite's temp config stamp and a mktemp dir's suffix dropped."""
    text = VITE_TEMP.sub(r".timestamp.\1", PID.sub(r"\1<pid>", unroot(line, root).strip()))
    text = untemp(text)
    return TIMING.sub("<time>", LINE_LIST.sub("(lines)", LINE_REF.sub(r"\1", text)))


def unroot(text: str, root: str) -> str:
    """The checkout root, as given and resolved (macOS /var is /private/var), as <root>."""
    for form in sorted({root, os.path.realpath(root)} if root else (), key=len, reverse=True):
        text = text.replace(form, "<root>")
    return text


def findings(output: str, root: str = "") -> list[tuple[str, str]]:
    """(key, shown) per finding: each Oxlint diagnostic, keyed by its path, code and whole message (wrapped lines
    and help included, the line number not), each GitHub workflow-command finding (ANNOTATION, keyed without its
    line and shown as `path:line:col: message`), and every other line of output, so an error the parser does not
    know (a crash, a config failure) is a finding of its own and never hides behind a known one."""
    out: list[tuple[str, str]] = []
    record: dict | None = None

    def close() -> None:
        nonlocal record
        if record:
            message = " ".join(record["message"])
            path = record["path"]
            # The message is unrooted too: a type error naming a node_modules type prints the checkout's root in it
            # (fast gates 45874767698 charged the base's bench/browsers.ts TS2345 to cmux#57053).
            found = untemp(unroot(f"{path}: {message}" if path else message, root))
            out.append((found, f"{path}: {message}" if path else message))
        record = None

    lines = ANSI.sub("", output).splitlines()

    def noise(i: int) -> bool:
        text = lines[i].strip()
        wraps = record is not None and not record["framed"] and i > 0 and lines[i - 1].strip() != ""
        return (bool(NOISE.match(text)) or (not wraps and bool(SUMMARY.match(text)))
                or (record is None and ui_review_count(lines, i)))

    for i, line in enumerate(lines):
        header = DIAGNOSTIC.match(line)
        if header:
            close()
            record = {"message": [f"{header['code']}: {header['message']}"], "path": "", "framed": False}
            continue
        if record is not None and ANNOTATION.match(line.strip()):
            close()  # a workflow-command finding is never part of an open diagnostic's message
        if record is not None:
            where = LOCATION.match(line)
            if where and not record["path"]:
                record["path"], record["framed"] = where["path"], True
                continue
            if FRAME.match(line) and record["framed"]:
                continue
            if HELP.match(line) or (not record["framed"] and line.strip() and not noise(i)):
                record["message"].append(line.strip().lstrip("|").strip())
                continue
            if not line.strip():
                continue
            close()
        if line.strip() and not noise(i):
            out.append(annotation(line, root) or (key(line, root), line.rstrip()))
    close()
    return out


# A ratchet's over-baseline row prints its count: `new surface bypass (3 > 0): FILE raw-button`, `new design token
# violation (2 > 1): FILE ...`. A pull request that lowers a row the base is already over prints `(1 > 0)`, which read
# as a new finding beside the base's `(3 > 0)`: cmux#82104 (raw buttons 20 -> 1 in EnvironmentsSetup.tsx) was charged
# for the rows it lowered (fast gates run 49087066190). The row is the key; it is new only above the base's count.
# Same change as cmux#82134 in manaflow-ai/cmux's copy.
RATCHET_ROW = re.compile(r"^(?P<head>.*?)\((?P<count>\d+) > \d+\)(?P<tail>.*)$")


def ratchet_row(found: str) -> tuple[str, int] | None:
    """(row key, count) of a ratchet row finding, else None."""
    row = RATCHET_ROW.match(found)
    return (f"{row['head']}(<n>){row['tail']}", int(row["count"])) if row else None


def compare(merge_output: str, base_output: str, merge_root: str = "", base_root: str = "") -> tuple[list, list]:
    """(new, old): the merge's findings beyond the base's, and those the base has too, in the merge's order.
    Counted, not a set: a second finding that reads like one the base already has is still new. The base's
    webviews/node_modules is the merge's (a symlink), so a base frame there names the merge's root: that is <root>
    too, or the base's vite stack would never match the merge's. A ratchet row (RATCHET_ROW) is the base's when
    its count is not above the base's count for the same row: lowering one is never new."""
    left: Counter = Counter()
    rows: dict[str, int] = {}
    for found, _ in findings(base_output, base_root):
        found = unroot(found, merge_root)
        row = ratchet_row(found)
        if row:
            rows[row[0]] = max(rows.get(row[0], 0), row[1])
        else:
            left[found] += 1
    new, old = [], []
    for found, shown in findings(merge_output, merge_root):
        row = ratchet_row(found)
        if row:
            (old if row[0] in rows and row[1] <= rows[row[0]] else new).append(shown)
        elif left[found] > 0:
            left[found] -= 1
            old.append(shown)
        else:
            new.append(shown)
    return new, old


def added(merge_output: str, base_output: str, merge_root: str = "", base_root: str = "") -> list[str]:
    """The merge's findings the base does not have (compare's first half)."""
    return compare(merge_output, base_output, merge_root, base_root)[0]


def optional_only(new: list[str], env: dict | None = None) -> list[str]:
    """ci-oops fault isolation (scripts/ci/oops/isolate.py): when every type error a pull request adds is in an
    optional unit (a page or the gallery that optional-units.json lists), the unit ids, reported as CI_OOPS soft
    fails (one per unit, for the follow-up); else []. Only a pull request build: a push, the nightly (which runs
    this without a base) and any ship path keep every error red. A finding with no path is core."""
    sys.path.insert(0, str(Path(__file__).resolve().parent / "oops"))
    import isolate  # noqa: PLC0415  (scripts/ci/oops/isolate.py)

    if not isolate.allowed(env)[0]:
        return []
    units: dict[str, str] = {}
    for line in new:
        path = line.split(": ", 1)[0] if ": " in line else ""
        unit = isolate.unit_of_path(isolate.webview_path(path), ("webview-page", "gallery")) if path else None
        if unit is None:
            return []
        units.setdefault(unit["name"], line)
    pages = {name: line for name, line in units.items() if name != "gallery"}
    if pages:
        isolate.report("webview-page", pages, step="webviews typecheck", env=env)
    if "gallery" in units:
        isolate.report("gallery", {"gallery": units["gallery"]}, step="webviews typecheck", env=env)
    return [("gallery" if name == "gallery" else f"webview-page:{name}") for name in units]


def shares_deps(repo: Path, base: str, directory: str) -> bool:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    import web_lint_prepush  # noqa: PLC0415  (scripts/web_lint_prepush.py)

    return web_lint_prepush.shares_deps(repo, base, directory)


def generate_strings(webviews: Path) -> None:
    """A worktree's page strings (generated/strings.json, gitignored) that bun install's postinstall writes;
    a base sharing the merge's node_modules installs nothing, and the type check reads them."""
    if (webviews / "scripts/pages/gen-strings.mjs").is_file():
        subprocess.run(["bun", "scripts/pages/gen-strings.mjs", "--best-effort"], cwd=webviews, capture_output=True)


BUN_INSTALL_STAMP = ".cmux-bun-install-ok"
BUN_INSTALL_ENV_DEFAULTS = {
    "BUN_CONFIG_HTTP_IDLE_TIMEOUT": "30",
    "BUN_CONFIG_HTTP_RETRY_COUNT": "5",
}
_BUN_VERSION_CACHE: str | None = None

# Single-process (<200 ms) probe verifying that optional native bindings (napi-rs addons such as @rolldown/binding-*,
# @tailwindcss/oxide-*, oxc-transform-react) actually load from CWD/node_modules. Runs under node when available
# (matching vp check's Node N-API loader), falling back to bun.
NATIVE_BINDING_PROBE_JS = """
import path from "node:path";
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";

const cwd = process.cwd();
const rootReq = createRequire(path.join(cwd, "package.json"));
const targets = JSON.parse(process.env.CMUX_NATIVE_PROBE_TARGETS || "[]");
const pick = (v) => (typeof v === "string" ? v : v && (v.import || v.default || v.node || v.require));
for (const { pkg, via } of targets) {
  let req = rootReq;
  if (via) {
    try {
      req = createRequire(rootReq.resolve(via + "/package.json"));
    } catch {}
  }
  let entry;
  try {
    entry = req.resolve(pkg);
  } catch {
    const pkgJson = req.resolve(pkg + "/package.json");
    const meta = req(pkgJson);
    const exp = meta.exports && (meta.exports["."] || meta.exports);
    const rel = pick(exp) || meta.module || meta.main || "index.js";
    entry = path.resolve(path.dirname(pkgJson), pick(rel) || "index.js");
  }
  await import(pathToFileURL(entry).href);
}
""".strip()


def bun_install_lock_path(cwd: Path) -> Path:
    """Use the job's shared $CI_TOOLS/bun-install.lock when present (matching ci/steps.toml's flock),
    else a lock file inside CWD so parallel invocations in the same checkout never race."""
    ci_tools = os.environ.get("CI_TOOLS", "").strip()
    if ci_tools:
        return Path(ci_tools) / "bun-install.lock"
    return cwd / ".bun-install.lock"


@contextlib.contextmanager
def bun_install_lock(cwd: Path):
    """Serialize bun install across parallel steps (e.g. webviews-typecheck and webviews-checks)."""
    lock_path = bun_install_lock_path(cwd)
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a+", encoding="utf-8") as handle:
        if fcntl is not None:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX)
        try:
            yield lock_path
        finally:
            if fcntl is not None:
                fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


def _bun_version() -> str:
    global _BUN_VERSION_CACHE
    if _BUN_VERSION_CACHE is not None:
        return _BUN_VERSION_CACHE
    bun = shutil.which("bun")
    if not bun:
        return "unknown"
    try:
        res = subprocess.run([bun, "--version"], capture_output=True, text=True, timeout=5)
        if res.returncode == 0 and res.stdout.strip():
            _BUN_VERSION_CACHE = res.stdout.strip()
            return _BUN_VERSION_CACHE
    except (OSError, subprocess.SubprocessError):
        pass
    return "unknown"


def bun_install_fingerprint(cwd: Path) -> str:
    """Content + host ABI fingerprint for CWD's installed node_modules."""
    h = hashlib.sha256()
    h.update(f"platform={sys.platform}\nmachine={platform.machine()}\nbun={_bun_version()}\n".encode("utf-8"))
    for name in ("package.json", "bun.lock", "bun.lockb"):
        file_path = cwd / name
        if file_path.is_file():
            h.update(name.encode("utf-8") + b"\0")
            h.update(file_path.read_bytes())
            h.update(b"\0")
    return h.hexdigest()


def native_binding_targets(cwd: Path) -> list[dict[str, str]]:
    """Return the native-binding packages that must load cleanly from CWD/node_modules."""
    deps: dict[str, str] = {}
    pkg_json = cwd / "package.json"
    if pkg_json.is_file():
        try:
            meta = json.loads(pkg_json.read_text(encoding="utf-8"))
            for section in ("dependencies", "devDependencies", "optionalDependencies"):
                block = meta.get(section)
                if isinstance(block, dict):
                    deps.update({str(k): str(v) for k, v in block.items()})
        except (OSError, ValueError):
            pass
    modules = cwd / "node_modules"
    targets: list[dict[str, str]] = []
    if (
        "vite-plus" in deps
        or "rolldown" in deps
        or "vite-plus" in deps.get("vite", "")
        or (modules / "rolldown").is_dir()
    ):
        targets.append({"pkg": "rolldown", "via": "vite"})
    if "@tailwindcss/vite" in deps or "@tailwindcss/oxide" in deps or (modules / "@tailwindcss" / "oxide").is_dir():
        targets.append({"pkg": "@tailwindcss/oxide", "via": ""})
    if "oxc-transform-react" in deps or (modules / "oxc-transform-react").is_dir():
        targets.append({"pkg": "oxc-transform-react", "via": ""})
    return targets


def verify_native_bindings(cwd: Path) -> tuple[bool, str]:
    """Fast (<200 ms) health check verifying optional native bindings load cleanly from CWD/node_modules."""
    targets = native_binding_targets(cwd)
    if not targets:
        return True, ""
    if not (cwd / "node_modules").is_dir():
        return False, "node_modules directory is missing"
    node = shutil.which("node")
    bun = shutil.which("bun")
    if node:
        argv = [node, "--input-type=module", "-e", NATIVE_BINDING_PROBE_JS]
    elif bun:
        argv = [bun, "-e", NATIVE_BINDING_PROBE_JS]
    else:
        return True, ""
    env = {**os.environ, "CMUX_NATIVE_PROBE_TARGETS": json.dumps(targets)}
    try:
        res = subprocess.run(argv, cwd=cwd, env=env, capture_output=True, text=True, timeout=15)
    except (OSError, subprocess.SubprocessError) as exc:
        return False, str(exc)
    if res.returncode == 0:
        return True, ""
    detail = ((res.stderr or "") + "\n" + (res.stdout or "")).strip()
    return False, (detail[:500] if detail else f"native binding probe exited {res.returncode}")


def _run_bun_install(cwd: Path, *, force: bool = False) -> int:
    cmd = ["bun", "install", "--frozen-lockfile"]
    if force:
        cmd.append("--force")
    env = {**BUN_INSTALL_ENV_DEFAULTS, **os.environ}
    code = subprocess.run(cmd, cwd=cwd, env=env).returncode
    if code == 0 or os.environ.get("BUN_TMPDIR"):
        return code
    try:
        tmp = tempfile.mkdtemp(prefix="bun-tmp-", dir=os.environ.get("RUNNER_TEMP") or None)
    except OSError:
        return code
    try:
        safe_print(f"webviews checks: bun install failed ({code}); asking again with BUN_TMPDIR={tmp}", flush=True)
        return subprocess.run(cmd, cwd=cwd, env={**env, "BUN_TMPDIR": tmp}).returncode
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def _write_install_stamp(cwd: Path, fingerprint: str) -> None:
    stamp = cwd / "node_modules" / BUN_INSTALL_STAMP
    if not stamp.parent.is_dir():
        return
    tmp = stamp.parent / f"{BUN_INSTALL_STAMP}.{os.getpid()}.tmp"
    try:
        tmp.write_text(fingerprint + "\n", encoding="utf-8")
        os.replace(tmp, stamp)
    except OSError:
        tmp.unlink(missing_ok=True)


def bun_install(cwd: Path) -> int:
    """Serialized, verified `bun install --frozen-lockfile` in CWD.

    1. Holds the shared $CI_TOOLS/bun-install.lock (matching ci/steps.toml) so parallel steps
       (webviews-typecheck and webviews-checks; PR #87464 job 156474101875) never mutate webviews/node_modules
       simultaneously and corrupt optional native bindings (@rolldown/binding-*, @tailwindcss/oxide-*, etc.).
    2. Skips re-running bun install when node_modules/.cmux-bun-install-ok matches package.json + bun.lock + host ABI
       AND verify_native_bindings(cwd) passes, preventing a second step from mutating node_modules mid-read.
    3. Verifies native bindings after install (<200 ms) and auto-repairs once via rm -rf node_modules + clean
       `bun install --frozen-lockfile --force` if any native binding is missing or corrupted.
    4. Preserves the BUN_TMPDIR retry on EACCES (cmux#60053)."""
    with bun_install_lock(cwd):
        fingerprint = bun_install_fingerprint(cwd)
        stamp = cwd / "node_modules" / BUN_INSTALL_STAMP
        try:
            stamped = stamp.read_text(encoding="utf-8").strip()
        except OSError:
            stamped = ""
        if stamped == fingerprint:
            ok, detail = verify_native_bindings(cwd)
            if ok:
                return 0
            safe_print(
                f"webviews checks: cached node_modules failed native binding check ({detail}); repairing",
                flush=True,
            )
        code = _run_bun_install(cwd)
        if code != 0:
            return code
        ok, detail = verify_native_bindings(cwd)
        if not ok:
            safe_print(
                f"webviews checks: native binding health check failed ({detail}); "
                "removing node_modules and retrying clean bun install",
                flush=True,
            )
            shutil.rmtree(cwd / "node_modules", ignore_errors=True)
            code = _run_bun_install(cwd, force=True)
            if code != 0:
                return code
            ok, detail = verify_native_bindings(cwd)
            if not ok:
                safe_print(
                    f"::error title=webviews native binding::native binding check still failed after clean bun install: {detail}",
                    flush=True,
                )
                return 1
        _write_install_stamp(cwd, fingerprint)
        return 0


# The base worktree's holder in the temp folder, ~1.1 GB (webviews and its node_modules). A run killed by a timeout,
# SIGKILL or a closed session never reaches close(), and acpmux keeps the session TMPDIR it sits in (a cloud lane VM,
# 2026-11-27: 5.4 GiB of them in one session's TMPDIR, five holders 1.2 to 6.4 h old, none with an owner file, so no
# sweep could tell a dead run's from a live one). Each holder names its owner (.owner-pid) and the next base checkout
# removes the holders whose owner is gone, as fast-gates-base-* and ci-receipt-* do (tests/test_ci_holder_sweep.py).
HOLDER_PREFIX = "fast-gate-webviews-base-"

EXCUSED_FILE_ENV = "CI_NEW_RED_ONLY_EXCUSED_FILE"


def _mark_excused(reason: str) -> None:
    """Record that a failing head check was excused (base comparison, new-check transition,
    optional-only typecheck, or nightly advisory), matching new_red_only.sh's marker protocol
    so ci_steps.py never caches a diff-excused pass under a diff-free head tree key."""
    path = os.environ.get(EXCUSED_FILE_ENV, "").strip()
    if not path:
        return
    try:
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(f"{reason}\n")
    except OSError:
        pass


CHANGED_FILES_ENV = "CMUX_WEB_LINT_CHANGED_FILES"


@contextlib.contextmanager
def changed_files_scope(repo: Path, base: str):
    """Scope PR checks to files changed from BASE, while leaving push checks as full scans."""
    if not base:
        yield
        return
    listed = subprocess.run(
        ["git", "-C", str(repo), "diff", "--name-only", "--no-renames", "--diff-filter=ACMRT", base, "HEAD"],
        capture_output=True,
        text=True,
    )
    if listed.returncode != 0:
        safe_print(f"webviews checks: could not list files changed from {base[:12]}; running the full scan", flush=True)
        yield
        return
    handle, path = tempfile.mkstemp(prefix="web-lint-changed-", suffix=".txt")
    previous = os.environ.get(CHANGED_FILES_ENV)
    try:
        with os.fdopen(handle, "w", encoding="utf-8") as output:
            output.write(listed.stdout)
        os.environ[CHANGED_FILES_ENV] = path
        yield
    finally:
        if previous is None:
            os.environ.pop(CHANGED_FILES_ENV, None)
        else:
            os.environ[CHANGED_FILES_ENV] = previous
        Path(path).unlink(missing_ok=True)


@contextlib.contextmanager
def full_scan_scope():
    """Base comparisons must scan every source file, independent of the PR's changed-file list."""
    previous = os.environ.pop(CHANGED_FILES_ENV, None)
    try:
        yield
    finally:
        if previous is not None:
            os.environ[CHANGED_FILES_ENV] = previous


def sweep_dead_holders(prefix: str) -> int:
    """ci_scratch.sweep (one sweep for every holder of this kind), with its worktree prune."""
    return ci_scratch.sweep(prefix)


def _try_reuse_base_strings(repo: Path, base: str, base_webviews: Path) -> bool:
    """Copy merge's generated/strings.json when neither gen-strings.mjs nor any *.xcstrings changed from BASE."""
    src = repo / "webviews" / "generated" / "strings.json"
    if src.is_file() and not src.is_symlink():
        try:
            diff = subprocess.run(
                [
                    "git", "-C", str(repo), "diff", "--quiet", base, "HEAD", "--",
                    "webviews/scripts/pages/gen-strings.mjs", "*.xcstrings",
                ],
                capture_output=True,
                timeout=10,
                check=False,
            )
            dirty = subprocess.run(
                [
                    "git", "-C", str(repo), "status", "--porcelain", "--",
                    "webviews/scripts/pages/gen-strings.mjs", "*.xcstrings",
                ],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            if diff.returncode == 0 and dirty.returncode == 0 and not dirty.stdout.strip():
                dst = base_webviews / "generated" / "strings.json"
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, dst)
                return True
        except (OSError, subprocess.SubprocessError):
            pass
    return False


def _seed_base_strings(repo: Path, base: str, base_webviews: Path) -> None:
    """Reuse merge's generated/strings.json when neither gen-strings.mjs nor any *.xcstrings changed from BASE,
    otherwise run generate_strings() in BASE_WEBVIEWS."""
    if _try_reuse_base_strings(repo, base, base_webviews):
        return
    generate_strings(base_webviews)


def _parallel_rmtree(root: Path) -> None:
    """Remove a worktree directory in parallel (2-level fan-out) to avoid single-threaded unlink stalls."""
    if not root.exists():
        return
    try:
        entries = list(root.iterdir())
    except OSError:
        shutil.rmtree(root, ignore_errors=True)
        return
    items: list[Path] = []
    top_dirs: list[Path] = []
    for entry in entries:
        if entry.is_dir() and not entry.is_symlink():
            try:
                children = list(entry.iterdir())
            except OSError:
                children = []
            if len(children) >= 4:
                items.extend(children)
                top_dirs.append(entry)
            else:
                items.append(entry)
        else:
            items.append(entry)

    def _rm(p: Path) -> None:
        if p.is_dir() and not p.is_symlink():
            shutil.rmtree(p, ignore_errors=True)
        else:
            try:
                p.unlink()
            except OSError:
                pass

    if len(items) >= 8:
        workers = min(8, os.cpu_count() or 4, len(items))
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            list(pool.map(_rm, items))
    else:
        for it in items:
            _rm(it)
    for d in top_dirs:
        shutil.rmtree(d, ignore_errors=True)
    shutil.rmtree(root, ignore_errors=True)


class BaseTree:
    """A worktree of BASE, made on first use. Its webviews/node_modules is the merge's only when the two install
    the same thing (web_lint_prepush.shares_deps: package.json, bun.lock, file: dependencies); otherwise it installs
    its own, so a pull request that bumps a dependency is never compared with a base checked on that bump.

    When `set_sparse_webviews(True)` is set (pure webviews/ checks such as check:surface-bypass), checks out only
    `webviews/` (~5.8x fewer files than the full 94k-file repo) and upgrades in-place via `ensure_full()` if a
    non-pure check later needs files outside `webviews/`."""

    def __init__(self, repo: Path, base: str):
        self.repo, self.base, self.path = repo, base, None
        self._sparse_webviews = False
        self._is_sparse = False
        self._strings_seeded = False
        self._lock = threading.Lock()

    def set_sparse_webviews(self, enabled: bool) -> None:
        with self._lock:
            self._sparse_webviews = bool(enabled)

    def _checkout_worktree(self, target: Path, sparse: bool) -> subprocess.CompletedProcess:
        if not sparse:
            return subprocess.run(
                [
                    "git", "-C", str(self.repo),
                    "-c", "checkout.workers=0",
                    "-c", "core.fsync=none",
                    "-c", "gc.auto=0",
                    "-c", "maintenance.auto=false",
                    "worktree", "add", "--quiet", "--detach",
                    str(target), self.base,
                ],
                capture_output=True,
                text=True,
            )
        made = subprocess.run(
            [
                "git", "-C", str(self.repo),
                "-c", "checkout.workers=0",
                "-c", "core.fsync=none",
                "-c", "gc.auto=0",
                "-c", "maintenance.auto=false",
                "worktree", "add", "--quiet", "--no-checkout", "--detach",
                str(target), self.base,
            ],
            capture_output=True,
            text=True,
        )
        if made.returncode != 0:
            return made
        sp_init = subprocess.run(
            ["git", "-C", str(target), "-c", "gc.auto=0", "-c", "maintenance.auto=false",
             "sparse-checkout", "init", "--cone"],
            capture_output=True, text=True,
        )
        sp_set = (
            subprocess.run(
                ["git", "-C", str(target), "-c", "checkout.workers=0", "-c", "core.fsync=none",
                 "-c", "gc.auto=0", "-c", "maintenance.auto=false",
                 "sparse-checkout", "set", "webviews"],
                capture_output=True, text=True,
            )
            if sp_init.returncode == 0
            else sp_init
        )
        co = subprocess.run(
            ["git", "-C", str(target), "-c", "checkout.workers=0", "-c", "core.fsync=none",
             "-c", "gc.auto=0", "-c", "maintenance.auto=false",
             "checkout", "--quiet", "HEAD"],
            capture_output=True, text=True,
        )
        if sp_init.returncode == 0 and sp_set.returncode == 0 and co.returncode == 0:
            self._is_sparse = True
            return co
        # Graceful fallback if sparse-checkout is unavailable or fails on this git version/repo.
        self._is_sparse = False
        return co

    def ensure_full(self) -> Path | None:
        with self._lock:
            self._sparse_webviews = False
            if self.path and self._is_sparse:
                dis = subprocess.run(
                    [
                        "git", "-C", str(self.path),
                        "-c", "checkout.workers=0",
                        "-c", "core.fsync=none",
                        "-c", "gc.auto=0",
                        "-c", "maintenance.auto=false",
                        "sparse-checkout", "disable",
                    ],
                    capture_output=True,
                    text=True,
                )
                if dis.returncode != 0:
                    print(f"webviews checks: could not widen sparse base {self.base}: {dis.stderr.strip()}", flush=True)
                    return None
                self._is_sparse = False
                if not self._strings_seeded:
                    _seed_base_strings(self.repo, self.base, self.path / "webviews")
                    self._strings_seeded = True
            return self.path / "webviews" if self.path else None

    def webviews(self) -> Path | None:
        with self._lock:
            if self.path is None:
                ci_scratch.sweep(HOLDER_PREFIX, self.repo)
                holder = ci_scratch.make_holder(HOLDER_PREFIX, self.repo)
                made = self._checkout_worktree(holder / "base", self._sparse_webviews)
                if made.returncode != 0:
                    print(f"webviews checks: could not check out the base {self.base}: {made.stderr.strip()}", flush=True)
                    _parallel_rmtree(holder)
                    subprocess.run(["git", "-C", str(self.repo), "-c", "gc.auto=0", "-c", "maintenance.auto=false",
                                    "worktree", "prune"], capture_output=True)
                    self.path = False
                    return None
                modules = self.repo / "webviews" / "node_modules"
                if modules.is_dir() and shares_deps(self.repo, self.base, "webviews"):
                    (holder / "base" / "webviews" / "node_modules").symlink_to(modules.resolve())
                elif bun_install(holder / "base" / "webviews"):
                    print(f"webviews checks: bun install failed on the base {self.base}", flush=True)
                    _parallel_rmtree(holder)
                    subprocess.run(["git", "-C", str(self.repo), "-c", "gc.auto=0", "-c", "maintenance.auto=false",
                                    "worktree", "prune"], capture_output=True)
                    self.path = False
                    return None
                if self._is_sparse:
                    self._strings_seeded = _try_reuse_base_strings(self.repo, self.base, holder / "base" / "webviews")
                else:
                    _seed_base_strings(self.repo, self.base, holder / "base" / "webviews")
                    self._strings_seeded = True
                self.path = holder / "base"
            return self.path / "webviews" if self.path else None

    def close(self) -> None:
        with self._lock:
            if self.path:
                holder = self.path.parent
                self.path = None
                self._is_sparse = False
                self._strings_seeded = False
                _parallel_rmtree(holder)
                subprocess.run(
                    ["git", "-C", str(self.repo), "-c", "gc.auto=0", "-c", "maintenance.auto=false",
                     "worktree", "prune"],
                    capture_output=True,
                )


_PRISM_WEBVIEWS_AC_SCOPE = "ci-webviews"
_PRISM_WEBVIEWS_AC_SCHEMA = "cmux-webviews-checks/v1"
_PRISM_WEBVIEWS_AC_TTL_S = 604800
_PRISM_CONNECT_TIMEOUT_S = 0.5
_PRISM_IO_TIMEOUT_S = 2.0
_PRISM_MAX_OUTPUT_BYTES = 56000
_PRISM_MAX_BODY_BYTES = 60000
_PRISM_HAS_BATCH_SIZE = 256

_BASE_CACHE_PRISM_SCOPE = "ci-webviews-base"
_BASE_CACHE_SCHEMA = "cmux-webviews-base/v1"
_BASE_CACHE_TTL_S = 86400
_BASE_CACHE_DISK_SUBDIR = "webviews-base-cache"
_BASE_CACHE_DISK_MAX_BYTES = 1024 * 1024
_BASE_CACHE_DISK_MAX_ENTRIES = 512
_BASE_CACHE_ROOT_SENTINEL = "__CMUX_WEBVIEWS_BASE_ROOT__"
_SHA40_RE = re.compile(r"^[0-9a-f]{40}$")

# Pure webviews/ checks that read ONLY files under webviews/ (plus optional CMUX_WEB_LINT_CHANGED_FILES).
# Keying these on HEAD:webviews lets commits/PRs touching Swift/Rust/CI/backend/docs hit prismd cross-commit.
_PRISM_PURE_WEBVIEWS_CHECKS = frozenset({
    "check:effect-cleanup",
    "check:browser-lanes",
    "check:fixed-waits",
    "check:whole-list-rows",
    "check:unbounded-list-maps",
    "check:design-tokens",
    "check:ui-review",
    "check:popup-hover-reveals",
    "check:surface-bypass",
    "check:status-outside-dot",
    "check:refresh-exports",
    "check:stable-ref-reads",
})
_PRISM_TYPECHECK_EXTRA_PATHS = (
    "cmux-tui/crates/acpmux/spec/acpmux-protocol.json",
    "cmux-tui/crates/cmux-github-refs",
    "cmux-tui/Cargo.toml",
    "cmux-tui/Cargo.lock",
    "schemas/settings",
)
_PRISM_BUNDLE_MATRIX_EXTRA_PATHS = (
    "cmux-tui/crates/acpmux/spec/acpmux-protocol.json",
    "scripts/build-webviews-app.sh",
    "scripts/cmux-next/sync-app-runtime.sh",
    "scripts/cmux-next/build-optchat-inspector-web.sh",
    "scripts/cmux-next/build-agent-pane-web.sh",
    "scripts/cmux-next/build-pages-web.sh",
    "scripts/cmux-next/build-agent-activity-web.sh",
)
_PRISM_BUNDLE_MATRIX_CI_SCRIPTS = (
    "scripts/ci/web-bundle-matrix.sh",
    "scripts/ci/web_bundle_typecheck.py",
)
_PRISM_OVERLAY_ROOTS = ("scripts/ci", "tests")


class _PrismUnixConn(http.client.HTTPConnection):
    def __init__(self, sock_path: str, timeout: float = _PRISM_IO_TIMEOUT_S) -> None:
        super().__init__("localhost", timeout=timeout)
        self._sock_path = sock_path

    def connect(self) -> None:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.settimeout(self.timeout)
        s.connect(self._sock_path)
        self.sock = s


def _prism_is_disabled(env: dict[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    if e.get("CMUX_PRISMD_DISABLE", "").strip() == "1":
        return True
    if e.get("CMUX_PRISM_DAEMON", "").strip().lower() in ("0", "off", "false", "no"):
        return True
    if e.get("CMUX_WEBVIEWS_CHECKS_NO_PRISM_CACHE", "").strip().lower() in ("1", "true", "yes"):
        return True
    return False


def _prism_probe_socket(path: str, timeout_s: float = _PRISM_CONNECT_TIMEOUT_S) -> bool:
    if not path or not hasattr(socket, "AF_UNIX"):
        return False
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.settimeout(timeout_s)
    try:
        s.connect(path)
        return True
    except OSError:
        return False
    finally:
        try:
            s.close()
        except OSError:
            pass


def _prism_resolve_socket(env: dict[str, str] | None = None) -> str:
    if not hasattr(socket, "AF_UNIX"):
        return ""
    e = os.environ if env is None else env
    if _prism_is_disabled(e):
        return ""
    # Rule #0 (Yield-If-Set): preserve explicit PRISM_DAEMON_SOCKET, including "".
    if "PRISM_DAEMON_SOCKET" in e:
        explicit = e.get("PRISM_DAEMON_SOCKET", "").strip()
        return explicit if (explicit and _prism_probe_socket(explicit)) else ""
    candidates: list[str] = []
    if e.get("CMUX_PRISMD_SOCKET"):
        candidates.append(e["CMUX_PRISMD_SOCKET"])
    real_home = ""
    if pwd is not None:
        try:
            real_home = pwd.getpwuid(os.getuid()).pw_dir
        except KeyError:
            real_home = ""
    if real_home:
        candidates.append(os.path.join(real_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    env_home = e.get("HOME", "")
    if env_home and env_home != real_home:
        candidates.append(os.path.join(env_home, "Library", "Caches", "cmux-prismd", "prismd.sock"))
    candidates.append("/run/cmux-prismd/prismd.sock")
    for cand in candidates:
        if _prism_probe_socket(cand):
            return cand
    return ""


def _prism_ac_has_batch(
    sock_path: str,
    digests: list[str],
    *,
    scope: str = _PRISM_WEBVIEWS_AC_SCOPE,
) -> set[str] | None:
    if not sock_path or not digests:
        return set()
    prefix = f"{scope}/"
    present: set[str] = set()
    for i in range(0, len(digests), _PRISM_HAS_BATCH_SIZE):
        chunk = digests[i : i + _PRISM_HAS_BATCH_SIZE]
        body = json.dumps({"keys": [prefix + d for d in chunk]}, separators=(",", ":")).encode("utf-8")
        conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
        try:
            conn.request(
                "POST",
                "/v1/ac/has",
                body=body,
                headers={"Content-Type": "application/json", "Content-Length": str(len(body))},
            )
            resp = conn.getresponse()
            raw = resp.read(262144)
            if resp.status != 200:
                return None
            data = json.loads(raw.decode("utf-8"))
            if not isinstance(data, dict) or not isinstance(data.get("present"), list):
                return None
            for k in data["present"]:
                if isinstance(k, str):
                    present.add(k[len(prefix):] if k.startswith(prefix) else k)
        except Exception:  # noqa: BLE001 - fail-open local cache
            return None
        finally:
            try:
                conn.close()
            except Exception:  # noqa: BLE001
                pass
    return present


def _prism_ac_get_raw(
    sock_path: str,
    digest_hex: str,
    *,
    scope: str = _PRISM_WEBVIEWS_AC_SCOPE,
) -> dict | None:
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request("GET", f"/v1/ac/{scope}/{digest_hex}")
        resp = conn.getresponse()
        raw = resp.read(_PRISM_MAX_BODY_BYTES + 16384)
        if resp.status != 200:
            return None
        data = json.loads(raw.decode("utf-8"))
        return data if isinstance(data, dict) else None
    except Exception:  # noqa: BLE001 - fail-open local cache
        return None
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def _prism_ac_get(sock_path: str, digest_hex: str) -> dict | None:
    data = _prism_ac_get_raw(sock_path, digest_hex, scope=_PRISM_WEBVIEWS_AC_SCOPE)
    if not isinstance(data, dict):
        return None
    if data.get("schema") != _PRISM_WEBVIEWS_AC_SCHEMA or data.get("ok") is not True:
        return None
    if not isinstance(data.get("output"), str):
        return None
    return data


def _prism_ac_put(
    sock_path: str,
    digest_hex: str,
    payload: dict,
    *,
    scope: str = _PRISM_WEBVIEWS_AC_SCOPE,
    ttl_s: int = _PRISM_WEBVIEWS_AC_TTL_S,
) -> bool:
    try:
        body = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    except (TypeError, ValueError):
        return False
    if len(body) > _PRISM_MAX_BODY_BYTES:
        return False
    conn = _PrismUnixConn(sock_path, timeout=_PRISM_IO_TIMEOUT_S)
    try:
        conn.request(
            "PUT",
            f"/v1/ac/{scope}/{digest_hex}",
            body=body,
            headers={
                "Content-Type": "application/json",
                "Content-Length": str(len(body)),
                "X-Prism-TTL-Seconds": str(ttl_s),
            },
        )
        resp = conn.getresponse()
        resp.read(4096)
        return 200 <= resp.status < 300
    except Exception:  # noqa: BLE001 - fail-open local cache
        return False
    finally:
        try:
            conn.close()
        except Exception:  # noqa: BLE001
            pass


def _base_cache_enabled(env: dict[str, str] | None = None) -> bool:
    e = os.environ if env is None else env
    raw = e.get("CMUX_WEBVIEWS_BASE_CACHE", "1").strip().lower()
    return raw not in ("0", "false", "off", "no")


def _base_cache_disk_dir(env: dict[str, str] | None = None, *, create: bool = False) -> Path | None:
    e = os.environ if env is None else env
    explicit = e.get("CMUX_WEBVIEWS_BASE_CACHE_DIR", "").strip()
    if explicit:
        cache_dir = Path(explicit)
    else:
        shared = e.get("CMUX_CI_SHARED_CACHE_DIR", "").strip()
        if not shared:
            return None
        shared_path = Path(shared)
        if shared_path.is_symlink() or not shared_path.is_dir():
            return None
        cache_dir = shared_path / _BASE_CACHE_DISK_SUBDIR
    if cache_dir.is_symlink():
        return None
    if create:
        try:
            cache_dir.mkdir(parents=True, exist_ok=True)
        except OSError:
            return None
    if not cache_dir.is_dir() or cache_dir.is_symlink():
        return None
    if not os.access(str(cache_dir), os.R_OK | (os.W_OK if create else 0)):
        return None
    return cache_dir


def _validate_base_cache_doc(doc: object) -> dict | None:
    if not isinstance(doc, dict):
        return None
    if doc.get("schema") != _BASE_CACHE_SCHEMA:
        return None
    missing = doc.get("missing_script")
    if not isinstance(missing, bool):
        return None
    if missing:
        return {"schema": _BASE_CACHE_SCHEMA, "missing_script": True, "code": 0, "output": ""}
    code = doc.get("code")
    out = doc.get("output")
    if not isinstance(code, int) or isinstance(code, bool) or not isinstance(out, str):
        return None
    if code < 0 or code == 124 or code >= 128:
        return None
    return {"schema": _BASE_CACHE_SCHEMA, "missing_script": False, "code": code, "output": out}


def _base_cache_disk_get(cache_dir: Path | None, key: str) -> dict | None:
    if cache_dir is None:
        return None
    entry = cache_dir / f"{key}.json"
    try:
        if entry.is_symlink() or not entry.is_file():
            return None
        st = entry.stat()
        if st.st_size > _BASE_CACHE_DISK_MAX_BYTES:
            return None
        raw = entry.read_bytes()
        return _validate_base_cache_doc(json.loads(raw.decode("utf-8")))
    except (OSError, ValueError):
        return None


def _base_cache_disk_put(cache_dir: Path | None, key: str, doc: dict) -> bool:
    if cache_dir is None:
        return False
    try:
        body = json.dumps(doc, separators=(",", ":")).encode("utf-8")
    except (TypeError, ValueError):
        return False
    if len(body) > _BASE_CACHE_DISK_MAX_BYTES:
        return False
    final = cache_dir / f"{key}.json"
    tmp = cache_dir / f".{key}.{os.getpid()}.{threading.get_ident()}.tmp"
    try:
        tmp.write_bytes(body)
        os.replace(tmp, final)
    except OSError:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        return False
    try:
        entries = []
        with os.scandir(cache_dir) as it:
            for e in it:
                if e.name.endswith(".json") and e.is_file(follow_symlinks=False):
                    try:
                        entries.append((e.stat(follow_symlinks=False).st_mtime, e.path))
                    except OSError:
                        pass
        if len(entries) > _BASE_CACHE_DISK_MAX_ENTRIES:
            entries.sort()
            for _, victim in entries[: len(entries) - _BASE_CACHE_DISK_MAX_ENTRIES]:
                try:
                    os.unlink(victim)
                except OSError:
                    pass
    except OSError:
        pass
    return True


def _build_base_cache_context(
    repo: Path,
    base_rev: str,
    checks: list[str],
    *,
    no_prism_cache: bool = False,
) -> dict | None:
    """Build sound content-addressed base-replay cache keys (L1 prismd + L2 shared host disk).

    Fail-closed: returns None if disabled, no tier is available, or base_rev does not resolve to a commit.
    """
    if not base_rev or not _base_cache_enabled():
        return None
    sock = "" if no_prism_cache else _prism_resolve_socket()
    disk = _base_cache_disk_dir(create=True)
    if not sock and disk is None:
        return None
    base_sha = _prism_git(repo, "rev-parse", "--verify", f"{base_rev}^{{commit}}")
    if not base_sha or not _SHA40_RE.match(base_sha):
        return None
    base_tree = _prism_git(repo, "rev-parse", "--verify", f"{base_sha}^{{tree}}")
    if not base_tree:
        return None
    try:
        script_sha = hashlib.sha256(Path(__file__).resolve().read_bytes()).hexdigest()
    except OSError:
        return None
    bun_ver = _bun_version()
    plat = [sys.platform, platform.machine(), f"{sys.version_info[0]}.{sys.version_info[1]}"]
    meta = {
        "schema": _BASE_CACHE_SCHEMA,
        "script_sha256": script_sha,
        "bun": bun_ver,
        "platform": plat,
    }
    has_pure = any(c in _PRISM_PURE_WEBVIEWS_CHECKS for c in checks)
    base_webviews_trees = _prism_ls_tree_entries(repo, base_sha, ("webviews",)) if has_pure else None
    commit_keys: dict[str, str] = {}
    scoped_keys: dict[str, str] = {}
    for check in checks:
        commit_keys[check] = hashlib.sha256(
            json.dumps({**meta, "tier": "base-commit", "check": check, "base_tree": base_tree},
                       sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
        if check in _PRISM_PURE_WEBVIEWS_CHECKS and base_webviews_trees:
            scoped_keys[check] = hashlib.sha256(
                json.dumps({**meta, "tier": "base-webviews-scoped", "check": check,
                            "webviews_trees": base_webviews_trees},
                           sort_keys=True, separators=(",", ":")).encode("utf-8")
            ).hexdigest()
    prism_present: set[str] | None = None
    if sock:
        probe = list(dict.fromkeys([*commit_keys.values(), *scoped_keys.values()]))
        prism_present = _prism_ac_has_batch(sock, probe, scope=_BASE_CACHE_PRISM_SCOPE)
    return {
        "base_sha": base_sha,
        "sock": sock,
        "disk": disk,
        "commit_keys": commit_keys,
        "scoped_keys": scoped_keys,
        "prism_present": prism_present,
    }


def _base_cache_lookup(ctx: dict | None, check: str) -> dict | None:
    if ctx is None:
        return None
    sock = ctx["sock"]
    disk = ctx["disk"]
    present = ctx["prism_present"]
    candidates = [ctx["commit_keys"].get(check), ctx["scoped_keys"].get(check)]
    for key in candidates:
        if not key:
            continue
        if sock and (present is None or key in present):
            doc = _validate_base_cache_doc(_prism_ac_get_raw(sock, key, scope=_BASE_CACHE_PRISM_SCOPE))
            if doc is not None:
                return doc
        doc = _base_cache_disk_get(disk, key)
        if doc is not None:
            if sock:
                _prism_ac_put(sock, key, doc, scope=_BASE_CACHE_PRISM_SCOPE, ttl_s=_BASE_CACHE_TTL_S)
            return doc
    return None


def _base_cache_store(
    ctx: dict | None,
    check: str,
    *,
    code: int,
    output: str,
    base_root: str,
    missing_script: bool = False,
) -> None:
    if ctx is None:
        return
    if not missing_script and (code < 0 or code == 124 or code >= 128):
        return
    norm_out = ""
    if not missing_script:
        norm_out = output
        if base_root:
            root_clean = base_root.rstrip("/")
            norm_out = norm_out.replace(root_clean + "/", _BASE_CACHE_ROOT_SENTINEL + "/").replace(
                root_clean, _BASE_CACHE_ROOT_SENTINEL
            )
    doc = {
        "schema": _BASE_CACHE_SCHEMA,
        "missing_script": bool(missing_script),
        "code": 0 if missing_script else int(code),
        "output": norm_out,
    }
    sock = ctx["sock"]
    disk = ctx["disk"]
    for key in (ctx["commit_keys"].get(check), ctx["scoped_keys"].get(check)):
        if not key:
            continue
        if sock and len(norm_out.encode("utf-8", errors="replace")) <= _PRISM_MAX_OUTPUT_BYTES:
            _prism_ac_put(sock, key, doc, scope=_BASE_CACHE_PRISM_SCOPE, ttl_s=_BASE_CACHE_TTL_S)
        _base_cache_disk_put(disk, key, doc)


def _prism_git(repo: Path, *args: str) -> str | None:
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), *args],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


def _prism_is_overlay_rel(rel: str) -> bool:
    for root in _PRISM_OVERLAY_ROOTS:
        prefix = root.rstrip("/") + "/"
        if rel == root or rel.startswith(prefix):
            return True
    return False


def _prism_repo_is_clean(repo: Path, pathspecs: tuple[str, ...] = (), *, allow_overlay: bool = True) -> bool:
    """True when no dirty/untracked path exists (optionally permitting ci-stable overlays under scripts/ci & tests)."""
    args = ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=normal"]
    if pathspecs:
        args.extend(["--", *pathspecs])
    try:
        proc = subprocess.run(args, capture_output=True, timeout=10, check=False)
    except (OSError, subprocess.SubprocessError):
        return False
    if proc.returncode != 0:
        return False
    tokens = proc.stdout.split(b"\0")
    idx = 0
    while idx < len(tokens):
        rec = tokens[idx]
        idx += 1
        if not rec:
            continue
        if len(rec) < 4 or rec[2:3] != b" ":
            return False
        code = rec[:2].decode("ascii", "replace")
        rel = os.fsdecode(rec[3:])
        if not (allow_overlay and _prism_is_overlay_rel(rel)):
            return False
        if code[0] in ("R", "C") or code[1] in ("R", "C"):
            if idx >= len(tokens) or not tokens[idx]:
                return False
            orig = os.fsdecode(tokens[idx])
            idx += 1
            if not (allow_overlay and _prism_is_overlay_rel(orig)):
                return False
    return True


def _prism_file_sha256(path: Path) -> str:
    if path.is_symlink():
        return ""
    if not path.exists():
        return "absent"
    if not path.is_file():
        return ""
    try:
        return hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError:
        return ""


def _prism_overlay_digest(repo: Path) -> str:
    """Hash modified/untracked/deleted files under ci-stable overlay roots (`scripts/ci`, `tests`)."""
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "status", "--porcelain", "-z", "--untracked-files=all", "--", *_PRISM_OVERLAY_ROOTS],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    if proc.returncode != 0:
        return ""
    raw_set: set[str] = set()
    del_set: set[str] = set()
    tokens = proc.stdout.split(b"\0")
    idx = 0
    while idx < len(tokens):
        rec = tokens[idx]
        idx += 1
        if not rec:
            continue
        if len(rec) < 4 or rec[2:3] != b" ":
            return ""
        code = rec[:2].decode("ascii", "replace")
        rel = os.fsdecode(rec[3:])
        if code[0] in ("R", "C") or code[1] in ("R", "C"):
            if idx >= len(tokens) or not tokens[idx]:
                return ""
            orig = os.fsdecode(tokens[idx])
            idx += 1
            if code[0] == "R" or code[1] == "R":
                del_set.add(orig)
        if code == "??":
            if "__pycache__" in rel.rstrip("/").split("/") or rel.endswith((".pyc", ".pyo")):
                continue
            raw_set.add(rel)
        elif "D" in code:
            del_set.add(rel)
        else:
            raw_set.add(rel)
    h = hashlib.sha256()
    for rel in sorted(raw_set):
        p = repo / rel
        if p.is_symlink():
            return ""
        if p.is_file():
            try:
                dig = hashlib.sha256(p.read_bytes()).hexdigest()
            except OSError:
                return ""
            h.update(rel.encode("utf-8") + b"\0" + dig.encode("ascii") + b"\n")
    for rel in sorted(del_set):
        h.update(rel.encode("utf-8") + b"\0deleted\n")
    return h.hexdigest()


def _prism_ls_tree_entries(repo: Path, ref: str, pathspecs: tuple[str, ...]) -> list[list[str]] | None:
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "ls-tree", "-z", ref, "--", *pathspecs],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    entries: list[list[str]] = []
    for rec in proc.stdout.split(b"\0"):
        if not rec:
            continue
        tab = rec.find(b"\t")
        if tab <= 0:
            return None
        meta = rec[:tab].decode("utf-8", errors="replace").split()
        if len(meta) < 3:
            return None
        rel = os.fsdecode(rec[tab + 1:])
        entries.append([rel, meta[0], meta[2]])
    entries.sort()
    return entries


def _prism_xcstrings_stage(repo: Path) -> list[list[str]] | None:
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), "ls-files", "--stage", "-z", "--", "*.xcstrings"],
            capture_output=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return None
    if proc.returncode != 0:
        return None
    entries: list[list[str]] = []
    for rec in proc.stdout.split(b"\0"):
        if not rec:
            continue
        tab = rec.find(b"\t")
        if tab <= 0:
            return None
        meta = rec[:tab].decode("utf-8", errors="replace").split()
        if len(meta) < 3:
            return None
        rel = os.fsdecode(rec[tab + 1:])
        entries.append([rel, meta[0], meta[1]])
    entries.sort()
    return entries


def _prism_changed_scope_digest(env: dict[str, str] | None = None) -> str:
    e = os.environ if env is None else env
    changed_path = e.get(CHANGED_FILES_ENV, "").strip()
    if not changed_path:
        return "full-scan"
    try:
        lines = sorted({ln.strip() for ln in Path(changed_path).read_text(encoding="utf-8").splitlines() if ln.strip()})
    except OSError:
        return ""
    webviews_lines = [ln for ln in lines if ln == "webviews" or ln.startswith("webviews/")]
    return "scoped:" + hashlib.sha256("\n".join(webviews_lines).encode("utf-8")).hexdigest()


def _prism_build_head_cache_keys(
    repo: Path,
    webviews: Path,
    checks: list[str],
    *,
    fixit: bool = True,
    overlay_digest: str = "",
    overlay_digest_fn: Callable[[], str] | None = None,
) -> dict[str, str]:
    """Compute sound content-addressed prismd AC keys for clean-tree webviews HEAD checks."""
    head_tree = _prism_git(repo, "rev-parse", "--verify", "HEAD^{tree}")
    if not head_tree:
        return {}
    changed_digest = _prism_changed_scope_digest()
    if not changed_digest:
        return {}
    try:
        script_sha = hashlib.sha256(Path(__file__).resolve().read_bytes()).hexdigest()
    except OSError:
        return {}
    webviews_trees = _prism_ls_tree_entries(repo, "HEAD", ("webviews",))
    if not webviews_trees:
        return {}

    bun_ver = _bun_version()
    base_meta = {
        "schema": _PRISM_WEBVIEWS_AC_SCHEMA,
        "script_sha256": script_sha,
        "bun": bun_ver,
        "platform": sys.platform,
        "arch": platform.machine(),
        "fixit": bool(fixit),
        "changed_scope": changed_digest,
    }

    need_xcstrings = "typecheck" in checks or "check:bundle-matrix" in checks
    shared_xcstrings = _prism_xcstrings_stage(repo) if need_xcstrings else None
    gen_strings_sha: str | None = None
    if need_xcstrings:
        gen_strings = webviews / "generated" / "strings.json"
        if gen_strings.is_file():
            try:
                gen_strings_sha = hashlib.sha256(gen_strings.read_bytes()).hexdigest()
            except OSError:
                gen_strings_sha = None
        else:
            gen_strings_sha = "absent"

    typecheck_extra = (
        _prism_ls_tree_entries(repo, "HEAD", ("webviews", *_PRISM_TYPECHECK_EXTRA_PATHS))
        if "typecheck" in checks
        else None
    )
    bundle_matrix_extra = None
    bundle_matrix_ci_shas: list[list[str]] | None = None
    if "check:bundle-matrix" in checks:
        bundle_matrix_extra = _prism_ls_tree_entries(repo, "HEAD", ("webviews", *_PRISM_BUNDLE_MATRIX_EXTRA_PATHS))
        ci_shas: list[list[str]] = []
        for rel in _PRISM_BUNDLE_MATRIX_CI_SCRIPTS:
            sha = _prism_file_sha256(repo / rel)
            if not sha:
                ci_shas = []
                break
            ci_shas.append([rel, sha])
        if len(ci_shas) == len(_PRISM_BUNDLE_MATRIX_CI_SCRIPTS):
            bundle_matrix_ci_shas = ci_shas

    resolved_overlay: list[str | None] = [overlay_digest if overlay_digest else None]

    def _need_overlay() -> str:
        if resolved_overlay[0] is None:
            resolved_overlay[0] = overlay_digest_fn() if overlay_digest_fn is not None else ""
        return resolved_overlay[0]

    keys: dict[str, str] = {}
    for check in checks:
        if check in _PRISM_PURE_WEBVIEWS_CHECKS:
            key_doc = {**base_meta, "tier": "webviews-scoped", "check": check, "webviews_trees": webviews_trees}
        elif check == "typecheck":
            if typecheck_extra is None or shared_xcstrings is None or gen_strings_sha is None:
                ov = _need_overlay()
                if not ov:
                    continue
                key_doc = {
                    **base_meta,
                    "tier": "repo-tree",
                    "check": check,
                    "head_tree": head_tree,
                    "overlay_digest": ov,
                }
            else:
                key_doc = {
                    **base_meta,
                    "tier": "typecheck-scoped",
                    "check": check,
                    "trees": typecheck_extra,
                    "xcstrings": shared_xcstrings,
                    "generated_strings_sha": gen_strings_sha,
                }
        elif check == "check:bundle-matrix":
            if (
                bundle_matrix_extra is None
                or shared_xcstrings is None
                or gen_strings_sha is None
                or bundle_matrix_ci_shas is None
            ):
                ov = _need_overlay()
                if not ov:
                    continue
                key_doc = {
                    **base_meta,
                    "tier": "repo-tree",
                    "check": check,
                    "head_tree": head_tree,
                    "overlay_digest": ov,
                }
            else:
                key_doc = {
                    **base_meta,
                    "tier": "bundle-matrix-scoped",
                    "check": check,
                    "trees": bundle_matrix_extra,
                    "xcstrings": shared_xcstrings,
                    "generated_strings_sha": gen_strings_sha,
                    "ci_scripts": bundle_matrix_ci_shas,
                }
        else:
            ov = _need_overlay()
            if not ov:
                continue
            key_doc = {
                **base_meta,
                "tier": "repo-tree",
                "check": check,
                "head_tree": head_tree,
                "overlay_digest": ov,
            }
        keys[check] = hashlib.sha256(
            json.dumps(key_doc, sort_keys=True, separators=(",", ":")).encode("utf-8")
        ).hexdigest()
    return keys

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--base", default="", help="the base sha (or ref) to compare with; none charges every red")
    parser.add_argument("--repo", type=Path, default=Path.cwd())
    parser.add_argument("--no-install", action="store_true", help="webviews' node_modules is already installed")
    parser.add_argument("--install-only", action="store_true",
                        help="install and verify webviews' node_modules under the shared lock, then exit")
    parser.add_argument("--only", action="append", default=[], metavar="CHECK", help="run only this check (repeat)")
    parser.add_argument("--skip", action="append", default=[], metavar="CHECK", help="leave this check out (repeat)")
    parser.add_argument("--advisory-out", type=Path, default=None,
                        help="the nightly: lint-class reds go to this JSON report and never fail the run")
    parser.add_argument("--no-prism-cache", action="store_true",
                        help="disable fail-open local prismd Action Cache lookup/write for clean-tree webviews checks")
    args = parser.parse_args(argv)
    unknown = sorted(set(args.only + args.skip) - set(CHECKS))
    if unknown:
        parser.error(f"not in CHECKS: {', '.join(unknown)}")
    checks = [c for c in CHECKS if (not args.only or c in args.only) and c not in args.skip]
    if args.advisory_out is not None and "check:bundle-matrix" not in args.only:
        # The nightly builds every bundle in its next step; the matrix is for the pull request and the push.
        checks = [c for c in checks if c != "check:bundle-matrix"]
    if args.advisory_out is not None:
        # The nightly runs only the checks that block it. A lint-class check is PR-time: the fast gates run it on
        # every pull request and ci-web on every push, so on the nightly it only repeated them and flooded the run's
        # annotations (run 47727630581: UI review hand-set-role, narration, mixed-row-weight). Leo, 2026-12-06,
        # flagged that run and asked why every check runs on every build.
        checks = [c for c in checks if CHECK_CLASSES[c][0] != "lint" or c in args.only]
    repo = args.repo.resolve()
    webviews = repo / "webviews"
    if args.install_only:
        if bun_install(webviews) != 0:
            safe_print("webviews checks: bun install --frozen-lockfile failed", flush=True)
            return 1
        return 0
    if not args.no_install and bun_install(webviews) != 0:
        safe_print("webviews checks: bun install --frozen-lockfile failed", flush=True)
        return 1
    base = BaseTree(repo, args.base) if args.base else None
    failed = []
    infra: list[str] = []  # killed twice (crash_retried()): infra reds, not findings
    shown: dict[str, list[str]] = {}  # a failed check's findings, for --advisory-out
    try:
        scope = changed_files_scope(repo, args.base)
        scope.__enter__()
        scope_active = True
        # The checks are independent reads of the one installed tree: run them side by side (the serial sum was
        # 280 s of 35 checks on 2026-11-28, the longest 63 s), then judge them in CHECKS order so the output and
        # the base comparison read as before. WEBVIEWS_CHECKS_JOBS=1 restores the serial order.
        prism_sock = ""
        prism_head_sha = ""
        prism_overlay_digest: str | None = None
        prism_bundle_ci_shas: list[tuple[str, str]] = []
        prism_keys: dict[str, str] = {}
        prism_cached_results: dict[str, tuple[int, str]] = {}
        prism_clean_scope: tuple[str, ...] = ("webviews",) if (checks and all(c in _PRISM_PURE_WEBVIEWS_CHECKS for c in checks)) else ()
        if not args.no_prism_cache and webviews.is_dir():
            prism_sock = _prism_resolve_socket()
            if prism_sock and _prism_repo_is_clean(repo, prism_clean_scope):
                prism_head_sha = _prism_git(repo, "rev-parse", "--verify", "HEAD") or ""
                if prism_head_sha:
                    def _lazy_overlay() -> str:
                        nonlocal prism_overlay_digest
                        if prism_overlay_digest is None:
                            prism_overlay_digest = _prism_overlay_digest(repo)
                        return prism_overlay_digest

                    if "check:bundle-matrix" in checks:
                        prism_bundle_ci_shas = [(rel, _prism_file_sha256(repo / rel)) for rel in _PRISM_BUNDLE_MATRIX_CI_SCRIPTS]
                    prism_keys = _prism_build_head_cache_keys(
                        repo, webviews, checks, fixit=True, overlay_digest_fn=_lazy_overlay
                    )
                    if prism_keys:
                        present = _prism_ac_has_batch(prism_sock, list(dict.fromkeys(prism_keys.values())))
                        for check in checks:
                            ck = prism_keys.get(check)
                            if ck and (present is None or ck in present):
                                cached_doc = _prism_ac_get(prism_sock, ck)
                                if cached_doc is not None:
                                    prism_cached_results[check] = (0, cached_doc["output"])

        jobs = max(1, int(os.environ.get("WEBVIEWS_CHECKS_JOBS") or min(usable_cpus(), 6)))
        pool = concurrent.futures.ThreadPoolExecutor(max_workers=jobs)
        base_pool: concurrent.futures.ThreadPoolExecutor | None = None
        base_prep_pool: concurrent.futures.ThreadPoolExecutor | None = None
        base_ready_future: concurrent.futures.Future | None = None
        early_base_futures: dict[str, concurrent.futures.Future] = {}
        base_cache_ctx: dict | None = None
        base_cache_init = False
        base_cache_hits: dict[str, dict] = {}
        uncached_checks = [c for c in checks if c not in prism_cached_results]
        futures = {check: pool.submit(run_check, webviews, check, True) for check in submit_order(uncached_checks)}

        def _ensure_base_cache() -> dict | None:
            nonlocal base_cache_ctx, base_cache_init
            if not base_cache_init:
                base_cache_init = True
                if base is not None:
                    base_cache_ctx = _build_base_cache_context(
                        repo, args.base, checks, no_prism_cache=args.no_prism_cache
                    )
            return base_cache_ctx

        def _lookup_base_hit(check: str) -> dict | None:
            if check in base_cache_hits:
                return base_cache_hits[check]
            hit = _base_cache_lookup(_ensure_base_cache(), check)
            if hit is not None:
                base_cache_hits[check] = hit
            return hit

        def _base_has_script(base_wv: Path, check: str) -> bool:
            script = NEW_CHECK_SCRIPTS.get(check)
            if script and not (base_wv / script).is_file():
                return False
            if check == "check:refresh-exports" and not (base_wv / "scripts/check-refresh-exports.mjs").is_file():
                return False
            return True

        def _prepare_base_full_scan() -> Path | None:
            _SUBPROCESS_ENV_DROP.keys = (CHANGED_FILES_ENV,)
            try:
                return base.webviews() if base is not None else None
            finally:
                _SUBPROCESS_ENV_DROP.keys = None

        def _run_base_when_ready(check: str) -> tuple[int, str] | None:
            assert base_ready_future is not None
            base_wv = base_ready_future.result()
            if base_wv is None:
                return None
            if check not in _PRISM_PURE_WEBVIEWS_CHECKS and base is not None and hasattr(base, "ensure_full"):
                base_wv = base.ensure_full()
                if base_wv is None:
                    return None
            if not _base_has_script(base_wv, check):
                return None
            _SUBPROCESS_ENV_DROP.keys = (CHANGED_FILES_ENV,)
            try:
                return run_check(base_wv, check)
            finally:
                _SUBPROCESS_ENV_DROP.keys = None

        # A killed check runs again after the rest are done (crash_retried()), so its second run has the memory
        # the others held; killed again, it is an infra red named as one, never compared as findings.
        # Non-killed failing checks first check the fail-closed base-replay verdict cache (skipping BaseTree
        # checkout completely on hit), else start base worktree setup + base comparison as soon as they fail
        # (overlapping with long checks like check:bundle-matrix), using thread-local env drops so merge checks stay scoped.
        done: dict[str, tuple[int, str]] = dict(prism_cached_results)
        if jobs > 1 and base is not None:
            future_to_check = {fut: check for check, fut in futures.items()}
            for fut in concurrent.futures.as_completed(future_to_check):
                check = future_to_check[fut]
                orig_code, orig_output = fut.result()
                done[check] = (orig_code, orig_output)
                if orig_code != 0 and not _is_stopped_check(check, orig_code, orig_output):
                    if _lookup_base_hit(check) is not None:
                        continue
                    if base_prep_pool is None:
                        if check in _PRISM_PURE_WEBVIEWS_CHECKS and hasattr(base, "set_sparse_webviews"):
                            base.set_sparse_webviews(True)
                        base_prep_pool = concurrent.futures.ThreadPoolExecutor(max_workers=1)
                        base_ready_future = base_prep_pool.submit(_prepare_base_full_scan)
                    if base_pool is None:
                        base_pool = concurrent.futures.ThreadPoolExecutor(max_workers=jobs)
                    early_base_futures[check] = base_pool.submit(_run_base_when_ready, check)
        else:
            for check in uncached_checks:
                done[check] = futures[check].result()
        pool.shutdown(wait=True)
        merge_judged: dict[str, tuple[int, str, bool, str]] = {}
        need_base: list[str] = []
        for check in checks:
            orig_code, orig_output = done[check]
            if check in prism_cached_results:
                merge_judged[check] = (0, orig_output, False, "")
                continue
            code, output, killed = crash_retried(webviews, check, orig_code, orig_output, True)
            retry_output = output if (code and output is not orig_output) else ""
            merge_judged[check] = (code, output, killed, retry_output)
            if not killed and code != 0 and base is not None:
                need_base.append(check)
        if prism_sock and prism_keys and prism_head_sha:
            to_put = [
                (prism_keys[check], merge_judged[check][1])
                for check in uncached_checks
                if check in prism_keys
                and merge_judged[check][0] == 0
                and not merge_judged[check][2]
                and len(merge_judged[check][1].encode("utf-8", errors="replace")) <= _PRISM_MAX_OUTPUT_BYTES
            ]
            overlay_ok = (
                (_prism_overlay_digest(repo) == prism_overlay_digest)
                if prism_overlay_digest is not None
                else all(_prism_file_sha256(repo / rel) == sha for rel, sha in prism_bundle_ci_shas)
            )
            if (
                to_put
                and _prism_repo_is_clean(repo, prism_clean_scope)
                and _prism_git(repo, "rev-parse", "--verify", "HEAD") == prism_head_sha
                and overlay_ok
            ):
                for ck, out_text in to_put:
                    _prism_ac_put(
                        prism_sock,
                        ck,
                        {"schema": _PRISM_WEBVIEWS_AC_SCHEMA, "ok": True, "output": out_text},
                    )
        # Resolve any remaining failing checks from the base-replay verdict cache before materializing BaseTree.
        if base is not None and need_base:
            for check in need_base:
                if check not in early_base_futures:
                    _lookup_base_hit(check)
        need_base_uncached = [check for check in need_base if check not in base_cache_hits]
        # Run any remaining failing check's base comparison side by side too (same pool width and submit_order),
        # then report and judge in CHECKS order so output, annotations and verdicts match serial execution byte-for-byte.
        if base_ready_future is not None:
            base_webviews = base_ready_future.result()
        else:
            if base is not None and need_base_uncached:
                if all(c in _PRISM_PURE_WEBVIEWS_CHECKS for c in need_base_uncached) and hasattr(base, "set_sparse_webviews"):
                    base.set_sparse_webviews(True)
                base_webviews = base.webviews()
            else:
                base_webviews = None
        if (
            base_webviews is not None
            and base is not None
            and any(c not in _PRISM_PURE_WEBVIEWS_CHECKS for c in need_base_uncached)
            and hasattr(base, "ensure_full")
        ):
            base_webviews = base.ensure_full()
        base_done: dict[str, tuple[int, str]] = {}
        if base_webviews is not None:
            remaining_base = [
                check for check in need_base_uncached
                if check not in early_base_futures and _base_has_script(base_webviews, check)
            ]
            if remaining_base:
                with full_scan_scope():
                    if len(remaining_base) > 1 and jobs > 1:
                        if base_pool is None:
                            base_pool = concurrent.futures.ThreadPoolExecutor(max_workers=min(jobs, len(remaining_base)))
                        rem_futures = {c: base_pool.submit(run_check, base_webviews, c) for c in submit_order(remaining_base)}
                        for c in remaining_base:
                            base_done[c] = rem_futures[c].result()
                    else:
                        for c in submit_order(remaining_base):
                            base_done[c] = run_check(base_webviews, c)
            for c in need_base_uncached:
                if c in early_base_futures:
                    res = early_base_futures[c].result()
                    if res is not None:
                        base_done[c] = res
        if base_pool is not None:
            base_pool.shutdown(wait=True)
            base_pool = None
        if base_prep_pool is not None:
            base_prep_pool.shutdown(wait=True)
            base_prep_pool = None
        for check in checks:
            orig_code, orig_output = done[check]
            code, output, killed, retry_output = merge_judged[check]
            safe_print(orig_output, end="", flush=True)
            if retry_output:
                safe_print(retry_output, end="", flush=True)
            if killed:
                note = lint_module().crash_note(f"webviews {check} (on {'the merge' if base else 'this commit'})")
                safe_print(f"::error title=webviews {check} (infra)::{note}", flush=True)
                infra.append(check)
                failed.append(check)
                continue
            if code == 0:
                continue
            cached_base_doc = base_cache_hits.get(check)
            if cached_base_doc is None and base_webviews is None:  # a push, or no base to compare with: the red is charged here
                failed.append(check)
                shown[check] = [line for _, line in findings(output, str(repo))]
                continue
            # A new ratchet is intentionally introduced in the same PR as its baseline and
            # package script. Until that PR lands, the merge parent cannot run this check; do not
            # charge the transition PR for the base's missing command. Later PRs see the script on
            # the base and are compared normally.
            if cached_base_doc is not None:
                if cached_base_doc["missing_script"]:
                    if check == "check:refresh-exports":
                        _mark_excused("check:refresh-exports:new-script-transition")
                        safe_print("webviews checks: check:refresh-exports is new; base has no command, so this transition is not charged", flush=True)
                    else:
                        _mark_excused(f"{check}:new-script-transition")
                        safe_print(f"webviews checks: {check} is new; base has no command, so this transition is not charged", flush=True)
                    continue
                base_code = cached_base_doc["code"]
                base_output = cached_base_doc["output"]
                base_root_for_cmp = _BASE_CACHE_ROOT_SENTINEL
            else:
                assert base_webviews is not None
                script = NEW_CHECK_SCRIPTS.get(check)
                if script and not (base_webviews / script).is_file():
                    _base_cache_store(base_cache_ctx, check, code=0, output="", base_root="", missing_script=True)
                    _mark_excused(f"{check}:new-script-transition")
                    safe_print(f"webviews checks: {check} is new; base has no command, so this transition is not charged", flush=True)
                    continue
                if check == "check:refresh-exports" and not (base_webviews / "scripts/check-refresh-exports.mjs").is_file():
                    _base_cache_store(base_cache_ctx, check, code=0, output="", base_root="", missing_script=True)
                    _mark_excused("check:refresh-exports:new-script-transition")
                    safe_print("webviews checks: check:refresh-exports is new; base has no command, so this transition is not charged", flush=True)
                    continue
                base_code, base_output = base_done[check]
                base_code, base_output, base_killed = crash_retried(base_webviews, check, base_code, base_output)
                if base_killed:
                    note = lint_module().crash_note(f"webviews {check} (on the base {args.base[:12]})")
                    safe_print(f"::error title=webviews {check} (infra)::{note}", flush=True)
                    infra.append(check)
                    failed.append(check)
                    continue
                base_root_for_cmp = str(base_webviews.parent)
                _base_cache_store(
                    base_cache_ctx, check, code=base_code, output=base_output, base_root=base_root_for_cmp
                )
            new, old = (compare(output, base_output, str(repo), base_root_for_cmp) if base_code != 0
                        else ([shown for _, shown in findings(output, str(repo))], []))
            if not new and not old:
                new = [f"{check} failed (exit {code}) and printed no finding to compare with the base"]
            if old:
                safe_print(f"::warning title=webviews {check} (base)::{len(old)} error(s) the base {args.base[:12]} "
                           "has too; not this change's", flush=True)
                for line in old:
                    safe_print(f"  base: {line}", flush=True)
            if not new:
                _mark_excused(f"{check}:base-excused")
                safe_print(f"webviews checks: {check} fails on the base {args.base[:12]} too and this adds nothing to it",
                           flush=True)
                continue
            if check == "typecheck" and (dropped := optional_only(new)):
                _mark_excused(f"{check}:optional-only")
                safe_print(f"webviews checks: typecheck adds errors only in optional units ({', '.join(dropped)}); "
                           "they are left out of this pull request's build and need a follow-up", flush=True)
                for line in new:
                    safe_print(f"  optional: {line}", flush=True)
                continue
            failed.append(check)
            shown[check] = new
            advisory = args.advisory_out is not None and advisory_class(check, new)
            safe_print(f"webviews checks: {check} adds, over the base {args.base[:12]}:", flush=True)
            for line in new:
                safe_print(f"  {line}", flush=True)
                safe_print(f"::{'warning' if advisory else 'error'} title=webviews {check}::{line}", flush=True)
    finally:
        if 'scope_active' in locals() and scope_active:
            scope.__exit__(None, None, None)
        pool.shutdown(wait=True, cancel_futures=True)
        if base_pool is not None:
            base_pool.shutdown(wait=True, cancel_futures=True)
        if "base_prep_pool" in locals() and base_prep_pool is not None:
            base_prep_pool.shutdown(wait=True, cancel_futures=True)
        if base:
            base.close()
    where = "the pull request merged with its base" if args.base else "this commit"
    advisory = ([c for c in failed if advisory_class(c, shown.get(c, []))] if args.advisory_out is not None else [])
    for check in failed:
        if check in infra:
            safe_print(f"::error title=webviews {check} (infra)::{check} was killed twice on {where}; an infra error, "
                       "not a finding of this change")
        elif check in advisory:
            kind = "lint-class" if CHECK_CLASSES[check][0] == "lint" else "only in files the app never ships"
            safe_print(f"::warning title=webviews {check} (fix forward)::{check} fails on {where}; {kind}, so it is "
                       "reported and never fails the nightly")
        else:
            safe_print(f"::error title=webviews {check}::{check} fails on {where}")
    if args.advisory_out is not None:
        report = {"failed": [{"check": c, "findings": shown.get(c, [])[:ADVISORY_EXCERPT]} for c in advisory]}
        args.advisory_out.parent.mkdir(parents=True, exist_ok=True)
        args.advisory_out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    if prism_cached_results:
        safe_print(f"webviews checks: {len(prism_cached_results)}/{len(checks)} cached (prismd)", flush=True)
    cached_base_used = sum(1 for c in need_base if c in base_cache_hits)
    if cached_base_used:
        safe_print(
            f"webviews checks: {cached_base_used}/{len(need_base)} base comparison(s) cached (base-cache)",
            flush=True,
        )
    safe_print(f"webviews checks: {', '.join(failed) + ' failed' if failed else 'all passed'}", flush=True)
    if failed and not any(c not in advisory for c in failed):
        _mark_excused("advisory-only:" + ",".join(failed))
        return 0
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
