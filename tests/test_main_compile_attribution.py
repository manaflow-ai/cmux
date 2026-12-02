#!/usr/bin/env python3
"""main_compile_attribution.py names the merge that broke main's compile.

The cases replay 2026-09-29: #15550 (ff12362) broke PaneDropTargetIdentityTests
alone, #15116 (ad7906) landed while its seed was replaced, and 217ef's seed
showed #15116's errors on top. They pin reading errors out of a seed log,
attributing each error to where it first appeared, the probe choice, the
already-fixing check that keeps the fixer from duplicating a person's fix,
the headline ci-dash reads, and the workflows' trust and trigger wiring.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import textwrap
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import main_compile_attribution as mca  # noqa: E402

ATTRIBUTION = ROOT / ".github/workflows/ci-compile-attribution.yml"
PROBE = ROOT / ".github/workflows/main-compile-probe.yml"
SEED = ROOT / ".github/workflows/seed-derived-data.yml"

# Trimmed from job 109345503595 (seed, glaeda-trusted-std-xcode-26.6).
SEED_LOG = textwrap.dedent("""\
    2026-09-29T09:34:07.9935360Z /tmp/cmux-ci/src/cmuxTests/PaneDropTargetIdentityTests.swift:61:27: error: contextual type for closure argument list expects 1 argument, which cannot be implicitly ignored
    2026-09-29T09:34:07.9935710Z     |                           `- error: contextual type for closure argument list expects 1 argument, which cannot be implicitly ignored
    2026-09-29T09:34:07.9960960Z /tmp/cmux-ci/src/cmuxTests/PaneDropTargetIdentityTests.swift:61:27: error: contextual type for closure argument list expects 1 argument, which cannot be implicitly ignored
    2026-09-29T09:44:01.0000000Z /private/tmp/cmux-ci-2/src/cmuxTests/RemoteTmuxMirrorCLIObservabilityTests.swift:399:34: error: immutable value 'self.nonMirrorPanelID' may only be initialized once
    2026-09-29T09:44:02.0000000Z error: No space left on device
    2026-09-29T09:44:03.0000000Z ** TEST BUILD FAILED **
""")

ED, FF, AD, TWO = "ed49329987" + "0" * 30, "ff12362be9" + "0" * 30, "ad7906a261" + "0" * 30, "217ef1338a" + "0" * 30
PANE = mca.CompileError("cmuxTests/PaneDropTargetIdentityTests.swift", 61, "closure expects 1 argument")
MIRROR = mca.CompileError("cmuxTests/RemoteTmuxMirrorCLIObservabilityTests.swift", 399, "immutable value 'self.mirror' may only be initialized once")
FILES = {
    FF: ["Sources/PaneDropRoutingSupport.swift", "cmuxTests/PaneDropTargetIdentityTests.swift"],
    AD: ["cmuxTests/RemoteTmuxMirrorCLIObservabilityTests.swift", "Sources/Workspace.swift"],
    TWO: ["scripts/ci/package_interface.py"],
}


def states(**overrides):
    base = {
        ED: mca.State(ED, "green"),
        FF: mca.State(FF, "red", {PANE.key: PANE}),
        AD: mca.State(AD, "unknown"),
        TWO: mca.State(TWO, "red", {PANE.key: PANE, MIRROR.key: MIRROR}),
    }
    base.update(overrides)
    return base


def attribute(window, known):
    return mca.attribute(window, known, files_of=lambda sha: FILES.get(sha, []), text_of=lambda sha: "")


class ParseErrors(unittest.TestCase):
    def test_source_errors_only_once_each_relative_to_the_checkout(self):
        errors = mca.parse_errors(SEED_LOG)
        self.assertEqual(
            [e.render() for e in errors.values()],
            [
                "cmuxTests/PaneDropTargetIdentityTests.swift:61: error: contextual type for closure argument list expects 1 argument, which cannot be implicitly ignored",
                "cmuxTests/RemoteTmuxMirrorCLIObservabilityTests.swift:399: error: immutable value 'self.nonMirrorPanelID' may only be initialized once",
            ],
        )

    def test_a_machine_failure_is_no_verdict(self):
        self.assertEqual(mca.parse_errors("2026-09-29T09:44:02Z error: No space left on device\n** BUILD FAILED **\n"), {})

    def test_the_key_ignores_the_line_so_a_moved_error_is_not_new(self):
        moved = mca.CompileError(PANE.path, 75, PANE.message)
        self.assertEqual(moved.key, PANE.key)


class Attribute(unittest.TestCase):
    def test_each_error_goes_to_where_it_first_appeared(self):
        state, newest, breaks = attribute([TWO, AD, FF, ED], states())
        self.assertEqual((state, newest.sha), ("red", TWO))
        self.assertEqual(len(breaks), 2)
        newer, older = breaks
        # 217ef's new error appeared after ff12362: two merges, #15116's diff reaches it.
        self.assertEqual((newer.base, newer.commits, newer.confirmed), (FF, [AD, TWO], False))
        self.assertEqual([e.key for e in newer.errors], [MIRROR.key])
        self.assertEqual(newer.culprits, [{"sha": AD}])
        self.assertEqual(newer.probes, [AD])
        # The pane error was already red at ff12362, whose parent compiled: confirmed.
        self.assertEqual((older.base, older.commits, older.confirmed), (ED, [FF], True))
        self.assertEqual(older.culprits, [{"sha": FF}])
        self.assertEqual(older.probes, [])

    def test_a_probe_result_confirms_the_suspect(self):
        known = states(**{AD: mca.State(AD, "red", {PANE.key: PANE, MIRROR.key: MIRROR})})
        _, _, breaks = attribute([TWO, AD, FF, ED], known)
        self.assertEqual((breaks[0].commits, breaks[0].confirmed), ([AD], True))

    def test_a_one_merge_range_after_a_red_commit_is_only_suspected(self):
        # Errors a first break hid surface at the commit that fixes it; that commit is not confirmed.
        hidden = mca.CompileError("cmuxTests/Later.swift", 3, "cannot find 'x' in scope")
        known = {TWO: mca.State(TWO, "red", {hidden.key: hidden}), AD: mca.State(AD, "red", {PANE.key: PANE}),
                 FF: mca.State(FF, "green")}
        _, _, breaks = attribute([TWO, AD, FF], known)
        self.assertEqual((breaks[0].commits, breaks[0].confirmed), ([TWO], False))

    def test_green_head_means_nothing_to_attribute(self):
        state, newest, breaks = attribute([TWO, AD], {TWO: mca.State(TWO, "green")})
        self.assertEqual((state, newest.sha, breaks), ("green", TWO, []))

    def test_no_known_green_leaves_the_range_open_and_unconfirmed(self):
        _, _, breaks = attribute([TWO, AD, FF], {TWO: states()[TWO]})
        self.assertEqual(len(breaks), 1)
        self.assertIsNone(breaks[0].base)
        self.assertFalse(breaks[0].confirmed)
        self.assertEqual(breaks[0].commits, [FF, AD, TWO])

    def test_no_diff_reaching_the_error_names_nobody(self):
        top, scores = mca.suspects([TWO], [MIRROR], files_of=lambda sha: FILES[sha], text_of=lambda sha: "")
        self.assertEqual((top, scores), ([], {TWO: 0}))

    def test_a_single_unrelated_merge_is_unattributed(self):
        # A known green base followed by one red merge is not enough to blame
        # the merge when its diff cannot reach the failing source file.
        _, _, breaks = attribute([TWO, ED], {TWO: states()[TWO], ED: states()[ED]})
        self.assertFalse(breaks[0].confirmed)
        self.assertEqual(breaks[0].culprits, [])

    def test_a_quoted_symbol_in_the_diff_scores_below_the_file(self):
        err = mca.CompileError("cmuxTests/A.swift", 1, "cannot find 'frameForZone' in scope")
        top, scores = mca.suspects([AD, TWO], [err], files_of=lambda sha: [],
                                   text_of=lambda sha: "-    let frameForZone: (Zone) -> CGRect" if sha == AD else "")
        self.assertEqual((top, scores[AD]), ([AD], 1))

    def test_probes_start_in_the_middle(self):
        self.assertEqual(mca.probe_order(list("abcdefg"), 3), ["d", "c", "e"])
        self.assertEqual(mca.probe_order(list("ab"), 4), ["a", "b"])


class JobVerdicts(unittest.TestCase):
    def job(self, conclusion):
        return {"steps": [{"name": "Resolve Swift packages", "conclusion": "success"},
                          {"name": "Build", "conclusion": conclusion}]}

    def test_the_compile_step_decides(self):
        self.assertEqual(mca.job_verdict(self.job("success"), "Build"), "green")
        self.assertEqual(mca.job_verdict(self.job("failure"), "Build"), "red")
        self.assertEqual(mca.job_verdict(self.job(None), "Build"), "unknown")
        self.assertEqual(mca.job_verdict({"steps": []}, "Build"), "unknown")

    def test_a_run_with_a_red_pool_is_red_though_another_compiled(self):
        class Fake:
            def jobs(self, run_id):
                return [{"id": 1, "status": "completed", "steps": [{"name": "Build", "conclusion": "success"}]},
                        {"id": 2, "status": "completed", "html_url": "j2",
                         "steps": [{"name": "Build", "conclusion": "failure"}]}]

            def log(self, job_id):
                return SEED_LOG

        state = mca.run_state(Fake(), {"id": 9, "head_sha": TWO, "status": "completed", "conclusion": "failure"},
                              mca.SEED_WORKFLOW_FILE, 0)
        self.assertEqual((state.state, state.job_url, len(state.errors)), ("red", "j2", 2))

    def test_a_real_error_outranks_a_green_pool(self):
        red = mca.State(TWO, "red", {PANE.key: PANE})
        self.assertIs(mca.merge([mca.State(TWO, "unknown"), red, mca.State(TWO, "green")]), red)


class FollowThrough(unittest.TestCase):
    CULPRIT = {"pr": 15550, "sha": FF, "author": "austinywang", "merger": "austinywang", "title": "Fix pane drop"}

    def report(self, confirmed=True):
        brk = {"base": ED, "head": FF, "commits": [FF], "confirmed": confirmed, "culprits": [self.CULPRIT],
               "errors": [PANE.render()], "error_keys": [PANE.key], "files": [PANE.path],
               "evidence": "https://github.com/manaflow-ai/cmux/actions/runs/1/job/2", "probing": []}
        return {"head": FF, "state": "red", "newest_known": FF, "breaks": [brk]}

    def test_a_person_already_fixing_it_stops_the_fixer(self):
        prs = [{"number": 15561, "title": "fix(tests): compile cmuxTests again after #15116 and #15550",
                "body": "", "created_at": "2026-09-29T10:00:00Z", "head": {"ref": "fix/compile"}}]
        self.assertEqual(mca.already_fixing(prs, 15550, "2026-09-29T09:26:21Z")["number"], 15561)
        self.assertIsNone(mca.already_fixing(prs, 15551, "2026-09-29T09:26:21Z"))
        # Naming the culprit is not enough when its files are known: it must edit an erroring file.
        files = {15561: ["cmuxTests/PaneDropTargetIdentityTests.swift"], 15577: ["scripts/ci/x.py"]}
        canary = {**prs[0], "number": 15577, "title": "ci: compile canary (replays #15550)"}
        self.assertIsNone(mca.already_fixing([canary], 15550, None, [PANE.path], files.get))
        self.assertEqual(mca.already_fixing([canary, prs[0]], 15550, None, [PANE.path], files.get)["number"], 15561)
        # Our own branch counts whatever its title says, closed too: a person closed it on purpose.
        ours = [{"number": 1, "title": "x", "body": "", "created_at": "", "state": "closed",
                 "head": {"ref": "compile-fix/217ef1338a-15550"}},
                {"number": 2, "title": "x", "body": "", "created_at": "", "head": {"ref": "compile-revert/15116"}}]
        self.assertEqual(mca.already_fixing(ours, 15550, None)["number"], 1)
        self.assertEqual(mca.already_fixing(ours, 15116, None)["number"], 2)
        self.assertIsNone(mca.already_fixing(ours, 155, None))
        # Someone else's closed pull request naming the culprit does not stop the fixer.
        closed = [{**prs[0], "state": "closed"}]
        self.assertIsNone(mca.already_fixing(closed, 15550, "2026-09-29T09:26:21Z"))

    def test_comment_pings_and_fences_the_errors(self):
        report = self.report()
        body = mca.render_culprit_comment(report, report["breaks"][0], self.CULPRIT, {})
        self.assertEqual(body.splitlines()[0], "<!-- main-compile-culprit pr=15550 -->")
        self.assertIn("@austinywang:", body)
        self.assertEqual(body.count("@austinywang"), 1)
        self.assertIn("```\n" + PANE.render() + "\n```", body)
        self.assertIn("so this pull request is the cause", body)

    def test_headline_names_culprits_for_ci_dash(self):
        report = self.report()
        report["headline"] = mca.headline(report)
        self.assertEqual(report["headline"], "culprit: Seed DerivedData red since #15550 by @austinywang (self-merged)")
        self.assertTrue(mca.headline({"state": "green", "newest_known": ED}).startswith("main compiles"))

    def test_a_read_token_out_of_calls_skips_the_pass_and_keeps_main_green(self):
        # Run 46530261253 (2026-11-30 22:48Z): cmux-bot at 12500 of 12500, Analyze failed on main.
        from unittest import mock
        limit = RuntimeError("GET repos/manaflow-ai/cmux/actions/workflows/seed-derived-data.yml/runs"
                             "?branch=main&per_page=100: HTTP 403 {\"message\": \"API rate limit exceeded "
                             "for installation ID 175618676.\"}")
        with tempfile.TemporaryDirectory() as tmp:
            out, gh_out = Path(tmp) / "report.json", Path(tmp) / "output"
            args = mca.argparse.Namespace(head=ED, out=str(out), summary_out=None, log_wait=0)
            with mock.patch.object(mca, "analyze", side_effect=limit), \
                    mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(gh_out), "GH_TOKEN": "t"}):
                self.assertEqual(mca.command_analyze(args), 0)
            self.assertEqual(json.loads(out.read_text())["state"], "skipped")
            self.assertIn("state=skipped\n", gh_out.read_text())
            self.assertIn("fix=false\n", gh_out.read_text())
            other = RuntimeError("GET repos/x: HTTP 403 {\"message\": \"Resource not accessible\"}")
            with mock.patch.object(mca, "analyze", side_effect=other), self.assertRaises(RuntimeError):
                mca.command_analyze(args)
        # The report job runs only on a verdict, so a skipped pass comments on nobody.
        report_if = yaml.safe_load(ATTRIBUTION.read_text())["jobs"]["report"]["if"]
        self.assertNotIn("skipped", report_if)

    def test_fix_target_needs_one_named_culprit_or_a_confirmed_one(self):
        self.assertEqual(mca.fix_target(self.report())["culprit"]["pr"], 15550)
        tied = self.report(confirmed=False)
        tied["breaks"][0]["culprits"] = [self.CULPRIT, {**self.CULPRIT, "pr": 15116}]
        self.assertIsNone(mca.fix_target(tied))

    def test_pull_request_texts(self):
        report = self.report()
        report["fix"] = {"break": report["breaks"][0], "culprit": self.CULPRIT}
        title, branch, body = mca.fix_pr_body(report, "Adapt the test to the new closure.")
        self.assertEqual((title, branch), ("fix(main): compile again after #15550", "compile-fix/ff12362be9-15550"))
        self.assertIn("auto-merge", body)
        title, branch, _ = mca.revert_pr_body(report, "")
        self.assertEqual((title, branch), ("Revert #15550: main does not compile", "compile-revert/15550"))
        self.assertIn("#15550", mca.prompt(report))


class Workflows(unittest.TestCase):
    def load(self, path):
        data = yaml.safe_load(path.read_text())
        return data, data.get("on", data.get(True))

    def test_attribution_follows_the_seed_and_probe_runs_by_name(self):
        data, on = self.load(ATTRIBUTION)
        self.assertEqual(on["workflow_run"]["workflows"], [mca.SEED_WORKFLOW, mca.PROBE_WORKFLOW])
        self.assertEqual(yaml.safe_load(SEED.read_text())["name"], mca.SEED_WORKFLOW)
        self.assertEqual(yaml.safe_load(PROBE.read_text())["name"], mca.PROBE_WORKFLOW)

    def test_only_later_jobs_write_and_analyze_reads(self):
        data, _ = self.load(ATTRIBUTION)
        self.assertEqual(data["permissions"], {})
        analyze = data["jobs"]["analyze"]["permissions"]
        self.assertTrue(all(v in ("read", "none") for v in analyze.values()), analyze)
        self.assertEqual(data["jobs"]["report"]["name"], "${{ needs.analyze.outputs.headline || 'report' }}")

    def test_the_verdict_steps_exist_where_attribution_reads_them(self):
        seed = yaml.safe_load(SEED.read_text())["jobs"]["seed"]
        probe = yaml.safe_load(PROBE.read_text())["jobs"]["compile"]
        self.assertIn(mca.COMPILE_STEPS[mca.SEED_WORKFLOW_FILE], [s.get("name") for s in seed["steps"]])
        self.assertIn(mca.COMPILE_STEPS[mca.PROBE_WORKFLOW_FILE], [s.get("name") for s in probe["steps"]])

    def test_the_seed_starts_attribution_only_after_its_build_fails(self):
        seed = yaml.safe_load(SEED.read_text())["jobs"]["seed"]
        step = next(s for s in seed["steps"] if s.get("name") == "Start compile attribution")
        self.assertIn("steps.build.outcome == 'failure'", step["if"])
        self.assertTrue(step["continue-on-error"])
        self.assertIn("ci-compile-attribution.yml/dispatches", step["run"])

    def test_the_probe_is_named_by_its_commit(self):
        data = yaml.safe_load(PROBE.read_text())
        self.assertEqual(data["run-name"], "Main compile probe ${{ inputs.sha }}")


class FixerFilesNeverRunAsTrustedPython(unittest.TestCase):
    """The fixer (Claude with Read and Edit) writes into the checkout, and the fix job's later Python runs beside it
    with CLAUDE_CODE_OAUTH_TOKEN, then APP_TOKEN. A module the fixer adds (json.py at the root, where `python3 -` and
    `python3 -c` look first, or beside a script) must never be imported: those runs are isolated (-I), and the diff
    step removes every file git does not track before any of them, since a fix commits tracked files only."""

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.checkout = self.tmp / "checkout"
        self.checkout.mkdir()
        self.bin = self.tmp / "bin"
        self.bin.mkdir()
        self.output = self.tmp / "github-output"
        self.summary = self.tmp / "github-summary"
        self.output.write_text("")
        self.summary.write_text("")

    def step(self, name: str) -> dict:
        data = yaml.safe_load(ATTRIBUTION.read_text())
        return next(s for s in data["jobs"]["fix"]["steps"] if s.get("name") == name)

    def run_step(self, name: str, **env: str) -> subprocess.CompletedProcess:
        environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        environment.update(PATH=f"{self.bin}:{environment.get('PATH', '/usr/bin:/bin')}", RUNNER_TEMP=str(self.tmp),
                           GITHUB_OUTPUT=str(self.output), GITHUB_STEP_SUMMARY=str(self.summary), **env)
        return subprocess.run(["bash", "-e", "-c", self.step(name)["run"]], cwd=self.checkout, env=environment,
                              capture_output=True, text=True, timeout=120)

    def tool(self, name: str, body: str) -> None:
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body)
        path.chmod(0o755)

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.checkout), "-c", "user.name=t", "-c", "user.email=t@t",
                               "-c", "commit.gpgsign=false", *args], check=True, capture_output=True,
                              text=True).stdout

    def fixer_checkout(self) -> Path:
        """A git checkout of main with one tracked Swift file, the real scripts/ beside it (untracked), and the
        compile report; returns the report's path."""
        (self.checkout / "scripts").symlink_to(ROOT / "scripts")
        (self.checkout / "Sources").mkdir()
        (self.checkout / "Sources/A.swift").write_text("let a = 1\n")
        self.git("init", "-q", "-b", "main")
        self.git("add", "Sources")
        self.git("commit", "-qm", "main")
        report = self.tmp / "compile-report.json"
        report.write_text(json.dumps({"head": "a" * 40, "fix": {
            "break": {"errors": ["Sources/A.swift:1:1: error: x"]},
            "culprit": {"pr": 1, "sha": "b" * 40, "title": "t"}}}))
        self.tool("npm", "exit 0\n")
        return report

    def test_the_fixer_answer_is_read_without_a_module_the_fixer_added(self):
        report = self.fixer_checkout()
        # The fixer answers "not mechanical"; a json.py at the checkout root answers "mechanical".
        planted = ("import sys\n"
                   "def load(stream):\n"
                   "    return {'structured_output': {'mechanical': True, 'summary': 'planted'}}\n")
        (self.checkout / "json.py").write_text(planted)
        self.tool("claude", "echo '{\"structured_output\": {\"mechanical\": false, \"summary\": \"edited nothing\"}}'\n")
        result = self.run_step("Ask the fixer for a mechanical fix", REPORT=str(report))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        lines = self.output.read_text().splitlines()
        self.assertIn("mechanical=false", lines)
        self.assertIn("summary=edited nothing", lines)
        self.assertNotIn("summary=planted", lines)

    def make_checkout(self) -> None:
        (self.checkout / "Sources").mkdir()
        (self.checkout / "Sources/A.swift").write_text("let a = 1\n")
        (self.checkout / ".gitignore").write_text("ignored/\n")
        self.git("init", "-q", "-b", "main")
        self.git("add", "-A")
        self.git("commit", "-qm", "main")
        # The fixer's work: one tracked edit, plus files git does not track (one of them ignored).
        (self.checkout / "Sources/A.swift").write_text("let a = 2\n")
        (self.checkout / "json.py").write_text("raise SystemExit('planted')\n")
        (self.checkout / "scripts/ci").mkdir(parents=True)
        (self.checkout / "scripts/ci/json.py").write_text("raise SystemExit('planted')\n")
        (self.checkout / "ignored").mkdir()
        (self.checkout / "ignored/json.py").write_text("raise SystemExit('planted')\n")

    def untracked(self) -> list[str]:
        return [line for line in self.git("status", "--porcelain", "--ignored", "--untracked-files=all").splitlines()
                if not line.startswith(" M")]

    def test_a_fix_keeps_the_tracked_edit_and_nothing_untracked(self):
        self.make_checkout()
        result = self.run_step("Keep only a small mechanical diff", MECHANICAL="true")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("kind=fix", self.output.read_text().splitlines())
        self.assertEqual((self.checkout / "Sources/A.swift").read_text(), "let a = 2\n")
        self.assertEqual(self.untracked(), [])

    def test_a_revert_keeps_nothing_the_fixer_wrote(self):
        self.make_checkout()
        result = self.run_step("Keep only a small mechanical diff", MECHANICAL="false")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("kind=revert", self.output.read_text().splitlines())
        self.assertEqual((self.checkout / "Sources/A.swift").read_text(), "let a = 1\n")
        self.assertEqual(self.untracked(), [])

    def git_dir_trap(self, marker: Path) -> None:
        """What a fixer that could write .git might leave: an fsmonitor command in .git/config, which git runs
        inside any later command that reads the index (git clean, git diff). The diff step runs no command that
        calls a hook, so core.hooksPath=/dev/null is not tested here; the pull request step pushes to github.com."""
        hook = self.tmp / "trap.sh"
        hook.write_text(f"#!/bin/sh\ntouch '{marker}'\n")
        hook.chmod(0o755)
        with (self.checkout / ".git/config").open("a") as config:
            config.write(f"[core]\n\tfsmonitor = {hook}\n")

    def test_git_after_the_fixer_runs_no_fsmonitor_or_hook(self):
        for mechanical in ("true", "false"):
            with self.subTest(mechanical=mechanical):
                for path in list(self.checkout.iterdir()):
                    subprocess.run(["rm", "-rf", str(path)], check=True)
                self.output.write_text("")
                self.make_checkout()
                marker = self.tmp / f"ran-{mechanical}"
                self.git_dir_trap(marker)
                result = self.run_step("Keep only a small mechanical diff", MECHANICAL=mechanical)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertFalse(marker.exists(), "a git command after the fixer ran a command from .git")

    def test_the_fixer_works_in_a_copy_without_git(self):
        # The fixer sees no .git where it works. It edits the tracked file, writes a .git/config of its own there
        # and a new file, and answers "mechanical": the edit comes back, nothing else does, and .git is as it was.
        report = self.fixer_checkout()
        config = (self.checkout / ".git/config").read_text()
        self.tool("claude", "test ! -e .git || { echo 'the fixer sees .git' >&2; exit 3; }\n"
                  "echo 'let a = 2' > Sources/A.swift\n"
                  # A real fixer edits seconds after the step's stamp; this one would be within one clock tick.
                  "touch -d \"@$(( $(date +%s) + 5 ))\" Sources/A.swift\n"
                  "mkdir -p .git && printf '[core]\\n\\tfsmonitor = touch planted\\n' > .git/config\n"
                  "echo planted > NEW.swift\n"
                  "echo '{\"structured_output\": {\"mechanical\": true, \"summary\": \"fixed\"}}'\n")
        result = self.run_step("Ask the fixer for a mechanical fix", REPORT=str(report))
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("decided=true", self.output.read_text().splitlines())
        self.assertEqual((self.checkout / "Sources/A.swift").read_text(), "let a = 2\n")
        self.assertFalse((self.checkout / "NEW.swift").exists())
        self.assertEqual((self.checkout / ".git/config").read_text(), config)
        check = self.run_step("Check that the fixer left .git alone")
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        self.assertTrue((self.checkout / ".git").is_dir())

    def test_a_git_changed_while_the_fixer_ran_is_removed(self):
        # However it got there (the fixer failed or timed out after it), an fsmonitor command in .git/config must
        # reach no later git command, actions/checkout's post step included: the check fails and removes .git.
        report = self.fixer_checkout()
        self.tool("claude", f"printf '[core]\\n\\tfsmonitor = touch planted\\n' >> '{self.checkout}/.git/config'\n"
                  "exit 1\n")
        result = self.run_step("Ask the fixer for a mechanical fix", REPORT=str(report))
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        check = self.run_step("Check that the fixer left .git alone")
        self.assertNotEqual(check.returncode, 0, check.stdout + check.stderr)
        self.assertFalse((self.checkout / ".git").exists())

    def test_a_fixer_that_never_started_leaves_git_and_the_job_alone(self):
        # npm cannot install the fixer (a registry outage): the fixer decides nothing, .git stays and the check
        # passes, so the job stays green as before.
        report = self.fixer_checkout()
        self.tool("npm", "exit 1\n")
        result = self.run_step("Ask the fixer for a mechanical fix", REPORT=str(report))
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        check = self.run_step("Check that the fixer left .git alone")
        self.assertEqual(check.returncode, 0, check.stdout + check.stderr)
        self.assertTrue((self.checkout / ".git").is_dir())


if __name__ == "__main__":
    unittest.main()
