#!/usr/bin/env python3
"""Which recent feat-cmux-next commits pass the nightly-next precheck, read once a tick.

The nightly-next tick ("Request nightly-next promotion on main" in nightly-next-tick.yml) walks
the commits that fast-forward from nightly-next newest-first (it names them in --shas-file; with
nightly-next unread, first-parent commits) and runs each commit's own request-nightly-next.sh. That script
searches for the commit's cmux-tui tree, and for an older published tree when its own is missing
(older-tree-for-tip.sh, a CDN walk over about 80 commits), before it reads the precheck: the build
fleet's Release compile verdict. A commit the fleet has not compiled yet was refused only after that
search. Tick 45821041380 (2026-11-26 12:38Z) took 82-101 s per refused commit, refused 15
("not prechecked yet" or "cannot resolve a published cmux-tui tree"), spent its 900 s walk budget
and promoted nothing, while an older commit was promotable.

This reads the same verdicts first, for the whole walk at once (one GET each, about 60 ms), and
answers per commit, newest first:

  <sha> ask <reason>    the precheck passes (or cannot be read), so its request runs
  <sha> skip <reason>   the commit's request-nightly-next.sh would refuse it on the precheck
  <sha> stop <reason>   nightly-next already contains it: the walk ends there, as the script's
                        "already on nightly-next" ends it

A commit whose app is the published one's (the script's app_unchanged, checked before its precheck)
is asked: its script answers "already on nightly-next" and the walk ends, as before.

It mirrors precheck() in scripts/cmux-next/request-nightly-next.sh (on feat-cmux-next): the commit's
own verdict (pass, fail, superseded and covered by the first later checked tip that passed), else
the nearest first-parent ancestor with a pass or fail verdict, within CMUX_NIGHTLY_NEXT_PRECHECK_DEPTH
(30), standing for it when the app is the same (scripts/ci/nightly_build_inputs.py and the cmux-tui
tree key). A skip is only ever a commit the script refuses too, so no safety check moves: the
script still runs every check on each asked commit (tree published and verified, never behind
nightly-next, strings, marker). Any doubt asks: a commit whose script has no precheck, a service
that does not answer (the script promotes unprechecked then), or a failure of this scan (the tick
then asks every commit, as before).

The pass and fail verdicts it reads go into the script's own per-run cache
(RUNNER_TEMP/nightly-next-precheck-RUN-ATTEMPT/<sha>), so the asked commits' prechecks read nothing
again.

The cmux-tui tree, read the same way (2026-12-01). An asked commit's script first resolves the
commit's own tree (pin-cmux-tui.sh resolve-newest-published over one commit, about 10 s), then
needs its tree-commit marker, and refuses a commit without either. Tick 46637644924 (11:35Z) walked
349 waiting commits: 86 asked ones were refused "the nightly cannot resolve a published cmux-tui
tree for it yet", one after the other, the 900 s walk budget ran out at the 122nd commit, and the
newest commit with a published tree, 86 down, was never reached (5 of the 92 distinct trees above
nightly-next were published; the feed stood on one build for 4.7 h and moved only on a dispatch by
hand). So for every commit the precheck would ask, except the walk's first (the script starts that
tip's missing tree), this reads the commit's tree-commit marker (one GET, in parallel): the object
its script's own check reads, written only for a commit whose tree is published and verified.

  marked                  ask: the commit can be promoted
  no marker (a 404)       within TREE_MARK_WINDOW first parents of the walk's start, its tree keys decide
                          (the sha256 object of its v2, v2-legacy and v1 keys, the first read of
                          the resolver's own check): every key a 404 is a skip with the script's
                          refusal; a published tree asks, so its script starts the run that marks
                          it. Deeper, a skip: no run marks a commit that far from the tip, so its
                          script can only refuse it. So is a commit off the start's first-parent
                          chain (a merged line's, from --shas-file): the run its script starts marks
                          the tip's first parents, and only a run on a commit of its own line (one
                          with it among its first parents) marks it.
  anything else           ask, as before: a read that is not a 200 or a 404, a key that cannot be
                          computed, a commit whose scripts are not the ones this read stands for,
                          or a commit not read within CMUX_NIGHTLY_NEXT_TREE_SCAN_SECONDS (90, and
                          never past what the tick's TICK_SCAN_SECONDS leaves); newest first.

A skip is only ever a commit its script refuses. A commit whose app is the published one's is never
passed over here: its script ends the walk. CMUX_NIGHTLY_NEXT_TREE_SCAN=0 turns the tree read off.
"""
from __future__ import annotations

import argparse
import contextlib
import io
import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

DEFAULT_RESULTS = "https://gh-events.cmux.com/compile-checks/v1"
SCRIPT = "scripts/cmux-next/request-nightly-next.sh"
# The literal line a commit's script carries when it promotes a commit whose verdict is still pending (its precheck
# then stands only for a red verdict; the nightly's own Release compile is the check).
PENDING_PROMOTES = "NIGHTLY_NEXT_PRECHECK_PENDING_DEFAULT=promote"
# The compile-results CDN rejects urllib's and curl's default user agents; the script sends this one.
USER_AGENT = "cmux-ci-fleet-compile-result/1"
# The tree read (module docstring). A commit is passed over on its tree only when its own scripts are the ones
# this read stands for: its request script checks the marker with tree-commit-marker.sh and refuses without it
# (MARKER_CHECK, MARKER_REFUSAL), resolves the commit's own tree and nothing else (TREE_RESOLVE; no channel look)
# and refuses with TREE_REFUSAL; its tree-commit-marker.sh and pin-cmux-tui.sh read the objects below from the
# default base (MARKER_OBJECT_READ, TREE_OBJECT_READ, TREE_BASE_LINE, MARKER_BASE_LINE); and its tree key script
# is the walked checkout's own.
DEFAULT_TREE_BASE = "https://files.cmux.com/cmux-tui"
TREE_TARGET = "aarch64-apple-darwin"
TREE_KEY_SCRIPT = "scripts/ci/cmux_tui_tree_key.py"
TREE_KEY_VERSIONS = ("v2", "v2-legacy", "v1")
PIN_SCRIPT = "scripts/cmux-next/pin-cmux-tui.sh"
MARKER_SCRIPT = "scripts/cmux-next/tree-commit-marker.sh"
TREE_RESOLVE = 'CMUX_TUI_TREE_SEARCH_COMMITS=1 bash "$script_dir/pin-cmux-tui.sh" resolve-newest-published'
TREE_REFUSAL = "the nightly cannot resolve a published cmux-tui tree for it yet"
MARKER_CHECK = 'bash "$script_dir/tree-commit-marker.sh" check "$1"'
MARKER_REFUSAL = "its tree is ready but it has no tree-commit marker yet"
# NIGHTLY_NEXT_TREE_FALLBACK (RFD 0021 step 1, cmux#75531): the script requests a commit whose own tree is missing on
# the newest published tree, so a missing tree alone is no refusal this read can stand for.
TREE_NOT_STOOD_FOR = ("CMUX_TUI_TREE_CHANNEL_LOOK", "NIGHTLY_NEXT_TREE_FALLBACK")
TREE_OBJECT_READ = 'download "$BASE/tree/$key/cmux-tui-$TARGET.sha256'
TREE_BASE_LINE = 'BASE="${CMUX_TUI_PIN_BASE:-https://files.cmux.com/cmux-tui}"'
MARKER_OBJECT_READ = 'url="$base/tree-commits/$sha.json"'
MARKER_BASE_LINE = 'base="${CMUX_TUI_PIN_BASE:-https://files.cmux.com/cmux-tui}"'
# cmux-tui-artifacts.yml's mark-tree-commits marks the ready commits within 40 first parents of its own commit and
# of the branch tip (tree-commit-marker.sh write --window 40 --tip-branch): a commit deeper than that from the tip
# gets no marker from the run its script would start.
TREE_MARK_WINDOW = 40
TREE_USER_AGENT = "cmux-ci-nightly-next-tree-scan/1"
APP_UNCHANGED = "nothing that reaches the app changed since the published nightly-next"
TREE_SCAN_MARGIN = 20  # seconds kept for the reads in flight at the bound and for printing the plan


def git(*args: str, cwd: Path, stdin: str | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(["git", *args], cwd=cwd, input=stdin, capture_output=True, text=True)


def parse_verdict(status: int, body: bytes, sha: str, repo: str) -> str:
    """fleet_verdict's answer: pass, fail, pending, superseded, none or down."""
    if status == 404:
        return "none"
    if status in (429, 503):
        return "pending"
    if status != 200:
        return "down"
    try:
        record = json.loads(body)
    except ValueError:
        return "none"
    if (
        not isinstance(record, dict)
        or record.get("sha") != sha
        or record.get("repo") != repo
        or record.get("recipe_version") != 2
        or record.get("configuration") != "release-onone"
    ):
        return "none"
    state = record.get("state")
    if state in ("pass", "fail"):
        return state
    if state in ("queued", "running", "deferred", "", None):
        return "pending"
    if state == "superseded":
        return "superseded"
    return "none"


class Scan:
    def __init__(self, workspace: Path, repo: str, results: str, depth: int, cache: Path | None):
        self.workspace = workspace
        self.repo = repo
        self.results = results.rstrip("/")
        self.depth = depth
        self.cache = cache
        self.verdicts: dict[str, str] = {}
        self.keys: dict[str, str | None] = {}
        self.has_precheck: dict[str, bool] = {}
        self.pending_promotes: dict[str, bool] = {}
        self.classifier = None
        self.tree_base = (os.environ.get("CMUX_NIGHTLY_NEXT_TREE_BASE") or DEFAULT_TREE_BASE).rstrip("/")
        self.blob_answers: dict[tuple, bool] = {}
        self.own_key_script: str | None = None
        # HEAD's first-parent chain, newest first, once (set by main): a walked commit's
        # ancestors and later tips are slices of it, not a git call each.
        self.chain: list[str] = []
        self.position: dict[str, int] = {}

    # The tree read. Every answer that is not "all of the commit's keys are a confirmed 404" asks.

    def blobs(self, sha: str, paths: tuple[str, ...]) -> tuple[str, ...] | None:
        """The object ids of paths at sha, from one git call; None when sha lacks one of them."""
        out = git("rev-parse", *(f"{sha}:{path}" for path in paths), cwd=self.workspace)
        ids = tuple(out.stdout.split())
        return ids if out.returncode == 0 and len(ids) == len(paths) and all(len(i) == 40 for i in ids) else None

    def blob_has(self, oid: str, needles: tuple[str, ...], absent: tuple[str, ...] = ()) -> bool:
        kept = (oid, needles, absent)
        if kept not in self.blob_answers:
            shown = git("cat-file", "blob", oid, cwd=self.workspace)
            self.blob_answers[kept] = (
                shown.returncode == 0
                and all(needle in shown.stdout for needle in needles)
                and not any(needle in shown.stdout for needle in absent)
            )
        return self.blob_answers[kept]

    def tree_read_stands_for(self, sha: str) -> bool:
        """The commit's own scripts answer as this read does (the constants above)."""
        if self.own_key_script is None:
            own = self.blobs("HEAD", (TREE_KEY_SCRIPT,))
            self.own_key_script = own[0] if own else ""
        ids = self.blobs(sha, (TREE_KEY_SCRIPT, SCRIPT, PIN_SCRIPT, MARKER_SCRIPT))
        if ids is None or not self.own_key_script or ids[0] != self.own_key_script:
            return False
        return (
            self.blob_has(ids[1], (TREE_RESOLVE, TREE_REFUSAL, MARKER_CHECK, MARKER_REFUSAL), TREE_NOT_STOOD_FOR)
            and self.blob_has(ids[2], (TREE_OBJECT_READ, TREE_BASE_LINE))
            and self.blob_has(ids[3], (MARKER_OBJECT_READ, MARKER_BASE_LINE))
        )

    def read_object(self, url: str) -> tuple[int, bytes]:
        """(status, body) of one GET; status 0 when no answer came."""
        request = urllib.request.Request(f"{url}?t={int(time.time())}", headers={"User-Agent": TREE_USER_AGENT})
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                return response.status, response.read()
        except urllib.error.HTTPError as error:
            error.close()
            return error.code, b""
        except (urllib.error.URLError, OSError, ValueError):
            return 0, b""

    def marker_state(self, sha: str) -> str:
        """marked, unmarked (a 404) or unknown: tree-commit-marker.sh check's read of the commit's marker."""
        status, body = self.read_object(f"{self.tree_base}/tree-commits/{sha}.json")
        if status == 404:
            return "unmarked"
        if status != 200:
            return "unknown"
        try:
            marker = json.loads(body)
        except ValueError:
            return "unknown"
        return "marked" if isinstance(marker, dict) and marker.get("commit") == sha else "unknown"

    def tree_keys(self, sha: str) -> list[str] | None:
        """The commit's v2, v2-legacy and v1 keys, as its resolver tries them; None when one cannot be computed."""
        keys = []
        for version in TREE_KEY_VERSIONS:
            try:
                out = subprocess.run(
                    [sys.executable, str(self.workspace / TREE_KEY_SCRIPT), "--version", version, sha],
                    cwd=self.workspace, capture_output=True, text=True, timeout=20,
                )
            except (OSError, subprocess.SubprocessError):
                return None
            key = out.stdout.strip()
            if out.returncode != 0 or len(key) != 40 or any(c not in "0123456789abcdef" for c in key):
                return None
            keys.append(key)
        self.keys.setdefault(sha, keys[0])
        return keys

    def tree_key_state(self, key: str) -> str:
        """published, absent (a 404) or unknown, for one key's sha256 object: verify_published_key's first read."""
        status, _ = self.read_object(f"{self.tree_base}/tree/{key}/cmux-tui-{TREE_TARGET}.sha256")
        return {200: "published", 404: "absent"}.get(status, "unknown")

    def trees_not_ready(self, asked: list[tuple[int, str]], seconds: float) -> dict[str, str]:
        """Why the walk passes over a commit on its tree (module docstring), for the (depth, sha) pairs the
        precheck would ask; depth counts first parents from the walk's start, None for a commit off that chain.
        A commit left out is asked."""
        deadline = time.monotonic() + seconds

        def in_time(read, unread):
            return lambda item: unread if time.monotonic() >= deadline else read(item)

        shas = [sha for _, sha in asked]
        with ThreadPoolExecutor(max_workers=8) as pool:
            stood = dict(zip(shas, pool.map(in_time(self.tree_read_stands_for, False), shas)))
            readable = [sha for sha in shas if stood[sha]]
            markers = dict(zip(readable, pool.map(in_time(self.marker_state, "unknown"), readable)))
            # A miss is read once more before a commit is passed over on it: the edge can answer an object
            # written a moment ago with the miss it kept (the query string asks past it).
            unmarked = [sha for sha in readable if markers[sha] == "unmarked"]
            unmarked = [sha for sha, again in zip(unmarked, pool.map(in_time(self.marker_state, "unknown"), unmarked))
                        if again == "unmarked"]
            near = [sha for depth, sha in asked if sha in set(unmarked) and depth is not None
                    and depth <= TREE_MARK_WINDOW]
            off_chain = {sha for depth, sha in asked if depth is None}
            keyed = dict(zip(near, pool.map(in_time(self.tree_keys, None), near)))
            wanted = list(dict.fromkeys(key for keys in keyed.values() if keys for key in keys))
            states = dict(zip(wanted, pool.map(in_time(self.tree_key_state, "unknown"), wanted)))
            missing = {sha: keys[0] for sha, keys in keyed.items()
                       if keys and all(states.get(key) == "absent" for key in keys)}
            again = list(dict.fromkeys(missing.values()))
            still = dict(zip(again, pool.map(in_time(self.tree_key_state, "unknown"), again)))
        reasons = {sha: f"{TREE_REFUSAL} (its tree {key[:12]} is not published)"
                   for sha, key in missing.items() if still.get(key) == "absent"}
        for sha in set(unmarked) - set(near):
            if sha in off_chain:
                reasons[sha] = ("no tree-commit marker for it yet: it is on a merged line, off the tip's first parents, "
                                "where only a cmux-tui artifacts run on its own line marks it")
                continue
            reasons[sha] = ("no tree-commit marker for it yet: its cmux-tui tree is not published, or was published "
                            f"with the commit more than {TREE_MARK_WINDOW} commits from the tip, where no run marks it")
        return reasons

    def read_verdict(self, sha: str) -> str:
        if self.cache is not None:
            kept = self.cache / sha
            try:
                word = kept.read_text(encoding="utf-8").strip()
                if word in ("pass", "fail"):
                    return word
            except OSError:
                pass
        url = f"{self.results}/{sha}?repo={urllib.parse.quote(self.repo, safe='')}"
        request = urllib.request.Request(url, headers={"User-Agent": USER_AGENT})
        try:
            with urllib.request.urlopen(request, timeout=20) as response:
                word = parse_verdict(response.status, response.read(), sha, self.repo)
        except urllib.error.HTTPError as error:
            word = parse_verdict(error.code, b"", sha, self.repo)
        except (urllib.error.URLError, OSError, ValueError):
            word = "down"
        if self.cache is not None and word in ("pass", "fail"):
            try:
                tmp = self.cache / f"{sha}.{os.getpid()}"
                tmp.write_text(word + "\n", encoding="utf-8")
                tmp.replace(self.cache / sha)
            except OSError:
                pass
        return word

    def prefetch(self, shas: list[str]) -> None:
        todo = [sha for sha in dict.fromkeys(shas) if sha not in self.verdicts]
        with ThreadPoolExecutor(max_workers=4) as pool:
            for sha, word in zip(todo, pool.map(self.read_verdict, todo)):
                self.verdicts[sha] = word
        # A busy or failed answer is read once more, one at a time: a burst refused is not a verdict,
        # and a commit passed over on one costs the tick its promotion.
        for sha in todo:
            if self.verdicts[sha] in ("pending", "down"):
                self.verdicts[sha] = self.read_verdict(sha)

    def verdict(self, sha: str) -> str:
        if sha not in self.verdicts:
            self.verdicts[sha] = self.read_verdict(sha)
        return self.verdicts[sha]

    def tree_key(self, sha: str) -> str | None:
        if sha not in self.keys:
            out = subprocess.run(
                [sys.executable, str(self.workspace / "scripts/ci/cmux_tui_tree_key.py"), "--version", "v2", sha],
                cwd=self.workspace, capture_output=True, text=True,
            )
            key = out.stdout.strip()
            self.keys[sha] = key if out.returncode == 0 and len(key) == 40 else None
        return self.keys[sha]

    def same_app(self, base: str, sha: str) -> bool:
        """same_app <base> <sha> of the script: nothing that reaches the app changed."""
        on_chain = base in self.position and sha in self.position and self.position[base] > self.position[sha]
        if not on_chain and git("merge-base", "--is-ancestor", base, sha, cwd=self.workspace).returncode != 0:
            return False
        classifier = self.workspace / "scripts/ci/nightly_build_inputs.py"
        if not classifier.is_file():
            return False
        diff = git("diff", "--no-renames", "--name-only", base, sha, cwd=self.workspace)
        if diff.returncode != 0:
            return False
        if not diff.stdout.strip():
            return True
        if self.inputs_changed([line for line in diff.stdout.splitlines() if line.strip()]):
            return False
        key_base, key_sha = self.tree_key(base), self.tree_key(sha)
        return key_base is not None and key_base == key_sha

    def inputs_changed(self, paths: list[str]) -> bool:
        """scripts/ci/nightly_build_inputs.py's answer, in this process: its start-up (about 0.4 s)
        once per commit was most of a 120-commit scan. Any error counts as changed."""
        if self.classifier is None:
            try:
                sys.path.insert(0, str(self.workspace / "scripts/ci"))
                import nightly_build_inputs  # noqa: PLC0415 - the checkout's own copy

                self.classifier = nightly_build_inputs.build_inputs_changed
            except Exception:  # noqa: BLE001 - an unreadable classifier never skips a commit
                self.classifier = False
        if self.classifier is False:
            return True
        try:
            with contextlib.redirect_stdout(sys.stderr), contextlib.redirect_stderr(io.StringIO()):
                changed, _ = self.classifier(paths, self.workspace)
        except Exception:  # noqa: BLE001
            return True
        return bool(changed)

    def script_has_precheck(self, sha: str) -> bool:
        if sha not in self.has_precheck:
            shown = git("show", f"{sha}:{SCRIPT}", cwd=self.workspace)
            self.has_precheck[sha] = shown.returncode == 0 and "fleet_verdict" in shown.stdout
            self.pending_promotes[sha] = shown.returncode == 0 and PENDING_PROMOTES in shown.stdout.splitlines()
        return self.has_precheck[sha]

    def script_promotes_pending(self, sha: str) -> bool:
        """The commit's script promotes a commit whose verdict is pending (NIGHTLY_NEXT_PRECHECK_PENDING, default
        promote in that script; this scan's own environment may say wait)."""
        self.script_has_precheck(sha)
        return self.pending_promotes.get(sha, False) and os.environ.get("NIGHTLY_NEXT_PRECHECK_PENDING") != "wait"

    def app_unchanged(self, sha: str, published: str, promoted: str) -> bool:
        """app_unchanged <sha> of the script, which answers before its precheck."""
        if not published or published == sha or not self.commit_known(published):
            return False
        if not self.same_app(published, sha):
            return False
        if promoted and promoted != published and git(
            "merge-base", "--is-ancestor", promoted, published, cwd=self.workspace
        ).returncode != 0:
            return self.commit_known(promoted) and self.same_app(promoted, sha)
        return True

    def commit_known(self, sha: str) -> bool:
        return git("cat-file", "-e", f"{sha}^{{commit}}", cwd=self.workspace).returncode == 0

    def decide(self, sha: str, tip: str, published: str = "", promoted: str = "") -> tuple[str, str]:
        verdict, reason = self.decide_precheck(sha, tip, published, promoted)
        if verdict == "skip" and reason.startswith("not prechecked yet") and self.script_promotes_pending(sha):
            # Its script promotes it anyway: the nightly's own Release compile is its check (a red one publishes
            # nothing), so the walk asks it. A red verdict still skips.
            return "ask", f"{reason}; its request-nightly-next.sh promotes a pending commit (NIGHTLY_NEXT_PRECHECK_PENDING)"
        return verdict, reason

    def decide_precheck(self, sha: str, tip: str, published: str = "", promoted: str = "") -> tuple[str, str]:
        if not self.script_has_precheck(sha):
            return "ask", "its request-nightly-next.sh has no precheck"
        if self.app_unchanged(sha, published, promoted):
            return "ask", APP_UNCHANGED
        word = self.verdict(sha)
        if word == "pass":
            return "ask", "the build fleet compiled it in Release"
        if word == "fail":
            return "skip", "precheck red: the build fleet's Release compile of it failed"
        if word == "down":
            return "ask", "the compile results service did not answer (the script promotes it unprechecked)"
        if word == "superseded":
            if sha in self.position and self.chain and self.chain[0] == tip:
                newer_tips = self.chain[: self.position[sha]][::-1]
            else:
                newer_tips = git(
                    "rev-list", "--first-parent", "--ancestry-path", "--reverse", f"{sha}..{tip}", cwd=self.workspace
                ).stdout.split()
            for newer in newer_tips[: self.depth]:
                covering = self.verdict(newer)
                if covering == "pass":
                    return "ask", f"its push was superseded by {newer[:12]}, whose Release compile passed"
                if covering in ("fail", "pending", "down"):
                    break
        at = self.position.get(sha)
        if at is not None and len(self.chain) >= at + 1 + self.depth:
            ancestors = self.chain[at + 1 : at + 1 + self.depth]
        else:
            ancestors = git("rev-list", "--first-parent", "-n", str(self.depth), f"{sha}^", cwd=self.workspace).stdout.split()
        for ancestor in ancestors:
            nearest = self.verdict(ancestor)
            if nearest not in ("pass", "fail"):
                continue
            if not self.same_app(ancestor, sha):
                return "skip", (
                    f"not prechecked yet: no Release compile verdict for it yet "
                    f"(the nearest one, {ancestor[:12]}, compiled another app)"
                )
            if nearest == "pass":
                return "ask", f"the build fleet compiled {ancestor[:12]} in Release, and nothing that reaches the app changed since"
            return "skip", f"precheck red: the build fleet's Release compile of {ancestor[:12]} failed, and nothing that reaches the app changed since"
        return "skip", "not prechecked yet: no Release compile verdict for it or the ancestors read yet"


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--repo", required=True)
    parser.add_argument("--workspace", default=".", help="the feat-cmux-next checkout the tick walks (its HEAD is the walk's start)")
    parser.add_argument("--commits", type=int, default=120, help="first-parent commits the walk covers (no --shas-file)")
    parser.add_argument("--shas-file", default="",
                        help="the commits the walk covers, newest first, one per line: the tick's commits that "
                             "fast-forward from nightly-next. Replaces --commits")
    parser.add_argument("--promoted", default="", help="nightly-next's commit, when it is in this history")
    parser.add_argument("--published", default="", help="the commit the nightly-next tag points at (its feed's last publish)")
    args = parser.parse_args(argv)
    started = time.monotonic()
    workspace = Path(args.workspace).resolve()
    depth_raw = os.environ.get("CMUX_NIGHTLY_NEXT_PRECHECK_DEPTH", "30")
    depth = int(depth_raw) if depth_raw.isdigit() else 30
    results = os.environ.get("CMUX_NIGHTLY_NEXT_PRECHECK_RESULTS") or DEFAULT_RESULTS
    cache = None
    if os.environ.get("GITHUB_RUN_ID"):
        base = os.environ.get("RUNNER_TEMP") or os.environ.get("TMPDIR") or "/tmp"
        cache = Path(base) / f"nightly-next-precheck-{os.environ['GITHUB_RUN_ID']}-{os.environ.get('GITHUB_RUN_ATTEMPT') or '1'}"
        try:
            cache.mkdir(parents=True, exist_ok=True)
        except OSError:
            cache = None
    tip_read = git("rev-parse", "HEAD", cwd=workspace)
    if args.shas_file:
        try:
            shas = Path(args.shas_file).read_text(encoding="utf-8").split()
        except OSError as error:
            print(f"error: could not read the walk's commits ({error})", file=sys.stderr)
            return 1
        walked = tip_read
    else:
        walked = git("rev-list", "--first-parent", "-n", str(args.commits), "HEAD", cwd=workspace)
        shas = walked.stdout.split()
    if tip_read.returncode != 0 or walked.returncode != 0:
        print("error: could not read the walk's history", file=sys.stderr)
        return 1
    tip = tip_read.stdout.strip()
    scan = Scan(workspace, args.repo, results, depth, cache)
    # Every verdict the walk can need, in parallel: the walk, HEAD's first-parent chain as far, and depth
    # ancestors past its end (the precheck's nearest checked ancestor is a first-parent one).
    more = git("rev-list", "--first-parent", "-n", str(len(shas) + depth), "HEAD", cwd=workspace)
    if more.returncode == 0:
        scan.chain = more.stdout.split()
        scan.position = {commit: i for i, commit in enumerate(scan.chain)}
    scan.prefetch([*shas, *scan.chain])
    promoted = args.promoted if len(args.promoted) == 40 else ""
    published = args.published if len(args.published) == 40 else ""
    plan: list[tuple[str, str, str]] = []
    for sha in shas:
        if promoted and git("merge-base", "--is-ancestor", sha, promoted, cwd=workspace).returncode == 0:
            plan.append((sha, "stop", f"it is already on nightly-next ({promoted[:12]})"))
            break
        plan.append((sha, *scan.decide(sha, tip, published, promoted)))
    # The tree, for the commits the walk would ask (module docstring). Never the walk's first commit (its script
    # starts a missing tree's publisher for the branch tip), nor one whose app is already published (its script
    # ends the walk).
    not_ready: dict[str, str] = {}
    seconds_raw = os.environ.get("CMUX_NIGHTLY_NEXT_TREE_SCAN_SECONDS", "90")
    seconds = float(seconds_raw) if seconds_raw.isdigit() else 90.0
    # Inside the tick's bound on this whole scan (TICK_SCAN_SECONDS, its `timeout`): a scan the tick stops is a
    # scan that answered nothing, so the tree read takes only what the precheck left, less TREE_SCAN_MARGIN.
    whole_raw = os.environ.get("TICK_SCAN_SECONDS", "")
    if whole_raw.isdigit():
        seconds = min(seconds, int(whole_raw) - (time.monotonic() - started) - TREE_SCAN_MARGIN)
    if os.environ.get("CMUX_NIGHTLY_NEXT_TREE_SCAN", "1") != "0" and seconds > 0:
        # The marking window counts first parents from the start (what the runs mark), not places in the walk:
        # a walk from --shas-file interleaves merged lines' commits, which have no first-parent depth.
        # An unread chain (a failed rev-list) counts places, as before.
        asked = [(scan.position.get(sha) if scan.position else place, sha)
                 for place, (sha, verdict, reason) in enumerate(plan)
                 if place > 0 and verdict == "ask" and reason != APP_UNCHANGED]
        try:
            not_ready = scan.trees_not_ready(asked, seconds)
        except Exception as error:  # noqa: BLE001 - a failed tree read never skips a commit
            print(f"warning: the tree read failed ({error}); every prechecked commit is asked", file=sys.stderr)
    for sha, verdict, reason in plan:
        if sha in not_ready:
            verdict, reason = "skip", not_ready[sha]
        print(f"{sha} {verdict} {reason}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
