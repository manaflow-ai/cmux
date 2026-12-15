#!/usr/bin/env python3
"""The nightly-next tick's promotion request is bounded in time.

On 2026-11-26 ticks sat 30+ minutes in "Request nightly-next promotion on main": the walk
asked 35 refused feat-cmux-next commits one by one, single commits taking up to 5 minutes in
rate-limit waits, and every later tick queued behind it in the one 'nightly-next-tick' group.
The feed stood still from 23:41Z (11-25) until a promotion by hand at 02:45Z.

These tests run the step's real script in a scratch repository whose commits carry a fake
request-nightly-next.sh, and check that a commit that never answers costs at most
TICK_COMMIT_SECONDS and the walk at most TICK_WALK_BUDGET_SECONDS.
"""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
TICK = ROOT / ".github" / "workflows" / "nightly-next-tick.yml"
STEP = "Request nightly-next promotion on main"

# One script in every commit; what each commit does comes from $BEHAVIOR/<sha>.
FAKE_REQUEST = """#!/usr/bin/env bash
# The tick refuses a commit whose script has no web bundle check (#60513);
# these fakes stand for a current script, so they carry its definition line.
web_bundles_green() { return 0; }
sha="$2"
case "${5:-}" in
    --exact-candidate) echo "exact admission $sha" ;;
esac
case "$(cat "$BEHAVIOR/$sha" 2>/dev/null)" in
  hang) sleep 60 ;;
  slow) sleep 1.2; echo "not promoting ${sha:0:12}: the nightly cannot resolve a published cmux-tui tree for it yet" ;;
  request) echo "requested nightly-next promotion of ${sha:0:12}" ;;
  stale-ffi) echo "not promoting ${sha:0:12}: its app FFI pin lags its FFI sources" ;;
  building-tree|fallback-tree)
    mode="$(cat "$BEHAVIOR/$sha")"
    if [[ "$mode" == building-tree && "${NIGHTLY_NEXT_PROMOTE_BUILDING_TREE:-1}" == 1 ]] ||
       [[ "$mode" == fallback-tree && "${NIGHTLY_NEXT_TREE_FALLBACK:-1}" == 1 ]]; then
      echo "requested nightly-next promotion of ${sha:0:12}"
    else
      echo "not promoting ${sha:0:12}: the nightly cannot resolve a published cmux-tui tree for it yet"
    fi ;;
  golden-covered)
    echo "golden tree: ${PROMOTED_SHA:0:12} is already on nightly-next; not asking"
    echo "not promoting ${sha:0:12}: the nightly cannot resolve a published cmux-tui tree for it yet" ;;
  other-covered) echo "not requesting ${PROMOTED_SHA:0:12}: it is already on nightly-next (${PROMOTED_SHA:0:12})" ;;
  covered) echo "not requesting ${sha:0:12}: it is already on nightly-next (${PROMOTED_SHA:0:12})" ;;
  app-unchanged)
    echo "not requesting ${sha:0:12}: nothing that reaches the app changed since the published ${PROMOTED_SHA:0:12} (docs only), so its app is already on nightly-next" ;;
  broken) echo "boom" >&2; exit 3 ;;
  *) echo "not promoting ${sha:0:12}: the nightly cannot resolve a published cmux-tui tree for it yet" ;;
esac
"""


def request_step() -> dict:
    steps = yaml.safe_load(TICK.read_text(encoding="utf-8"))["jobs"]["request"]["steps"]
    return next(step for step in steps if step.get("name") == STEP)


@unittest.skipUnless(shutil.which("timeout") and shutil.which("git"), "needs coreutils timeout and git")
class RequestWalkBoundTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="tick-bound-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.repo = self.tmp / "repo"
        self.behavior = self.tmp / "behavior"
        self.bin = self.tmp / "bin"
        self.runner_temp = self.tmp / "runner"
        for d in (self.repo, self.behavior, self.bin, self.runner_temp):
            d.mkdir()
        gh = self.bin / "gh"
        # A fake gh: `gh api repos/.../commits/<sha>/statuses` prints what the step's --jq would
        # (failure <url> | success | none) from $STATUSES/<sha>; every other call prints nothing.
        self.statuses = self.tmp / "statuses"
        self.statuses.mkdir()
        gh.write_text(
            "#!/usr/bin/env bash\n"
            'if [[ "${1:-} ${2:-}" == "api graphql" && -n "${GQ_DIR:-}" ]]; then\n'
            '  n=0; [[ ! -f "$GQ_DIR/calls" ]] || read -r n < "$GQ_DIR/calls"\n'
            '  n=$((n+1)); echo "$n" > "$GQ_DIR/calls"; cat "$GQ_DIR/$n.json"; exit $?\n'
            'fi\n'
            'for a in "$@"; do case "$a" in */commits/*/statuses*) s="${a#*/commits/}"; cat "$STATUSES/${s%%/*}" 2>/dev/null || echo none;; esac; done\n'
            "exit 0\n"
        )
        gh.chmod(0o755)
        git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "init", "-q", "-b", "main"], check=True)
        script = self.repo / "scripts/cmux-next/request-nightly-next.sh"
        script.parent.mkdir(parents=True)
        script.write_text(FAKE_REQUEST)
        script.chmod(0o755)
        tree_key = self.repo / "scripts/ci/cmux_tui_tree_key.py"
        tree_key.parent.mkdir(parents=True)
        tree_key.write_text('print("a" * 40)\n')
        self.shas: list[str] = []
        for i in range(4):
            (self.repo / "n.txt").write_text(str(i))
            subprocess.run([*git, "add", "-A"], check=True)
            subprocess.run([*git, "commit", "-q", "-m", f"c{i}"], check=True)
            self.shas.append(subprocess.run([*git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip())
        self.shas.reverse()  # newest first, as the walk goes
        scan = self.repo / ".tick-tooling/scripts/ci/nightly_next_precheck_scan.py"
        scan.parent.mkdir(parents=True)
        scan.write_text("# An empty precheck plan visits every candidate.\n")
        self.script = self.tmp / "step.sh"
        self.script.write_text(request_step()["run"])

    def behave(self, *kinds: str) -> None:
        for sha, kind in zip(self.shas, kinds):
            (self.behavior / sha).write_text(kind)

    def run_step(self, **env: str) -> tuple[subprocess.CompletedProcess, float]:
        full = os.environ.copy()
        full.update({k: str(v) for k, v in request_step().get("env", {}).items()})
        full.update(
            PATH=f"{self.bin}{os.pathsep}{os.environ['PATH']}",
            RUNNER_TEMP=str(self.runner_temp),
            GITHUB_OUTPUT=str(self.tmp / "github-output"),
            GITHUB_REPOSITORY="example/repo",
            BEHAVIOR=str(self.behavior),
            STATUSES=str(self.statuses),
            GIT_TERMINAL_PROMPT="0",
        )
        full.update(env)
        started = time.monotonic()
        result = subprocess.run(["bash", str(self.script)], cwd=self.repo, env=full, capture_output=True, text=True, timeout=40)
        return result, time.monotonic() - started

    def test_admitted_source_and_same_sha_fallback_use_the_workflow_scanner(self):
        source = self.repo
        self.repo = self.tmp / "workspace"
        self.repo.mkdir()
        (source / ".tick-tooling").rename(self.repo / ".tick-tooling")
        # Only the scanner in the sibling checkout can skip the newest candidate.
        scan = self.repo / ".tick-tooling/scripts/ci/nightly_next_precheck_scan.py"
        scan.write_text(f'print("{self.shas[0]} skip fixture")\n')
        self.behave("broken", "request")
        for name in (".tick-history", ".tick-source"):
            with self.subTest(name=name):
                shutil.copytree(source, self.repo / name)
                result, _ = self.run_step(TICK_SOURCE_DIR=name)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"requested nightly-next promotion of {self.shas[1][:12]}", result.stdout)

    def test_a_commit_that_never_answers_is_a_refusal_and_the_walk_goes_on(self) -> None:
        self.behave("hang", "request")
        result, took = self.run_step(TICK_COMMIT_SECONDS="1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"not promoting {self.shas[0][:12]}: its request did not answer within 1s", result.stdout)
        self.assertIn(f"requested nightly-next promotion of {self.shas[1][:12]}", result.stdout)
        self.assertLess(took, 25)

    def test_missing_tree_does_not_start_a_nightly(self) -> None:
        for kind in ("building-tree", "fallback-tree"):
            with self.subTest(kind=kind):
                self.behave(kind, "request")
                result, _ = self.run_step()
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertNotIn(f"requested nightly-next promotion of {self.shas[0][:12]}", result.stdout)
                self.assertIn(f"requested nightly-next promotion of {self.shas[1][:12]}", result.stdout)

    def test_the_walk_stops_at_its_budget_and_still_tallies_the_refusals(self) -> None:
        self.behave("slow", "slow", "slow", "slow")
        result, _ = self.run_step(TICK_WALK_BUDGET_SECONDS="1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("::notice title=nightly-next tick::walk budget of 1s spent", result.stdout)
        asked = result.stdout.count("answered in")
        self.assertGreaterEqual(asked, 1)
        self.assertLess(asked, len(self.shas))
        self.assertIn("::warning title=nightly-next tick::no newer feat-cmux-next commit is promotable", result.stdout)

    def test_each_commit_logs_how_long_it_took(self) -> None:
        self.behave("refuse", "request")
        result, _ = self.run_step()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"({self.shas[0][:12]} answered in ", result.stdout)

    def promote_oldest(self) -> None:
        """An origin whose nightly-next is the oldest commit, so the other three wait above it."""
        remote = self.tmp / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", str(remote)], check=True)
        git = ["git", "-C", str(self.repo)]
        subprocess.run([*git, "remote", "add", "origin", str(remote)], check=True)
        subprocess.run([*git, "push", "-q", "origin", f"{self.shas[-1]}:refs/heads/nightly-next"], check=True)

    def graphql_pages(self, *pages: list[str]) -> Path:
        directory = self.tmp / "graphql"
        directory.mkdir()
        for i, shas in enumerate(pages, 1):
            (directory / f"{i}.json").write_text(json.dumps({
                "data": {"repository": {"object": {"history": {
                    "pageInfo": {"hasNextPage": True, "endCursor": f"page-{i}"},
                    "nodes": [{"oid": sha, "status": {"contexts": []}} for sha in shas],
                }}}}
            }))
        return directory

    @unittest.skipUnless(shutil.which("jq"), "needs jq")
    def test_graphql_prefetch_stops_when_the_walk_is_covered(self) -> None:
        self.promote_oldest()
        self.behave("request")
        directory = self.graphql_pages(self.shas[:-1], [self.shas[-1]])
        result, _ = self.run_step(GQ_DIR=str(directory))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((directory / "calls").read_text().strip(), "1")
        self.assertIn(f"requested nightly-next promotion of {self.shas[0][:12]}", result.stdout)

    @unittest.skipUnless(shutil.which("jq"), "needs jq")
    def test_graphql_prefetch_continues_for_missing_walk_candidates(self) -> None:
        self.promote_oldest()
        self.behave("request")
        directory = self.graphql_pages([self.shas[0], self.shas[-1]], self.shas[1:-1], [])
        result, _ = self.run_step(GQ_DIR=str(directory))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((directory / "calls").read_text().strip(), "2")
        self.assertIn(f"requested nightly-next promotion of {self.shas[0][:12]}", result.stdout)

    def test_already_promoted_walk_reads_no_graphql(self) -> None:
        self.promote_oldest()
        subprocess.run(["git", "-C", str(self.repo), "push", "-q", "origin",
                        "HEAD:refs/heads/nightly-next"], check=True)
        directory = self.graphql_pages(self.shas)
        result, _ = self.run_step(GQ_DIR=str(directory))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((directory / "calls").exists())
        self.assertIn("nothing to request", result.stdout)

    def test_an_already_published_other_commit_does_not_cover_this_candidate(self) -> None:
        self.promote_oldest()
        for kind in ("golden-covered", "other-covered"):
            with self.subTest(kind=kind):
                self.behave(kind, "request")
                result, _ = self.run_step(PROMOTED_SHA=self.shas[-1])
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"requested nightly-next promotion of {self.shas[1][:12]}", result.stdout)

    def test_a_stale_ffi_pin_does_not_refuse_the_next_commit_with_the_same_tree_key(self) -> None:
        self.promote_oldest()
        self.behave("stale-ffi", "request")
        result, _ = self.run_step()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(f"not promoting {self.shas[0][:12]}: its app FFI pin lags", result.stdout)
        self.assertIn(f"exact admission {self.shas[1]}", result.stdout)
        self.assertIn(f"requested nightly-next promotion of {self.shas[1][:12]}", result.stdout)

    def test_this_candidate_can_still_cover_its_ancestors(self) -> None:
        self.promote_oldest()
        for kind in ("covered", "app-unchanged"):
            with self.subTest(kind=kind):
                self.behave(kind, "request")
                result, _ = self.run_step(PROMOTED_SHA=self.shas[-1])
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn(f"({self.shas[0][:12]} answered in ", result.stdout)
                self.assertNotIn(f"({self.shas[1][:12]} answered in ", result.stdout)

    def test_a_stalled_train_is_an_error_in_the_first_minute_of_the_tick(self) -> None:
        # 2026-11-29: nightly-next sat 3 h while every green tick was a silent no-op (the walk's own
        # warning needs the walk to finish, and about 95% of ticks are replaced first).
        self.promote_oldest()
        self.behave("refuse", "refuse", "refuse", "refuse")
        result, _ = self.run_step(TICK_STALL_MINUTES="0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        error = result.stdout.index("::error title=nightly-next stalled::")
        self.assertLess(error, result.stdout.index("answered in"))
        self.assertIn(f"above nightly-next ({self.shas[-1][:12]})", result.stdout)

    def test_a_long_train_still_raises_the_stall_error(self) -> None:
        # The alarm read the oldest waiting commit with `git log --reverse | head -1` under pipefail:
        # head exits after one line, git's next write dies of SIGPIPE, and with hundreds of commits
        # waiting (the case the alarm is for) it was skipped on every tick.
        self.promote_oldest()
        self.behave("refuse", "refuse", "refuse", "refuse")
        tree = subprocess.run(["git", "-C", str(self.repo), "rev-parse", "HEAD^{tree}"], check=True, capture_output=True, text=True).stdout.strip()
        head = self.shas[0]
        env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t"}
        for i in range(400):
            head = subprocess.run(["git", "-C", str(self.repo), "commit-tree", tree, "-p", head, "-m", f"w{i}"], check=True, capture_output=True, text=True, env=env).stdout.strip()
        subprocess.run(["git", "-C", str(self.repo), "reset", "-q", "--hard", head], check=True)
        result, _ = self.run_step(TICK_STALL_MINUTES="0", TICK_WALK_BUDGET_SECONDS="1")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("::error title=nightly-next stalled::", result.stdout)

    def compile_verdicts(self, *verdicts: str) -> None:
        for sha, verdict in zip(self.shas, verdicts):
            (self.statuses / sha).write_text(verdict + "\n")

    def test_a_stall_behind_a_compile_failure_names_the_first_red_commit(self) -> None:
        # 2026-12-05: feat-cmux-next did not compile from 6c917c82 (08:48Z) to cmux#75040 (10:33Z)
        # and the alarm only said "nothing was promoted".
        self.promote_oldest()
        self.behave("refuse", "refuse", "refuse", "refuse")
        self.compile_verdicts("none", "failure https://ci/b", "failure https://ci/a")
        result, _ = self.run_step(TICK_STALL_MINUTES="0")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn(
            f"::error title=nightly-next stalled::feat-cmux-next does not compile since {self.shas[2][:12]} (https://ci/a); "
            "the 1 newer commits have no compile verdict yet. the oldest commit above nightly-next",
            result.stdout,
        )
        self.assertLess(result.stdout.index("does not compile"), result.stdout.index("answered in"))

    def test_a_red_run_ends_at_the_newest_green_compile(self) -> None:
        self.promote_oldest()
        self.behave("refuse", "refuse", "refuse", "refuse")
        self.compile_verdicts("failure https://ci/c", "success", "failure https://ci/a")
        result, _ = self.run_step(TICK_STALL_MINUTES="0")
        self.assertIn(f"does not compile since {self.shas[0][:12]} (https://ci/c).", result.stdout)

    def test_a_newest_green_compile_names_no_compile_cause(self) -> None:
        self.promote_oldest()
        self.behave("refuse", "refuse", "refuse", "refuse")
        self.compile_verdicts("success", "failure https://ci/b", "failure https://ci/a")
        result, _ = self.run_step(TICK_STALL_MINUTES="0")
        self.assertIn("::error title=nightly-next stalled::the oldest commit above nightly-next", result.stdout)
        self.assertNotIn("does not compile", result.stdout)

    def test_a_reason_every_commit_shares_is_named_by_the_stall_alarm(self) -> None:
        self.promote_oldest()
        self.behave("refuse", "refuse", "refuse", "refuse")
        result, _ = self.run_step(TICK_STALL_MINUTES="0")
        self.assertIn(
            "::error title=nightly-next stalled::every one of the 3 commits asked is refused for one reason: "
            "the nightly cannot resolve a published cmux-tui tree for it yet.",
            result.stdout,
        )

    def test_mixed_reasons_name_no_shared_reason(self) -> None:
        self.promote_oldest()
        self.behave("refuse", "hang", "refuse", "refuse")
        result, _ = self.run_step(TICK_STALL_MINUTES="0", TICK_COMMIT_SECONDS="1")
        self.assertNotIn("refused for one reason", result.stdout)

    def test_a_shared_reason_without_a_stall_raises_no_error(self) -> None:
        self.promote_oldest()
        self.behave("refuse", "refuse", "refuse", "refuse")
        result, _ = self.run_step()
        self.assertNotIn("refused for one reason", result.stdout)

    def test_a_train_that_moved_recently_raises_no_stall_error(self) -> None:
        self.promote_oldest()
        self.behave("refuse", "refuse", "refuse", "refuse")
        result, _ = self.run_step()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("::error title=nightly-next stalled", result.stdout)

    def test_a_request_that_fails_still_fails_the_step(self) -> None:
        self.behave("broken", "request")
        result, _ = self.run_step()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("boom", result.stdout)
        self.assertNotIn("requested nightly-next promotion", result.stdout)


class RequestStepBoundsTests(unittest.TestCase):
    def test_the_step_and_its_waits_are_bounded(self) -> None:
        job = yaml.safe_load(TICK.read_text(encoding="utf-8"))["jobs"]["request"]
        step = request_step()
        minutes = int(step["timeout-minutes"])
        self.assertLessEqual(minutes, 30)
        env = step["env"]
        walk = int(env["TICK_WALK_BUDGET_SECONDS"])
        commit = int(env["TICK_COMMIT_SECONDS"])
        scan = int(env["TICK_SCAN_SECONDS"])
        # The precheck scan runs first; the last commit may start just before the walk budget runs out.
        self.assertLess(scan + walk + commit, minutes * 60)
        # A commit outlasts the step's rate-limit waits, so a promotion waiting out a limit is not cut off.
        self.assertLess(int(env["GH_BUDGET_WAIT_MAX_SECONDS"]), commit)
        self.assertGreaterEqual(int(job["timeout-minutes"]), minutes + 10)
        self.assertNotIn("cancel-in-progress: true", TICK.read_text(encoding="utf-8"))

    def test_the_tooling_checkouts_are_shallow_and_not_promisor_clones(self) -> None:
        # actions/checkout turns sparse-checkout into --filter=blob:none, and the blobs then come
        # over a lazy fetch at checkout: on 2026-11-26 it stalled ("Operation too slow", "could not
        # fetch ... from promisor remote") and the tick died before it asked for anything.
        doc = yaml.safe_load(TICK.read_text(encoding="utf-8"))
        found = 0
        for name, job in doc["jobs"].items():
            for step in job["steps"]:
                if str(step.get("uses", "")).startswith("actions/checkout@") and step.get("with", {}).get("path") == ".tick-tooling":
                    found += 1
                    self.assertNotIn("sparse-checkout", step["with"], name)
                    self.assertNotIn("filter", step["with"], name)
                    self.assertEqual(step["with"].get("fetch-depth"), 1, name)
        self.assertEqual(found, 4)  # a try and its retry in each of request and unstick (#58127)


def stall_verdict_filter() -> str:
    """The jq filter the stall alarm runs on a commit's statuses (the fake gh above does not run it)."""
    run = request_step()["run"]
    match = re.search(r"/statuses\?per_page=100\" --jq '([^']+)'", run)
    if match is None:
        raise AssertionError("the stall alarm's statuses read is gone from the step")
    return match.group(1)


def status(context: str, state: str, description: str, url: str = "https://ci/x") -> dict:
    return {"context": context, "state": state, "description": description, "target_url": url}


@unittest.skipUnless(shutil.which("jq"), "needs jq")
class StallVerdictFilterTests(unittest.TestCase):
    """Statuses newest first, as the API lists them."""

    def verdict(self, statuses: list[dict]) -> str:
        result = subprocess.run(["jq", "-r", stall_verdict_filter()], input=json.dumps(statuses),
                                capture_output=True, text=True, check=True)
        return result.stdout.strip()

    def test_a_superseded_compile_is_no_verdict_not_a_failure(self) -> None:
        # 2026-12-06: the compile check posted `failure` "[no-verdict] A newer head ... superseded this one"
        # on every feat-cmux-next commit for 2 h, and the alarm said "does not compile since 62e0d21cb497".
        self.assertEqual(self.verdict([
            status("cmux-next/compile", "failure", "[no-verdict] A newer head of this pull request or branch superseded this one; its compile check stopped"),
            status("cmux-next/compile", "pending", "The Release compile (-Onone) of this head is running"),
        ]), "none")

    def test_a_real_compile_failure_is_still_a_failure(self) -> None:
        self.assertEqual(self.verdict([
            status("nightly-golden/compile", "failure", "FileTreePageProvider.swift:64:62: error", "https://ci/red"),
            status("nightly-golden/compile", "pending", "Release compile running"),
        ]), "failure https://ci/red")

    def test_a_superseded_check_beside_a_green_one_is_green(self) -> None:
        self.assertEqual(self.verdict([
            status("cmux-next/compile", "failure", "[no-verdict] superseded"),
            status("nightly-golden/compile", "success", "Release compile passed"),
        ]), "success")


if __name__ == "__main__":
    unittest.main()
