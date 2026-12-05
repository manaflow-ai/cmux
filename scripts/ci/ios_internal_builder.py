#!/usr/bin/env python3
"""cmux-next INTERNAL iOS TestFlight builder: trigger decision, build number, runner admission, watch loop.

Design: plans/cmux-next/ios-testflight-builder-DESIGN.md.

  ios_internal_builder.py plan --head SHA [--repo DIR]   decide (GitHub Actions, needs GH_TOKEN)
  ios_internal_builder.py dispatch --sha SHA [--base B]  start the build plan chose (needs GH_TOKEN)
  ios_internal_builder.py twin --sha SHA [--base B]      from INTERNAL's run: start cmux's TestFlight build of it
  ios_internal_builder.py stamp [--project-yml FILE]     print MARKETING_VERSION and the build number
  ios_internal_builder.py admit                          runner job-started hook; exit 1 refuses
  ios_internal_builder.py watch [--loop]                 one health tick on the builder mini
  ios_internal_builder.py status [--json]                print the last tick
"""
from __future__ import annotations
import os as _jd_os, sys as _jd_sys  # noqa: E402
_jd_sys.path.append(_jd_os.path.join(_jd_os.path.dirname(_jd_os.path.abspath(__file__))))
try:  # JOB_END_EPOCH: no rate-limit wait sleeps past the job's deadline
    import job_deadline  # noqa: E402
except ImportError:  # a sparse or one-file checkout without the sibling: the same check, inline
    class job_deadline:  # noqa: N801
        _real = __import__("time").sleep

        @staticmethod
        def sleep(want, what="a GitHub API call", *, reset_at=None, sleep=None, **_kw):
            import time as t
            fn = sleep or t.sleep
            end = int(float(_jd_os.environ.get("JOB_END_EPOCH") or 0))
            if fn is job_deadline._real and end and t.time() + want > end - 90:
                until = t.strftime("%H:%MZ", t.gmtime(reset_at or t.time() + want))
                print(f"::error title=GitHub rate limit::{what}: rate-limited until {until}; not waiting {int(want)}s: "
                      f"the job ends first (JOB_END_EPOCH). Rerun after {until}.", flush=True)
                raise SystemExit(1)
            fn(want)

import argparse
import dataclasses
import importlib.util
import datetime as dt
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
import urllib.parse
import urllib.request

REPO = "manaflow-ai/cmux"
BUILD_WORKFLOW = ".github/workflows/ios-internal-nightly.yml"
# The plain cmux record's (com.cmux.app) TestFlight build of each head INTERNAL builds (dispatched beside it).
CMUX_TESTFLIGHT_WORKFLOW = ".github/workflows/ios-cmux-testflight.yml"
BUILD_JOB = "archive"
BUILDER_REF = "refs/heads/rc/cnx-ios-builder"
MIN_FREE_BYTES = 40 * 1024 ** 3
FALLBACK_AFTER = dt.timedelta(hours=12)
PACKAGE_SWIFT = "cmux-next-ios/CmuxMobileKit/Package.swift"
PROJECT_YML = "cmux-next-ios/project.yml"
BUILDER_SCRIPT = "cmux-next-ios/scripts/testflight-build.sh"
# A failing builder backs off instead of building every new head: after the second failure in a row it waits
# FAILURE_BACKOFF_START, doubling per failure up to FAILURE_BACKOFF_MAX, and the same iOS input as the newest
# failure waits FAILURE_BACKOFF_MAX (one retry for an infra failure). A success resets it, and so does a new
# commit on BUILDER_REF: failures on an older builder do not hold the first build on the new one.
FAILURE_BACKOFF_START = dt.timedelta(minutes=30)
FAILURE_BACKOFF_MAX = dt.timedelta(hours=6)
# At most one upload per MIN_UPLOAD_GAP, counted from the newest successful or in-flight build's dispatch. Every
# upload mailed the team an ITMS-90725 email while builds used the iOS 26 SDK (2026-11-22: eight in five hours), so
# the gap was 3 h. The archive and the signer now pin Xcode 27 (that warning is gone), and the 3 h gap alone held
# every iPhone fix up to 3 h before its build began (2026-11-25: 8c8416506ba1 uploaded 20:09Z, the next head waited
# until 22:04Z; merge to TestFlight p50 7.9 h over 299 iOS commits since 11-24). Leo, 2026-11-25: "Why are these
# iPhone builds still so slow and unverified?" The goal is merge to INTERNAL within about 1 h, so the gap is under
# one build (dispatch to upload about 40 to 65 min): a head merged during a build is dispatched once the build is
# MIN_UPLOAD_GAP old and waits in the concurrency group, starting the moment the build ends. A person's dispatch
# (force) skips the gap. Leo, 2026-11-27: "and then idk what im supposed to be able to do to test and verify on my
# end either like faster dev loops and testflight or anything"; the promise is merge to TestFlight in about 30 min.
# Measured with the 30 min gap (29 iOS commits, 00:54Z to 03:18Z): merge to upload p50 38 min, max 64. A build
# takes 17 to 22 min (dispatch to upload), so a gap under one build adds no wait: a head merged during a build
# still starts the moment it ends, and a head merged 15 to 30 min after an idle build's dispatch no longer waits.
MIN_UPLOAD_GAP = dt.timedelta(minutes=15)
# iPhone YOLO builds (scripts/ci/ios_internal_yolo.py): feat-cmux-next plus a named list of PRs, stacked on a branch
# under this prefix and built by the same builder. The plan tells them from nightlies by that branch's tip.
YOLO_PREFIX = "ios-yolo/"

# What ships in the iPhone app (Leo, 2026-11-30: "why did i get a testflight build with "no new app changes since
# last update" why would it say that if it's true why would it even build"). The plan built on any path under
# cmux-next-ios/ plus the builder's own scripts, and on any change at all once the last upload was 12 h old, while
# the note counted only app code: 9ed01ae57b09 (build 20261130213252) uploaded for one Rust test file
# (cmux-mobile-host/tests/host.rs) and told testers "No app changes since the last build (42ae21f876a9)". Both now
# read the same answer, shipped_prefixes() at the head and ships() per path: cmux-next-ios/ without what the
# archive never compiles, the icon, the Xcode pins, the local Swift packages project.yml and CmuxMobileKit link
# (transitively) with their plugins' repo inputs, and every input of the Rust FFI build (ios_link_ffi_key.py).
STATIC_PREFIXES = (
    "cmux-next-ios/",
    "AppIcon.icon/",
    ".xcode-version",
    "scripts/ci/xcode-pins.txt",
)
APP_DIR = "cmux-next-ios/"
# Never compiled into the app, wherever it sits: test targets and folders, benchmarks, examples, Rust unit-test
# siblings (`foo_tests.rs`, `tests.rs`: `#[cfg(test)] mod`), and documents (a Markdown file under Resources/ is
# bundled, so it ships).
NOT_SHIPPED = re.compile(r"(?:^|/)(?:[\w.-]*Tests|tests?|benches|examples)/|Tests?\.swift$|(?:^|/|_)tests\.rs$"
                         r"|^(?!.*/Resources/).*\.md$")
# A `#[cfg(test)]` item in a Rust file: the attribute, then `mod name;` or `mod name {` up to the `}` line at the
# attribute's own indentation. Only that shape is stripped, so a brace inside a string never cuts real code.
CFG_TEST_MOD = re.compile(r"^(?P<i>[ \t]*)#\[cfg\(test\)\]\n(?:(?P=i)#\[[^\n]*\]\n)*(?P=i)(?:pub(?:\([^)]*\))? )?mod \w+"
                          r"(?:;\n|[ \t]*\{\n(?:.*\n)*?(?P=i)\}\n)", re.M)
# Inside cmux-next-ios/: what the archive does not build into the app. Its Rust crates ship only when the FFI links
# them, and ios_link_ffi_key.py's closure names those crates as prefixes of their own.
APP_DIR_NOT_SHIPPED = re.compile(
    r"^cmux-next-ios/(?:UITests|FlowSuite|verify|AppStoreReview|backend|design|contract|reliability-matrix"
    r"|rust/crates)/|^cmux-next-ios/scripts/(?!testflight-build\.sh$)")
# When the Rust closure cannot be read (no tomllib, a manifest git cannot show): every crate counts (builds more,
# never misses one).
RUST_FALLBACK = ("cmux-tui/", "cmux-next-ios/rust/crates/")
PACKAGE_PATH = re.compile(r'\.package\(\s*path:\s*"([^"]+)"')
PLUGIN_REPO_VAR = re.compile(r'let\s+(\w+)\s*=\s*\w+\.appending\((?:path:\s*)?"((?:\.\./)+)"\)')


# The iPhone Release compile guard (cmux-next-ios-release-compile.yml): the build fleet compiles every
# feat-cmux-next commit that changes GUARD_PATHS (its push paths, the same list) and the controller posts
# GUARD_CHECK on it. The builder builds the newest first-parent commit whose iPhone sources passed it, never a newer
# head that failed or has no verdict yet. Leo, 2026-11-29: "you guys absolutely need to be rushing to fix compile
# breaks man and compile breaking logic needs to be part of fast-guards absolutely". 11-22..11-29: 28 of the 64
# failed INTERNAL runs archived a commit that did not compile (runs 46102799288, 46234731244), 25-30 min each.
# vars.IOS_INTERNAL_GUARD=0 builds the pushed head as before.
GUARD_CHECK = "iPhone Release compile"
GUARD_PATHS = (
    "cmux-next-ios/**", "Packages/iOS/**", "Packages/Shared/**", "cmux-tui/crates/**", "cmux-tui/Cargo.toml",
    "cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml", "scripts/cmux-next/gen-*",
    "webviews/src/ui/deviceGlyphKinds.json", "scripts/ci/cmux-next-ios-sim.sh",
    ".github/workflows/cmux-next-ios-release-compile.yml",
)
GUARD_DEPTH = 40  # first-parent commits the trigger looks back through (its checkout's fetch-depth)


def guarded_path(path: str) -> bool:
    """Whether a change to `path` starts the guard's compile (its workflow's push paths, `!**/*.md` included)."""
    import fnmatch
    if path.endswith(".md"):
        return False
    for glob in GUARD_PATHS:
        if glob.endswith("/**") and path.startswith(glob[:-2]):
            return True
        if fnmatch.fnmatchcase(path, glob):
            return True
    return False


def guarded_head(commits: list[str], touches, verdict) -> tuple[str | None, str]:
    """The newest commit of `commits` (first-parent, newest first) whose iPhone sources passed the guard.

    touches(sha): whether the commit changes a guarded path (else its iPhone sources are its parent's).
    verdict(sha): the guard check's conclusion on it: "success", "failure", "pending", or None (no check).
    A commit that changes no guarded path inherits the verdict of the newest older one that does, so the answer is
    the top of the newest run of commits that sits on a passed compile. No verdict in the whole window (the guard
    is off or not running) answers the head: the builder builds as it did before the guard (fail open).
    """
    if not commits:
        return None, "no commits to choose from"
    top, seen, held = None, False, []
    for sha in commits:
        if top is None:
            top = sha
        if not touches(sha):
            continue
        v = verdict(sha)
        seen = seen or v is not None
        if v == "success":
            skipped = f"; newer: {', '.join(held)}" if held else ""
            return top, f"{top[:12]} sits on {sha[:12]}, which passed {GUARD_CHECK}{skipped}"
        held.append(f"{sha[:12]} {v or 'no verdict'}")
        top = None
    if not seen:
        return commits[0], f"no {GUARD_CHECK} verdict in the last {len(commits)} commits (the guard is not running); building the head (fail open)"
    return None, f"no commit in the last {len(commits)} passed {GUARD_CHECK} ({', '.join(held[:6])})"


# ---- pure logic (tests/test_ios_internal_builder.py) ----

def next_build_number(now: dt.datetime, last: str | None) -> str:
    """CFBundleVersion: the UTC timestamp yyyyMMddHHmmss, or one past `last` if the clock is not ahead of it."""
    stamp = int(now.astimezone(dt.timezone.utc).strftime("%Y%m%d%H%M%S"))
    if last is not None:
        if not str(last).isdigit():
            raise ValueError(f"last build number {last!r} is not digits")
        stamp = max(stamp, int(last) + 1)
    return str(stamp)


def marketing_version(project_yml: str) -> str:
    """MARKETING_VERSION from cmux-next-ios/project.yml; X.Y or X.Y.Z."""
    match = re.search(r"^\s*MARKETING_VERSION:\s*(\S+)\s*$", project_yml, re.M)
    if not match or not re.fullmatch(r"\d+\.\d+(\.\d+)?", match.group(1)):
        raise ValueError("cmux-next-ios/project.yml has no X.Y.Z MARKETING_VERSION")
    return match.group(1)


def _join(base: str, rel: str) -> str:
    parts: list[str] = [p for p in base.split("/") if p]
    for piece in rel.split("/"):
        if piece == "..":
            if parts:
                parts.pop()
        elif piece not in ("", "."):
            parts.append(piece)
    return "/".join(parts)


def package_paths(package_swift: str, base: str = "cmux-next-ios/CmuxMobileKit") -> list[str]:
    """Repo-relative directories ("/"-ended) of the local packages a Package.swift in BASE depends on."""
    return [_join(base, rel) + "/" for rel in PACKAGE_PATH.findall(package_swift)]


def swift_packages(read) -> list[str]:
    """Every local Swift package directory the app builds ("/"-ended, sorted): project.yml's packages, then each
    Package.swift's `.package(path:)`, transitively. read(path) is the file's text at the commit, None if absent."""
    project = read(PROJECT_YML) or ""
    # project.yml's `path:` lines name packages and also plists and source folders: a seed counts only with a
    # Package.swift. A `.package(path:)` dependency always counts.
    seeds = [_join(APP_DIR, rel) + "/" for rel in re.findall(r"^\s+path:\s*(\S+)\s*$", project, re.M)]
    todo = [(s, False) for s in [*seeds, PACKAGE_SWIFT.rsplit("/", 1)[0] + "/"]]
    seen: set[str] = set()
    while todo:
        pkg, named = todo.pop()
        if pkg in seen:
            continue
        text = read(pkg + "Package.swift")
        if text is None and not named:
            continue
        seen.add(pkg)
        todo += [(dep, True) for dep in package_paths(text or "", pkg.rstrip("/"))]
    return sorted(seen)


def plugin_inputs(package: str, sources: dict[str, str]) -> list[str]:
    """Repo files a package's build plugins read (`<repo>.appending("...")`): sources is plugin path -> text."""
    out = []
    for path, text in sources.items():
        for var, up in PLUGIN_REPO_VAR.findall(text):
            base = _join(package, up)
            out += [_join(base, rel) for rel in re.findall(rf'\b{var}\.appending\((?:path:\s*)?"([^"]+)"\)', text)]
    return out


def ships(path: str, prefixes: tuple[str, ...]) -> bool:
    """Whether a change to PATH changes the app: under a shipped prefix and not a test, document or builder file."""
    if NOT_SHIPPED.search(path):
        return False
    for pre in prefixes:
        if path == pre or (pre.endswith("/") and path.startswith(pre)):
            if pre != APP_DIR or not APP_DIR_NOT_SHIPPED.search(path):
                return True
    return False


def shipped_changes(paths: list[str], prefixes: tuple[str, ...]) -> list[str]:
    return [p for p in paths if ships(p, prefixes)]


def without_test_modules(rust: str) -> str:
    """Rust source without its `#[cfg(test)]` modules: what a release build compiles."""
    return CFG_TEST_MOD.sub("", rust if rust.endswith("\n") else rust + "\n")


def only_tests_moved(before: str | None, after: str | None) -> bool:
    """A Rust file whose change is only inside `#[cfg(test)]` modules (#70036 moved inline tests to `_tests.rs`
    siblings in crates the app links: "no code change")."""
    return before is not None and after is not None and without_test_modules(before) == without_test_modules(after)


def touches_ios(paths: list[str], prefixes: tuple[str, ...]) -> bool:
    return any(ships(p, prefixes) for p in paths)


def _parse(stamp: str) -> dt.datetime:
    return dt.datetime.fromisoformat(stamp.replace("Z", "+00:00"))


@dataclasses.dataclass
class Decision:
    build: bool
    reason: str
    base: str | None  # last uploaded SHA: the "What to Test" range starts here
    head: str | None = None  # the commit to build when the guard chose one older than the pushed head


def failure_streak(runs: list[dict]) -> tuple[int, dict | None]:
    """Completed runs that failed since the newest success (newest first), and the newest of them."""
    done = [r for r in runs if r.get("status") == "completed" and r.get("conclusion") not in ("cancelled", "skipped")]
    streak = 0
    for r in done:
        if r.get("conclusion") == "success":
            break
        streak += 1
    return streak, (done[0] if streak else None)


def failure_backoff(streak: int) -> dt.timedelta:
    """How long after the newest failure the next head may build: none after one failure, then 30 min doubling to 6 h."""
    if streak < 2:
        return dt.timedelta(0)
    return min(FAILURE_BACKOFF_MAX, FAILURE_BACKOFF_START * 2 ** min(streak - 2, 16))


# After this many nightly builds fail in a row, the trigger's decide job fails (red on every feat-cmux-next push)
# instead of only backing off. 2026-12-03: seven INTERNAL builds failed the App Store rules check one after
# another for 15 hours (#73277 restored a PrivateFrameworks path) while every decide run stayed green, so no
# one saw that cmux INTERNAL had stopped shipping. One or two failures stay quiet: the backoff retries infra.
STALL_STREAK = 3


def stall_alarm(runs: list[dict]) -> str | None:
    """The alarm text when the nightly builder has failed STALL_STREAK or more times in a row, else None."""
    nightly = sorted((r for r in runs if not r.get("yolo") and r.get("conclusion") not in ("cancelled", "skipped")),
                     key=lambda r: (_parse(r["created_at"]), r.get("id", 0)), reverse=True)
    streak, newest = failure_streak(nightly)
    if streak < STALL_STREAK or newest is None:
        return None
    last_ok = next((r for r in nightly if r.get("conclusion") == "success"), None)
    since = f"since run {last_ok.get('id')} ({last_ok['created_at']})" if last_ok else "with no success on record"
    return (f"cmux INTERNAL is not shipping: {streak} builds failed in a row {since}; newest failure "
            f"https://github.com/{REPO}/actions/runs/{newest.get('id')} on {newest['sha'][:12]}. Fix its cause; "
            "this trigger stays red until a build uploads")


# A run that has not started: a newer run in the builder's concurrency group replaces it.
WAITING_STATUSES = frozenset({"queued", "pending", "waiting", "requested"})


def plan(head: str, runs: list[dict], changed: list[str] | None, has_cmux_next_ios: bool,
         now: dt.datetime, prefixes: tuple[str, ...], builder_ready: bool = True,
         since_failure: list[str] | None = None, force: bool = False,
         builder_sha: str | None = None) -> Decision:
    """Whether to dispatch a build of `head`.

    runs: this builder's runs, newest first: {id, sha, status, conclusion, created_at, submittable, yolo}.
    A yolo run (an ios-yolo/ stack, not a feat-cmux-next head) is never a nightly's base and never counts as a
    nightly failure; waiting, it is not replaced; uploaded or running, it counts for MIN_UPLOAD_GAP.
    changed: files changed from the last uploaded SHA to head; None when unknown. Only the ones that ship in the app
    (ships(path, prefixes)) start a build.
    since_failure: files changed from the newest failed run's SHA to head; None when unknown or not failing.
    force: a person dispatched the trigger; the failure backoff does not apply.
    builder_sha: BUILDER_REF's tip, None when unknown. A failure whose run's "builder" (the BUILDER_REF commit it
    ran) differs holds nothing: the builder moved since, so the next build runs (one try per builder change).
    """
    runs = sorted((r for r in runs if r.get("conclusion") not in ("cancelled", "skipped")),
                  key=lambda r: (_parse(r["created_at"]), r.get("id", 0)), reverse=True)
    nightly = [r for r in runs if not r.get("yolo")]
    last_ok = next((r for r in nightly if r.get("conclusion") == "success"), None)
    base = last_ok["sha"] if last_ok else None
    if not has_cmux_next_ios:
        return Decision(False, "cmux-next-ios/ is not on feat-cmux-next yet (a191's merge)", base)
    if not builder_ready:
        return Decision(False, f"{BUILDER_REF} has no {BUILDER_SCRIPT} (it predates the cnx-ios -> cmux-next-ios "
                               "rename): an admin fast-forwards it to feat-cmux-next "
                               "(plans/cmux-next/ios-testflight-builder-DESIGN.md, Operations)", base)
    if base == head:
        return Decision(False, f"{head[:12]} is already in cmux INTERNAL", base)
    if any(r["sha"] == head and r.get("status") != "completed" for r in runs):
        return Decision(False, f"a build of {head[:12]} is already queued or running", base)
    # The builder's concurrency group keeps one waiting run, and a newer dispatch cancels it. A person's
    # submittable build (an App Store candidate) waiting there would be replaced by the next push's nightly
    # (run 45037765374, 2026-11-22, cancelled in under 3 min), so no nightly is dispatched until it starts.
    waiting = next((r for r in runs if (r.get("submittable") or r.get("yolo"))
                    and r.get("status") in WAITING_STATUSES), None)
    if waiting:
        kind = "submittable" if waiting.get("submittable") else "YOLO"
        return Decision(False, f"{kind} build run {waiting.get('id')} of {waiting['sha'][:12]} is waiting to "
                               "start; a dispatch now would replace it", base)
    def on_older_builder(r: dict) -> bool:
        return bool(builder_sha and r.get("builder") and r["builder"] != builder_sha)

    failed = next((r for r in nightly if r["sha"] == head and r.get("conclusion") == "failure"), None)
    if failed and on_older_builder(failed):
        failed = None
    if failed and now - _parse(failed["created_at"]) < FALLBACK_AFTER:
        return Decision(False, f"{head[:12]} already failed in run {failed.get('id')}; waiting for a new head", base)
    streak, newest_failure = failure_streak(nightly)
    if newest_failure and not force:
        failed_at, run_id = _parse(newest_failure["created_at"]), newest_failure.get("id")
        if any(r.get("status") != "completed" for r in nightly):
            # A dispatch now would start the moment the running build ends, before the plan sees how it ended.
            return Decision(False, f"BLOCKED: the builder is failing (run {run_id}) and a build is still running; "
                                   "the next push after it ends plans again", base)
        moved = on_older_builder(newest_failure)
        if not moved and since_failure is not None and not touches_ios(since_failure, prefixes) \
                and now - failed_at < FAILURE_BACKOFF_MAX:
            return Decision(False, f"BLOCKED: run {run_id} failed on {newest_failure['sha'][:12]} and nothing the app "
                                   f"builds from changed since; it retries after {FAILURE_BACKOFF_MAX} (an infra "
                                   "failure) or on an iOS change", base)
        wait = failure_backoff(streak)
        if not moved and now - failed_at < wait:
            return Decision(False, f"BLOCKED: {streak} builds failed in a row (newest run {run_id}); backing off "
                                   f"{wait} after it, until {(failed_at + wait).isoformat()}", base)
    recent = next((r for r in runs if r.get("conclusion") == "success" or r.get("status") != "completed"), None)
    if recent and not force and now - _parse(recent["created_at"]) < MIN_UPLOAD_GAP:
        due = _parse(recent["created_at"]) + MIN_UPLOAD_GAP
        return Decision(False, f"run {recent.get('id')} of {recent['sha'][:12]} started under {MIN_UPLOAD_GAP} ago; "
                               f"the next upload waits until {due.isoformat()}", base)
    if last_ok is None:
        return Decision(True, "no upload yet from this builder", base)
    if changed is None:
        return Decision(True, "change since the last upload is unknown; building (fail open)", base)
    app = shipped_changes(changed, prefixes)
    if app:
        more = f" and {len(app) - 1} more" if len(app) > 1 else ""
        return Decision(True, f"app change since {base[:12]}: {app[0]}{more}", base)
    # No time-based fallback: a build with nothing new in the app reached testers as "No app changes since the
    # last build" (Leo, 2026-11-30). A person who wants one anyway dispatches the builder with the SHA.
    return Decision(False, f"nothing that ships in the app changed since {base[:12]}", base)


def twin(sha: str, runs: list[dict], now: dt.datetime) -> Decision:
    """Whether cmux INTERNAL's build of `sha` starts its cmux TestFlight twin (CMUX_TESTFLIGHT_WORKFLOW).

    INTERNAL's plan already picked the head (its change rules, MIN_UPLOAD_GAP and backoff), so the twin builds the
    same heads; on its own runs (newest first, as builder_runs reads them) it keeps INTERNAL's head rules: never a
    head already uploaded, queued or running, a failed head waits FAILURE_BACKOFF_MAX, and failures in a row back
    off like INTERNAL's (failure_backoff). Aziz, 2026-12-05: "make sure ... that CI for it is set up just exactly
    like INTERNAL ios"."""
    runs = sorted((r for r in runs if r.get("conclusion") not in ("cancelled", "skipped")),
                  key=lambda r: (_parse(r["created_at"]), r.get("id", 0)), reverse=True)
    mine = [r for r in runs if r["sha"] == sha]
    if any(r.get("conclusion") == "success" for r in mine):
        return Decision(False, f"{sha[:12]} is already in cmux (com.cmux.app)", None)
    if any(r.get("status") != "completed" for r in mine):
        return Decision(False, f"a cmux build of {sha[:12]} is already queued or running", None)
    failed = next((r for r in mine if r.get("conclusion") == "failure"), None)
    if failed and now - _parse(failed["created_at"]) < FAILURE_BACKOFF_MAX:
        return Decision(False, f"the cmux build of {sha[:12]} failed (run {failed.get('id')}); it retries after "
                               f"{FAILURE_BACKOFF_MAX}", None)
    streak, newest = failure_streak(runs)
    wait = failure_backoff(streak)
    if newest and now - _parse(newest["created_at"]) < wait:
        return Decision(False, f"BLOCKED: {streak} cmux builds failed in a row (newest run {newest.get('id')}); "
                               f"backing off {wait} after it", None)
    return Decision(True, f"cmux INTERNAL builds {sha[:12]}", None)


def admit(env: dict, free_bytes: int, min_free: int = MIN_FREE_BYTES) -> tuple[bool, str]:
    """Admit only a builder's archive job (cmux INTERNAL's, or its cmux TestFlight twin's: the same feat-cmux-next
    commit, no secret), dispatched on rc/cnx-ios-builder in manaflow-ai/cmux."""
    workflow_ref = env.get("GITHUB_WORKFLOW_REF", "")
    checks = [
        (env.get("GITHUB_REPOSITORY", "") == REPO, f"repository {env.get('GITHUB_REPOSITORY') or '<unset>'} is not {REPO}"),
        (any(workflow_ref.startswith(f"{REPO}/{w}@") for w in (BUILD_WORKFLOW, CMUX_TESTFLIGHT_WORKFLOW)),
         f"workflow {workflow_ref or '<unset>'} is not {BUILD_WORKFLOW} or {CMUX_TESTFLIGHT_WORKFLOW}"),
        (env.get("GITHUB_JOB", "") == BUILD_JOB, f"job {env.get('GITHUB_JOB') or '<unset>'} is not {BUILD_JOB}"),
        (env.get("GITHUB_EVENT_NAME", "") == "workflow_dispatch",
         f"event {env.get('GITHUB_EVENT_NAME') or '<unset>'} is not workflow_dispatch"),
        (env.get("GITHUB_REF", "") == BUILDER_REF, f"ref {env.get('GITHUB_REF') or '<unset>'} is not {BUILDER_REF}"),
        (free_bytes >= min_free, f"disk has {free_bytes / 1024 ** 3:.1f} GiB free, below {min_free / 1024 ** 3:.0f} GiB"),
    ]
    for ok, reason in checks:
        if not ok:
            return False, reason
    lane = "cmux TestFlight" if workflow_ref.startswith(f"{REPO}/{CMUX_TESTFLIGHT_WORKFLOW}@") else "INTERNAL"
    return True, f"admitted: cmux-next {lane} iOS archive"


# ---- GitHub Actions side: plan ----

class GitHubUnavailable(RuntimeError):
    """The GitHub API stayed rate-limited or down through every retry."""


# A transient answer is worth a retry: rate limits (primary and secondary), 5xx, network drops.
# A plain 403 ("Resource not accessible by integration") is a real permission error and is not.
_TRANSIENT = re.compile(r"rate limit|HTTP 429|HTTP 5\d\d|timed out|timeout|connection reset|"
                        r"unexpected EOF|Bad Gateway|Service Unavailable", re.IGNORECASE)


def _gh_json(args: list[str], runner=subprocess.run, sleep=time.sleep, attempts: int = 4):
    """`gh api ARGS` as JSON; retries transient failures, then raises GitHubUnavailable.

    Other failures raise CalledProcessError with gh's stderr attached and printed.
    """
    return json.loads(_gh_api(args, runner=runner, sleep=sleep, attempts=attempts))


def _refused(stderr: str, detail: str) -> str:
    """GitHub's reason for a refused `gh api` call: its message line (scripts/ci/github_refusal.py gh_reason), else
    DETAIL."""
    try:
        from github_refusal import gh_reason  # noqa: PLC0415 - a log line only; a checkout without it says less
    except ImportError:
        return detail
    return gh_reason(stderr) if (stderr or "").strip() else detail


def _gh_api(args: list[str], runner=subprocess.run, sleep=time.sleep, attempts: int = 4) -> str:
    """`gh api ARGS`'s stdout, with _gh_json's retries."""
    detail = ""
    for attempt in range(attempts):
        r = runner(["gh", "api", *args], capture_output=True, text=True)
        if r.returncode == 0:
            return r.stdout
        detail = (r.stderr or r.stdout or "").strip()
        if not _TRANSIENT.search(detail):
            print(f"gh api {' '.join(args)}: {_refused(r.stderr, detail)}", file=sys.stderr)
            raise subprocess.CalledProcessError(r.returncode, r.args, r.stdout, r.stderr)
        if attempt + 1 < attempts:
            wait = 10 * 2 ** attempt  # 10 s, 20 s, 40 s: inside a secondary limit's usual window
            print(f"::warning::gh api {args[0]}: {_refused(r.stderr, detail)}; retry {attempt + 1}/{attempts - 1} "
                  f"in {wait}s", file=sys.stderr)
            job_deadline.sleep(wait, "gh api (rate limit)", sleep=sleep)
    raise GitHubUnavailable(detail)


# A plan or a dispatch that meets a spent or failing GitHub API waits for it instead of dropping the head. On
# 2026-11-25 the installation's REST limit was spent ("API rate limit exceeded for installation"): decide runs
# wrote "skip: GitHub API rate-limited or down; the next push re-plans", the next push met the same limit, and no
# INTERNAL build ran from 19:04Z to 21:47Z until a person dispatched one (trigger run 45707227721). Waiting never
# floods: the trigger's concurrency group runs one decide at a time and keeps only the newest push waiting. GET
# /rate_limit spends no budget, so the wait asks it when the limit resets. The decide job's timeout-minutes
# covers both waits.
PLAN_API_WAIT = dt.timedelta(minutes=45)
DISPATCH_API_WAIT = dt.timedelta(minutes=20)
API_WAIT_STEP_S = 60  # between tries when GitHub names no reset time (a secondary limit, a 5xx)


def api_reset_in(runner=subprocess.run, clock=time.time) -> float | None:
    """Seconds until the spent core REST limit resets; None when it is not spent or GitHub cannot say."""
    try:
        r = runner(["gh", "api", "rate_limit"], capture_output=True, text=True)
        core = json.loads(r.stdout)["resources"]["core"] if r.returncode == 0 else None
    except (OSError, ValueError, KeyError, TypeError):
        return None
    if not isinstance(core, dict) or core.get("remaining", 1) > 0 or not isinstance(core.get("reset"), (int, float)):
        return None
    return max(0.0, core["reset"] - clock())


def with_api_wait(read, budget: dt.timedelta, what: str, runner=subprocess.run, sleep=time.sleep, clock=time.time):
    """read() until it stops raising GitHubUnavailable, sleeping to the limit's reset between tries, for up to
    `budget`; then re-raises the last GitHubUnavailable."""
    deadline = clock() + budget.total_seconds()
    for _ in range(10_000):  # bounded by the deadline; the count only guards a clock that never moves
        try:
            return read()
        except GitHubUnavailable as error:
            left = deadline - clock()
            if left <= 0:
                raise
            reset = api_reset_in(runner=runner, clock=clock)
            wait = min(left, API_WAIT_STEP_S if reset is None else reset + 5)
            print(f"::warning::GitHub API unavailable for {what}: {str(error)[:200]}; trying again in {int(wait)}s "
                  f"({int(left)}s of {int(budget.total_seconds())}s left)")
            job_deadline.sleep(wait, "GitHub read (rate limit)", sleep=sleep)
    raise GitHubUnavailable(f"{what}: gave up after 10000 tries")


def builder_runs(runner=subprocess.run, sleep=time.sleep, workflow: str = BUILD_WORKFLOW) -> list[dict]:
    """Recent builds; each run's title is "cmux-next-ios INTERNAL <sha> ..." (the workflow's run-name), or
    "cmux-next-ios cmux TestFlight <sha>" for CMUX_TESTFLIGHT_WORKFLOW."""
    try:
        data = _gh_json([f"repos/{REPO}/actions/workflows/{Path(workflow).name}/runs?per_page=50"],
                        runner=runner, sleep=sleep)
    except subprocess.CalledProcessError as error:
        # GitHub answers 404 until the workflow's first run registers it.
        if "404" in (error.stdout or "") + (error.stderr or ""):
            return []
        raise
    runs = []
    for r in data.get("workflow_runs", []):
        m = re.search(r"\b([0-9a-f]{40})\b", r.get("display_title") or "")
        if m:
            runs.append({"id": r["id"], "sha": m.group(1), "status": r["status"],
                         "conclusion": r.get("conclusion"), "created_at": r["created_at"],
                         "builder": r.get("head_sha"),
                         "submittable": "(submittable)" in (r.get("display_title") or "")})
    for r in [r for r in runs if r["status"] == "completed" and r["conclusion"] == "failure"][:NO_RUNNER_CHECKS]:
        if archive_never_ran(r["id"], runner=runner, sleep=sleep):
            r["conclusion"] = "cancelled"
            r["no_runner"] = True
    return runs


# A run whose archive never got a runner is no build attempt: it says nothing about the commit or the builder.
# Run 46081613482 (2026-11-27 23:17Z): GitHub gave up on the archive job ("The job was not acquired by Runner of
# type self-hosted even after multiple attempts"), cancelled it with no runner, and the run concluded failure.
# The plan read that as an infra failure of the head and held every automatic INTERNAL build for 6 h (decide run
# 46083735879) while the phone-link fix waited for TestFlight. Such a run now counts as cancelled, so the next
# push builds. Only the newest few failures are read (one jobs call each), which covers the backoff's window.
NO_RUNNER_CHECKS = 3


def archive_never_ran(run_id: int, runner=subprocess.run, sleep=time.sleep) -> bool:
    """Whether the run's archive job ended without a runner (cancelled before it started a step). False when unsure."""
    try:
        data = _gh_json([f"repos/{REPO}/actions/runs/{run_id}/jobs?per_page=30"], runner=runner, sleep=sleep, attempts=2)
    except (subprocess.CalledProcessError, GitHubUnavailable, OSError, ValueError):
        return False
    jobs = data.get("jobs") if isinstance(data, dict) else None
    if not isinstance(jobs, list):
        return False
    archive = [j for j in jobs if isinstance(j, dict) and str(j.get("name", "")).startswith("Archive")]
    if not archive or any(j.get("conclusion") == "failure" for j in jobs if isinstance(j, dict)):
        return False
    return all(j.get("conclusion") == "cancelled" and not j.get("runner_name") for j in archive)


def yolo_shas(runner=subprocess.run, sleep=time.sleep) -> set[str]:
    """Tips of the ios-yolo/ stack branches; empty when there are none or GitHub cannot say."""
    try:
        data = _gh_json([f"repos/{REPO}/git/matching-refs/heads/{YOLO_PREFIX}"], runner=runner, sleep=sleep)
    except (subprocess.CalledProcessError, GitHubUnavailable, OSError, ValueError):
        return set()
    return {r["object"]["sha"] for r in data if isinstance(r, dict) and r.get("object", {}).get("type") == "commit"}


def mark_yolo(runs: list[dict], shas: set[str]) -> list[dict]:
    for r in runs:
        r["yolo"] = r["sha"] in shas
    return runs


def _git(repo: str, *args: str) -> str:
    return subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True, check=True).stdout


def _show(repo: str, sha: str, path: str) -> str | None:
    try:
        return _git(repo, "show", f"{sha}:{path}")
    except subprocess.CalledProcessError:
        return None


def _ffi_key_module():
    """scripts/ci/ios_link_ffi_key.py, loaded by path so `python3 -I` works."""
    spec = importlib.util.spec_from_file_location("ios_link_ffi_key", Path(__file__).with_name("ios_link_ffi_key.py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def rust_inputs(repo: str, sha: str) -> tuple[str, ...]:
    """The Rust FFI build's inputs at SHA as prefixes (crate directories "/"-ended, workspace files exact); every
    crate (RUST_FALLBACK) when the closure cannot be read."""
    try:
        ffi = _ffi_key_module()
        if ffi.tomllib is None:
            raise RuntimeError("no tomllib (Python 3.11+)")
        ffi.REPO = repo
        packages, files = ffi.input_paths(sha)
        return tuple(d.rstrip("/") + "/" for d in packages) + tuple(files)
    except (Exception, SystemExit) as error:  # noqa: BLE001 - any failure reads as "every crate ships"
        print(f"warning: the Rust FFI's inputs at {sha[:12]} are unreadable ({error}); every crate counts",
              file=sys.stderr)
        return RUST_FALLBACK


def shipped_prefixes(repo: str, sha: str) -> tuple[str, ...]:
    """Every path prefix whose change changes the app built from SHA (ships() filters tests and builder files)."""
    packages = swift_packages(lambda path: _show(repo, sha, path))
    plugins: list[str] = []
    for pkg in packages:
        try:
            listed = _git(repo, "ls-tree", "-r", "--name-only", sha, "--", pkg + "Plugins").split()
        except subprocess.CalledProcessError:
            listed = []
        sources = {f: _show(repo, sha, f) or "" for f in listed if f.endswith(".swift")}
        plugins += plugin_inputs(pkg.rstrip("/"), sources)
    out = [*STATIC_PREFIXES, *packages, *plugins, *rust_inputs(repo, sha)]
    return tuple(dict.fromkeys(out))


def release_changes(repo: str, base: str, head: str, changed: list[str], prefixes: tuple[str, ...]) -> list[str]:
    """CHANGED without the shipped Rust files whose release code is the same at BASE and HEAD (only_tests_moved).
    Reads both versions of those files only; any other file stays as it is."""
    return [p for p in changed
            if not (p.endswith(".rs") and ships(p, prefixes) and only_tests_moved(_show(repo, base, p), _show(repo, head, p)))]


def changed_files(repo: str, base: str | None, head: str) -> list[str] | None:
    if not base:
        return None
    try:
        # --depth only in an already-shallow checkout; it would make a full clone shallow.
        depth = ["--depth=1"] if _git(repo, "rev-parse", "--is-shallow-repository").strip() == "true" else []
        subprocess.run(["git", "-C", repo, "fetch", "-q", "--no-tags", *depth, "--filter=blob:none", "origin", base], capture_output=True, timeout=300)
        return [line for line in _git(repo, "diff", "--no-renames", "--name-only", base, head).splitlines() if line]
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None


def _git_has_builder_script(repo: str) -> bool | None:
    """The signing branch's answer from git: a depth-1 blobless fetch of its tip, then a tree lookup. No REST call
    (the public repo's git fetch does not spend the shared Actions token's budget). None when git cannot tell."""
    branch = BUILDER_REF.removeprefix("refs/heads/")
    ref = f"refs/ios-internal-upstream/{branch}"
    try:
        depth = ["--depth=1"] if _git(repo, "rev-parse", "--is-shallow-repository").strip() == "true" else []
        fetched = subprocess.run(["git", "-C", repo, "fetch", "-q", "--no-tags", *depth, "--filter=blob:none",
                                  "origin", f"+{BUILDER_REF}:{ref}"], capture_output=True, timeout=300)
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired, OSError):
        return None
    if fetched.returncode != 0:
        return None
    try:
        found = subprocess.run(["git", "-C", repo, "ls-tree", "--name-only", ref, "--", BUILDER_SCRIPT],
                               capture_output=True, text=True, timeout=60)
    except (subprocess.TimeoutExpired, OSError):
        return None
    if found.returncode != 0:
        return None
    return found.stdout.strip() == BUILDER_SCRIPT


def builder_tip(repo: str = ".") -> str | None:
    """BUILDER_REF's tip as _git_has_builder_script fetched it; None when git has not fetched it."""
    ref = f"refs/ios-internal-upstream/{BUILDER_REF.removeprefix('refs/heads/')}"
    try:
        return _git(repo, "rev-parse", "--verify", "-q", f"{ref}^{{commit}}").strip() or None
    except (subprocess.CalledProcessError, OSError):
        return None


def builder_has_script(repo: str = ".") -> bool:
    """Whether the signing branch carries this layout's testflight-build.sh. Read with git first; the contents API
    is the fallback, which fails open on API errors."""
    answer = _git_has_builder_script(repo)
    if answer is not None:
        return answer
    branch = BUILDER_REF.removeprefix("refs/heads/")
    gh_repo = os.environ.get("GITHUB_REPOSITORY", "manaflow-ai/cmux")
    r = subprocess.run(["gh", "api", "-X", "GET", f"repos/{gh_repo}/contents/{BUILDER_SCRIPT}", "-f", f"ref={branch}",
                        "--jq", ".path"], capture_output=True, text=True)
    if r.returncode == 0:
        return True
    return "Not Found" not in (r.stderr + r.stdout)


def _write_outputs(decision: Decision) -> None:
    print(f"{'BUILD' if decision.build else 'skip'}: {decision.reason}")
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a") as fh:
            fh.write(f"build={'true' if decision.build else 'false'}\n")
            if decision.head:
                fh.write(f"head={decision.head}\n")
            fh.write(f"base={decision.base or ''}\n")
            fh.write(f"reason={decision.reason}\n")


def _read_runs(runner, sleep) -> list[dict]:
    """The builder's runs, YOLO-marked. A rate limit on GH_TOKEN retries once on GH_FALLBACK_TOKEN.

    2026-11-25 21:35Z and 21:38Z: the repository's shared GITHUB_TOKEN quota was spent, so two decides in a
    row skipped and nothing built (Leo: "Why are these iPhone builds still so slow and unverified?"). The
    trigger now reads with its own App token (GH_TOKEN) and keeps the workflow token as GH_FALLBACK_TOKEN,
    so one exhausted quota never skips a dispatch."""
    try:
        return mark_yolo(builder_runs(runner=runner, sleep=sleep), yolo_shas(runner=runner, sleep=sleep))
    except GitHubUnavailable as error:
        fallback = os.environ.get("GH_FALLBACK_TOKEN") or ""
        if not fallback or fallback == os.environ.get("GH_TOKEN"):
            raise
        print(f"::warning::GH_TOKEN rate-limited or down ({error}); reading again with GH_FALLBACK_TOKEN")
        os.environ["GH_TOKEN"] = fallback
        return mark_yolo(builder_runs(runner=runner, sleep=sleep), yolo_shas(runner=runner, sleep=sleep))


def _first_parents(repo: str, head: str, depth: int = GUARD_DEPTH) -> list[str]:
    try:
        return _git(repo, "rev-list", "--first-parent", f"--max-count={depth}", head).split()
    except subprocess.CalledProcessError:
        return [head]


def _touches_guard(repo: str, sha: str) -> bool:
    try:
        files = _git(repo, "diff-tree", "--no-commit-id", "--no-renames", "--name-only", "-r", f"{sha}^", sha).split()
    except subprocess.CalledProcessError:
        return True  # unknown (the window's oldest commit, a root): judge it by its own verdict
    return any(guarded_path(f) for f in files)


def _guard_verdict(sha: str, runner=subprocess.run, sleep=time.sleep) -> str | None:
    try:
        data = _gh_json([f"repos/{REPO}/commits/{sha}/check-runs?check_name={urllib.parse.quote(GUARD_CHECK)}&per_page=10"],
                        runner=runner, sleep=sleep)
    except (subprocess.CalledProcessError, GitHubUnavailable, ValueError):
        return None
    runs = sorted(data.get("check_runs") or [], key=lambda r: r.get("started_at") or "", reverse=True)
    if not runs:
        return None
    if runs[0].get("status") != "completed":
        return "pending"
    return "success" if runs[0].get("conclusion") == "success" else runs[0].get("conclusion") or "failure"


def cmd_plan(head: str, repo: str, runner=subprocess.run, sleep=time.sleep, force: bool = False,
             clock=time.time, api_wait: dt.timedelta = PLAN_API_WAIT) -> int:
    # The trigger sets IOS_INTERNAL_GUARD=1 (vars.IOS_INTERNAL_GUARD, default on); unset, the plan is the head's.
    if os.environ.get("IOS_INTERNAL_GUARD", "0") == "1":
        guarded, why = guarded_head(_first_parents(repo, head), lambda c: _touches_guard(repo, c),
                                    lambda c: _guard_verdict(c, runner=runner, sleep=sleep))
        print(f"guard: {why}")
        if guarded is None:
            _write_outputs(Decision(False, f"no guarded head: {why}", None))
            return 0
        head = guarded
    has_cmux_next_ios = _show(repo, head, PROJECT_YML) is not None
    try:
        runs = with_api_wait(lambda: _read_runs(runner, sleep), api_wait, "the builder's run list", runner=runner, sleep=sleep, clock=clock)
    except GitHubUnavailable as error:
        # Still no run list after the whole wait: build the head (fail open), as the plan does when the diff is
        # unknown. A skip here lost every head of the outage (2026-11-25, 19:04Z to 21:47Z). The builder's
        # concurrency group runs one build and keeps one waiting, and a newer dispatch replaces the waiting one,
        # so an outage that outlasts the wait costs at most one build per build time, never a flood.
        print(f"::warning::GitHub API unavailable for {api_wait}: {error}")
        if not has_cmux_next_ios:
            _write_outputs(Decision(False, "cmux-next-ios/ is not on feat-cmux-next yet (a191's merge)", None))
            return 0
        _write_outputs(Decision(True, f"the builder's run list stayed unreadable for {api_wait} (GitHub API "
                                      "rate-limited or down); building the head (fail open)", None))
        return 0
    ready = builder_has_script(repo)
    tip = builder_tip(repo)
    first = plan(head, runs, [], has_cmux_next_ios, dt.datetime.now(dt.timezone.utc), STATIC_PREFIXES, ready)
    changed = changed_files(repo, first.base, head) if first.base else None
    prefixes = shipped_prefixes(repo, head)
    if changed:
        changed = release_changes(repo, first.base, head, changed, prefixes)
    _, newest_failure = failure_streak(sorted((r for r in runs if not r.get("yolo")), key=lambda r: (_parse(r["created_at"]), r.get("id", 0)),
                                              reverse=True))
    since_failure = changed_files(repo, newest_failure["sha"], head) if newest_failure else None
    decision = plan(head, runs, changed, has_cmux_next_ios, dt.datetime.now(dt.timezone.utc),
                    prefixes, ready,
                    since_failure=since_failure, force=force, builder_sha=tip)
    decision = dataclasses.replace(decision, head=head)
    _write_outputs(decision)
    if decision.reason.startswith("BLOCKED"):
        # An annotation on the decide run; for a failure backoff the builder's own newest run stays red.
        print(f"::error title=cmux INTERNAL builder held::{decision.reason}")
    _write_stall(stall_alarm(runs))
    return 0


def _write_stall(alarm: str | None) -> None:
    """stalled=true and an error annotation; the workflow's last step fails the decide job on it."""
    if alarm:
        print(f"::error title=cmux INTERNAL stalled::{alarm}")
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a") as fh:
            fh.write(f"stalled={'true' if alarm else 'false'}\n")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if alarm and summary:
        with open(summary, "a") as fh:
            fh.write(f"**{alarm}**\n")


def _dispatch_once(args: list[str], runner, sleep):
    """One dispatch with GH_TOKEN, then GH_FALLBACK_TOKEN (the trigger's App token) when GH_TOKEN's quota is spent."""
    try:
        return _gh_api(args, runner=runner, sleep=sleep)
    except GitHubUnavailable as error:
        fallback = os.environ.get("GH_FALLBACK_TOKEN") or ""
        if not fallback or fallback == os.environ.get("GH_TOKEN"):
            raise
        print(f"::warning::dispatch with GH_TOKEN failed ({str(error)[:200]}); trying GH_FALLBACK_TOKEN")
        saved = os.environ.get("GH_TOKEN")
        os.environ["GH_TOKEN"] = fallback
        try:
            return _gh_api(args, runner=runner, sleep=sleep)
        finally:
            if saved is None:
                os.environ.pop("GH_TOKEN", None)
            else:
                os.environ["GH_TOKEN"] = saved


def cmd_dispatch(sha: str, base: str, runner=subprocess.run, sleep=time.sleep, clock=time.time,
                 api_wait: dt.timedelta = DISPATCH_API_WAIT, submittable: bool = False,
                 workflow: str = BUILD_WORKFLOW) -> int:
    """Dispatch BUILD_WORKFLOW on BUILDER_REF for `sha`, waiting out a spent or failing API like the plan does
    (a bare `gh workflow run` meets the same limit and loses the head the plan just picked). `submittable`: the
    build App Review may take, gated as an internal-submission (the builder's own input; nightlies leave it off).
    `workflow`: another builder on BUILDER_REF that takes the same sha and base, CMUX_TESTFLIGHT_WORKFLOW (the
    plain cmux record's TestFlight build of the same head)."""
    if workflow not in (BUILD_WORKFLOW, CMUX_TESTFLIGHT_WORKFLOW):
        raise ValueError(f"dispatch: {workflow} is not a builder on {BUILDER_REF}")
    if submittable and workflow != BUILD_WORKFLOW:
        raise ValueError("dispatch: --submittable is cmux INTERNAL's App Review build only")
    args = ["-X", "POST", f"repos/{REPO}/actions/workflows/{Path(workflow).name}/dispatches",
            "-f", f"ref={BUILDER_REF.removeprefix('refs/heads/')}", "-f", f"inputs[sha]={sha}",
            "-f", f"inputs[base]={base}"] + (["-f", "inputs[submittable]=true"] if submittable else [])
    try:
        with_api_wait(lambda: _dispatch_once(args, runner, sleep), api_wait, f"the dispatch of {sha[:12]}",
                      runner=runner, sleep=sleep, clock=clock)
    except GitHubUnavailable as error:
        what = "cmux INTERNAL" if workflow == BUILD_WORKFLOW else "cmux TestFlight"
        print(f"::error title={what} dispatch lost::{sha[:12]}: GitHub API unavailable for {api_wait}: "
              f"{str(error)[:200]}; the next push plans again")
        return 1
    lane = "INTERNAL" if workflow == BUILD_WORKFLOW else "cmux (com.cmux.app)"
    line = f"dispatched cmux-next-ios {lane} {sha} (base {base or 'none'}){' (submittable)' if submittable else ''}"
    print(line)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as fh:
            fh.write(line + "\n")
    return 0


def cmd_twin(sha: str, base: str, runner=subprocess.run, sleep=time.sleep,
             now: dt.datetime | None = None) -> int:
    """cmux INTERNAL's builder run starts the cmux TestFlight build of the same commit (twin() says whether). An
    unreadable run list dispatches anyway: the twin's concurrency group keeps one build running and one waiting."""
    try:
        runs = builder_runs(runner=runner, sleep=sleep, workflow=CMUX_TESTFLIGHT_WORKFLOW)
    except (GitHubUnavailable, subprocess.CalledProcessError, OSError, ValueError) as error:
        print(f"::warning::could not read the cmux TestFlight builds ({str(error)[:200]}); dispatching {sha[:12]}")
        runs = []
    decision = twin(sha, runs, now or dt.datetime.now(dt.timezone.utc))
    print(f"cmux (com.cmux.app) twin of {sha[:12]}: {'build' if decision.build else 'skip'}: {decision.reason}")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as fh:
            fh.write(f"cmux (com.cmux.app) TestFlight twin of {sha[:12]}: {decision.reason}\n")
    if not decision.build:
        return 0
    return cmd_dispatch(sha, base, runner=runner, sleep=sleep, workflow=CMUX_TESTFLIGHT_WORKFLOW)


def cmd_stamp(project_yml: Path, last: str | None) -> int:
    version = marketing_version(project_yml.read_text())
    number = next_build_number(dt.datetime.now(dt.timezone.utc), last)
    print(f"marketing={version}")
    print(f"build_number={number}")
    out = os.environ.get("GITHUB_OUTPUT")
    if out:
        with open(out, "a") as fh:
            fh.write(f"marketing={version}\nbuild_number={number}\n")
    return 0


# ---- builder mini side: watch loop (process, network and filesystem probes) ----

HOME = Path.home()
RUNNER_DIR = Path(os.environ.get("IOS_BUILDER_RUNNER_DIR", HOME / "actions-runner-ios-internal"))
STATE_DIR = Path(os.environ.get("IOS_BUILDER_STATE_DIR", HOME / "Library/Application Support/ios-internal-builder"))
LOG_PATH = Path(os.environ.get("IOS_BUILDER_LOG", HOME / "Library/Logs/ios-internal-builder.log"))
BUILDS_ROOT = Path(os.environ.get("CMUX_MOBILE_BUILDS_ROOT", HOME / "cmux-mobile-builds"))
RUNS_EVERY_S = 300
KEEP = {"_diag": 7 * 86400, "_work/_temp": 86400}
OUTPUT_KEEP_S = 3 * 86400
KEEP_OUTPUTS = 5  # newest *-testflight build folders; older ones beyond these go too (3-day rule aside)
# The pre-rename build root (cnx -> cmux-mobile, 2026-10-20). Nothing reads it any more, but its
# cargo target, xcframeworks and SwiftPM checkouts stayed on disk (cmux23 fell to 39.9 GiB free
# on 2026-10-22 and refused every archive job).
LEGACY_ROOTS = (HOME / "cnx-ios-builds",)
# Below this, an idle builder also trims its caches: failed builds' .work (source and DerivedData),
# xcframeworks beyond the newest KEEP_XCFRAMEWORKS keys, and the cargo target (rebuilt only on an
# xcframework cache miss). SwiftPM checkouts stay. 20 GiB above the admission floor.
PRESSURE_FREE_BYTES = 60 * 1024 ** 3
KEEP_XCFRAMEWORKS = 3


def _log(event: dict) -> None:
    LOG_PATH.parent.mkdir(parents=True, exist_ok=True)
    with LOG_PATH.open("a") as fh:
        fh.write(json.dumps(event, sort_keys=True) + "\n")


def _remove(entry: Path) -> bool:
    try:
        if entry.is_dir() and not entry.is_symlink():
            shutil.rmtree(entry, ignore_errors=True)
        else:
            entry.unlink()
        return True
    except OSError:
        return False


def _discard(entry: Path) -> bool:
    """Move entry into BUILDS_ROOT/.trash (one atomic rename on the same volume), then delete it there.

    A build that starts while a slow delete runs then gets a fresh directory instead of a half-deleted one.
    """
    trash = BUILDS_ROOT / ".trash"
    try:
        trash.mkdir(parents=True, exist_ok=True)
        moved = trash / f"{entry.name}-{os.getpid()}-{time.time_ns()}"
        entry.rename(moved)
    except OSError:
        return False
    return _remove(moved)


def _by_age(folder: Path, suffix: str = "") -> list[Path]:
    """Folder's non-dot children (ending in suffix), newest first. A symlinked folder is not followed."""
    if not folder.is_dir() or folder.is_symlink():
        return []
    entries = []
    for entry in folder.iterdir():
        if entry.name.startswith(".") or not entry.name.endswith(suffix):
            continue
        try:
            entries.append((entry.lstat().st_mtime, entry))
        except OSError:
            continue
    return [e for _, e in sorted(entries, key=lambda pair: pair[0], reverse=True)]


# Any of these means a build may be using the caches. `Runner.Worker` is matched anywhere: after a
# self-update the runner starts it from `bin.<version>/`, not `bin/`, and cmux23 has no other runner.
BUSY_PATTERNS = ("Runner.Worker", "testflight-build.sh", "build-xcframework.sh")


def job_running() -> bool:
    """A runner job or a manual build is in progress: its caches and .work must not move under it."""
    return any(subprocess.run(["pgrep", "-f", pattern], capture_output=True).returncode == 0
               for pattern in BUSY_PATTERNS)


def prune_caches() -> int:
    """Disk-pressure trim, only while no build runs (the concurrency group allows one build)."""
    removed = sum(_remove(root) for root in LEGACY_ROOTS if root.exists() and not root.is_symlink())
    removed += sum(_discard(entry) for entry in _by_age(BUILDS_ROOT / ".work"))
    removed += sum(_discard(entry) for entry in _by_age(BUILDS_ROOT / ".cache/xcframework")[KEEP_XCFRAMEWORKS:])
    target = BUILDS_ROOT / ".cache/cmux-mobile-rust-target"
    if target.is_dir() and not target.is_symlink():
        removed += _discard(target)
    return removed


def _prune(now: float) -> int:
    removed = sum(_remove(entry) for entry in _by_age(BUILDS_ROOT / ".trash"))  # an interrupted _discard
    removed += sum(_remove(entry) for entry in _by_age(BUILDS_ROOT, "-testflight")[KEEP_OUTPUTS:])
    targets = [(RUNNER_DIR / sub, keep) for sub, keep in KEEP.items()]
    targets += [(BUILDS_ROOT, OUTPUT_KEEP_S), (BUILDS_ROOT / ".work", OUTPUT_KEEP_S)]
    for folder, keep in targets:
        if not folder.is_dir():
            continue
        for entry in folder.iterdir():
            if entry.name.startswith("."):  # .cache and .work stay; .work's children are pruned above
                continue
            try:
                if now - entry.lstat().st_mtime <= keep:
                    continue
            except OSError:
                continue
            removed += _remove(entry)
    return removed


def _public_runs() -> list[dict]:
    url = f"https://api.github.com/repos/{REPO}/actions/workflows/ios-internal-nightly.yml/runs?per_page=10"
    req = urllib.request.Request(url, headers={"Accept": "application/vnd.github+json", "User-Agent": "ios-internal-builder"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        data = json.load(resp)
    keep = ("id", "status", "conclusion", "display_title", "created_at", "html_url")
    return [{k: r.get(k) for k in keep} for r in data.get("workflow_runs", [])]


def tick() -> dict:
    STATE_DIR.mkdir(parents=True, exist_ok=True)
    path = STATE_DIR / "status.json"
    prev = json.loads(path.read_text()) if path.exists() else {}
    now = dt.datetime.now(dt.timezone.utc)
    state = {"time": now.isoformat(), "host": os.uname().nodename}
    try:
        line = subprocess.run(["git", "ls-remote", f"https://github.com/{REPO}.git", "refs/heads/feat-cmux-next"],
                              capture_output=True, text=True, timeout=60, check=True).stdout.split()
        state["feat_cmux_next"] = line[0] if line else None
    except Exception as error:  # network blips must not stop the loop
        state["feat_cmux_next"], state["heads_error"] = prev.get("feat_cmux_next"), str(error)
    runs_at = prev.get("runs_at")
    if not runs_at or (now - _parse(runs_at)).total_seconds() >= RUNS_EVERY_S:
        try:
            state["runs"], state["runs_at"] = _public_runs(), now.isoformat()
        except Exception as error:
            state["runs"], state["runs_at"], state["runs_error"] = prev.get("runs", []), runs_at, str(error)
    else:
        state["runs"], state["runs_at"] = prev.get("runs", []), runs_at
    state["runner_alive"] = subprocess.run(["pgrep", "-f", f"{RUNNER_DIR}/bin/Runner.Listener"],
                                           capture_output=True).returncode == 0
    state["pruned"] = _prune(time.time())
    state["free_bytes"] = shutil.disk_usage(HOME).free
    if state["free_bytes"] < PRESSURE_FREE_BYTES and not job_running():
        state["pruned"] += prune_caches()
        state["free_bytes"] = shutil.disk_usage(HOME).free
    reasons = []
    if not state["runner_alive"]:
        reasons.append("runner-down")
    if state["free_bytes"] < MIN_FREE_BYTES:
        reasons.append("disk-low")
    done = [r for r in state["runs"] if r.get("conclusion") not in (None, "cancelled", "skipped")]
    if done and done[0].get("conclusion") == "failure":
        reasons.append("build-failed")
    state["status"], state["reasons"] = ("alert" if reasons else "ok"), reasons
    changed = {k: state.get(k) for k in ("feat_cmux_next", "status", "reasons", "runner_alive")}
    if changed != {k: prev.get(k) for k in changed}:
        _log({"time": state["time"], **changed})
    tmp = path.with_suffix(".tmp")
    tmp.write_text(json.dumps(state, indent=2, sort_keys=True))
    tmp.replace(path)
    return state


def print_status(as_json: bool) -> int:
    path = STATE_DIR / "status.json"
    if not path.exists():
        print("no status yet: the watch loop has not run")
        return 1
    state = json.loads(path.read_text())
    if as_json:
        print(json.dumps(state, indent=2, sort_keys=True))
        return 0
    age = (dt.datetime.now(dt.timezone.utc) - _parse(state["time"])).total_seconds()
    print(f"{state['status'].upper()} {' '.join(state['reasons'])}  (tick {int(age)} s ago on {state['host']})")
    print(f"feat-cmux-next {(state.get('feat_cmux_next') or '?')[:12]}; runner {'up' if state.get('runner_alive') else 'DOWN'};"
          f" disk free {state.get('free_bytes', 0) / 1024 ** 3:.0f} GiB")
    for run in (state.get("runs") or [])[:5]:
        print(f"  {run['status']}/{run.get('conclusion') or '-'} {run['created_at']} {run['display_title']} {run['html_url']}")
    return 0 if state["status"] == "ok" else 2


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--head", required=True)
    p.add_argument("--repo", default=".")
    p.add_argument("--force", action="store_true", help="a person asked: skip the failure backoff")
    d = sub.add_parser("dispatch")
    d.add_argument("--sha", required=True)
    d.add_argument("--base", default="")
    d.add_argument("--submittable", action="store_true", help="the App Review candidate build (gated internal-submission)")
    d.add_argument("--workflow", default=BUILD_WORKFLOW, choices=(BUILD_WORKFLOW, CMUX_TESTFLIGHT_WORKFLOW),
                   help="the builder to dispatch (default cmux INTERNAL's)")
    tw = sub.add_parser("twin", help="from cmux INTERNAL's builder run: start the cmux TestFlight build of the same sha")
    tw.add_argument("--sha", required=True)
    tw.add_argument("--base", default="")
    s = sub.add_parser("stamp")
    s.add_argument("--project-yml", type=Path, default=Path(PROJECT_YML))
    s.add_argument("--last", default=None)
    sub.add_parser("admit")
    w = sub.add_parser("watch")
    w.add_argument("--loop", action="store_true")
    w.add_argument("--interval", type=int, default=60)
    st = sub.add_parser("status")
    st.add_argument("--json", action="store_true")
    args = parser.parse_args(argv)
    if args.cmd == "plan":
        return cmd_plan(args.head, args.repo, force=args.force)
    if args.cmd == "dispatch":
        return cmd_dispatch(args.sha, args.base, submittable=args.submittable, workflow=args.workflow)
    if args.cmd == "twin":
        return cmd_twin(args.sha, args.base)
    if args.cmd == "stamp":
        return cmd_stamp(args.project_yml, args.last)
    if args.cmd == "admit":
        env, disk = dict(os.environ), os.environ.get("GITHUB_WORKSPACE", str(HOME))
        ok, reason = admit(env, shutil.disk_usage(disk).free)
        if not ok and admit(env, MIN_FREE_BYTES)[0]:
            # Only the disk refused an admitted archive job, and that job has not started building
            # (the hook runs first; the concurrency group allows one build): trim caches, re-check.
            try:
                prune_caches()
            except OSError as error:  # a trim error still ends in the plain disk refusal below
                _log({"time": dt.datetime.now(dt.timezone.utc).isoformat(), "error": repr(error)})
            ok, reason = admit(env, shutil.disk_usage(disk).free)
        print(f"ios-internal-builder: {reason}", file=sys.stdout if ok else sys.stderr)
        _log({"time": dt.datetime.now(dt.timezone.utc).isoformat(), "admit": ok, "reason": reason,
              "run": os.environ.get("GITHUB_RUN_ID"), "job": os.environ.get("GITHUB_JOB"),
              "workflow": os.environ.get("GITHUB_WORKFLOW_REF")})
        return 0 if ok else 1
    if args.cmd == "status":
        return print_status(args.json)
    while True:
        try:
            tick()
        except Exception as error:  # keep the loop alive; launchd restarts it if it dies anyway
            _log({"time": dt.datetime.now(dt.timezone.utc).isoformat(), "error": repr(error)})
        if not args.loop:
            return 0
        time.sleep(args.interval)  # the loop's poll period; launchd owns its lifetime


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
