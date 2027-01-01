#!/usr/bin/env python3
"""The nightly-next tick reads the precheck once and walks to the newest prechecked commit.

Tick 45821041380 (2026-11-26 12:38Z) ran request-nightly-next.sh on 15 feat-cmux-next commits
newest-first, 82-101 s each: every one searched for its cmux-tui tree (and an older one) before it
read the build fleet's Release compile verdict, and every one was refused "not prechecked yet". The
900 s walk budget ran out before an older, prechecked commit, and nothing was promoted.

scripts/ci/nightly_next_precheck_scan.py reads those verdicts for the whole walk first, and the
tick's walk passes over a commit its script would refuse on the precheck. These tests check the
scan against precheck()'s rules (a scratch repository and a local results service) and the tick's
step against a fake scan and a fake request script.
"""
from __future__ import annotations

import http.server
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest import mock
from pathlib import Path

import importlib.util

import yaml

ROOT = Path(__file__).resolve().parents[1]
# Every git this file runs (the 200-commit fixture source, its clones, the step's own git) starts no detached
# `git maintenance run --auto`: one still writing in the source broke setUp's clone (docs: temp-repo-git-maintenance).
_FIXTURE = importlib.util.spec_from_file_location("git_fixture_env", Path(__file__).resolve().with_name("git_fixture_env.py"))
_FIXTURE.loader.exec_module(importlib.util.module_from_spec(_FIXTURE))
SCAN = ROOT / "scripts" / "ci" / "nightly_next_precheck_scan.py"
TICK = ROOT / ".github" / "workflows" / "nightly-next-tick.yml"
STEP = "Request nightly-next promotion on main"
REPO = "example/repo"

# The checkout's own helpers, as the scan finds them on feat-cmux-next: a path under app/ reaches
# the app, and every commit has one tree key.
FAKE_CLASSIFIER = '''
def build_inputs_changed(paths, root=None):
    hit = next((p for p in paths if p.startswith("app/")), None)
    return (hit is not None, f"{hit} reaches the app" if hit else "nothing reaches the app")
'''
FAKE_TREE_KEY = 'import sys\nprint("f" * 40)\n'
REQUEST_WITH_PRECHECK = "#!/usr/bin/env bash\nfleet_verdict() { :; }\n"


class Server(http.server.ThreadingHTTPServer):
    # The scan reads in parallel: the default backlog of 5 refuses some of its connections on macOS, and a read
    # with no answer asks, so a test of a skip would fail on the test's own server.
    request_queue_size = 128
    daemon_threads = True


class Results(http.server.BaseHTTPRequestHandler):
    records: dict[str, tuple[int, dict | None]] = {}
    hits: list[str] = []

    def do_GET(self) -> None:  # noqa: N802
        sha = self.path.split("?")[0].rsplit("/", 1)[-1]
        Results.hits.append(sha)
        code, record = Results.records.get(sha, (404, None))
        body = json.dumps(record).encode() if record is not None else b"not found"
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args) -> None:
        pass


def record(sha: str, state: str) -> tuple[int, dict]:
    return 200, {"sha": sha, "repo": REPO, "recipe_version": 2, "configuration": "release-onone", "state": state}


class ScanCase(unittest.TestCase):
    """The scratch repository and the local results service; ScanTests and TreeScanTests scan it."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.server = Server(("127.0.0.1", 0), Results)
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()
        cls.url = f"http://127.0.0.1:{cls.server.server_address[1]}/compile-checks/v1"

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="precheck-scan-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        Results.records = {}
        Results.hits = []
        self.git("init", "-q", "-b", "main")
        (self.repo / "scripts/ci").mkdir(parents=True)
        (self.repo / "scripts/cmux-next").mkdir(parents=True)
        (self.repo / "scripts/ci/nightly_build_inputs.py").write_text(FAKE_CLASSIFIER)
        (self.repo / "scripts/ci/cmux_tui_tree_key.py").write_text(FAKE_TREE_KEY)
        (self.repo / "scripts/cmux-next/request-nightly-next.sh").write_text(REQUEST_WITH_PRECHECK)
        self.commits: list[str] = []  # oldest first

    def git(self, *args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args],
            check=True, capture_output=True, text=True,
        ).stdout.strip()

    def commit(self, path: str) -> str:
        target = self.repo / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(f"{len(self.commits)}\n")
        self.git("add", "-A")
        self.git("commit", "-q", "-m", f"c{len(self.commits)}")
        sha = self.git("rev-parse", "HEAD")
        self.commits.append(sha)
        return sha

    def scan(self, *extra: str, **more: str) -> dict[str, tuple[str, str]]:
        env = {k: v for k, v in os.environ.items() if not k.startswith(("GITHUB_", "CMUX_NIGHTLY_NEXT_"))}
        env["CMUX_NIGHTLY_NEXT_PRECHECK_RESULTS"] = self.url
        env.update(more)
        out = subprocess.run(
            [sys.executable, str(SCAN), "--repo", REPO, "--workspace", str(self.repo), *extra],
            env=env, capture_output=True, text=True, timeout=60,
        )
        self.assertEqual(out.returncode, 0, out.stderr)
        plan: dict[str, tuple[str, str]] = {}
        for line in out.stdout.splitlines():
            sha, verdict, reason = line.split(" ", 2)
            plan[sha] = (verdict, reason)
        return plan


class ScanTests(ScanCase):
    def test_tick_45821041380_walks_past_unchecked_commits_to_the_newest_green_one(self) -> None:
        green = self.commit("app/a.swift")
        Results.records[green] = record(green, "pass")
        unchecked = [self.commit("app/b.swift") for _ in range(5)]
        plan = self.scan()
        for sha in unchecked:
            self.assertEqual(plan[sha][0], "skip", plan[sha])
            self.assertIn("not prechecked yet", plan[sha][1])
            self.assertIn(green[:12], plan[sha][1])
        self.assertEqual(plan[green], ("ask", "the build fleet compiled it in Release"))

    def test_a_compile_break_is_passed_over_for_the_newest_green_commit(self) -> None:
        green = self.commit("app/a.swift")
        Results.records[green] = record(green, "pass")
        red = self.commit("app/b.swift")
        Results.records[red] = record(red, "fail")
        after_red = self.commit("docs/readme.md")  # no app change: the red verdict stands for it
        plan = self.scan()
        self.assertEqual(plan[red][0], "skip")
        self.assertIn("precheck red", plan[red][1])
        self.assertEqual(plan[after_red][0], "skip")
        self.assertIn(f"compile of {red[:12]} failed", plan[after_red][1])
        self.assertEqual(plan[green][0], "ask")

    def test_an_app_unchanged_descendant_of_a_green_commit_is_asked(self) -> None:
        green = self.commit("app/a.swift")
        Results.records[green] = record(green, "pass")
        docs = self.commit("docs/readme.md")
        plan = self.scan()
        self.assertEqual(plan[docs][0], "ask")
        self.assertIn(f"compiled {green[:12]} in Release", plan[docs][1])

    def test_a_superseded_commit_is_covered_by_the_next_checked_tip(self) -> None:
        base = self.commit("app/a.swift")
        superseded = self.commit("app/b.swift")
        covering = self.commit("app/c.swift")
        Results.records[superseded] = record(superseded, "superseded")
        Results.records[covering] = record(covering, "pass")
        plan = self.scan()
        self.assertEqual(plan[superseded][0], "ask")
        self.assertIn(covering[:12], plan[superseded][1])
        self.assertEqual(plan[base][0], "skip")

    def test_a_hung_running_compile_does_not_hold_the_promotion_of_an_older_green_commit(self) -> None:
        # 2026-11-29: nightly-next sat at 45a777e from 12:52Z with 261 commits waiting while a fleet
        # Release compile (job 5168d278, fss-1129-063908-27, from 11:42Z) stayed "running": its worker
        # kept renewing the lease. Every later push was superseded by the newest tip, whose compile
        # was deferred behind it. The hung run must not stand for its descendants, and the walk must
        # still reach the newest commit the fleet compiled green.
        green = self.commit("app/a.swift")
        Results.records[green] = record(green, "pass")
        hung = self.commit("app/b.swift")
        Results.records[hung] = record(hung, "running")
        superseded = [self.commit(f"app/s{i}.swift") for i in range(3)]
        tip = self.commit("app/tip.swift")
        Results.records[tip] = record(tip, "deferred")
        for sha in superseded:
            Results.records[sha] = (200, {**record(sha, "superseded")[1], "superseded_by": tip})
        plan = self.scan()
        self.assertEqual(plan[green], ("ask", "the build fleet compiled it in Release"))
        for sha in [hung, *superseded, tip]:
            self.assertEqual(plan[sha][0], "skip", plan[sha])
            self.assertIn("not prechecked yet", plan[sha][1])
            self.assertIn(green[:12], plan[sha][1], "names the green commit it stopped at")

    def test_a_hung_running_compile_is_not_a_verdict_for_its_app_unchanged_descendants(self) -> None:
        green = self.commit("app/a.swift")
        Results.records[green] = record(green, "pass")
        hung = self.commit("app/b.swift")
        Results.records[hung] = record(hung, "running")
        docs = self.commit("docs/readme.md")
        plan = self.scan()
        # The running record is passed over as no verdict; the nearest verdict is green's, and the
        # app changed since (app/b.swift), so docs is not prechecked. green is still asked.
        self.assertEqual(plan[docs][0], "skip", plan[docs])
        self.assertEqual(plan[hung][0], "skip", plan[hung])
        self.assertEqual(plan[green][0], "ask")

    def test_an_unreadable_service_asks_every_commit(self) -> None:
        sha = self.commit("app/a.swift")
        Results.records[sha] = (500, None)
        plan = self.scan()
        self.assertEqual(plan[sha][0], "ask")
        self.assertIn("did not answer", plan[sha][1])

    def test_a_busy_answer_is_read_again_before_a_commit_is_passed_over(self) -> None:
        sha = self.commit("app/a.swift")
        Results.records[sha] = (429, None)
        self.scan()
        self.assertEqual(Results.hits.count(sha), 2)

    def test_a_commit_whose_script_has_no_precheck_is_asked(self) -> None:
        (self.repo / "scripts/cmux-next/request-nightly-next.sh").write_text("#!/usr/bin/env bash\n")
        sha = self.commit("app/a.swift")
        plan = self.scan()
        self.assertEqual(plan[sha][0], "ask")

    def test_a_script_that_promotes_pending_is_asked_before_its_compile_result_lands(self) -> None:
        # Leo: "how much more can we just fold these into builds themselves and union the steps?"
        (self.repo / "scripts/cmux-next/request-nightly-next.sh").write_text(
            REQUEST_WITH_PRECHECK + "NIGHTLY_NEXT_PRECHECK_PENDING_DEFAULT=promote\n"
        )
        red = self.commit("app/a.swift")
        Results.records[red] = record(red, "fail")
        pending = self.commit("app/b.swift")
        plan = self.scan()
        self.assertEqual(plan[pending][0], "ask", plan[pending])
        self.assertEqual(plan[red][0], "skip", plan[red])
        self.assertIn("precheck red", plan[red][1])
        os.environ["NIGHTLY_NEXT_PRECHECK_PENDING"] = "wait"
        self.addCleanup(os.environ.pop, "NIGHTLY_NEXT_PRECHECK_PENDING", None)
        plan = self.scan()
        self.assertEqual(plan[pending][0], "skip", plan[pending])
        self.assertIn("not prechecked yet", plan[pending][1])

    def test_the_walk_stops_at_nightly_next(self) -> None:
        promoted = self.commit("app/a.swift")
        newer = self.commit("app/b.swift")
        plan = self.scan("--promoted", promoted)
        self.assertEqual(plan[newer][0], "skip")
        self.assertEqual(plan[promoted][0], "stop")
        self.assertEqual(len(plan), 2)

    def test_an_app_already_published_is_asked_so_its_script_ends_the_walk(self) -> None:
        published = self.commit("app/a.swift")
        docs = self.commit("docs/readme.md")
        plan = self.scan("--published", published)
        self.assertEqual(plan[docs][0], "ask")
        self.assertIn("published nightly-next", plan[docs][1])

    def test_verdicts_go_into_the_scripts_per_run_cache(self) -> None:
        green = self.commit("app/a.swift")
        Results.records[green] = record(green, "pass")
        env = {k: v for k, v in os.environ.items() if not k.startswith(("GITHUB_", "CMUX_NIGHTLY_NEXT_"))}
        env.update(CMUX_NIGHTLY_NEXT_PRECHECK_RESULTS=self.url, GITHUB_RUN_ID="7", GITHUB_RUN_ATTEMPT="1", RUNNER_TEMP=str(self.tmp))
        subprocess.run([sys.executable, str(SCAN), "--repo", REPO, "--workspace", str(self.repo)], env=env, check=True, capture_output=True)
        self.assertEqual((self.tmp / "nightly-next-precheck-7-1" / green).read_text().strip(), "pass")

    def test_the_whole_walk_reads_each_verdict_once(self) -> None:
        for i in range(40):
            self.commit(f"app/{i}.swift")
        self.scan()
        self.assertEqual(len(Results.hits), len(set(Results.hits)))


# The tick's step with a fake scan (its plan from $PLAN) and a fake request script.
FAKE_SCAN = """import os, sys
sys.stdout.write(open(os.environ["PLAN"]).read())
sys.exit(int(os.environ.get("SCAN_RC", "0")))
"""
FAKE_REQUEST = """#!/usr/bin/env bash
# The tick refuses a commit whose script has no web bundle check (#60513);
# these fakes stand for a current script, so they carry its definition line.
web_bundles_green() { return 0; }
sha="$2"
echo "$sha" >> "$ASKED"
case "$(cat "$BEHAVIOR/$sha" 2>/dev/null)" in
  request) echo "requested nightly-next promotion of ${sha:0:12}" ;;
  unchanged) echo "not requesting ${sha:0:12}: nothing that reaches the app changed since the published nightly-next, so its app is already on nightly-next" ;;
  *) echo "not promoting ${sha:0:12}: the nightly cannot resolve a published cmux-tui tree for it yet" ;;
esac
"""


# A tree key per commit and version, from the commit's own tree.txt, as cmux_tui_tree_key.py keys a revision.
KEYED_TREE_KEY = '''
import hashlib, subprocess, sys
version, rev = sys.argv[2], sys.argv[3]
text = subprocess.run(["git", "show", f"{rev}:tree.txt"], capture_output=True, text=True, check=True).stdout
print(hashlib.sha1(f"{version} {text}".encode()).hexdigest())
'''
# The lines of the real scripts the tree read stands for (scan constants TREE_RESOLVE, TREE_REFUSAL,
# MARKER_CHECK, MARKER_REFUSAL, TREE_OBJECT_READ, TREE_BASE_LINE, MARKER_OBJECT_READ, MARKER_BASE_LINE).
REQUEST_WITH_TREE = REQUEST_WITH_PRECHECK + """
if ! resolved="$(env CMUX_TUI_TREE_DISPATCH=0 \\
    CMUX_TUI_TREE_SEARCH_COMMITS=1 bash "$script_dir/pin-cmux-tui.sh" resolve-newest-published 2>&1)"; then
  echo "not promoting ${sha:0:12}: the nightly cannot resolve a published cmux-tui tree for it yet"
fi
if ! bash "$script_dir/tree-commit-marker.sh" check "$1"; then
  echo "not promoting ${sha:0:12}: its tree is ready but it has no tree-commit marker yet"
fi
"""
PIN_WITH_TREE = """#!/usr/bin/env bash
BASE="${CMUX_TUI_PIN_BASE:-https://files.cmux.com/cmux-tui}"
download "$BASE/tree/$key/cmux-tui-$TARGET.sha256?t=$(date +%s)" "$dir/sha256"
"""
MARKER_WITH_TREE = """#!/usr/bin/env bash
base="${CMUX_TUI_PIN_BASE:-https://files.cmux.com/cmux-tui}"
url="$base/tree-commits/$sha.json"
"""
MARK_WINDOW = 40  # the scan's TREE_MARK_WINDOW


class Trees(http.server.BaseHTTPRequestHandler):
    published: set[str] = set()  # tree keys
    marked: set[str] = set()  # commits
    bodies: dict[str, dict] = {}  # commit -> the marker served for it
    answers: dict[str, int] = {}  # key or commit -> a status other than 200 or 404
    hits: list[str] = []

    def do_GET(self) -> None:  # noqa: N802
        parts = self.path.split("?")[0].strip("/").split("/")
        if len(parts) >= 3 and parts[-3] == "tree":
            name = parts[-2]
            code, body = (200, b"a" * 64 + b"\n") if name in Trees.published else (404, b"no")
        else:
            name = parts[-1].removesuffix(".json")
            marker = Trees.bodies.get(name) or ({"commit": name} if name in Trees.marked else None)
            code, body = (200, json.dumps(marker).encode()) if marker else (404, b"no")
        Trees.hits.append(name)
        if name in Trees.answers:
            code, body = Trees.answers[name], b"no"
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args) -> None:
        pass


class TreeScanTests(ScanCase):
    """Tick 46637644924 (2026-12-01 11:35Z): 349 commits waited, 86 asked ones were refused one by one for an
    unpublished cmux-tui tree, the 900 s walk ended at the 122nd, and the newest commit with a published tree,
    86 down, was never asked. The scan reads each asked commit's tree-commit marker (and, near the tip, its
    tree keys) and the walk passes over a commit its script can only refuse."""

    @classmethod
    def setUpClass(cls) -> None:
        super().setUpClass()
        cls.trees = Server(("127.0.0.1", 0), Trees)
        threading.Thread(target=cls.trees.serve_forever, daemon=True).start()
        cls.tree_base = f"http://127.0.0.1:{cls.trees.server_address[1]}/cmux-tui"

    @classmethod
    def tearDownClass(cls) -> None:
        cls.trees.shutdown()
        super().tearDownClass()

    def setUp(self) -> None:
        super().setUp()
        Trees.published, Trees.marked, Trees.bodies, Trees.answers, Trees.hits = set(), set(), {}, {}, []
        (self.repo / "scripts/ci/cmux_tui_tree_key.py").write_text(KEYED_TREE_KEY)
        (self.repo / "scripts/cmux-next/request-nightly-next.sh").write_text(REQUEST_WITH_TREE)
        (self.repo / "scripts/cmux-next/pin-cmux-tui.sh").write_text(PIN_WITH_TREE)
        (self.repo / "scripts/cmux-next/tree-commit-marker.sh").write_text(MARKER_WITH_TREE)

    def scan(self, *extra: str, **more: str) -> dict[str, tuple[str, str]]:
        more.setdefault("CMUX_NIGHTLY_NEXT_TREE_BASE", self.tree_base)
        return super().scan(*extra, **more)

    def tree_commit(self, tree: str) -> str:
        (self.repo / "tree.txt").write_text(tree + "\n")
        sha = self.commit("app/a.swift")
        Results.records[sha] = record(sha, "pass")
        return sha

    def bury(self, commits: int = MARK_WINDOW) -> None:
        """Put `commits` more commits, each marked, above the ones so far."""
        for n in range(commits):
            Trees.marked.add(self.tree_commit(f"above {len(self.commits)} {n}"))

    def key(self, sha: str, version: str = "v2") -> str:
        return subprocess.run(
            [sys.executable, str(self.repo / "scripts/ci/cmux_tui_tree_key.py"), "--version", version, sha],
            cwd=self.repo, check=True, capture_output=True, text=True,
        ).stdout.strip()

    def test_tick_46637644924_passes_over_unmarked_commits_to_the_newest_marked_one(self) -> None:
        marked = self.tree_commit("t0")
        unmarked_deep = [self.tree_commit(f"deep{n}") for n in range(3)]
        self.bury(MARK_WINDOW - 3)
        unpublished_near = [self.tree_commit(f"near{n}") for n in range(3)]
        tip = self.tree_commit("t-tip")
        Trees.marked.add(marked)
        plan = self.scan()
        for sha in unmarked_deep:
            self.assertEqual(plan[sha][0], "skip", plan[sha])
            # The NOW row's tick-tree-wait reading keys on these words.
            self.assertIn("cmux-tui tree", plan[sha][1])
            self.assertIn("no tree-commit marker", plan[sha][1])
            self.assertNotIn(self.key(sha), Trees.hits)  # no key is read for a deep commit
        for sha in unpublished_near:
            self.assertEqual(plan[sha][0], "skip", plan[sha])
            self.assertIn("the nightly cannot resolve a published cmux-tui tree for it yet", plan[sha][1])
            self.assertIn(self.key(sha)[:12], plan[sha][1])
        self.assertEqual(plan[marked][0], "ask", plan[marked])
        # The walk's first commit is always asked: its script starts the tip's missing tree.
        self.assertEqual(plan[tip][0], "ask", plan[tip])
        self.assertNotIn(tip, Trees.hits)

    def test_a_published_tree_near_the_tip_is_asked_so_its_script_gets_it_marked(self) -> None:
        for version in ("v2", "v2-legacy", "v1"):
            with self.subTest(version=version):
                old = self.tree_commit(f"old-{version}")
                self.tree_commit(f"tip-{version}")
                Trees.published = {self.key(old, version)}
                self.assertEqual(self.scan()[old][0], "ask")

    def walk_file(self, *shas: str) -> str:
        """The tick's walk (--shas-file): the commits that fast-forward from nightly-next, newest first."""
        path = self.tmp / "walk.txt"
        path.write_text("".join(f"{sha}\n" for sha in shas))
        return str(path)

    def merge_side(self) -> str:
        """Merge branch `side` into main as the second parent (main's tree kept, as no conflict matters here)."""
        self.git("checkout", "-q", "main")
        self.git("merge", "-q", "--no-ff", "-s", "ours", "-m", "Merge origin/feat-cmux-next into feat-cmux-next", "side")
        return self.git("rev-parse", "HEAD")

    def test_a_merged_line_commit_without_a_marker_is_passed_over_and_a_marked_one_asked(self) -> None:
        # The run a commit's script starts marks the tip's first parents; a merged line's commit is marked only by a
        # run on its own line, so one without a marker can only be refused.
        base = self.tree_commit("base")
        self.git("checkout", "-q", "-b", "side", base)
        unmarked = self.tree_commit("side-unmarked")
        marked = self.tree_commit("side-marked")
        Trees.marked.add(marked)
        Trees.published = {self.key(unmarked)}
        self.git("checkout", "-q", "main")
        first_parent = self.tree_commit("first-parent")
        merge = self.merge_side()
        tip = self.tree_commit("tip")
        plan = self.scan("--shas-file", self.walk_file(tip, merge, marked, unmarked, first_parent))
        self.assertEqual(set(plan), {tip, merge, marked, unmarked, first_parent})
        self.assertEqual(plan[unmarked][0], "skip", plan[unmarked])
        self.assertIn("on a merged line", plan[unmarked][1])
        self.assertEqual(plan[marked][0], "ask", plan[marked])
        self.assertEqual(plan[tip][0], "ask", plan[tip])

    def test_the_marking_window_counts_first_parents_not_places_in_the_walk(self) -> None:
        # 45 commits of a merged line sit between the tip and a first-parent commit 4 first parents down: the run
        # its script starts still marks it, so its published tree asks.
        old = self.tree_commit("old")
        Trees.published = {self.key(old)}
        self.git("checkout", "-q", "-b", "side", old)
        self.bury(45)
        side = self.git("rev-list", "--first-parent", f"{old}..side").split()
        self.git("checkout", "-q", "main")
        above = [self.tree_commit(f"above{n}") for n in range(2)]
        merge = self.merge_side()
        tip = self.tree_commit("tip")
        walk = [tip, merge, *side, *reversed(above), old]
        self.assertGreater(walk.index(old), MARK_WINDOW)
        plan = self.scan("--shas-file", self.walk_file(*walk))
        self.assertEqual(plan[old][0], "ask", plan[old])

    def test_a_published_tree_deeper_than_the_marking_window_is_passed_over(self) -> None:
        old = self.tree_commit("old")
        Trees.published = {self.key(old)}
        self.bury(MARK_WINDOW)
        self.assertEqual(self.scan()[old][0], "ask")  # MARK_WINDOW commits down: still inside
        self.bury(1)
        plan = self.scan()
        self.assertEqual(plan[old][0], "skip", plan[old])
        self.assertIn("more than 40 commits from the tip", plan[old][1])

    def test_a_read_that_is_not_a_200_or_a_404_asks(self) -> None:
        near = self.tree_commit("t1")
        self.tree_commit("t-tip")
        for code in (403, 500, 503):
            for name in (near, self.key(near)):
                with self.subTest(code=code, name=name):
                    Trees.answers = {name: code}
                    self.assertEqual(self.scan()[near][0], "ask")
        Trees.answers = {}
        self.bury()
        for code in (403, 500, 503):
            with self.subTest(code=code, deep=True):
                Trees.answers = {near: code}
                self.assertEqual(self.scan()[near][0], "ask")

    def test_a_marker_for_another_commit_asks(self) -> None:
        old = self.tree_commit("t1")
        self.bury(MARK_WINDOW + 1)
        Trees.bodies = {old: {"commit": "0" * 40}}
        self.assertEqual(self.scan()[old][0], "ask")
        Trees.bodies = {}
        self.assertEqual(self.scan()[old][0], "skip")

    def test_an_unreachable_tree_store_asks(self) -> None:
        old = self.tree_commit("t1")
        self.bury(MARK_WINDOW + 1)
        plan = self.scan(CMUX_NIGHTLY_NEXT_TREE_BASE="http://127.0.0.1:9/cmux-tui")
        self.assertEqual(plan[old][0], "ask")

    def test_a_commit_whose_scripts_this_read_does_not_stand_for_is_asked(self) -> None:
        cases = {
            "scripts/cmux-next/request-nightly-next.sh": [
                (REQUEST_WITH_TREE, REQUEST_WITH_TREE + "CMUX_TUI_TREE_CHANNEL_LOOK=1\n"),
                (REQUEST_WITH_TREE, REQUEST_WITH_TREE.replace('tree-commit-marker.sh" check', 'tree-commit-marker.sh" look')),
            ],
            "scripts/cmux-next/pin-cmux-tui.sh": [
                (PIN_WITH_TREE, PIN_WITH_TREE.replace("cmux-tui-$TARGET.sha256", "$TARGET.digest")),
            ],
            "scripts/cmux-next/tree-commit-marker.sh": [
                (MARKER_WITH_TREE, MARKER_WITH_TREE.replace("tree-commits/$sha.json", "ready/$sha")),
            ],
            # Keyed by another revision of the key script: its keys are not this checkout's to compute.
            "scripts/ci/cmux_tui_tree_key.py": [(KEYED_TREE_KEY, KEYED_TREE_KEY + "# another revision\n")],
        }
        for path, pairs in cases.items():
            for n, (ours, theirs) in enumerate(pairs):
                with self.subTest(path=path, n=n):
                    (self.repo / path).write_text(theirs)
                    other = self.tree_commit(f"other {path} {n}")
                    (self.repo / path).write_text(ours)
                    self.tree_commit(f"tip {path} {n}")
                    self.assertEqual(self.scan()[other][0], "ask")

    def test_a_precheck_skip_is_not_read_for_its_tree(self) -> None:
        red = self.tree_commit("t1")
        Results.records[red] = record(red, "fail")
        self.tree_commit("t-tip")
        plan = self.scan()
        self.assertEqual(plan[red][0], "skip")
        self.assertIn("precheck red", plan[red][1])
        self.assertNotIn(red, Trees.hits)

    def test_the_tree_read_turns_off_and_a_spent_bound_asks(self) -> None:
        old = self.tree_commit("t1")
        self.tree_commit("t-tip")
        self.assertEqual(self.scan()[old][0], "skip")
        self.assertEqual(self.scan(CMUX_NIGHTLY_NEXT_TREE_SCAN="0")[old][0], "ask")
        self.assertEqual(self.scan(CMUX_NIGHTLY_NEXT_TREE_SCAN_SECONDS="0")[old][0], "ask")
        # The tick stops a scan at TICK_SCAN_SECONDS and then has no plan at all: with too little of it left,
        # the tree is not read and the precheck's plan still goes out.
        self.assertEqual(self.scan(TICK_SCAN_SECONDS="15")[old][0], "ask")
        self.assertEqual(self.scan(TICK_SCAN_SECONDS="180")[old][0], "skip")


def request_step() -> dict:
    steps = yaml.safe_load(TICK.read_text(encoding="utf-8"))["jobs"]["request"]["steps"]
    return next(step for step in steps if step.get("name") == STEP)


def assert_step_requests_without_runner_github_output(case: unittest.TestCase, run) -> None:
    """The fleet's Linux pool (cmux-ci job 8a125209dd8160074c3ac9e0) sets no GITHUB_OUTPUT, and the step's `set -u`
    died on it ("GITHUB_OUTPUT: unbound variable") in nine tests of this file. Each class's run_step gives the step its
    own output file under RUNNER_TEMP, so it neither depends on nor writes into the runner's: with the runner's unset,
    a requesting walk exits 0 and writes requested=true there."""
    with mock.patch.dict(os.environ):
        os.environ.pop("GITHUB_OUTPUT", None)
        result = run()
    case.assertEqual(result.returncode, 0, result.stdout + result.stderr)
    out = case.runner_temp / "github-output"
    case.assertTrue(out.is_file(), "the step wrote no output file under RUNNER_TEMP")
    case.assertIn("requested=true", out.read_text().splitlines())


@unittest.skipUnless(shutil.which("timeout") and shutil.which("git"), "needs coreutils timeout and git")
class TickWalkTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="tick-walk-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        self.behavior = self.tmp / "behavior"
        self.bin = self.tmp / "bin"
        self.runner_temp = self.tmp / "runner"
        for d in (self.repo, self.behavior, self.bin, self.runner_temp):
            d.mkdir()
        gh = self.bin / "gh"
        gh.write_text("#!/usr/bin/env bash\nexit 0\n")
        gh.chmod(0o755)
        git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "init", "-q", "-b", "main"], check=True)
        script = self.repo / "scripts/cmux-next/request-nightly-next.sh"
        script.parent.mkdir(parents=True)
        script.write_text(FAKE_REQUEST)
        script.chmod(0o755)
        self.shas: list[str] = []
        for i in range(5):
            (self.repo / "n.txt").write_text(str(i))
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-q", "-m", f"c{i}"], check=True)
            self.shas.append(subprocess.run([*git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip())
        self.shas.reverse()  # newest first, as the walk goes
        # main's tooling, untracked beside the walked checkout as in the job.
        tooling = self.repo / ".tick-tooling/scripts/ci"
        tooling.mkdir(parents=True)
        (tooling / "nightly_next_precheck_scan.py").write_text(FAKE_SCAN)
        self.plan = self.tmp / "plan.txt"
        self.asked = self.tmp / "asked.txt"
        self.asked.write_text("")
        self.script = self.tmp / "step.sh"
        self.script.write_text(request_step()["run"])

    def run_step(self, plan: list[tuple[int, str]], behave: dict[int, str], **env: str) -> subprocess.CompletedProcess:
        self.plan.write_text("".join(f"{self.shas[i]} {verdict} because\n" for i, verdict in plan))
        for i, kind in behave.items():
            (self.behavior / self.shas[i]).write_text(kind)
        full = {k: str(v) for k, v in request_step().get("env", {}).items()}
        full.update(os.environ)
        full.update(
            PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            RUNNER_TEMP=str(self.runner_temp), GITHUB_OUTPUT=str(self.runner_temp / "github-output"),
            GITHUB_REPOSITORY=REPO,
            BEHAVIOR=str(self.behavior),
            PLAN=str(self.plan),
            ASKED=str(self.asked),
            GIT_TERMINAL_PROMPT="0",
        )
        full.update(env)
        return subprocess.run(["bash", str(self.script)], cwd=self.repo, env=full, capture_output=True, text=True, timeout=60)

    def asked_commits(self) -> list[str]:
        return self.asked.read_text().split()

    def test_the_step_runs_where_the_runner_set_no_github_output(self) -> None:
        assert_step_requests_without_runner_github_output(
            self, lambda: self.run_step([(0, "skip"), (1, "skip"), (2, "skip"), (3, "ask"), (4, "ask")], {3: "request"}))

    def test_unprechecked_commits_are_passed_over_without_their_request(self) -> None:
        result = self.run_step([(0, "skip"), (1, "skip"), (2, "skip"), (3, "ask"), (4, "ask")], {3: "request"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.asked_commits(), [self.shas[3]])
        self.assertIn(f"requested nightly-next promotion of {self.shas[3][:12]}", result.stdout)
        self.assertIn(f"not promoting {self.shas[0][:12]}: because (read before the walk; its request was not run)", result.stdout)
        self.assertIn("precheck scan: 2 to ask, 3 passed over", result.stdout)

    def test_an_asked_commit_refused_on_its_tree_moves_the_walk_on(self) -> None:
        result = self.run_step([(0, "skip"), (1, "ask"), (2, "skip"), (3, "ask"), (4, "ask")], {3: "request"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.asked_commits(), [self.shas[1], self.shas[3]])

    def test_the_walk_ends_at_nightly_next(self) -> None:
        result = self.run_step([(0, "skip"), (1, "stop")], {})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.asked_commits(), [])
        self.assertIn("::warning title=nightly-next tick::no newer feat-cmux-next commit is promotable (1 refused)", result.stdout)

    def test_a_failed_scan_asks_every_commit(self) -> None:
        result = self.run_step([(0, "skip"), (1, "skip")], {2: "request"}, SCAN_RC="1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("the precheck scan failed; every commit is asked", result.stdout)
        self.assertEqual(self.asked_commits(), self.shas[:3])

    def test_a_commit_the_scan_did_not_name_is_asked(self) -> None:
        result = self.run_step([(0, "skip")], {1: "request"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.asked_commits(), [self.shas[1]])

    def test_a_commit_whose_script_predates_the_web_bundle_check_is_refused_unasked(self) -> None:
        # #60513: d5599c721e05's script had no web_bundles_green, ran no web
        # check, and was promoted. The walk refuses such a commit and goes on.
        script = self.repo / "scripts/cmux-next/request-nightly-next.sh"
        script.write_text(FAKE_REQUEST.replace("web_bundles_green() { return 0; }\n", ""))
        git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "commit", "-q", "-am", "old script"], check=True)
        old = subprocess.run([*git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()
        self.plan.write_text(f"{old} ask because\n")
        (self.behavior / old).write_text("request")
        result = self.run_step([(0, "ask")], {0: "request"})
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"not promoting {old[:12]}: its request-nightly-next.sh predates the web bundle check (#60088)", result.stdout)
        self.assertEqual(self.asked_commits(), [self.shas[0]])
        self.assertIn(f"requested nightly-next promotion of {self.shas[0][:12]}", result.stdout)


FAKE_SCAN_ARGS = """import os, sys
open(os.environ["SCAN_ARGS"], "w").write(" ".join(sys.argv[1:]))
"""


@unittest.skipUnless(shutil.which("timeout") and shutil.which("git"), "needs coreutils timeout and git")
class TickWalkReachesNightlyNextTests(unittest.TestCase):
    """2026-11-28: the feed sat at ececce733689 from 23:33Z while 184 commits landed. The 150-deep
    checkout no longer held nightly-next and the walk stopped at 120 commits, so the newest green
    commit just above nightly-next was never asked: "0 to ask, 120 passed over" every tick."""

    def git(self, cwd: Path, *args: str) -> str:
        return subprocess.run(
            ["git", "-C", str(cwd), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false", *args],
            check=True, capture_output=True, text=True,
        ).stdout.strip()

    def test_the_fixture_git_runs_no_detached_maintenance(self):
        # Release-notary on cmux#82339 (job 151097970402): setUp's bare clone of the 200-commit source died with
        # "fatal: failed to copy file to .../origin.git/objects/maintenance.lock": a commit's detached
        # `git maintenance run --auto` was still writing into the source. Every git this test runs must see it off.
        out = subprocess.run(["git", "-C", str(self.tmp / "source"), "config", "--get", "maintenance.auto"],
                             capture_output=True, text=True).stdout.strip()
        self.assertEqual(out, "false")

    def test_the_step_runs_where_the_runner_set_no_github_output(self):
        assert_step_requests_without_runner_github_output(self, self.run_step)

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="tick-reach-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        source = self.tmp / "source"
        source.mkdir()
        self.git(source, "init", "-q", "-b", "feat-cmux-next")
        script = source / "scripts/cmux-next/request-nightly-next.sh"
        script.parent.mkdir(parents=True)
        script.write_text(FAKE_REQUEST)
        script.chmod(0o755)
        self.shas: list[str] = []
        for i in range(200):
            (source / "n.txt").write_text(str(i))
            self.git(source, "add", "-A")
            self.git(source, "commit", "-q", "-m", f"c{i}")
            self.shas.append(self.git(source, "rev-parse", "HEAD"))
        self.shas.reverse()  # newest first
        # nightly-next 185 commits behind, the newest green commit right above it.
        self.promoted = self.shas[185]
        self.green = self.shas[184]
        self.git(source, "branch", "nightly-next", self.promoted)
        self.origin = self.tmp / "origin.git"
        subprocess.run(["git", "clone", "-q", "--bare", str(source), str(self.origin)], check=True)
        self.repo = self.tmp / "repo"
        # The job's checkout: 150 deep, so nightly-next is not in it.
        subprocess.run(["git", "clone", "-q", "--depth", "150", "--branch", "feat-cmux-next",
                        f"file://{self.origin}", str(self.repo)], check=True)
        self.assertNotEqual(subprocess.run(["git", "-C", str(self.repo), "cat-file", "-e", f"{self.promoted}^{{commit}}"],
                                           capture_output=True).returncode, 0)
        tooling = self.repo / ".tick-tooling/scripts/ci"
        tooling.mkdir(parents=True)
        (tooling / "nightly_next_precheck_scan.py").write_text(FAKE_SCAN_ARGS + FAKE_SCAN)
        self.bin = self.tmp / "bin"
        self.runner_temp = self.tmp / "runner"
        self.behavior = self.tmp / "behavior"
        for d in (self.bin, self.runner_temp, self.behavior):
            d.mkdir()
        gh = self.bin / "gh"
        gh.write_text("#!/usr/bin/env bash\nexit 0\n")
        gh.chmod(0o755)
        self.plan = self.tmp / "plan.txt"
        self.asked = self.tmp / "asked.txt"
        self.asked.write_text("")
        self.args = self.tmp / "scan-args.txt"
        self.script = self.tmp / "step.sh"
        self.script.write_text(request_step()["run"])

    def run_step(self, **env: str) -> subprocess.CompletedProcess:
        # Every commit above the green one red ("skip"), as the scan read them on 2026-11-28.
        self.plan.write_text("".join(f"{sha} skip because\n" for sha in self.shas[:184])
                             + f"{self.green} ask because\n{self.promoted} stop because\n")
        (self.behavior / self.green).write_text("request")
        full = {k: str(v) for k, v in request_step().get("env", {}).items()}
        full.update(os.environ)
        full.update(PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}", RUNNER_TEMP=str(self.runner_temp), GITHUB_OUTPUT=str(self.runner_temp / "github-output"),
                    GITHUB_REPOSITORY=REPO, BEHAVIOR=str(self.behavior), PLAN=str(self.plan), ASKED=str(self.asked),
                    SCAN_ARGS=str(self.args), GIT_TERMINAL_PROMPT="0")
        full.update(env)
        return subprocess.run(["bash", str(self.script)], cwd=self.repo, env=full, capture_output=True, text=True, timeout=120)

    def scanned(self) -> list[str]:
        """The commits the step named to the scan (--shas-file), newest first."""
        args = self.args.read_text().split()
        return Path(args[args.index("--shas-file") + 1]).read_text().split()

    def test_the_walk_deepens_to_nightly_next_and_asks_the_green_commit_above_it(self) -> None:
        result = self.run_step()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"walking 185 of the 185 commits above nightly-next ({self.promoted[:12]})", result.stdout)
        self.assertEqual(self.scanned(), self.shas[:185])
        self.assertIn(f"--promoted {self.promoted}", self.args.read_text())
        self.assertEqual(self.asked.read_text().split(), [self.green])
        self.assertIn(f"requested nightly-next promotion of {self.green[:12]}", result.stdout)

    def test_the_walk_is_bounded(self) -> None:
        result = self.run_step(TICK_WALK_MAX_COMMITS="150")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.scanned(), self.shas[:150])
        self.assertEqual(self.asked.read_text().split(), [])

    def test_a_nightly_next_read_but_never_fetched_asks_nothing(self) -> None:
        # git ls-remote reads nightly-next, every deepening fetch fails: no commit's fast-forward from it can be
        # checked, so the step asks none (a first-parent walk would ask lines without it).
        broken = self.tmp / "broken-fetch"
        broken.mkdir()
        (broken / "timeout").write_text("#!/usr/bin/env bash\n"
                                        'for arg; do [[ "$arg" == fetch ]] && exit 128; done\n'
                                        f'exec {shutil.which("timeout")} "$@"\n')
        (broken / "timeout").chmod(0o755)
        result = self.run_step(PATH=f"{broken}{os.pathsep}{self.bin}{os.pathsep}{os.environ['PATH']}")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"nightly-next ({self.promoted[:12]}) is not in this checkout after deepening it", result.stdout)
        self.assertEqual(self.asked.read_text().split(), [])
        self.assertFalse(self.args.exists(), "no walk, so no scan")


@unittest.skipUnless(shutil.which("timeout") and shutil.which("git"), "needs coreutils timeout and git")
class TickWalkFastForwardTests(unittest.TestCase):
    """2026-12-02: feat-cmux-next's merges put another line first (b79ee596 = merge(189a241e, fa6e01e7), "Merge
    origin/feat-cmux-next (fa6e01e7) into feat-cmux-next"). The walk went down first parents, onto a line that does not
    hold nightly-next, and asked its published 5a182f9b and 30f11258: main's promote job refused each ("not an
    ancestor (diverged)") and the NIGHTLY stood still 14:24-14:58Z and again at 15:32Z.

    The same shape here: nightly-next N on the second parent's line, a published commit S1 on the first parent's
    line that does not hold N, and two published commits above N (O0, then O1). The tick asks only commits that
    fast-forward from N, newest first, and requests the newest published one."""

    def git(self, *args: str, when: int | None = None) -> str:
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
               "GIT_COMMITTER_EMAIL": "t@t"}
        if when is not None:
            env["GIT_AUTHOR_DATE"] = env["GIT_COMMITTER_DATE"] = f"@{1_796_200_000 + when * 60} +0000"
        return subprocess.run(["git", "-C", str(self.repo), "-c", "commit.gpgsign=false", *args],
                              check=True, capture_output=True, text=True, env=env).stdout.strip()

    def commit(self, name: str, when: int) -> str:
        (self.repo / f"{name}.txt").write_text(name)
        self.git("add", "-A")
        self.git("commit", "-q", "-m", name, when=when)
        return self.git("rev-parse", "HEAD")

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="tick-ff-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        self.repo.mkdir()
        self.git("init", "-q", "-b", "feat-cmux-next")
        script = self.repo / "scripts/cmux-next/request-nightly-next.sh"
        script.parent.mkdir(parents=True)
        script.write_text(FAKE_REQUEST)
        script.chmod(0o755)
        # Every commit's tree key is $TREE_KEY when the test sets it; unset, no key (the walk asks every commit).
        key = self.repo / "scripts/ci/cmux_tui_tree_key.py"
        key.parent.mkdir(parents=True)
        key.write_text('import os, sys\nkey = os.environ.get("TREE_KEY")\nprint(key) if key else sys.exit(1)\n')
        c = self.c = {}
        c["B"] = self.commit("B", 0)
        c["N"] = self.commit("N", 10)  # nightly-next
        self.git("checkout", "-q", "-b", "side", c["B"])
        c["S1"] = self.commit("S1", 20)  # the other line: published, but it does not hold N (5a182f9b, 30f11258)
        self.git("checkout", "-q", "feat-cmux-next")
        c["O0"] = self.commit("O0", 30)
        self.git("checkout", "-q", "side")
        c["S2"] = self.commit("S2", 40)
        self.git("checkout", "-q", "feat-cmux-next")
        c["O1"] = self.commit("O1", 50)
        # The local line first, origin's (with N) second, as b79ee596 and a3272be5 were made.
        self.git("checkout", "-q", "side")
        self.git("merge", "-q", "--no-ff", "-m", "Merge origin/feat-cmux-next into feat-cmux-next", c["O1"], when=60)
        c["M"] = self.git("rev-parse", "HEAD")
        c["T"] = self.commit("T", 70)  # the tip, its tree still building
        self.assertEqual(self.git("rev-list", "--first-parent", "HEAD").split()[:4], [c["T"], c["M"], c["S2"], c["S1"]])
        origin = self.tmp / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True)
        self.git("remote", "add", "origin", str(origin))
        self.git("push", "-q", "origin", f"{c['N']}:refs/heads/nightly-next")
        tooling = self.repo / ".tick-tooling/scripts/ci"
        tooling.mkdir(parents=True)
        (tooling / "nightly_next_precheck_scan.py").write_text(FAKE_SCAN)
        self.plan = self.tmp / "plan.txt"
        self.plan.write_text("")  # the scan passes nothing over: every commit the walk names is asked
        self.behavior = self.tmp / "behavior"
        self.bin = self.tmp / "bin"
        self.runner_temp = self.tmp / "runner"
        for d in (self.behavior, self.bin, self.runner_temp):
            d.mkdir()
        gh = self.bin / "gh"
        gh.write_text("#!/usr/bin/env bash\nexit 0\n")
        gh.chmod(0o755)
        self.asked = self.tmp / "asked.txt"
        self.asked.write_text("")
        self.script = self.tmp / "step.sh"
        self.script.write_text(request_step()["run"])

    def run_step(self, published: tuple[str, ...], **env: str) -> subprocess.CompletedProcess:
        for name in published:
            (self.behavior / self.c[name]).write_text("request")
        full = {k: str(v) for k, v in request_step().get("env", {}).items()}
        full.update(os.environ)
        full.update(PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}", RUNNER_TEMP=str(self.runner_temp), GITHUB_OUTPUT=str(self.runner_temp / "github-output"),
                    GITHUB_REPOSITORY=REPO, BEHAVIOR=str(self.behavior), PLAN=str(self.plan), ASKED=str(self.asked),
                    GIT_TERMINAL_PROMPT="0")
        full.pop("TREE_KEY", None)
        full.update(env)
        return subprocess.run(["bash", str(self.script)], cwd=self.repo, env=full, capture_output=True, text=True,
                              timeout=60)

    def names(self, shas: list[str]) -> list[str]:
        by_sha = {sha: name for name, sha in self.c.items()}
        return [by_sha.get(sha, sha[:12]) for sha in shas]

    def test_the_step_runs_where_the_runner_set_no_github_output(self) -> None:
        assert_step_requests_without_runner_github_output(self, lambda: self.run_step(published=("S1", "O0", "O1")))

    def test_the_newest_published_commit_above_nightly_next_is_requested_never_another_line_s(self) -> None:
        result = self.run_step(published=("S1", "O0", "O1"))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn(f"requested nightly-next promotion of {self.c['S1'][:12]}", result.stdout,
                         "S1 does not hold nightly-next: main's promote job refuses it as diverged")
        self.assertIn(f"requested nightly-next promotion of {self.c['O1'][:12]}", result.stdout)
        self.assertEqual(self.names(self.asked.read_text().split()), ["T", "M", "O1"])

    def test_with_no_published_tree_above_nightly_next_it_says_so_and_asks_the_tip_first(self) -> None:
        # The other line's tree is published; nothing that fast-forwards from nightly-next has one.
        result = self.run_step(published=("S1",))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("requested nightly-next promotion", result.stdout)
        asked = self.names(self.asked.read_text().split())
        self.assertEqual(asked[0], "T", "the tip's request is the one that starts its tree build (backfill)")
        self.assertEqual(sorted(asked), sorted(["T", "M", "O1", "O0"]))
        self.assertIn(f"No commit that fast-forwards from nightly-next ({self.c['N'][:12]}) has a published, "
                      "marked cmux-tui tree yet", result.stdout)

    def test_a_tip_whose_parents_both_hold_nightly_next_waits_for_its_tree_never_a_diverged_commit(self) -> None:
        # 15:41-15:58Z: the tip 2a3d60a7 = merge(28bc64b3, 5ec3000b), both parents above nightly-next 5085b3e0, its
        # tree 322b12d5 not published yet. The first-parent walk went on down to 30f11258 (published, on the line
        # without nightly-next) and requested it four times. Here: T2 = merge(T, O2), both above N; only the other
        # line's S1 is published.
        self.git("checkout", "-q", "feat-cmux-next")
        o2 = self.c["O2"] = self.commit("O2", 75)
        self.git("checkout", "-q", "side")
        self.git("merge", "-q", "--no-ff", "-m", "Merge origin/feat-cmux-next into feat-cmux-next", o2, when=80)
        self.c["T2"] = self.git("rev-parse", "HEAD")
        for parent in self.git("rev-list", "--parents", "-n", "1", "HEAD").split()[1:]:
            self.git("merge-base", "--is-ancestor", self.c["N"], parent)
        result = self.run_step(published=("S1",))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("requested nightly-next promotion", result.stdout)
        asked = self.names(self.asked.read_text().split())
        self.assertEqual(asked[0], "T2", "the tip's request starts its tree build (backfill)")
        self.assertEqual(sorted(asked), sorted(["T2", "T", "O2", "M", "O1", "O0"]))
        self.assertIn(f"No commit that fast-forwards from nightly-next ({self.c['N'][:12]}) has a published, "
                      "marked cmux-tui tree yet", result.stdout)

    def test_an_app_already_published_ends_only_its_own_ancestors_not_another_line(self) -> None:
        # The walk is in date order across lines: O2 (origin's line) comes before T (the local line), and its app
        # being the published one says nothing about T's. Only O2's ancestors (O1, O0) are passed over.
        self.git("checkout", "-q", "feat-cmux-next")
        o2 = self.c["O2"] = self.commit("O2", 75)
        self.git("checkout", "-q", "side")
        self.git("merge", "-q", "--no-ff", "-m", "Merge origin/feat-cmux-next into feat-cmux-next", o2, when=80)
        self.c["T2"] = self.git("rev-parse", "HEAD")
        (self.behavior / o2).write_text("unchanged")
        result = self.run_step(published=("T",))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.names(self.asked.read_text().split()), ["T2", "O2", "T"])
        self.assertIn(f"requested nightly-next promotion of {self.c['T'][:12]}", result.stdout)

    def test_a_merged_line_commit_is_asked_even_when_a_first_parent_commit_asked_its_tree(self) -> None:
        # One tree key for every commit. The tip's request covers the first-parent commits with that tree (its
        # script's candidates), so M is passed over; O1, on the merged line, is not among them and is asked.
        result = self.run_step(published=("O1",), TREE_KEY="a" * 40)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual(self.names(self.asked.read_text().split()), ["T", "O1"])
        self.assertIn(f"requested nightly-next promotion of {self.c['O1'][:12]}", result.stdout)


class TickStepBoundTests(unittest.TestCase):
    def test_the_scan_fits_the_step_with_the_walk(self) -> None:
        step = request_step()
        env = step["env"]
        total = int(env["TICK_SCAN_SECONDS"]) + int(env["TICK_WALK_BUDGET_SECONDS"]) + int(env["TICK_COMMIT_SECONDS"])
        self.assertLess(total, int(step["timeout-minutes"]) * 60)
        self.assertIn(".tick-tooling/scripts/ci/nightly_next_precheck_scan.py", step["run"])


class FleetCompileCheckBoundTests(unittest.TestCase):
    """A dispatched fleet compile-check cannot hold fleet/compile-check pending past its job bound."""

    def test_the_client_bounds_fit_inside_the_job_timeout(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github" / "workflows" / "fleet-compile-check.yml").read_text())
        job = workflow["jobs"]["compile-check"]
        run = "\n".join(step.get("run", "") for step in job["steps"])
        import re

        run_timeout = re.search(r"--timeout (\d+)", run)
        queue_timeout = re.search(r"--queue-timeout (\d+)", run)
        self.assertIsNotNone(run_timeout, "the client call carries a run bound")
        self.assertIsNotNone(queue_timeout, "the client call carries a queue bound")
        self.assertLess(int(run_timeout.group(1)) + int(queue_timeout.group(1)), int(job["timeout-minutes"]) * 60)
        # No verdict (a hang, a timeout) posts error, never leaves pending behind.
        self.assertIn('post error "No build-fleet verdict', run)


if __name__ == "__main__":
    unittest.main()
