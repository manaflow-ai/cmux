#!/usr/bin/env python3
"""cmux-next base autofix lands its repairs while feat-cmux-next keeps moving, and never lands a wrong one.

2026-10-19: the settings exports went stale on feat-cmux-next (defaults-snapshot red on every PR) because
each push cancelled the running Mac export job and the autofix job, and autofix refused to push once the
base had moved. With merges minutes apart, 9 runs in a row were cancelled and the repair never landed.
A repair generated at an older head may land on the moved tip only where nothing in between touched that
file's input areas; otherwise the newer run regenerates it (a revert in between would make it wrong).
That is judged file by file (2026-10-20): the files of untouched areas land even when another area moved,
and the run still fails so the next run's "since" covers what was left out. Since 2026-10-21 the push is
scripts/cmux-next/base-autofix-push.sh, which this drives against a local remote; it also holds a file a
newer commit wrote itself, and its own cases are in scripts/cmux-next/tests/base-autofix-push.test.sh.
"""
from __future__ import annotations

import contextlib
import io
import json
import multiprocessing
import os
import re
from pathlib import Path
import subprocess
import tempfile
import threading
import time
import unittest

import sys

import yaml
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402
from cmux_next_step_text import inline_steps  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
DOC = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-base-autofix.yml").read_text())
PUSH_SCRIPT = ROOT / "scripts/cmux-next/base-autofix-push.sh"
SETTINGS = "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift"
EXPORT = "schemas/settings/settings-schema.json"
SNAPSHOT = "schemas/defaults/cmux-next.json"
SHORTCUTS = "web/data/cmux-shortcuts.generated.json"
SETTINGS_REF = "web/data/next-docs/settings-reference.generated.json"
CLI_REF = "web/data/next-docs/cli-reference.generated.json"
DOCS_GENERATOR = "web/scripts/export-next-docs.ts"
SURFACES = "plans/cmux-next/action-surfaces.json"
WEBVIEWS = "webviews/src/generated.ts"
APP = "first-party-apps/app/fragment.json"
ACTION_TESTS = "Packages/macOS/CmuxNext/Tests/CmuxNextActionsTests/ActionTests.swift"
# A file the namespace rewrite changes (base-autofix.sh 1f'), which the compile gate judges.
NAMESPACE_SWIFT = "Packages/macOS/CmuxNext/Sources/CmuxNextControl/Policy.swift"
FFI_PIN = "Packages/macOS/CmuxNext/app-ffi-pin.json"


def git(cwd, *args):
    return subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True, text=True).stdout.strip()


class BaseAutofixFinishes(unittest.TestCase):
    def test_a_running_repair_finishes(self):
        # A newer push still replaces a pending autofix, so at most one waits.
        self.assertFalse(DOC["jobs"]["autofix"]["concurrency"]["cancel-in-progress"])

    def test_a_failed_repair_lands_the_others_and_ends_red(self):
        # One failed repair (cargo fmt, 2026-12-21 to 12-25) ended the job before the commit, so nothing landed.
        steps = DOC["jobs"]["autofix"]["steps"]
        names = [s.get("name") for s in steps]
        repair, push, red, marker = (names.index(n) for n in (
            "Repair", "Push the repairs", "Name the repairs that failed", "Write the own-exports marker"))
        self.assertTrue(repair < push < red < marker)
        self.assertEqual(steps[red]["if"], "${{ !cancelled() }}")
        for word in ("always()", "cancelled()", "failure()"):
            self.assertNotIn(word, steps[marker]["if"], "the marker needs a green job, so the next run repeats a failed repair")

        def run(index, cwd, temp):
            env = {**os.environ, "RUNNER_TEMP": str(temp), "GITHUB_WORKSPACE": str(cwd), "GITHUB_SHA": "a" * 40,
                   "GITHUB_STEP_SUMMARY": str(temp / "summary.md")}
            return subprocess.run(["bash", "-c", steps[index]["run"]], cwd=cwd, env=env, capture_output=True, text=True)

        for status, repair_code, red_code in ((0, 0, 0), (3, 0, 1), (1, 1, None)):
            with self.subTest(status=status), tempfile.TemporaryDirectory() as folder:
                cwd, temp = Path(folder) / "repo", Path(folder) / "temp"
                (cwd / "scripts/cmux-next").mkdir(parents=True)
                temp.mkdir()
                script = cwd / "scripts/cmux-next/base-autofix-repair.sh"
                named = "echo 'failed: cargo fmt in cmux-tui: broke'\n" if status == 3 else ""
                script.write_text(f"#!/bin/sh\necho 'fixed: regenerated x'\n{named}exit {status}\n")
                script.chmod(0o755)
                self.assertEqual(run(repair, cwd, temp).returncode, repair_code)
                if red_code is not None:
                    done = run(red, cwd, temp)
                    self.assertEqual(done.returncode, red_code, done.stderr)
                    self.assertEqual("cargo fmt in cmux-tui: broke" in done.stdout, status == 3)

    def test_the_batch_window_counts_only_a_finished_main_push(self):
        # base-autofix-window.sh reads the step by name. The CI target graph's own commit held the next runs for 120
        # minutes after a main push that landed nothing (run 51885991602, 2026-12-26).
        steps = DOC["jobs"]["autofix"]["steps"]
        names = [s.get("name") for s in steps]
        self.assertIn("The main push finished", names)
        push, finished = names.index("Push the repairs"), names.index("The main push finished")
        self.assertEqual(finished, push + 1)
        self.assertEqual(steps[push]["id"], "push")
        self.assertEqual(steps[finished]["if"], "steps.push.outcome == 'success' && steps.push.outputs.left != 'true'"
                                                " && vars.CMUX_NEXT_BASE_AUTOFIX == '1'")
        window = (ROOT / "scripts/cmux-next/base-autofix-window.sh").read_text()
        self.assertIn('finished_step="The main push finished"\n', window)
        others = [s.get("name") for name, job in DOC["jobs"].items() if name != "autofix" for s in job.get("steps", [])]
        self.assertNotIn("The main push finished", others)

    def test_a_refused_settings_schema_leaves_the_other_repairs(self):
        steps = DOC["jobs"]["autofix"]["steps"]
        gate = next(s for s in steps if s.get("name") == "The daemon parses the regenerated settings schema")
        push = next(s for s in steps if s.get("name") == "Push the repairs")
        self.assertIn(f"steps.{gate['id']}.outputs.empty != 'true'", push["if"])
        keys, reference = "schemas/settings/published-keys.txt", "web/data/next-docs/settings-reference.generated.json"
        for others in (True, False):
            with self.subTest(others=others), tempfile.TemporaryDirectory() as folder:
                repo, temp = Path(folder) / "repo", Path(folder) / "temp"
                (temp / "bin").mkdir(parents=True)

                def write(path, text):
                    (repo / path).parent.mkdir(parents=True, exist_ok=True)
                    (repo / path).write_text(text)

                write("cmux-tui/Cargo.toml", "[workspace]\n")
                write("scripts/cmux-next/settings-exports.txt", f"# the exports\n{EXPORT}\n")
                # The snapshot is made from both exports, as defaults_guard.py makes it.
                write("scripts/ci/defaults_guard.py", "from pathlib import Path\n"
                      f"Path({SNAPSHOT!r}).write_text(Path({EXPORT!r}).read_text() + Path({SURFACES!r}).read_text())\n")
                for path in (EXPORT, SURFACES, keys, reference):
                    write(path, "old\n")
                write(SNAPSHOT, "old\nold\n")
                git(repo, "init", "-q")
                git(repo, "config", "user.name", "t")
                git(repo, "config", "user.email", "t@t")
                git(repo, "add", "-A")
                git(repo, "commit", "-qm", "base")
                for path in (EXPORT, keys, reference):
                    write(path, "refused\n")
                if others:
                    write(SURFACES, "new\n")
                write(SNAPSHOT, "refused\n" + ("new\n" if others else "old\n"))
                git(repo, "commit", "-qam", f"chore(next): base autofix\n\n- regenerated {EXPORT}\n- regenerated {SURFACES}")
                cargo = temp / "bin/cargo"
                cargo.write_text(f"#!/bin/sh\ngrep -q refused ../{EXPORT} || exit 0\necho 'test schema::parses ... FAILED'\nexit 1\n")
                cargo.chmod(0o755)
                done = subprocess.run(["bash", "-c", gate["run"]], cwd=repo, capture_output=True, text=True, env={
                    **os.environ, "PATH": f"{temp / 'bin'}:{os.environ['PATH']}", "RUNNER_TEMP": str(temp),
                    "GITHUB_OUTPUT": str(temp / "output"), "GITHUB_STEP_SUMMARY": str(temp / "summary.md")})
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                self.assertIn("settings schema: ", (temp / "base-autofix-failed.txt").read_text())
                output = (temp / "output").read_text() if (temp / "output").exists() else ""
                self.assertEqual("empty=true" in output, not others)
                if others:
                    self.assertEqual(git(repo, "diff", "--name-only", "HEAD~1", "HEAD").split(), [SURFACES, SNAPSHOT])
                    self.assertEqual(git(repo, "show", f"HEAD:{SNAPSHOT}"), "old\nnew")
                    self.assertEqual(git(repo, "status", "--porcelain"), "")
                    message = git(repo, "log", "-1", "--format=%B")
                    self.assertIn(SURFACES, message)
                    self.assertNotIn(EXPORT, message)

    def test_a_queued_mac_export_job_keeps_its_place(self):
        # 2026-10-21 11:15-11:36Z: with the Mac runners saturated, every run's Mac job waited minutes for a
        # runner and the next push replaced it while pending, so none ever started (no export after 02:14Z).
        # It has no concurrency group now: nothing replaces it.
        self.assertNotIn("concurrency", DOC["jobs"]["action-exports"])

    def test_a_run_skips_its_mac_job_while_another_is_queued_or_running(self):
        areas = DOC["jobs"]["action-areas"]
        self.assertIn("mac_busy", areas["outputs"])
        busy = next(s for s in areas["steps"] if "base-autofix-mac-busy.sh" in s.get("run", ""))
        self.assertIn("$GITHUB_RUN_ID", busy["run"])
        self.assertIn("GITHUB_OUTPUT", busy["run"])
        self.assertIn("needs.action-areas.outputs.mac_busy != 'true'", DOC["jobs"]["action-exports"]["if"])

    def test_a_push_lands_its_quick_repairs_without_the_exports(self):
        # One group for the whole workflow let the exports (a wait of up to 45 minutes, then a Mac) hold every quick
        # repair: 65 to 116 minutes a run on 2026-12-25. A push run leaves them to a dispatched run of its own group.
        self.assertIn("workflow_dispatch", DOC[True])
        self.assertIn("github.event_name == 'workflow_dispatch' && '-exports'", DOC["concurrency"]["group"])
        self.assertIn("github.ref == 'refs/heads/feat-cmux-next'", DOC["jobs"]["window"]["if"])
        busy = next(s for s in DOC["jobs"]["action-areas"]["steps"] if s.get("id") == "busy")
        start = next(s for s in DOC["jobs"]["mac-exports-deferred"]["steps"] if "gh workflow run" in s.get("run", ""))
        self.assertIn("github.event_name == 'push'", start["if"])
        self.assertEqual(DOC["jobs"]["mac-exports-deferred"]["permissions"], {"actions": "write"})

        def run(step, repo, **env):
            return subprocess.run(["bash", "-e", "-c", step["run"]], cwd=repo, capture_output=True, text=True, env={
                **os.environ, "PATH": f"{repo / 'bin'}:{os.environ['PATH']}", "GITHUB_OUTPUT": str(repo / "output"),
                "GITHUB_STEP_SUMMARY": str(repo / "summary.md"), "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "7",
                "GITHUB_REF_NAME": "feat-cmux-next", "COALESCE": "", **env})

        with tempfile.TemporaryDirectory() as folder:
            repo = Path(folder)
            for path, text in (("scripts/cmux-next/base-autofix-mac-busy.sh", "echo mac_busy=false\n"),
                               ("bin/gh", 'echo "$@" >> gh.log\n[ ! -e refuse ]\n')):
                (repo / path).parent.mkdir(parents=True, exist_ok=True)
                (repo / path).write_text(f"#!/bin/sh\n{text}")
                (repo / path).chmod(0o755)
            for event, coalesce, left in (("push", "", "true"), ("push", "0", "false"), ("workflow_dispatch", "", "false")):
                with self.subTest(event=event, coalesce=coalesce):
                    (repo / "output").write_text("")
                    done = run(busy, repo, GITHUB_EVENT_NAME=event, COALESCE=coalesce)
                    self.assertEqual(done.returncode, 0, done.stderr)
                    self.assertEqual((repo / "output").read_text(), f"mac_busy={left}\n")
            self.assertEqual(run(start, repo).returncode, 0)
            self.assertEqual((repo / "gh.log").read_text().split(),
                             "workflow run cmux-next-base-autofix.yml -R o/r --ref feat-cmux-next".split())
            # Nothing else would make the exports, so a refused start is red.
            (repo / "refuse").touch()
            self.assertNotEqual(run(start, repo).returncode, 0)

    def test_a_deferred_run_is_not_red(self):
        # While the Mac runners are saturated most runs defer, and base-red-watch would blame each red one
        # on whoever pushed. A deferred run ends green and names the run that carries its exports.
        # autofix reads mac_busy only for the own-exports marker (base-autofix-since.sh), whose upload cannot fail
        # the job; every repair runs whether or not the run deferred.
        for step in DOC["jobs"]["autofix"]["steps"]:
            if "own-exports marker" in str(step.get("name", "")):
                self.assertTrue(step.get("run") or step.get("continue-on-error") is True, step)
                continue
            self.assertNotIn("mac_busy", str(step.get("if", "")))
        job = DOC["jobs"]["mac-exports-deferred"]
        self.assertEqual(job["name"], "Mac exports deferred")
        # The primary check skips pushed-exports; its App recheck completes without looking for a pack.
        self.assertEqual(job["needs"], ["action-areas", "pushed-exports"])
        self.assertIn("!cancelled()", job["if"])
        self.assertIn("needs.action-areas.outputs.mac_busy == 'true'", job["if"])
        self.assertIn("needs.pushed-exports.outputs.deferred == 'true'", job["if"])
        self.assertNotIn("continue-on-error", job)
        run = "\n".join(s.get("run", "") for s in job["steps"])
        self.assertIn("GITHUB_STEP_SUMMARY", run)
        self.assertIn("mac_busy_run", str(job["steps"]))
        self.assertNotIn("exit 1", run)
        self.assertNotIn("::error::", run)

    def test_both_change_lookups_skip_runs_that_deferred_their_exports(self):
        # A deferred run is green but exported nothing: the next run's "since" must reach past it.
        for job in ("action-areas", "autofix"):
            with self.subTest(job=job):
                areas = next(s for s in DOC["jobs"][job]["steps"] if s.get("id") == "areas")
                self.assertIn("scripts/cmux-next/base-autofix-since.sh", areas["run"])
                self.assertNotIn("status=success", areas["run"])
        self.assertIn("scripts/cmux-next/base-autofix-since.sh", DOC[True]["push"]["paths"])

    def test_the_autofix_that_carries_mac_exports_is_never_replaced_while_pending(self):
        # 2026-10-21: runs whose own Mac job a newer push replaced still run autofix (about 1.5 minutes,
        # every minute or two), so the run whose Mac job finished queued its autofix behind one of them,
        # and the next push replaced it: half an hour of Mac exports lost. That autofix has a group of
        # its own; the others still queue only the latest, one group per branch.
        group = DOC["jobs"]["autofix"]["concurrency"]["group"]
        self.assertIn("(needs.pushed-exports.outputs.hit == 'true' && needs.pushed-exports.outputs.exports || needs.action-exports.outputs.exports) == 'true'", group)
        self.assertIn("github.run_id", group)
        self.assertIn("github.ref_name", group)

    def push(self, moved: dict[str, str] | None, *, repair: dict[str, str] | None = None,
             reject_without_moving=False, move_again: dict[str, str] | None = None,
             env: dict[str, str] | None = None):
        """Run the push loop: a repair (default: the settings export) made at HEAD_SHA, while feat-cmux-next
        gained `moved`; with `move_again`, the first push is rejected after the branch moves once more."""
        repair = repair or {EXPORT: "new"}
        work = Path(tempfile.mkdtemp())
        os.environ.update({"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                           "GIT_COMMITTER_EMAIL": "t@t"})
        git_fixture_env.init_repo("remote.git", "--bare", cwd=work)
        seed = work / "seed"
        git(work, "clone", "-q", "remote.git", "seed")
        git(seed, "checkout", "-q", "-b", "feat-cmux-next")
        files = {SETTINGS: "k1", EXPORT: "old", SNAPSHOT: "old", SHORTCUTS: "old", SETTINGS_REF: "old", CLI_REF: "old", DOCS_GENERATOR: "g1", SURFACES: "old", WEBVIEWS: "old", APP: "a1", ACTION_TESTS: "t1",
                 "README.md": "r", "unlisted/output.txt": "old", NAMESPACE_SWIFT: "public enum Policy {}\n", FFI_PIN: "p1",
                 "scripts/cmux-next/autofix-areas.sh": (ROOT / "scripts/cmux-next/autofix-areas.sh").read_text()}
        for path, text in files.items():
            (seed / path).parent.mkdir(parents=True, exist_ok=True)
            (seed / path).write_text(text)
        (seed / "scripts/cmux-next/autofix-areas.sh").chmod(0o755)
        git(seed, "add", "-A")
        git(seed, "commit", "-qm", "base")
        git(seed, "push", "-q", "origin", "feat-cmux-next")
        head = git(seed, "rev-parse", "HEAD")
        git(work, "clone", "-q", "--depth=1", "-b", "feat-cmux-next", f"file://{work}/remote.git", "runner")
        runner = work / "runner"
        if moved:
            for path, text in moved.items():
                (seed / path).write_text(text)
            git(seed, "commit", "-qam", "someone merged")
            git(seed, "push", "-q", "origin", "feat-cmux-next")
        if move_again:
            for path, text in move_again.items():
                (seed / path).write_text(text)
            git(seed, "commit", "-qam", "someone merged again")
            git(seed, "push", "-q", "origin", "HEAD:refs/heads/later")
            hook = work / "remote.git" / "hooks" / "pre-receive"
            hook.write_text("#!/bin/sh\nunset GIT_QUARANTINE_PATH\nif [ ! -e moved-once ]; then touch moved-once; "
                            "git update-ref refs/heads/feat-cmux-next refs/heads/later; exit 1; fi\n")
            hook.chmod(0o755)
        for path, text in repair.items():
            (runner / path).write_text(text)
        git(runner, "commit", "-qam", f"chore(next): base autofix at {head[:12]}")
        if reject_without_moving:
            hook = work / "remote.git" / "hooks" / "pre-receive"
            hook.write_text("#!/bin/sh\nexit 1\n")
            hook.chmod(0o755)
        done = subprocess.run(["bash", "-c", 'tmp=$1; source "$2"; shift 2; exec bash "$@"',
                               "publication-fixture", str(work),
                               str(ROOT / "scripts/cmux-next/tests/lib/action-parity-stub.sh"),
                               str(PUSH_SCRIPT), f"file://{work}/remote.git", "feat-cmux-next", head],
                              cwd=runner, capture_output=True, text=True, env={**os.environ, **(env or {})})
        tip = git(work / "remote.git", "rev-parse", "refs/heads/feat-cmux-next")
        landed = {path: git(work / "remote.git", "show", f"{tip}:{path}") for path in repair}
        return done, landed, done.stdout + done.stderr

    def test_the_repair_lands_on_a_base_that_moved_elsewhere(self):
        done, landed, out = self.push({"README.md": "r2"})
        self.assertEqual(done.returncode, 0, out)
        self.assertEqual(landed[EXPORT], "new")

    def test_a_retry_when_the_base_moves_twice(self):
        done, landed, out = self.push({"README.md": "r2"}, move_again={"README.md": "r3"})
        self.assertEqual(done.returncode, 0, out)
        self.assertEqual(landed[EXPORT], "new")
        # The script reads the tip before its first push, so the second move costs one retry, not two.
        self.assertIn("attempt 2 of", out)

    def test_a_repair_whose_inputs_changed_meanwhile_is_left_to_the_newer_run(self):
        # The settings sources moved (a revert, say): this run's export would be wrong at the tip.
        done, landed, out = self.push({SETTINGS: "k0"})
        self.assertEqual(done.returncode, 1)
        self.assertEqual(landed[EXPORT], "old")
        self.assertIn("newer run", out)

    def test_the_unaffected_part_of_a_repair_lands_while_the_affected_part_waits(self):
        # 2026-10-20: 4 of ~50 runs landed in a day. Packages/ (the graph area) moves on nearly every push,
        # so a repair that also carried the graph, settings or webviews never landed any of it. Each file
        # whose areas are untouched since HEAD_SHA is exactly right at the tip, so it lands alone.
        done, landed, out = self.push({SETTINGS: "k0"}, repair={EXPORT: "new", SHORTCUTS: "new"})
        self.assertEqual(landed[SHORTCUTS], "new")
        self.assertEqual(landed[EXPORT], "old")
        self.assertIn(EXPORT, out)
        self.assertIn("next run", out)
        # The run still fails, so the next run's "since" stays at the last whole repair.
        self.assertEqual(done.returncode, 1, out)

    def test_a_partial_repair_stays_partial_when_the_base_moves_again(self):
        done, landed, out = self.push({SETTINGS: "k0"}, repair={EXPORT: "new", SHORTCUTS: "new"},
                                      move_again={"README.md": "r3"})
        self.assertEqual(landed[SHORTCUTS], "new")
        self.assertEqual(landed[EXPORT], "old")
        # As above: one retry for the second move.
        self.assertIn("attempt 2 of", out)
        self.assertEqual(done.returncode, 1, out)

    def test_a_partial_repair_never_overwrites_an_output_changed_meanwhile(self):
        # web/data/ is no input area: the tip's own edit of the output keeps it out of the partial repair.
        done, landed, out = self.push({SETTINGS: "k0", SHORTCUTS: "someone else's"},
                                      repair={EXPORT: "new", SHORTCUTS: "new", WEBVIEWS: "new"})
        self.assertEqual(landed[SHORTCUTS], "someone else's")
        self.assertEqual(landed[EXPORT], "old")
        self.assertEqual(landed[WEBVIEWS], "new")
        self.assertEqual(done.returncode, 1, out)

    def test_outputs_built_from_an_export_whose_inputs_moved_wait_for_the_tip(self):
        # Greptile on #22474: the shortcuts file built from the action export at the run's commit must not
        # land past a move of the export's inputs. The export itself lands as progress (run 39633520123:
        # held, none landed), and base-autofix-land.sh makes the shortcuts again on the tip from it.
        done, landed, out = self.push({ACTION_TESTS: "changed"},
                                      repair={SURFACES: "new", SHORTCUTS: "new", WEBVIEWS: "new"})
        self.assertEqual(landed[SURFACES], "new")
        self.assertEqual(landed[SHORTCUTS], "old")
        self.assertEqual(landed[WEBVIEWS], "new")
        self.assertEqual(done.returncode, 1, out)

    def test_an_app_host_input_change_does_not_hold_the_action_export(self):
        # The action exports read the actions area only (2026-10-21: held for areas they don't read,
        # they never landed). The shortcuts file lands with the export it was built from.
        done, landed, out = self.push({APP: "changed"}, repair={SURFACES: "new", SHORTCUTS: "new", WEBVIEWS: "new"})
        self.assertEqual(landed[SURFACES], "new")
        self.assertEqual(landed[SHORTCUTS], "new")
        self.assertEqual(landed[WEBVIEWS], "new")
        self.assertEqual(done.returncode, 0, out)

    def test_the_defaults_snapshot_never_lands_in_a_partial_repair(self):
        # defaults_guard.py also reads *Enabled flags and keybind lines across the sources, outside any area.
        done, landed, out = self.push({SETTINGS: "k0"}, repair={SNAPSHOT: "new", SHORTCUTS: "new"})
        self.assertEqual(landed[SNAPSHOT], "old")
        self.assertEqual(landed[SHORTCUTS], "new")
        self.assertEqual(done.returncode, 1, out)

    def test_the_defaults_snapshot_waits_when_the_action_exports_moved(self):
        # The snapshot is built from the settings and the action exports (coord-2 review of c30bfe5).
        done, landed, out = self.push({SURFACES: "changed"}, repair={SNAPSHOT: "new"})
        self.assertEqual(done.returncode, 1, out)
        self.assertEqual(landed[SNAPSHOT], "old")

    def test_a_shortcuts_repair_lands_past_an_unrelated_change(self):
        done, landed, out = self.push({"README.md": "r2"}, repair={SHORTCUTS: "new"})
        self.assertEqual(done.returncode, 0, out)
        self.assertEqual(landed[SHORTCUTS], "new")

    def test_the_docs_settings_reference_lands_with_the_settings_export(self):
        # dee3e635 (2026-11-09): the schema landed on a moved tip, its docs reference was "unknown" and
        # held "to the next run", and web/tests/next-docs.test.ts stayed red on feat-cmux-next (#39914).
        done, landed, out = self.push({"README.md": "r2"}, repair={EXPORT: "new", SETTINGS_REF: "new", CLI_REF: "new"})
        self.assertEqual(done.returncode, 0, out)
        self.assertEqual((landed[EXPORT], landed[SETTINGS_REF], landed[CLI_REF]), ("new", "new", "new"))

    def test_the_docs_settings_reference_waits_with_a_held_settings_export(self):
        # Held together, the schema and its reference stay as each other's: the docs test stays green.
        done, landed, out = self.push({SETTINGS: "k0"}, repair={EXPORT: "new", SETTINGS_REF: "new", CLI_REF: "new"})
        self.assertEqual(done.returncode, 1, out)
        self.assertEqual((landed[EXPORT], landed[SETTINGS_REF]), ("old", "old"))
        self.assertEqual(landed[CLI_REF], "new")

    def test_the_docs_references_wait_when_their_generator_moved(self):
        # Codex review of #39919: a new export-next-docs.ts on the tip moved only the shortcuts area, so
        # references the old generator wrote still landed over it.
        done, landed, out = self.push({DOCS_GENERATOR: "g2"}, repair={SETTINGS_REF: "new", CLI_REF: "new"})
        self.assertEqual(done.returncode, 1, out)
        self.assertEqual((landed[SETTINGS_REF], landed[CLI_REF]), ("old", "old"))

    def test_an_output_no_area_claims_is_never_reapplied(self):
        done, landed, out = self.push({"README.md": "r2"}, repair={"unlisted/output.txt": "new"})
        self.assertEqual(done.returncode, 1, out)
        self.assertEqual(landed["unlisted/output.txt"], "old")
        self.assertIn("unlisted/output.txt", out)

    def test_a_newer_write_of_the_file_fails_without_pushing(self):
        # web/data/ is no input area; the script holds a file a newer commit wrote (it applies no patch,
        # so there is no conflict to report) and names it.
        done, landed, out = self.push({SHORTCUTS: "someone else's"}, repair={SHORTCUTS: "new"})
        self.assertEqual(done.returncode, 1, out)
        self.assertEqual(landed[SHORTCUTS], "someone else's")
        self.assertIn(SHORTCUTS, out)

    def test_a_push_rejected_without_the_base_moving_says_so(self):
        done, _, out = self.push(None, reject_without_moving=True)
        self.assertEqual(done.returncode, 1)
        self.assertIn("rejected", out)
        self.assertNotIn("kept moving", out)

    def gated_push(self, verdict: int, repair: dict[str, str], moved: dict[str, str] | None = None,
                   move_again: dict[str, str] | None = None):
        """push() with a fake compile gate that exits `verdict` and logs each candidate it is asked about."""
        gate_dir = Path(tempfile.mkdtemp())
        log = gate_dir / "calls"
        gate = gate_dir / "gate.sh"
        gate.write_text(f'#!/bin/sh\necho "$2" >> "{log}"\nexit {verdict}\n')
        gate.chmod(0o755)
        done, landed, out = self.push(moved, repair=repair, move_again=move_again,
                                      env={"CMUX_BASE_AUTOFIX_COMPILE_GATE": str(gate)})
        calls = log.read_text().split() if log.exists() else []
        return done, landed, out, calls

    def test_a_swift_repair_lands_after_the_compile_gate_passes(self):
        # 8f33d7030 (2026-11-17): a namespace rewrite that did not compile went straight to the base.
        done, landed, out, calls = self.gated_push(0, {NAMESPACE_SWIFT: "public struct Policy {}\n"})
        self.assertEqual(done.returncode, 0, out)
        self.assertEqual(landed[NAMESPACE_SWIFT], "public struct Policy {}")
        self.assertEqual(len(calls), 1, out)

    def test_a_swift_repair_the_gate_does_not_pass_is_never_pushed(self):
        done, landed, out, calls = self.gated_push(1, {NAMESPACE_SWIFT: "public struct Policy {}\n"})
        self.assertEqual(done.returncode, 1, out)
        self.assertEqual(landed[NAMESPACE_SWIFT], "public enum Policy {}")
        self.assertIn("did not pass", out)
        self.assertEqual(len(calls), 1, out)

    def test_without_a_gate_verdict_the_rest_of_the_repair_still_lands(self):
        done, landed, out, calls = self.gated_push(
            2, {NAMESPACE_SWIFT: "public struct Policy {}\n", SHORTCUTS: "new"})
        self.assertEqual(done.returncode, 1, out)
        self.assertEqual(landed[SHORTCUTS], "new")
        self.assertEqual(landed[NAMESPACE_SWIFT], "public enum Policy {}")
        self.assertIn("without its Swift changes", out)

    def test_a_repair_without_swift_never_asks_the_gate(self):
        done, landed, out, calls = self.gated_push(1, {SHORTCUTS: "new"})
        self.assertEqual(done.returncode, 0, out)
        self.assertEqual(landed[SHORTCUTS], "new")
        self.assertEqual(calls, [])

    def test_a_retry_onto_a_moved_tip_does_not_compile_the_same_change_again(self):
        done, landed, out, calls = self.gated_push(
            0, {NAMESPACE_SWIFT: "public struct Policy {}\n"}, moved={"README.md": "r2"}, move_again={"README.md": "r3"})
        self.assertEqual(done.returncode, 0, out)
        self.assertEqual(landed[NAMESPACE_SWIFT], "public struct Policy {}")
        self.assertIn("attempt 2 of", out)
        self.assertEqual(len(calls), 1, out)

    def test_a_swift_repair_compiled_on_one_tree_never_lands_on_a_tip_that_moved_a_package(self):
        # Review F1 of #45139: the same Swift patch on a tip whose package inputs moved is a different program.
        # The push holds it (base-autofix-land.sh remakes it on the tip, where the gate compiles that tree).
        done, landed, out, calls = self.gated_push(
            0, {NAMESPACE_SWIFT: "public struct Policy {}\n"}, moved={"README.md": "r2"}, move_again={FFI_PIN: "p2"})
        self.assertEqual(done.returncode, 1, out)
        self.assertEqual(landed[NAMESPACE_SWIFT], "public enum Policy {}")
        self.assertEqual(len(calls), 1, out)

    def test_the_verdict_is_kept_per_packages_and_ios_tree(self):
        push = PUSH_SCRIPT.read_text()
        self.assertIn("HEAD:Packages", push)
        self.assertIn("HEAD:ios", push)
        self.assertNotIn("patch-id", push)

    def test_the_workflow_gives_the_push_its_compile_gate(self):
        job = DOC["jobs"]["autofix"]
        self.assertEqual(job["permissions"].get("statuses"), "read")
        push = next(step for step in job["steps"] if step.get("name") == "Push the repairs")
        self.assertIn("COMPILE_GATE_TOKEN", push["env"])
        land = (ROOT / "scripts/cmux-next/base-autofix-land.sh").read_text()
        self.assertIn("base-autofix-compile-gate.sh", land)
        gate = (ROOT / "scripts/cmux-next/base-autofix-compile-gate.sh").read_text()
        self.assertIn("fleet-compile-check.yml", gate)

    def test_the_workflow_pushes_through_the_script(self):
        # base-autofix-land.sh pushes with base-autofix-push.sh, and makes a held repair again on the tip.
        push = next(step for step in DOC["jobs"]["autofix"]["steps"] if step.get("name") == "Push the repairs")["run"]
        self.assertIn("scripts/cmux-next/base-autofix-land.sh", push)
        self.assertIn("base-autofix-push.sh", (ROOT / "scripts/cmux-next/base-autofix-land.sh").read_text())

    def test_each_publishing_job_installs_pinned_rust_before_publication(self):
        for name in ("autofix", "target-graph"):
            with self.subTest(job=name):
                steps = DOC["jobs"][name]["steps"]
                setup = next(i for i, step in enumerate(steps)
                             if step.get("uses") == "./.github/actions/setup-cmux-tui-rust")
                publish = next(i for i, step in enumerate(steps)
                               if "base-autofix-land.sh" in step.get("run", ""))
                self.assertLess(setup, publish)
                self.assertNotIn("if", steps[setup])

    def test_the_mac_job_regenerates_the_settings_exports_on_the_newest_tip(self):
        # 2026-10-21: a run takes ~28 minutes and feat-cmux-next takes a push a minute, so some push
        # nearly always moved a settings input and the exports made at HEAD_SHA were held on every run.
        # The Mac job regenerates them on the newest tip (a bounded number of times) and says where.
        job = DOC["jobs"]["action-exports"]
        step = next(step for step in job["steps"] if step.get("id") == "settings")
        self.assertIn("scripts/cmux-next/base-autofix-settings-exports.sh", step["run"])
        self.assertIn("made_at=", step["run"])
        self.assertEqual(job["outputs"]["settings_made_at"], "${{ steps.settings.outputs.made_at }}")

    def test_the_mac_job_makes_the_action_exports_on_the_newest_tip(self):
        # 2026-10-21: judged from the run's own commit, the action exports were held on every run
        # (the Mac job queues for half an hour; the actions area moves every few minutes).
        job = DOC["jobs"]["action-exports"]
        step = next(s for s in job["steps"] if s.get("id") == "actions")
        self.assertIn("scripts/cmux-next/base-autofix-action-exports.sh", step["run"])
        self.assertIn("made_at=", step["run"])
        self.assertIn("CMUX_BASE_AUTOFIX_ACTIONS_PREPARE", step["env"])
        self.assertIn("timeout-minutes", step)
        self.assertEqual(job["outputs"]["actions_made_at"], "${{ steps.actions.outputs.made_at }}")
        push = next(s for s in DOC["jobs"]["autofix"]["steps"] if "base-autofix-land.sh" in s.get("run", ""))
        self.assertEqual(push["env"]["ACTIONS_MADE_AT"], "${{ needs.pushed-exports.outputs.hit == 'true' && needs.pushed-exports.outputs.made_at || needs.action-exports-linux.outputs.actions_made_at || needs.action-exports.outputs.actions_made_at }}")
        self.assertIn('"$SETTINGS_MADE_AT" "$ACTIONS_MADE_AT"', push["run"])
        self.assertIn("scripts/cmux-next/base-autofix-action-exports.sh", DOC[True]["push"]["paths"])
        self.assertGreaterEqual(job["timeout-minutes"], step["timeout-minutes"] + 40)

    def test_a_slow_settings_regeneration_never_costs_the_action_exports(self):
        # Up to three swift builds: the settings step has its own timeout, below the job's, so a slow
        # one fails that step (continue-on-error) and the upload of the action exports still runs.
        job = DOC["jobs"]["action-exports"]
        steps = job["steps"]
        settings = next(i for i, step in enumerate(steps) if step.get("id") == "settings")
        upload = next(i for i, step in enumerate(steps) if "upload-artifact" in str(step.get("uses", "")))
        self.assertTrue(steps[settings].get("continue-on-error"))
        self.assertIn("timeout-minutes", steps[settings])
        self.assertLess(steps[settings]["timeout-minutes"], job["timeout-minutes"])
        before = [step for step in steps[:settings] if "timeout-minutes" not in step]
        self.assertLessEqual(steps[settings]["timeout-minutes"] + 15, job["timeout-minutes"],
                             "leave the earlier steps and the upload room inside the job's timeout")
        self.assertGreater(upload, settings)
        self.assertTrue(before)

    def test_the_push_judges_the_settings_exports_from_where_they_were_made(self):
        step = next(step for step in DOC["jobs"]["autofix"]["steps"] if step.get("name") == "Push the repairs")
        self.assertEqual(step["env"]["SETTINGS_MADE_AT"], "${{ needs.pushed-exports.outputs.hit == 'true' && needs.pushed-exports.outputs.made_at || needs.settings-exports-linux.outputs.settings_made_at || needs.action-exports.outputs.settings_made_at }}")
        self.assertIn('"$HEAD_SHA" "$SETTINGS_MADE_AT"', step["run"])

    def test_the_push_script_knows_every_settings_export(self):
        # The push lands the whole export made at SETTINGS_MADE_AT, file by file from this list.
        def listed(path: Path, name: str) -> set[str]:
            text = path.read_text()
            body = text.split(f"{name}=(", 1)[1].split(")", 1)[0]
            return set(body.split())
        self.assertEqual(listed(PUSH_SCRIPT, "settings_exports"),
                         listed(ROOT / "scripts/cmux-next/regenerate-settings-exports.sh", "exports"))

    def test_the_target_graph_never_waits_for_the_mac_job(self):
        # 2026-10-21: a push to feat-cmux-next added a test target without the graph (Tier routing red on
        # every PR) and the graph landed 90 minutes later: autofix, which made it, needed the Mac exports
        # job, 12-15 minutes in the owned queue and 15-26 running, and two of those runs' repairs were
        # held. The graph is made on Linux from the manifest alone, so its own job needs only the batch
        # window (one Linux read, cmux#49308), never the Mac exports.
        job = DOC["jobs"]["target-graph"]
        # The push preflight is one API read on a JIT Linux runner (2026-11-27), never the Mac job.
        # The Swift package dump (cmux#77922) is a Docker job on Linux that holds no secret, never the Mac job.
        self.assertIn(job.get("needs", "window"), ("window", ["window"], ["window", "push-preflight"],
                                                   ["window", "push-preflight", "package-dump"]))
        if "package-dump" in (job.get("needs") or []):
            dump = DOC["jobs"]["package-dump"]
            self.assertEqual(dump.get("needs"), ["window"])
            dump_cells = workflow_jobs.runs_on_cells(dump)
            self.assertTrue(dump_cells)
            for runner in dump_cells:
                self.assertNotIn("macos", runner)
                self.assertNotIn("mac-", runner)
        cells = workflow_jobs.runs_on_cells(job)
        self.assertIsNotNone(cells, "target-graph runs-on reads a matrix value nothing resolves")
        self.assertTrue(cells)
        for runner in cells:
            self.assertIn("ubuntu", runner)
            self.assertNotIn("macos", runner)
        self.assertFalse(job["concurrency"]["cancel-in-progress"])
        self.assertNotEqual(job["concurrency"]["group"], DOC["jobs"]["autofix"]["concurrency"]["group"])
        push = next(step for step in job["steps"] if step.get("name") == "Push the graph")
        self.assertIn("scripts/cmux-next/base-autofix-land.sh", push["run"])
        self.assertEqual(push["env"]["ENABLED"], "${{ vars.CMUX_NEXT_BASE_AUTOFIX == '1' }}")

    def test_the_target_graph_job_makes_the_graph_and_nothing_else(self):
        # Its repair env asks for the graph only, and as a remake on the tip: no Mac export, nothing built
        # from one (the defaults snapshot, the docs shortcuts, the app-host files), no formatting.
        job = DOC["jobs"]["target-graph"]
        steps = [step for step in job["steps"] if "base-autofix-repair.sh" in step.get("run", "")]
        self.assertEqual(len(steps), 1)
        env = {key: str(value) for key, value in steps[0]["env"].items()}
        push = next(step for step in job["steps"] if step.get("name") == "Push the graph")
        # The land script makes it again on a moved tip with the same areas.
        self.assertEqual({key: push["env"][key] for key in ("GRAPH", "CMUX_BASE_AUTOFIX_AGAIN")},
                         {key: env[key] for key in ("GRAPH", "CMUX_BASE_AUTOFIX_AGAIN")})
        work = Path(tempfile.mkdtemp())
        stub = work / "autofix.sh"
        stub.write_text('#!/bin/sh\nprintf "%s\\n" "$@" > "$ARGS_OUT"\n')
        stub.chmod(0o755)
        dump = work / "dump.sh"
        dump.write_text("#!/bin/sh\necho '{}'\n")
        dump.chmod(0o755)
        clean = {key: value for key, value in os.environ.items()
                 if key not in ("GRAPH", "STRINGS", "SDK", "SHORTCUTS", "APPHOST", "ACTIONS", "SETTINGS", "RATCHETS",
                                "CLOUD", "LOCKS", "FMT", "EXPORTS_DIR", "WEBVIEWS_PATCH", "CMUX_BASE_AUTOFIX_AGAIN")}
        done = subprocess.run(["bash", str(ROOT / "scripts/cmux-next/base-autofix-repair.sh"), str(work)],
                              env={**clean, **env, "CMUX_BASE_AUTOFIX_SCRIPT": str(stub),
                                   "CMUX_BASE_AUTOFIX_DUMP": str(dump), "ARGS_OUT": str(work / "args")},
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        args = (work / "args").read_text().split()
        self.assertIn("--package-dump", args)
        for flag in ("--unverified-exports", "--unverified-settings-exports", "--no-fmt"):
            self.assertIn(flag, args)
        for flag in ("--generated", "--strings", "--sdk", "--docs-shortcuts", "--app-host", "--ratchets",
                     "--cloud-clients", "--webviews-fmt-patch", "--locks"):
            self.assertNotIn(flag, args)

    def mac_busy(self, runs: dict[int, list[tuple[str, str]]], self_run: int = 1, fail: bool = False,
                 older_only: bool = False) -> str:
        """Runs base-autofix-mac-busy.sh with a gh stand-in: `runs` maps an unfinished run to its (job, status)."""
        work = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(work)])
        (work / "bin").mkdir()
        data = work / "runs.json"
        data.write_text(json.dumps({str(k): v for k, v in runs.items()}))
        gh = work / "bin/gh"
        # The script's own --jq filter runs on the API's JSON, so the job names it counts are its own.
        gh.write_text(f"""#!/usr/bin/env python3
import json, re, subprocess, sys
if {fail!r}:
    sys.exit(1)
runs = json.load(open({str(data)!r}))
path, jq = sys.argv[2], sys.argv[sys.argv.index("--jq") + 1]
m = re.search(r"/runs/(\\d+)/jobs", path)
if m:
    body = {{"jobs": [{{"name": name, "status": status}} for name, status in runs[m.group(1)]]}}
else:
    body = {{"workflow_runs": [{{"id": int(run), "status": "in_progress"}} for run in runs]}}
sys.exit(subprocess.run(["jq", "-r", jq], input=json.dumps(body), text=True).returncode)
""")
        gh.chmod(0o755)
        args = ["bash", str(ROOT / "scripts/cmux-next/base-autofix-mac-busy.sh"), str(self_run)]
        if older_only:
            args.extend(["feat-cmux-next", "--older-only"])
        done = subprocess.run(args,
                              capture_output=True, text=True, env={**os.environ, "PATH": f"{work / 'bin'}:{os.environ['PATH']}"})
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout

    def test_mac_busy_sees_another_runs_queued_or_running_mac_job(self):
        # Another run's pushed-exports wait carries the exports too (2026-11-01: with only the Mac job
        # counted, every run waited up to 45 minutes there and its formatting repairs with it).
        for job in ("action exports (Mac)", "exports from the push's generated files"):
            for status in ("queued", "in_progress", "waiting"):
                with self.subTest(job=job, status=status):
                    out = self.mac_busy({1: [], 7: [(job, status)]})
                    self.assertEqual(out, "mac_busy=true\nmac_busy_run=7\n")

    def test_mac_busy_is_false_without_another_unfinished_mac_job(self):
        self.assertEqual(self.mac_busy({1: [("action exports (Mac)", "queued")]}), "mac_busy=false\n")  # its own
        self.assertEqual(self.mac_busy({1: [("exports from the push's generated files", "in_progress")]}), "mac_busy=false\n")
        self.assertEqual(self.mac_busy({1: [], 7: [("action exports (Mac)", "completed"), ("autofix feat-cmux-next",
                                                                                          "in_progress")]}),
                         "mac_busy=false\n")
        self.assertEqual(self.mac_busy({}), "mac_busy=false\n")

    def test_mac_busy_fails_open_when_github_cannot_be_read(self):
        # Two Mac jobs beat none.
        self.assertEqual(self.mac_busy({7: [("action exports (Mac)", "queued")]}, fail=True), "mac_busy=false\n")

    def test_secondary_carrier_check_never_defers_to_a_newer_run(self):
        runs = {8: [("exports from the push's generated files", "in_progress")],
                9: [("action exports (Mac)", "queued")]}
        self.assertEqual(self.mac_busy(runs, self_run=8, older_only=True), "mac_busy=false\n")
        self.assertEqual(self.mac_busy(runs, self_run=9, older_only=True),
                         "mac_busy=true\nmac_busy_run=8\n")

    def test_secondary_carrier_check_preserves_unknown_and_completed_fallbacks(self):
        runs = {7: [("exports from the push's generated files", "in_progress")]}
        self.assertEqual(self.mac_busy(runs, self_run=9, fail=True, older_only=True), "mac_busy=false\n")
        self.assertEqual(self.mac_busy({7: [("action exports (Mac)", "completed")]},
                                       self_run=9, older_only=True), "mac_busy=false\n")

    def since(self, markers: list[tuple[int, str, str]], fail: bool = False, branch: str = "feat-cmux-next"
              ) -> tuple[str, list[str]]:
        """Runs base-autofix-since.sh with a gh stand-in that applies its --jq filter (with jq) to an artifact
        listing. `markers` lists own-exports markers, newest first, as (run id, head branch, head sha); `fail`
        makes every gh call fail. Returns its output and the calls made."""
        work = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(work)])
        (work / "bin").mkdir()
        data = work / "artifacts.json"
        data.write_text(json.dumps({"artifacts": [
            {"name": "base-autofix-own-exports", "expired": n % 2 == 1,
             "workflow_run": {"id": i, "head_branch": b, "head_sha": sha}} for n, (i, b, sha) in enumerate(markers)]}))
        log = work / "calls.log"
        gh = work / "bin/gh"
        gh.write_text(f"""#!/usr/bin/env python3
import subprocess, sys
path = sys.argv[2]
open({str(log)!r}, "a").write(path + "\\n")
if {fail!r} or "/artifacts?" not in path:
    sys.exit(1)  # the marker listing is the only one this script needs
assert "name=base-autofix-own-exports" in path, path
assert sys.argv[3] == "--jq", sys.argv
sys.exit(subprocess.run(["jq", "-r", sys.argv[4], {str(data)!r}]).returncode)
""")
        gh.chmod(0o755)
        done = subprocess.run(["bash", str(ROOT / "scripts/cmux-next/base-autofix-since.sh"), branch],
                              capture_output=True, text=True,
                              env={**os.environ, "PATH": f"{work / 'bin'}:{os.environ['PATH']}"})
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout, (log.read_text().splitlines() if log.exists() else [])

    def test_since_is_the_newest_run_on_the_branch_that_made_its_own_exports(self):
        # A run that made its own exports (or had none to make) uploads the marker from its autofix job; a run that
        # deferred them, and the run of the bot's own repair push (every job skipped), upload none.
        self.assertEqual(self.since([(9, "feat-cmux-next", "c" * 40), (7, "feat-cmux-next", "a" * 40)])[0],
                         "c" * 40 + "\n")
        # Another branch's marker is not this branch's start.
        self.assertEqual(self.since([(9, "lane/x", "c" * 40), (7, "feat-cmux-next", "a" * 40)])[0], "a" * 40 + "\n")

    def test_since_reaches_a_marker_past_any_number_of_superseded_runs(self):
        # 2026-11-29: the newest 30 completed runs were 29 superseded (completed/cancelled) and 1 failure, so the
        # runs listing never reached the marker run (46197053838) and every run repaired all areas cold (run
        # 46301641807). One call to the marker listing, however many runs came after it.
        out, calls = self.since([(46197053838, "feat-cmux-next", "5" * 40)])
        self.assertEqual((out, len(calls)), ("5" * 40 + "\n", 1), calls)

    def test_since_is_empty_when_no_run_qualifies_or_github_cannot_be_read(self):
        # The caller then runs every repair: a missing marker or an unread listing only widens the range.
        self.assertEqual(self.since([])[0], "")
        self.assertEqual(self.since([(9, "lane/x", "c" * 40)])[0], "")
        self.assertEqual(self.since([(7, "feat-cmux-next", "a" * 40)], fail=True)[0], "")

    def test_since_shell_test_passes(self):
        # scripts/cmux-next/tests/base-autofix-since.test.sh: the 2026-11-29 page of 29 cancelled runs and 1 failure
        # (it fails on the runs-listing script, "got ''"), another branch's marker, an expired one, a refused read.
        done = subprocess.run(["bash", str(ROOT / "scripts/cmux-next/tests/base-autofix-since.test.sh")],
                              capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)

    def test_only_a_run_that_kept_its_exports_uploads_the_marker(self):
        # The marker's condition is the deferred job's, negated (mac-exports-deferred): autofix already skips the
        # bot's own repair push and a cancelled run.
        autofix = DOC["jobs"]["autofix"]
        self.assertIn("action-areas", autofix["needs"])
        (step,) = [s for s in autofix["steps"] if (s.get("with") or {}).get("name") == "base-autofix-own-exports"]
        condition = re.sub(r"\s+", " ", str(step.get("if")))
        self.assertIn("needs.action-areas.outputs.mac_busy != 'true'", condition)
        self.assertIn("needs.pushed-exports.outputs.deferred != 'true'", condition)
        # A run its batch window held (cmux#49308) skips autofix, so it uploads no marker and "since" passes it.
        self.assertIn("window", autofix["needs"])
        self.assertIn("needs.window.outputs.run == 'true'", re.sub(r"\s+", " ", str(autofix["if"])))

    def test_a_run_that_left_held_files_to_the_next_run_is_green_but_uploads_no_marker(self):
        # base-autofix-land.sh ends green when the only held files are ones a newer push moved the inputs of
        # (that push started the run that makes them), and writes them to CMUX_BASE_AUTOFIX_LEFT. Failing
        # for them made every run of 2026-11-28 red (46176330727). The marker steps come after the push and
        # skip on its left output, so the next run's "since" still covers those files; the settings check
        # after landing skips too, since the held exports are stale on the tip by design.
        steps = DOC["jobs"]["autofix"]["steps"]
        names = [str(s.get("name", "")) for s in steps]
        push = names.index("Push the repairs")
        self.assertEqual(steps[push].get("id"), "push")
        self.assertIn("CMUX_BASE_AUTOFIX_LEFT", steps[push]["run"])
        self.assertIn("left=true", steps[push]["run"])
        markers = [i for i, n in enumerate(names) if "own-exports marker" in n]
        self.assertEqual(len(markers), 2, names)
        for i in markers:
            self.assertGreater(i, push, names)
            self.assertIn("steps.push.outputs.left != 'true'", str(steps[i].get("if")))
        landed = steps[names.index("Settings exports current after landing")]
        self.assertIn("steps.push.outputs.left != 'true'", str(landed.get("if")))

    def test_ci_runs_this_test(self):
        steps = DOC_NEXT["jobs"]["checks"]["steps"]
        (pool,) = [step for step in steps if step.get("name") == "Start the slow checks in the background"]
        run = pool["run"]
        manifest = "scripts/ci/cmux-next-slow-checks.txt"
        self.assertIn("scripts/ci/run-checks-concurrently.sh --start", run)
        self.assertIn("< " + manifest, run)
        self.assertIn("python3 tests/test_cmux_next_base_autofix_finishes.py",
                      (ROOT / manifest).read_text().splitlines())



class ExportsWaitToken(unittest.TestCase):
    """The up to 45-minute wait can outlive the CI pool token it started with."""

    def reads(self, spare: str) -> tuple[list[str], str]:
        """Three reads while the pool token expires after the first: the tokens GitHub saw, and the miss."""
        import email.message
        import urllib.error
        from unittest import mock
        with mock.patch.object(sys, "path", [str(ROOT / "scripts/cmux-next"), *sys.path]):
            import base_autofix_pushed_exports as px
        seen: list[str] = []

        class Answer(io.BytesIO):
            headers = email.message.Message()

        def urlopen(request, timeout):
            seen.append(request.get_header("Authorization").removeprefix("Bearer "))
            if seen[-1] == "pool" and len(seen) > 1:
                raise urllib.error.HTTPError(request.full_url, 401, "Unauthorized", email.message.Message(), io.BytesIO())
            return Answer(b'{"id": 1}')

        api = px.Api("pool", "o/r", "https://api.invalid", time.monotonic() + 60, **({"spare": spare} if spare else {}))
        with mock.patch.object(px.urllib.request, "urlopen", urlopen), contextlib.redirect_stderr(io.StringIO()):
            try:
                for run in range(3):
                    self.assertEqual(api.json(f"actions/runs/{run}"), {"id": 1})
            except px.Miss as why:
                return seen, str(why)
        return seen, ""

    def test_an_expired_pool_token_goes_on_with_the_spare(self):
        self.assertEqual(self.reads("spare"), (["pool", "pool", "spare", "spare"], ""))

    def test_without_a_spare_an_expired_token_ends_the_wait(self):
        seen, miss = self.reads("")
        self.assertEqual(seen, ["pool", "pool"])
        self.assertIn("401", miss)

    def test_the_wait_gets_a_spare_only_beside_a_pool_token(self):
        steps = {step.get("id"): step for step in DOC["jobs"]["pushed-exports"]["steps"]}
        self.assertIn("read-token-spare", steps)
        spare = steps["read-token-spare"]
        self.assertIn("steps.read-token-pool.outputs.token != ''", spare["if"])
        self.assertEqual(spare["with"]["permission-actions"], "read")
        self.assertEqual(steps["lookup"]["env"]["GH_TOKEN_SPARE"], "${{ steps.read-token-spare.outputs.token }}")


class CompileGate(unittest.TestCase):
    """scripts/cmux-next/base-autofix-compile-gate.sh against a local remote and a fake gh."""

    def gate(self, status: str, token: str = "t"):
        work = Path(tempfile.mkdtemp())
        os.environ.update({"GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                           "GIT_COMMITTER_EMAIL": "t@t"})
        git_fixture_env.init_repo("remote.git", "--bare", cwd=work)
        git(work, "clone", "-q", "remote.git", "repo")
        repo = work / "repo"
        (repo / "a.swift").write_text("struct A {}\n")
        git(repo, "add", "-A")
        git(repo, "commit", "-qm", "candidate")
        sha = git(repo, "rev-parse", "HEAD")
        bin_dir = work / "bin"
        bin_dir.mkdir()
        calls = work / "gh-calls"
        # `gh workflow run` records the dispatch; `gh api .../statuses` answers the --jq result: the status.
        (bin_dir / "gh").write_text(
            f'#!/bin/sh\necho "$*" >> "{calls}"\n'
            f'case "$1" in workflow) exit 0 ;; api) echo "{status}" ;; esac\n')
        (bin_dir / "gh").chmod(0o755)
        seen = {}

        done = subprocess.run(
            ["bash", str(ROOT / "scripts/cmux-next/base-autofix-compile-gate.sh"), f"file://{work}/remote.git", sha],
            cwd=repo, capture_output=True, text=True,
            env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}", "COMPILE_GATE_TOKEN": token,
                 "GITHUB_REPOSITORY": "o/r", "CMUX_BASE_AUTOFIX_COMPILE_WAIT": "3",
                 "CMUX_BASE_AUTOFIX_COMPILE_POLL": "1"})
        seen["calls"] = calls.read_text() if calls.exists() else ""
        seen["branches"] = git(work / "remote.git", "for-each-ref", "--format=%(refname)", "refs/heads/")
        return done, seen, sha

    def test_a_pass_is_exit_zero_and_the_staging_branch_is_gone(self):
        done, seen, sha = self.gate("success")
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn(f"workflow run fleet-compile-check.yml -R o/r --ref feat-cmux-next -f sha={sha}", seen["calls"])
        self.assertEqual(seen["branches"], "")

    def test_a_compile_failure_is_exit_one(self):
        done, seen, _ = self.gate("failure")
        self.assertEqual(done.returncode, 1, done.stdout + done.stderr)
        self.assertEqual(seen["branches"], "")

    def test_no_verdict_is_exit_two(self):
        for status in ("error", "pending"):
            done, _, _ = self.gate(status)
            self.assertEqual(done.returncode, 2, status + done.stdout + done.stderr)

    def test_without_a_token_nothing_is_pushed_or_dispatched(self):
        done, seen, _ = self.gate("success", token="")
        self.assertEqual(done.returncode, 2, done.stdout + done.stderr)
        self.assertEqual(seen["calls"], "")
        self.assertEqual(seen["branches"], "")


BRANCH = "feat-cmux-next"
SELF_COMMIT_PREFIXES =("chore(next): base autofix at ", "chore(next): pin GhosttyKit for ghostty ")


class ObjcProbeFlag(unittest.TestCase):
    """action-areas' "Super calls the ObjC selector table lacks" sets probe=true when the check needs a probe.

    2026-12-05: #74188, #74610 and #74825 merged super calls with no objc-selector-table.json row. The check exits 1
    then, and the step's `out="$(...)"` under Actions' `bash -e` ended the step before it wrote probe=true; with
    continue-on-error the job stayed green, the Mac probe job was skipped, and the base stayed red. The step runs
    here under `bash -e` against a check that prints the given output and exits with the given code."""

    def flag(self, output: str, code: int) -> str:
        step = next(s for s in DOC["jobs"]["action-areas"]["steps"] if s.get("id") == "objc")
        work = Path(tempfile.mkdtemp())
        check = work / "scripts/cmux-next/check-objc-selectors.py"
        check.parent.mkdir(parents=True)
        check.write_text(f"import sys\nprint({output!r})\nsys.exit({code})\n")
        out = work / "github-output"
        out.touch()
        subprocess.run(["bash", "-e", "-c", step["run"]], cwd=work, env={**os.environ, "GITHUB_OUTPUT": str(out)},
                       capture_output=True, text=True, timeout=60)
        return out.read_text()

    def test_a_probe_needed_red_sets_the_flag(self):
        line = "objc-selectors: A.swift:3: super.draw (NSTextView call:draw/1): probe needed; run x on a Mac"
        self.assertEqual(self.flag(line, 1), "probe=true\n")

    def test_a_green_check_leaves_it_off(self):
        self.assertEqual(self.flag("check-objc-selectors: 9 super calls, 0 failure(s)", 0), "probe=false\n")

    def test_another_red_leaves_it_off(self):
        self.assertEqual(self.flag("objc-selectors: A.swift:3: super.x (NSView call:x/0): missing", 1),
                         "probe=false\n")


def workflow_docs():
    for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
        yield path.name, _safe_load_yaml(path.read_text())


def pushes_the_branch(step: dict) -> bool:
    run = step.get("run", "")
    return f"HEAD:refs/heads/{BRANCH}" in run or ("base-autofix-land.sh" in run and BRANCH in run)


class BotPushesStartWorkflows(unittest.TestCase):
    """A bot push to feat-cmux-next starts the push workflows like any other commit.

    2026-10-26: 60c696be ("chore(next): base autofix at 7f042d4d3741") was pushed with a job's GITHUB_TOKEN,
    which starts no workflow, so it had no cmux-next.yml push run and the nightly-next promotion passed it
    over. Every step that pushes the branch pushes with an App token first (GITHUB_TOKEN only when the App
    token can't be minted), and the workflow that pushes skips its own commits, so the push can't loop."""

    def test_every_push_to_the_branch_uses_an_app_token(self):
        found = []
        for name, doc in workflow_docs():
            for job_id, job in (doc.get("jobs") or {}).items():
                steps = job.get("steps") or []
                minted = {s["id"] for s in steps if "create-github-app-token" in str(s.get("uses", "")) and "id" in s}
                for step in steps:
                    if not pushes_the_branch(step):
                        continue
                    found.append((name, job_id))
                    token = str((step.get("env") or {}).get("TOKEN", ""))
                    with self.subTest(workflow=name, job=job_id, step=step.get("name")):
                        self.assertTrue(any(token.startswith(f"${{{{ steps.{i}.outputs.token") for i in minted), token)
                        mint = next(s for s in steps if s.get("id") in minted and f"steps.{s['id']}." in token)
                        self.assertEqual(mint["with"].get("permission-contents"), "write")
                        self.assertNotIn("permission-workflows", mint["with"])
        self.assertEqual(sorted(found), sorted([("cmux-next-base-autofix.yml", "target-graph"),
                                                ("cmux-next-base-autofix.yml", "autofix"),
                                                ("cmux-next-base-autofix.yml", "ghosttykit-checksum")]))

    def test_the_bot_head_dispatch_is_only_the_fallback(self):
        # An App push starts cmux-tui-artifacts.yml itself; a dispatch too would race its push run.
        for job_id in ("target-graph", "autofix", "ghosttykit-checksum"):
            step = next(s for s in DOC["jobs"][job_id]["steps"] if "publish-bot-head-tree.sh" in s.get("run", ""))
            with self.subTest(job=job_id):
                self.assertIn("steps.push-token.outputs.token == ''", step["if"])

    def test_every_job_skips_its_own_repair_push(self):
        for job_id, job in DOC["jobs"].items():
            needs = job.get("needs") or []
            if needs and "!cancelled()" not in str(job.get("if", "")):
                continue  # skipped with the job it needs
            with self.subTest(job=job_id):
                condition = str(job.get("if", ""))
                self.assertIn("github.event.head_commit.author.name == 'github-actions[bot]'", condition)
                for prefix in SELF_COMMIT_PREFIXES:
                    self.assertIn(f"startsWith(github.event.head_commit.message, '{prefix}')", condition)

    def test_its_commits_carry_the_skipped_prefixes(self):
        # A commit message the guard does not know would start the workflow again on its own push.
        texts = (ROOT / ".github/workflows/cmux-next-base-autofix.yml").read_text() + (
            ROOT / "scripts/cmux-next/base-autofix-land.sh").read_text()
        messages = re.findall(r'git commit[^\n]*?-(?:a?m) "([^"$]*)', texts)
        self.assertTrue(messages)
        for message in messages:
            with self.subTest(message=message):
                self.assertTrue(message.startswith(SELF_COMMIT_PREFIXES), message)


DOC_NEXT = _safe_load_yaml(inline_steps((ROOT / ".github/workflows/cmux-next.yml").read_text()))


def _available_cpus_base_autofix():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool_base_autofix(workers):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated above
        raise
    else:
        pool.close()
        pool.join()  # bounded: pool closed after all tests finished


def _run_one_base_autofix_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TextTestRunner(stream=io.StringIO(), verbosity=0).run(suite)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_base_autofix():
    t0 = time.perf_counter()
    loader = unittest.defaultTestLoader
    work = []
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    if not work:
        return 0

    workers = min(len(work), min(_available_cpus_base_autofix(), 8))
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    with _managed_fork_pool_base_autofix(workers) as pool:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_base_autofix_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp

    elapsed = time.perf_counter() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if not ok:
        out.write("FAILED")
        if all_failures:
            infos.append(f"failures={len(all_failures)}")
        if all_errors:
            infos.append(f"errors={len(all_errors)}")
    else:
        out.write("OK")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        len(sys.argv) == 1
        and os.environ.get("TEST_CMUX_NEXT_BASE_AUTOFIX_FINISHES_SERIAL") != "1"
        and _available_cpus_base_autofix() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and hasattr(os, "fork")
    ):
        sys.exit(_run_parallel_base_autofix())
    unittest.main()
