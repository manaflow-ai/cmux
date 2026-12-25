#!/usr/bin/env python3
"""gallery-health.yml renders a pull request merged with its base, as the other PR gates do.

It checked out pull_request.head.sha, so a branch cut before a base fix kept failing on what base
had already fixed (transcript-density: "Module not found health.ts" after #23333). The merge ref
(GitHub's refs/pull/N/merge, the default checkout of a pull_request event) is what lands.
"""

from __future__ import annotations

import contextlib
import functools
import importlib.util
import io
import json
import multiprocessing
import os
import pathlib
import re
import subprocess
import tempfile
import threading
import time
import unittest
from pathlib import Path

import sys

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
WORKFLOW = ROOT / ".github" / "workflows" / "gallery-health.yml"


@functools.lru_cache(maxsize=16)
def _workflow_doc(path: Path = WORKFLOW) -> dict:
    return _safe_load_yaml(path.read_text(encoding="utf-8"))


def steps() -> list[dict]:
    workflow = _workflow_doc()
    return workflow["jobs"]["health"]["steps"]


def step(name: str) -> dict:
    found = [entry for entry in steps() if entry.get("name") == name]
    if not found:
        raise AssertionError(f"gallery-health.yml has no step named {name!r}")
    return found[0]


def plan_step(name: str) -> dict:
    workflow = _workflow_doc()
    found = [entry for entry in workflow["jobs"]["plan"]["steps"] if entry.get("name") == name]
    if not found:
        raise AssertionError(f"gallery-health.yml's plan job has no step named {name!r}")
    return found[0]


# The bundler's resolution of an extension-less specifier (scripts/cmux-next/web-bundle-key.py FILE_SUFFIXES and
# INDEX_FILES): `from "../../../../web/services/upstreamError"` is web/services/upstreamError.ts. Matched as written,
# it named no file, so the first test below skipped it and the second asked for a path no checkout lists, while
# every gallery:build failed with "Could not resolve" (base red, 2026-11-29, cmux#62023).
IMPORT_SUFFIXES = ("", ".ts", ".tsx", ".js", ".jsx", ".mjs", ".json", "/index.ts", "/index.tsx", "/index.js")


def resolve_import(target: str) -> str:
    for suffix in IMPORT_SUFFIXES:
        if (ROOT / (target + suffix)).is_file():
            return target + suffix
    return target


class GalleryHealthMergeRef(unittest.TestCase):
    def test_a_pull_request_renders_its_merge_with_base(self) -> None:
        checkout = step("Checkout")
        ref = str((checkout.get("with") or {}).get("ref", ""))
        self.assertNotIn("pull_request.head.sha", ref, "check out the merge ref, not the pull request head")

    def test_the_merge_ref_is_confirmed_on_the_pull_request_head(self) -> None:
        resolve = step("Resolve the head and the merge")
        self.assertIn("github.event.pull_request.head.sha", str(resolve.get("env")))
        self.assertIn("HEAD^2", resolve["run"])

    def test_the_touched_entries_are_the_pull_requests_own_change(self) -> None:
        # The merge's first parent is the base it was merged with: diffing against it is the pull
        # request's change, never base commits the branch has not merged yet.
        run = plan_step("Choose the entries to render")["run"]
        self.assertIn('git diff --name-only HEAD^1 HEAD', run)
        self.assertNotIn("git merge-base", run)

    def test_the_upload_carries_only_the_screenshots_a_reader_needs(self) -> None:
        # cmuxterm-hq#9131: the upload carried a screenshot of every passing state, ~190 MB a shard on a
        # full render, and nothing read them. upload-set.ts drops them first (upload-set.test.ts holds what
        # it keeps); it runs after the base replay has read health.json, on the folder the upload takes.
        names = [entry.get("name") for entry in steps()]
        trim = step("Keep only the screenshots a reader needs")
        upload = step("Upload the health run")
        self.assertLess(names.index("Judge the red states against the base"), names.index(trim["name"]))
        self.assertEqual(names.index(trim["name"]) + 1, names.index(upload["name"]))
        self.assertIn("always()", trim["if"])
        self.assertIn('upload-set.ts --dir "$RUNNER_TEMP/health"', trim["run"])
        self.assertEqual(upload["with"]["path"], "${{ runner.temp }}/health")
        # More screenshots only on an explicit dispatch input, empty by default.
        inputs = triggers()["workflow_dispatch"]["inputs"]
        self.assertEqual(inputs["screenshots"]["default"], "")
        self.assertEqual(trim["env"]["KEEP"], "${{ inputs.screenshots }}")

    def test_reports_keep_the_pull_request_head(self) -> None:
        # The artifact names the head the pull request shows, beside the merge commit rendered.
        record = step("Record what was rendered")
        self.assertIn("steps.resolve.outputs.head_sha", str(record.get("env")))
        self.assertIn("health/source.json", record["run"])
        names = [entry.get("name") for entry in steps()]
        self.assertLess(names.index("Record what was rendered"), names.index("Upload the health run"))


class GalleryHealthBaseReds(unittest.TestCase):
    """A pull request's red state that is red the same way on its base warns instead of failing.

    Base reds are warnings, not failures (the rulebook). SHIP'd webview PRs sat held by health shards whose only
    reds were base entries (streaming-text#jump-during-stream, narrow#model-menu, model-picker#many-harnesses).
    """

    def test_the_render_goes_on_to_the_base_judgement(self) -> None:
        render = step("Render the gallery and judge it")
        self.assertEqual(render.get("id"), "render")
        self.assertIs(render.get("continue-on-error"), True)
        judge = step("Judge the red states against the base")
        self.assertIn("steps.render.outcome == 'failure'", judge["if"])
        self.assertIn("!cancelled()", judge["if"])
        names = [entry.get("name") for entry in steps()]
        # Only the base gallery's download sits between them, and it runs only when the render failed too.
        self.assertEqual(names[names.index("Render the gallery and judge it") + 1:names.index("Judge the red states against the base")],
                         ["Fetch the base gallery"])
        self.assertLess(names.index("Judge the red states against the base"), names.index("Upload the health run"))

    def test_the_base_is_the_merges_first_parent_rendered_by_the_same_checker(self) -> None:
        judge = step("Judge the red states against the base")
        self.assertIn("steps.resolve.outputs.base_sha", str(judge.get("env")))
        run = judge["run"]
        self.assertIn("git restore --source=\"$BASE_SHA\"", run)
        self.assertIn("':(exclude)scripts/gallery-matrix'", run)
        self.assertIn('--entries "$entries"', run)
        self.assertIn("bun health.ts", run)

    def test_the_base_replays_only_the_red_states_within_a_budget(self) -> None:
        # Whole entries (matched by prefix) re-rendered 1,308 cases for ~40 red states and the job was cancelled
        # at its timeout with no verdict.
        judge = step("Judge the red states against the base")
        run = judge["run"]
        self.assertIn("gallery --head \"$head\" --states", run)
        self.assertIn('"$RUNNER_TEMP/base-entries.json" > "$RUNNER_TEMP/base-manifest.json"', run)
        self.assertLess(run.index("base-manifest.json"), run.index("bun health.ts"))
        self.assertIn('--manifest "$RUNNER_TEMP/base-manifest.json"', run)
        workflow = _workflow_doc()
        self.assertLess(int(judge["timeout-minutes"]), int(workflow["jobs"]["health"]["timeout-minutes"]))

    def test_a_shared_slot_render_gets_its_verdict_before_the_job_ends(self) -> None:
        # Batch run 46515698998: 7 of 10 red shards on shared pool hosts (2 CPUs each) were cut at a 20-minute
        # render step after ~4 min of build and ~16 of render, with no health.json and so no verdict.
        render = step("Render the gallery and judge it")
        judge = step("Judge the red states against the base")
        workflow = _workflow_doc()
        self.assertGreaterEqual(int(render["timeout-minutes"]), 30)
        self.assertLess(int(render["timeout-minutes"]) + int(judge["timeout-minutes"]),
                        int(workflow["jobs"]["health"]["timeout-minutes"]))

    def test_the_shard_count_matches_the_matrix(self) -> None:
        # The plan job sizes the matrix; health.ts splits the cases over exactly the shards that started.
        workflow = _workflow_doc()
        self.assertEqual(workflow["jobs"]["health"]["strategy"]["matrix"]["shard"],
                         "${{ fromJSON(needs.plan.outputs.shards) }}")
        render = step("Render the gallery and judge it")
        # The full split from the plan: a push's full render starts only a slice of it.
        self.assertEqual(render["env"]["SHARDS"], "${{ needs.plan.outputs.split || strategy.job-total }}")
        self.assertIn('--shard-count "$SHARDS" --shard-index "$SHARD"', render["run"])

    def test_every_health_run_may_render(self) -> None:
        # health.ts refuses to render without CMUX_GALLERY_IN_VM=1 and writes no verdict; the base replay
        # first ran without it, so no base result ever existed and every red failed (review of #27100).
        workflow = workflow_jobs.document(WORKFLOW)
        job = workflow["jobs"]["health"]
        runs = [entry for entry in job["steps"] if "bun health.ts" in str(entry.get("run", ""))]
        self.assertEqual(len(runs), 2)
        for entry in runs:
            env = workflow_jobs.effective_env(workflow, job, entry)
            self.assertEqual(str(env.get("CMUX_GALLERY_IN_VM")), "1", entry.get("name"))

    def test_a_base_replay_with_no_verdict_fails_loudly(self) -> None:
        run = step("Judge the red states against the base")["run"]
        replay = run[run.index("bun health.ts"):]
        self.assertNotIn("|| true", replay.split("\n", 2)[0] + replay.split("\n", 2)[1])
        self.assertIn('[ ! -s "$RUNNER_TEMP/health/base/$pass/health.json" ]', run)
        self.assertLess(run.index('[ ! -s "$RUNNER_TEMP/health/base/$pass/health.json" ]'), run.index('"${bases[@]}"'))

    def test_a_state_red_in_any_base_render_is_the_bases(self) -> None:
        # The head holds a state red only when every retry shows it; the base must not need that too, or a state
        # that flakes on the base is the pull request's own (pages.home-channels#emoji-return, run 41393541781).
        run = step("Judge the red states against the base")["run"]
        self.assertIn("for pass in 1 2", run)
        self.assertIn("--retries 0", run)

    def test_the_base_builds_only_the_red_entries(self) -> None:
        # The whole gallery (3,224 modules) took ~80 s of every judged shard to replay a handful of states
        # (2026-11-11); galleryEntrySubset builds only CMUX_GALLERY_ENTRIES.
        run = step("Judge the red states against the base")["run"]
        build = next(line for line in run.splitlines() if "bun run gallery:build" in line)
        self.assertIn('CMUX_GALLERY_ENTRIES="$entries"', build)
        self.assertLess(run.index("entries=$(python3"), run.index(build))
        config = (ROOT / "webviews/vite.config.gallery.ts").read_text(encoding="utf-8")
        self.assertIn("galleryEntrySubset()", config)

    def test_the_base_gallery_is_built_once_a_run_for_the_shards_to_fetch(self) -> None:
        # Each judged shard built the whole base gallery itself (~55-85 s, 2026-11-11), and 54 of 72 pull request
        # runs judged all 16 shards. One job builds it while the shards render the head.
        workflow = _workflow_doc()
        job = workflow["jobs"]["base-gallery"]
        self.assertIn("github.event_name == 'pull_request'", job["if"])
        self.assertIn("head.repo.full_name == github.repository", job["if"])
        # It runs beside the shards, not before them: it waits for no job, so it never delays a shard.
        self.assertIsNone(job.get("needs"), "it runs beside the shards, not before them")
        self.assertEqual(workflow["jobs"]["health"]["needs"], "plan", "the shards wait only for their plan")
        runs_on = "\n".join(workflow_jobs.runs_on_cells(job) or ["<unresolved matrix>"])
        self.assertTrue(runs_on.endswith("'cmux-linux' }}"), runs_on)
        self.assertNotIn("blacksmith", runs_on)
        # It checks out what the shards check out, and restores the base by the judge step's own command.
        self.assertEqual(job["steps"][0]["with"], step("Checkout")["with"])
        build = next(entry for entry in job["steps"] if entry.get("name") == "Build the base gallery")["run"]
        restore = next(line.strip() for line in build.splitlines() if line.strip().startswith("git restore"))
        judge = step("Judge the red states against the base")["run"]
        self.assertIn(restore.replace('"$base"', '"$BASE_SHA"'), judge)
        self.assertIn("base=$(git rev-parse HEAD^1)", build)
        self.assertIn('> "$RUNNER_TEMP/base-gallery/base-sha.txt"', build)
        upload = next(entry for entry in job["steps"] if entry.get("name") == "Upload the base gallery")
        fetch = step("Fetch the base gallery")
        self.assertEqual(upload["with"]["name"], fetch["with"]["name"])
        # A whole-workflow rerun uploads the same name again under the same run (review F1 of #41429).
        self.assertIs(upload["with"].get("overwrite"), True)
        self.assertEqual(fetch["with"]["path"], "${{ runner.temp }}/base-gallery")
        self.assertIs(fetch.get("continue-on-error"), True)
        self.assertIn("steps.render.outcome == 'failure'", fetch["if"])
        names = [entry.get("name") for entry in steps()]
        self.assertEqual(names.index("Fetch the base gallery") + 1, names.index("Judge the red states against the base"))

    def test_a_shard_uses_the_fetched_gallery_only_for_its_own_base(self) -> None:
        judge = step("Judge the red states against the base")["run"]
        check = judge.index('"$(cat "$RUNNER_TEMP/base-gallery/base-sha.txt" 2>/dev/null)" = "$BASE_SHA"')
        build = judge.index("bun run gallery:build")
        self.assertLess(check, build)
        self.assertLess(check, judge.index('rm -rf "$RUNNER_TEMP/base-gallery"'))
        # Run the branch: a gallery for another base (a moved merge ref) is not used.
        with tempfile.TemporaryDirectory(prefix="gallery-base-") as tmp:
            block = judge[judge.index('if [ "$(cat'):judge.index("\nfi\n", check) + len("\nfi\n")]
            gallery = Path(tmp) / "base-gallery"
            for stamped, built in (("a" * 40, False), ("b" * 40, True)):
                gallery.mkdir(exist_ok=True)
                (gallery / "base-sha.txt").write_text(stamped + "\n")
                env = {**os.environ, "RUNNER_TEMP": tmp, "BASE_SHA": "a" * 40, "entries": "x",
                       "PATH": f"{tmp}/bin:{os.environ['PATH']}"}
                (Path(tmp) / "bin").mkdir(exist_ok=True)
                (Path(tmp) / "bin/bun").write_text("#!/bin/sh\necho BUILT\n")
                (Path(tmp) / "bin/bun").chmod(0o755)
                out = subprocess.run(["bash", "-euc", block], env=env, capture_output=True, text=True, check=True).stdout
                self.assertEqual("BUILT" in out, built, out)

    def test_the_two_base_renders_run_side_by_side_each_one_case_at_a_time(self) -> None:
        # One after the other they were ~55 s each for ten red cases, most of it waiting out a play's timeout.
        run = step("Judge the red states against the base")["run"]
        replay = run[run.index("for pass in 1 2"):]
        self.assertIn("--concurrency 1", replay)
        self.assertIn(") &", replay)
        self.assertLess(replay.index(") &"), replay.index("\nwait\n"))
        # Both verdicts are read only after both renders ended.
        self.assertLess(replay.index("\nwait\n"), replay.index('[ ! -s "$RUNNER_TEMP/health/base/$pass/health.json" ]'))

    def test_one_classifier_judges_it_and_fails_closed(self) -> None:
        run = step("Judge the red states against the base")["run"]
        self.assertIn("scripts/ci/test_reds.py", run)
        self.assertIn("gallery --head", run)
        self.assertIn("--annotate", run)
        # The classifier is copied before the base replaces it in the checkout.
        self.assertLess(run.index("cp scripts/ci/test_reds.py"), run.index("git restore"))
        # Only a run with no base (the nightly dispatch, a new tip) fails on every red; a failed render
        # with no red state is a tool failure.
        self.assertIn('if [ -z "$BASE_SHA" ]; then', run)
        self.assertNotIn("!= pull_request", run)
        self.assertIn('[ "$rc" = 2 ]', run)
        self.assertTrue(run.rstrip().endswith('exit "$rc"'))


class GalleryHealthPushBase(unittest.TestCase):
    """A push to feat-cmux-next is judged against the tip it replaced, so a red names the push that
    caused it. With no base, every red failed every push (8 of 8 shards on 6 of 8 pushes, 2026-11-10)
    and a red one push introduced could not be told from one already there."""

    def resolve(self, event: str, before: str, batch_base: str = "") -> dict[str, str]:
        run = step("Resolve the head and the merge")["run"]
        with tempfile.TemporaryDirectory() as tmp:
            git = ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t"]
            subprocess.run(["git", "init", "-q", tmp], check=True)
            shas = []
            for n in range(2):
                subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", str(n)], check=True)
                shas.append(subprocess.run([*git, "rev-parse", "HEAD"], check=True, capture_output=True,
                                           text=True).stdout.strip())
            out = Path(tmp) / "out"
            env = {**os.environ, "EVENT": event, "PR_HEAD": "", "GITHUB_OUTPUT": str(out),
                   "BEFORE": shas[0] if before == "previous" else before,
                   "BATCH_BASE": shas[0] if batch_base == "previous" else batch_base}
            subprocess.run(["bash", "-c", run], cwd=tmp, env=env, check=True, capture_output=True)
            values = dict(line.split("=", 1) for line in out.read_text().splitlines())
            return {**values, "previous": shas[0], "tip": shas[1]}

    def test_a_push_compares_with_the_tip_it_replaced(self) -> None:
        self.assertIn("github.event.before", str(step("Resolve the head and the merge").get("env")))
        values = self.resolve("push", "previous")
        self.assertEqual(values["base_sha"], values["previous"])
        self.assertEqual(values["head_sha"], values["tip"])

    def test_a_batch_is_judged_against_the_base_its_caller_names(self) -> None:
        """The post-merge batch passes the last judged batch's head (a probe: its known-good commit): a state
        red there too is a standing red, so only a red new since then fails. With no base (the nightly
        dispatch) every red still fails."""
        env = step("Resolve the head and the merge")["env"]
        self.assertEqual(env["BATCH_BASE"], "${{ inputs.sha != '' && inputs.base || '' }}")
        values = self.resolve("workflow_dispatch", "", batch_base="previous")
        self.assertEqual((values["base_sha"], values["head_sha"]), (values["previous"], values["tip"]))
        self.assertEqual(self.resolve("workflow_dispatch", "")["base_sha"], "")
        post_merge = _safe_load_yaml((WORKFLOW.parent / "cmux-next-post-merge.yml").read_text(encoding="utf-8"))
        self.assertEqual(post_merge["jobs"]["gallery-health"]["with"]["base"], "${{ needs.plan.outputs.base }}")
        self.assertEqual(post_merge["jobs"]["plan"]["outputs"]["base"], "${{ steps.plan.outputs.base }}")
        judge = step("Judge the red states against the base")["run"]
        self.assertIn("jq -r '.shared[]'", judge)
        self.assertIn("Standing reds", judge)

    def test_a_push_fetches_the_history_its_before_is_in(self) -> None:
        """A push compares with `before`, which may be any depth back, so it fetches full history. GitHub's
        `cond && a || b` gives b whenever a is falsy, and 0 is falsy: `push && 0 || 2` fetched depth 2 on
        every push, and a multi-commit push lost its base (review of cmux#40994)."""
        depth = str(step("Checkout")["with"]["fetch-depth"])
        match = re.fullmatch(r"\$\{\{ github\.event_name == 'push' && (\S+) \|\| (\S+) \}\}", depth)
        self.assertIsNotNone(match, depth)
        when_push, otherwise = match.group(1), match.group(2)
        self.assertNotIn(when_push, {"0", "false", "''", "null"}, "a falsy value here makes `||` take the right side")
        self.assertEqual(int(when_push.strip("'")), 0)
        self.assertEqual(int(otherwise.strip("'")), 2)

    def test_a_new_tip_or_the_nightly_has_no_base(self) -> None:
        self.assertEqual(self.resolve("push", "0" * 40)["base_sha"], "")
        self.assertEqual(self.resolve("workflow_dispatch", "")["base_sha"], "")


class GalleryHealthBrowserConsistency(unittest.TestCase):
    def test_gallery_head_and_base_receive_the_same_resolved_browser(self):
        workflow = _workflow_doc()
        steps = workflow["jobs"]["health"]["steps"]
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            for folder in ("webviews", "scripts/ci", "scripts/gallery-matrix", "bin"):
                (work / folder).mkdir(parents=True)
            browser = str(work / "resolved chrome-headless-shell")
            env_file, launches = work / "env", work / "launches"
            env_file.touch()
            stubs = {
                "scripts/ci/ensure-system-chrome.sh":
                    '#!/bin/sh\nprintf "CMUX_CHROME_HEADLESS_SHELL=%s\\n" "$TEST_BROWSER" >> "$GITHUB_ENV"\n',
                "scripts/ci/pin-browser-test-font.sh": "#!/bin/sh\nexit 0\n",
                "bin/git": '#!/bin/sh\nprintf "%s\\n" "$GITHUB_WORKSPACE"\n',
                "bin/bun": '#!/bin/sh\nif [ "$1" = health.ts ]; then\n'
                    '  printf "%s\\n" "${CMUX_CHROME_HEADLESS_SHELL:-chrome}" >> "$TEST_LAUNCHES"\nfi\n',
            }
            for name, contents in stubs.items():
                script = work / name
                script.write_text(contents)
                script.chmod(0o755)
            env = git_fixture_env.fixture_env({
                "PATH": str(work / "bin") + os.pathsep + os.defpath,
                "GITHUB_WORKSPACE": str(work), "GITHUB_ENV": str(env_file),
                "RUNNER_TEMP": str(work), "TEST_BROWSER": browser, "TEST_LAUNCHES": str(launches),
                "ALL": "true", "IDS": "", "SHARD": "0", "SHARDS": "1", "pass": "1",
            })
            render = next(entry for entry in steps if entry.get("id") == "render")
            for entry in steps:
                script = entry.get("run", "")
                if "ensure-system-chrome.sh" not in script and "bun health.ts" not in script:
                    continue
                if "ensure-system-chrome.sh" in script:
                    self.assertEqual(entry.get("if"), render.get("if"))
                if "git restore" in script:
                    # Only execute the base browser invocation; classification and rebuilding
                    # do not select the executable. Keep its real command and arguments.
                    script = re.search(r"(?m)^[ \t]*bun health\.ts(?:[^\n]*\\\n)*[^\n]*", script).group()
                subprocess.run(["bash", "-euc", script], cwd=work / entry.get("working-directory", "."), env=env,
                               check=True, capture_output=True, text=True)
                # Actions imports GITHUB_ENV between steps, never into the writer's shell.
                env.update(line.split("=", 1) for line in env_file.read_text().splitlines())
            self.assertEqual(launches.read_text().splitlines(), [browser, browser])


def triggers() -> dict:
    workflow = _workflow_doc()
    return workflow.get("on", workflow.get(True))


BATCH_MANIFEST = ROOT / ".github" / "post-merge-batch.json"


def routed_paths() -> list[str]:
    """What starts a render: the gallery-health suite's paths in the post-merge batch manifest (the workflow has
    no push or pull_request trigger since 2026-11-21)."""
    return json.loads(BATCH_MANIFEST.read_text(encoding="utf-8"))["suites"]["gallery-health"]["paths"]


_spec = importlib.util.spec_from_file_location("gallery_unplaced", ROOT / "scripts/gallery-matrix/unplaced.py")
unplaced_tool = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(unplaced_tool)
triggered = unplaced_tool.routed


@functools.lru_cache(maxsize=32)
def tracked(*paths: str) -> tuple[str, ...]:
    return tuple(subprocess.run(["git", "-C", str(ROOT), "ls-files", "--", *paths], check=True,
                                capture_output=True, text=True).stdout.split())


# The scripts a gallery render runs: the build's entry points, the scripts build-agent-pane-web.sh runs, and
# the checker. What they reach through relative imports, and the files beside them they name in a string
# (broken-allowlist.json), is what a render reads from those folders; the workflow lists those files by name.
RENDER_SCRIPTS = (
    "webviews/vite.config.ts",
    "webviews/vite.config.gallery.ts",
    "webviews/scripts/pages/gen-strings.mjs",
    "webviews/scripts/pages/split-strings.mjs",
    "webviews/scripts/agent-pane/bundle.mjs",
    "webviews/scripts/agent-pane/tailwind-css.mjs",
    "webviews/scripts/gallery/manifest.ts",
    "webviews/scripts/gallery/touched.ts",
    "scripts/gallery-matrix/health.ts",
    "scripts/gallery-matrix/unplaced.py",
    "scripts/gallery-matrix/upload-set.ts",
)
_RELATIVE = re.compile(r"""(?:\bfrom\s*|\bimport\s*\(?\s*|\bnew\s+URL\(\s*)["'](\.{1,2}/[^"'?$]+)""")
_SIBLING = re.compile(r"""["']([\w.-]+\.(?:json|py|ts|mjs))["']""")


@functools.lru_cache(maxsize=1)
def render_script_closure() -> frozenset[str]:
    """Repo paths reachable from RENDER_SCRIPTS: relative imports, and a sibling file named in a string."""
    files = set(tracked("webviews", "scripts/gallery-matrix", "config/vite-plus"))
    seen: set[str] = set()
    queue = list(RENDER_SCRIPTS)
    while queue:
        name = queue.pop()
        if name in seen or name not in files:
            continue
        seen.add(name)
        text = (ROOT / name).read_text(encoding="utf-8", errors="replace")
        folder = os.path.dirname(name)
        targets = [os.path.normpath(os.path.join(folder, spec)) for spec in _RELATIVE.findall(text)]
        targets += [os.path.join(folder, sibling) for sibling in _SIBLING.findall(text)]
        for target in targets:
            for candidate in (target, *(target + ext for ext in (".ts", ".tsx", ".mjs", ".js")),
                              re.sub(r"\.js$", ".ts", target)):
                if candidate in files:
                    queue.append(candidate)
                    break
    return frozenset(seen)


class GalleryHealthPathRouting(unittest.TestCase):
    """A pull request runs gallery health only when a path the gallery render reads changes.

    2026-11-05 CI audit (cmuxterm-hq plans/ci/baggage-2026-11-05.md): ~403,000 runner-minutes in 14 days, the
    most expensive check on the base. Leo, 2026-11-05: "we're kind of pushing a lot of frontiers here. We are at
    the same time, like doing a lot of goofy stuff and, like, keeping around a lot of baggage."
    """

    def test_it_renders_in_the_post_merge_batch_and_dispatches_not_pull_requests(self) -> None:
        # 2026-11-21 CI time map: ~75,000 runner-minutes a day, 89% on pull requests at a 3% miss rate
        # (cmuxterm-hq#16094), so the render runs after the merge, on the base: in the post-merge batch, not
        # on each push. Putting `pull_request:` back with the batch suite's paths is the revert; the path tests
        # below read that list.
        on = triggers()
        self.assertNotIn("pull_request", on)
        self.assertNotIn("push", on)
        self.assertEqual(set(on["workflow_call"]["inputs"]), {"sha", "only", "job", "base", "states"})
        self.assertIn("workflow_dispatch", on)
        self.assertEqual(json.loads(BATCH_MANIFEST.read_text(encoding="utf-8"))["suites"]["gallery-health"]["workflow"],
                         "gallery-health.yml")

    def test_what_the_render_reads_triggers_it(self) -> None:
        paths = routed_paths()
        for path in (
            "webviews/src/agent-session/acpmux/conversation/conversation.css",
            "webviews/src/gallery/frame/main.ts",
            "webviews/dev-server/galleryHost.ts",
            "webviews/scripts/gallery/touched.ts",
            "webviews/scripts/agent-pane/bundle.mjs",
            "webviews/scripts/pages/gen-strings.mjs",
            "webviews/vite.config.gallery.ts",
            "webviews/bun.lock",
            "scripts/gallery-matrix/bun.lock",
            "scripts/gallery-matrix/health.ts",
            "scripts/ci/test_reds.py",
            ".github/workflows/gallery-health.yml",
            "Resources/ghostty/themes/Token Dark",
            "webviews/src/gallery/fixtures/markdown-showcase.md",
            "scripts/gallery-matrix/broken-allowlist.json",
            "scripts/gallery-matrix/geometry-collector.ts",
        ):
            self.assertTrue(triggered(path, paths), path)

    def test_what_the_render_never_reads_does_not_trigger_it(self) -> None:
        paths = routed_paths()
        for path in (
            "webviews/src/agent-session/acpmux/conversation/scrollAnchor.test.ts",
            "webviews/test/transcript-cohesion.browser.test.ts",
            "webviews/bench/hover-sweep.ts",
            "webviews/scripts/check-design-tokens.ts",
            "webviews/README.md",
            "bun.lock",
            "Packages/macOS/CmuxNext/Sources/CmuxNextApp/AppDelegate.swift",
            # The matrix's other tools, benches, capture tools and docs: no render reads them.
            "scripts/gallery-matrix/README.md",
            "scripts/gallery-matrix/geometry-audit.ts",
            "scripts/gallery-matrix/health.test.ts",
            "webviews/scripts/agent-pane/hidden-idle-bench.ts",
            "webviews/scripts/agent-pane/chat-load/reopen.sh",
            "webviews/scripts/gallery/capture-window-chrome.ts",
            "webviews/scripts/pages/layout-check.mjs",
            "webviews/src/ui/README.md",
            "webviews/src/gallery/ENTRIES.md",
        ):
            self.assertFalse(triggered(path, paths), path)

    def test_every_broad_touched_path_triggers_it(self) -> None:
        # touched.ts's EVERYTHING list re-renders every entry; each of its files must start the workflow. The
        # repository's root bun.lock is the exception: neither install here (webviews/, scripts/gallery-matrix/)
        # reads it.
        source = (ROOT / "webviews/scripts/gallery/touched.ts").read_text(encoding="utf-8")
        block = source[source.index("const EVERYTHING"):source.index("];", source.index("const EVERYTHING"))]
        broad = [re.compile(body) for body in re.findall(r"^\s*/(.+)/,\s*$", block, re.M)]
        self.assertGreater(len(broad), 5)
        paths = routed_paths()
        files = [path for path in tracked(".") if any(pattern.search(path) for pattern in broad)]
        # A unit test beside the gallery (`*.test.ts`) is never bundled, so it renders nothing either.
        # A matrix tool or a gallery script no render runs (geometry-audit.ts, capture-window-chrome.ts) and a doc
        # (ENTRIES.md) change no render either: of those folders, only what the render scripts reach must trigger.
        reached = render_script_closure()
        missed = [path for path in files
                  if path != "bun.lock" and not re.search(r"\.test\.tsx?$", path) and not path.endswith(".md")
                  and (path in reached or not path.startswith(("scripts/gallery-matrix/", "webviews/scripts/gallery/")))
                  and not triggered(path, paths)]
        self.assertEqual(missed, [])

    def test_every_script_a_render_runs_triggers_it(self) -> None:
        # The scripts folders are routed file by file; a module the build or the checker starts importing must
        # join the list, or a change to it would skip the check.
        paths = routed_paths()
        reached = render_script_closure()
        self.assertGreater(len(reached), 20)
        self.assertIn("scripts/gallery-matrix/shift-baseline.json", reached)
        self.assertIn("webviews/scripts/pages/gen-feature-tips.mjs", reached)
        self.assertEqual(sorted(path for path in reached if not triggered(path, paths)), [])

    def test_every_routed_script_is_one_a_render_runs(self) -> None:
        # The other way round: a file listed by name under the scripts folders is one a render reaches, so the
        # list keeps no file nothing reads.
        paths = routed_paths()
        reached = render_script_closure()
        folders = ("scripts/gallery-matrix/", "webviews/scripts/agent-pane/", "webviews/scripts/pages/",
                   "webviews/scripts/gallery/", "webviews/scripts/lint/")
        listed = [path for path in paths if path.startswith(folders) and not path.endswith("/bun.lock")]
        self.assertTrue(listed)
        self.assertEqual(sorted(path for path in listed if path not in reached), [])

    def test_a_markdown_file_a_gallery_source_imports_triggers_it(self) -> None:
        # webviews/src Markdown is routed only under src/gallery/fixtures/; a page that imports one from
        # elsewhere (`?raw`) must still start the check.
        paths = routed_paths()
        pattern = re.compile(r"""["'](\.{1,2}/[^"'?]+\.md)(?:\?raw)?["']""")
        missed = set()
        for name in tracked("webviews/src"):
            if not re.search(r"\.(ts|tsx|js|mjs|css)$", name) or re.search(r"\.test\.tsx?$", name):
                continue
            text = (ROOT / name).read_text(encoding="utf-8", errors="replace")
            for match in pattern.finditer(text):
                target = os.path.normpath(os.path.join(os.path.dirname(name), match.group(1)))
                if (ROOT / target).is_file() and not triggered(target, paths):
                    missed.add(f"{target} (from {name})")
        self.assertEqual(sorted(missed), [])

    def test_every_file_the_gallery_imports_from_outside_webviews_triggers_it(self) -> None:
        # A gallery file, a component or a stylesheet that imports a fixture, a schema or a font from outside
        # webviews/: that file changes what renders, so it must start the workflow.
        paths = routed_paths()
        pattern = re.compile(r"""(?:\bfrom\s*|\bimport\s*\(?\s*|@import\s+(?:url\()?|new URL\(\s*)["'](\.{1,2}/[^"'?]+)""")
        missed = set()
        for name in tracked("webviews/src", "webviews/dev-server", "webviews/scripts/gallery",
                            "webviews/scripts/agent-pane", "webviews/scripts/pages"):
            if not re.search(r"\.(ts|tsx|js|mjs|css)$", name) or re.search(r"\.test\.tsx?$", name):
                continue
            # A script no render runs (a bench, a capture tool) is not routed, and neither is what it imports.
            if not triggered(name, paths):
                continue
            text = (ROOT / name).read_text(encoding="utf-8", errors="replace")
            if "../" not in text:
                continue
            # `import type`/`export type` is erased by the bundler: no render reads it.
            if "type" in text:
                text = re.sub(r"""^\s*(?:import|export)\s+type\b[^;"']*?\bfrom\s+["'][^"']+["']""", "", text, flags=re.MULTILINE)
            for match in pattern.finditer(text):
                target = resolve_import(os.path.normpath(os.path.join(os.path.dirname(name), match.group(1))))
                # Inside webviews/, only a test helper a gallery stage imports (test/latency/mock-host.ts) sits
                # outside the routed folders.
                if target.startswith("webviews/") and not target.startswith("webviews/test/"):
                    continue
                if (ROOT / target).is_file() and not triggered(target, paths):
                    missed.add(f"{target} (from {name})")
        self.assertEqual(sorted(missed), [])

    def test_the_string_catalogs_the_gallery_build_reads_trigger_it(self) -> None:
        # gallery:build runs gen-strings.mjs, which reads these catalogs into the pages' strings.
        paths = routed_paths()
        source = (ROOT / "webviews/scripts/pages/gen-strings.mjs").read_text(encoding="utf-8")
        sources = re.search(r'const sources = "([^"]+)"', source).group(1)
        files = {f.replace("${sources}", sources) for f in re.findall(r'file: [`"]([^`"]+)[`"]', source)}
        files |= set(re.findall(r'inputs: \["([^"]+)"', source))
        self.assertGreater(len(files), 10)
        self.assertEqual(sorted(f for f in files if not triggered(f, paths)), [])

    def test_the_design_scale_and_feature_tips_the_build_writes_trigger_it(self) -> None:
        # gen-strings.mjs (gallery:build) also writes the design scale (gen-design-scale.mjs) and the feature
        # tips (gen-feature-tips.mjs); their sources must start the workflow.
        paths = routed_paths()
        scale = (ROOT / "webviews/scripts/pages/gen-design-scale.mjs").read_text(encoding="utf-8")
        sources = re.findall(r'_?SOURCE = "([^"]+)"', scale)
        self.assertGreaterEqual(len(sources), 3)
        tips = [path for path in tracked("release-notes/next/highlights")][:1]
        for path in [*sources, *tips]:
            self.assertTrue(triggered(path, paths), path)

    def test_the_tool_reads_the_same_paths_yaml_does(self) -> None:
        self.assertEqual(unplaced_tool.routed_paths(str(WORKFLOW)), routed_paths())

    def test_a_global_input_no_entry_imports_renders_every_entry(self) -> None:
        # A theme, a font or a string catalog is global to every page: touched.ts names no entry for it, and
        # rendering nothing would pass with no verdict (review of #36741).
        paths = routed_paths()
        touched = {"all": False, "entries": ["a"], "reasons": {"a": [
            "Packages/Shared/CmuxAgentQuestion/Sources/CmuxAgentQuestion/Fixtures/cancelled.json"]}}
        for path in ("Resources/ghostty/themes/Token Dark", "webviews/bun.lock", "scripts/ci/test_reds.py",
                     "scripts/ci/pin-browser-test-font.sh",
                     "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings"):
            self.assertEqual(unplaced_tool.unplaced(paths, [path], touched), [path])
        # An imported fixture renders only the entries that import it; an unreached webviews/src file and an
        # unrouted file render nothing.
        for path in ("Packages/Shared/CmuxAgentQuestion/Sources/CmuxAgentQuestion/Fixtures/cancelled.json",
                     "webviews/src/unused/Thing.tsx", "Packages/macOS/CmuxNext/Sources/CmuxNextApp/AppDelegate.swift"):
            self.assertEqual(unplaced_tool.unplaced(paths, [path], touched), [], path)
        run = plan_step("Choose the entries to render")["run"]
        self.assertIn("scripts/gallery-matrix/unplaced.py ../.github/workflows/gallery-health.yml", run)

    def test_an_untraced_webviews_asset_or_string_catalog_renders_every_entry(self) -> None:
        # A string catalog gen-strings.mjs compiles and an asset no import traces reach no entry, but they
        # change what pages show, so they render every entry; a placed asset renders only its entries.
        paths = routed_paths()
        placed = "webviews/src/agent-session/acpmux/art/Placed.png"
        touched = {"all": False, "entries": ["a"], "reasons": {"a": [placed]}}
        for path in ("webviews/src/agent-session/acpmux/Localizable.xcstrings",
                     "webviews/src/pages/import-history/Localizable.xcstrings",
                     "webviews/src/agent-session/acpmux/art/Untraced.png"):
            self.assertEqual(unplaced_tool.unplaced(paths, [path], touched), [path])
        self.assertEqual(unplaced_tool.unplaced(paths, [placed], touched), [])

    def test_a_catalog_touched_ts_routed_through_its_table_is_placed(self) -> None:
        # touched.ts routes a catalog gen-strings.mjs lists, and a What's New highlight, through the table built
        # from it (cmux#49853): exact, so it renders the entries that import that table and none when no entry
        # does, never every entry (a Settings catalog edit rendered all ~13,000 cases).
        paths = routed_paths()
        catalog = "Packages/macOS/CmuxNext/Sources/CmuxNextSidebar/Resources/Localizable.xcstrings"
        highlight = "release-notes/next/highlights/prompt-rail-shows.md"
        touched = {"all": False, "entries": [], "reasons": {}, "derived": [catalog, highlight]}
        self.assertEqual(unplaced_tool.unplaced(paths, [catalog, highlight], touched), [])
        # A catalog touched.ts did not route still renders every entry.
        other = "Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings"
        self.assertEqual(unplaced_tool.unplaced(paths, [catalog, other], touched), [other])

    def test_a_dispatch_renders_every_entry(self) -> None:
        # The nightly full render of the base: a main-side dispatcher starts it on feat-cmux-next, since a
        # schedule on this branch never fires.
        self.assertIn("workflow_dispatch", triggers())
        run = plan_step("Choose the entries to render")["run"]
        branch = run[run.index('[ "$EVENT" = workflow_dispatch ]'):]
        branch = branch[:branch.index("elif", 1)]
        self.assertIn("echo .github/workflows/gallery-health.yml", branch)
        workflow = _workflow_doc()
        self.assertIn("github.event_name", workflow["concurrency"]["group"])
        # A post-merge batch run (inputs.sha set) takes the same full-render path, whatever event started the
        # batch (judged against inputs.base when the caller names one), and keys its concurrency on its own
        # commit, not the caller's tip.
        batch_event = "${{ inputs.sha != '' && 'workflow_dispatch' || github.event_name }}"
        self.assertEqual(plan_step("Choose the entries to render")["env"]["EVENT"], batch_event)
        self.assertEqual(step("Resolve the head and the merge")["env"]["EVENT"], batch_event)
        self.assertIn("inputs.sha || github.sha", workflow["concurrency"]["group"])


def sparse_patterns() -> list[str]:
    checkout = step("Checkout")["with"]
    return [line.strip() for line in str(checkout["sparse-checkout"]).splitlines() if line.strip()]


@functools.lru_cache(maxsize=16)
def _compiled_sparse(patterns: tuple[str, ...]) -> tuple[frozenset[str], tuple[str, ...], tuple[re.Pattern[str], ...]]:
    exact: set[str] = set()
    prefixes: list[str] = []
    regexes: list[re.Pattern[str]] = []
    for pattern in patterns:
        rel = pattern.lstrip("/")
        if rel.endswith("/"):
            prefixes.append(rel)
        elif "*" in rel:
            if rel.endswith("/**") and "*" not in rel[:-3]:
                prefixes.append(rel[:-2])
            else:
                regexes.append(unplaced_tool.glob_regex(rel))
        else:
            exact.add(rel)
    return frozenset(exact), tuple(prefixes), tuple(regexes)


def in_sparse(path: str, patterns: list[str] | tuple[str, ...]) -> bool:
    """Whether the job's allow-list checkout (non-cone: folders, files and `**` globs, no negation) has PATH."""
    exact, prefixes, regexes = _compiled_sparse(tuple(patterns))
    if path in exact or (prefixes and path.startswith(prefixes)):
        return True
    return any(rx.match(path) for rx in regexes)


class GalleryHealthTime(unittest.TestCase):
    """Leo, 2026-11-11: "what the heck is 30 minutes of 'gallery health'". Each shard's job is held to 10 minutes."""

    def test_the_checkout_has_every_path_a_render_reads(self) -> None:
        # The checkout takes only the folders a render reads (the full tree's blobs were ~60 s of every shard);
        # each routed path is what a render reads, so each routed file must be in it, and so must the job's tools.
        patterns = sparse_patterns()
        checkout = step("Checkout")["with"]
        self.assertIs(checkout["sparse-checkout-cone-mode"], False)
        self.assertEqual(str(checkout["filter"]), "blob:none")
        self.assertFalse(any(p.startswith("!") for p in patterns), "an allow-list: name what the job reads")
        routed = routed_paths()
        missing = [path for path in tracked() if triggered(path, routed) and not in_sparse(path, patterns)]
        self.assertEqual(missing, [], "add these to the Checkout step's sparse-checkout")
        for path in ("scripts/ci/api_call_log/env.sh", "scripts/ci/test_reds.py", "scripts/ci/ensure-system-chrome.sh",
                     ".github/actions/playwright-apt-cache/action.yml", ".github/workflows/gallery-health.yml",
                     "scripts/gallery-matrix/upload-set.ts", "webviews/package.json"):
            self.assertTrue(in_sparse(path, patterns), path)
        self.assertFalse(in_sparse("cmux-tui/Cargo.toml", patterns))

    def test_the_checkout_has_every_file_webviews_imports_from_outside_it(self) -> None:
        # Base red, 2026-11-22: Customize looks imported examples/gallery/gallery.json and globbed
        # examples/looks/*/cmux-setup.json, the checkout had no examples/, and every shard's gallery:build
        # failed with "Could not resolve". A relative import or glob that leaves webviews/ must be checked out.
        patterns = sparse_patterns()
        # A static import or re-export (not `import type`/`export type`, which the bundler erases), a dynamic
        # import, or an import.meta.glob.
        static = re.compile(r"""^\s*(?:import|export)(\s+type\b)?[^;"']*?\bfrom\s+["'](\.\.?/[^"']+)["']""",
                            re.MULTILINE)
        dynamic = re.compile(r"""(?:\bimport\s*\(\s*|import\.meta\.glob(?:<[^>]*>)?\(\s*)["'](\.\.?/[^"']+)["']""")
        missing: set[str] = set()
        outside_imports: set[str] = set()
        for source in tracked("webviews/src"):
            if not source.endswith((".ts", ".tsx")) or source.endswith((".test.ts", ".test.tsx")):
                continue
            text = (ROOT / source).read_text(encoding="utf-8")
            if "../" not in text:
                continue
            targets = [target for erased, target in static.findall(text) if not erased] + dynamic.findall(text)
            for target in targets:
                resolved = os.path.normpath(os.path.join(os.path.dirname(source), target))
                if resolved.startswith("webviews/") or resolved.startswith(".."):
                    continue
                if "*" in resolved:
                    files = [p for p in tracked(resolved.split("*")[0]) if unplaced_tool.glob_regex(resolved).match(p)]
                else:
                    files = [resolve_import(resolved)]
                missing.update(f"{source} -> {path}" for path in files if not in_sparse(path, patterns))
                outside_imports.update(files)
        self.assertEqual(sorted(missing), [], "add these to the Checkout step's sparse-checkout")
        self.assertFalse(in_sparse("Packages/macOS/CmuxNext/Sources/CmuxNextApp/AppDelegate.swift", patterns))

        # The advisory builds both sides of a PR with its own sparse list. The base gallery, the plan
        # (it builds the gallery to count the cases) and first-user journey also bundle these imports in
        # independent sparse checkouts: each needs every one (base red 2026-11-29: the plan lacked
        # web/services/upstreamError.ts and no shard rendered).
        for name, job in (("gallery-advisory.yml", "capture"), ("gallery-health.yml", "base-gallery"),
                          ("gallery-health.yml", "plan"), ("first-user-journey-web.yml", "journey")):
            with self.subTest(workflow=name, job=job):
                workflow = _workflow_doc(WORKFLOW.parent / name)
                checkout = next(s for s in workflow["jobs"][job]["steps"] if s.get("uses", "").startswith("actions/checkout@"))
                included = checkout["with"]["sparse-checkout"].splitlines()
                self.assertEqual(sorted(p for p in outside_imports if not in_sparse(p, included)), [])

    def test_a_shard_past_its_case_budget_fails_naming_the_shard_count(self) -> None:
        cap = step("Hold each shard within its time budget")
        self.assertEqual(cap["env"]["SHARDS"], "${{ needs.plan.outputs.split || strategy.job-total }}")
        # The first shard that started: a push's slice may not hold shard 0.
        self.assertIn("strategy.job-index == 0", cap["if"])
        self.assertIn("!cancelled()", cap["if"])
        names = [entry.get("name") for entry in steps()]
        # It counts before the base replay restores the base's webviews/ (review of #41296), goes on so the
        # render still gives its verdict, and a later step fails the job.
        self.assertLess(names.index("Hold each shard within its time budget"), names.index("Render the gallery and judge it"))
        self.assertIs(cap["continue-on-error"], True)
        fail = step("Fail past the case budget")
        self.assertIn("steps.cap.outcome == 'failure'", fail["if"])
        self.assertLess(names.index("Judge the red states against the base"), names.index("Fail past the case budget"))
        self.assertIn("exit 1", fail["run"])
        self.assertEqual(cap["env"]["CASES"], "${{ needs.plan.outputs.cases }}")
        def run(cases: int) -> subprocess.CompletedProcess:
            env = {**os.environ, "CASES": str(cases), "SHARDS": "16",
                   "MAX_CASES_PER_SHARD": cap["env"]["MAX_CASES_PER_SHARD"]}
            return subprocess.run(["bash", "-c", cap["run"]], env=env, capture_output=True, text=True)

        limit = 16 * int(cap["env"]["MAX_CASES_PER_SHARD"])
        self.assertEqual(run(limit).returncode, 0, run(limit).stdout + run(limit).stderr)
        over = run(limit + 1)
        self.assertEqual(over.returncode, 1, over.stdout + over.stderr)
        self.assertIn("::error", over.stdout)
        self.assertIn("to 17 shards", over.stdout)

    def test_the_matrix_is_sized_to_the_cases_the_run_renders(self) -> None:
        # 2026-11-22: sixteen shards started for every run, a one-entry push included, and a full render past
        # 16 x 800 cases failed shard 0 on every run. The plan gives ceil(cases / 800) shards, none for no cases.
        size = plan_step("Size the matrix to the cases")
        self.assertEqual(size["env"]["MAX_CASES_PER_SHARD"],
                         step("Hold each shard within its time budget")["env"]["MAX_CASES_PER_SHARD"])
        workflow = _workflow_doc()
        plan = workflow["jobs"]["plan"]
        self.assertEqual(plan["outputs"]["shards"], "${{ steps.size.outputs.shards }}")
        self.assertEqual(plan["outputs"]["split"], "${{ steps.size.outputs.split }}")
        self.assertIn("needs.plan.outputs.shards != '[]'", workflow["jobs"]["health"]["if"])
        # A fork's pull request gets no plan and so no shards, as before.
        self.assertIn("head.repo.full_name == github.repository", plan["if"])
        with tempfile.TemporaryDirectory(prefix="gallery-size-") as tmp:
            root = Path(tmp)
            (root / "webviews").mkdir()
            (root / "bin").mkdir()
            (root / "bin/bun").write_text(
                "#!/bin/sh\nwhile [ $# -gt 0 ]; do [ \"$1\" = --out ] && { python3 -c \"import json,sys; "
                "json.dump([{}]*int(sys.argv[1]), open(sys.argv[2], 'w'))\" \"$CASES\" \"$2\"; }; shift; done\n")
            (root / "bin/bun").chmod(0o755)

            def shards(cases: int, all_: str = "false", ids: str = "a", **extra: str) -> list[int]:
                out = root / "out"
                out.write_text("")
                env = {**os.environ, "PATH": f"{root / 'bin'}:{os.environ['PATH']}", "RUNNER_TEMP": tmp,
                       "GITHUB_OUTPUT": str(out), "CASES": str(cases), "ALL": all_, "IDS": ids,
                       **{k: str(v) for k, v in size["env"].items() if k.startswith("MAX_")}, **extra}
                done = subprocess.run(["bash", "-c", size["run"]], cwd=root, env=env, capture_output=True, text=True)
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                values = dict(line.split("=", 1) for line in out.read_text().splitlines())
                self.assertEqual(values["cases"], str(0 if all_ == "false" and not ids else cases))
                return json.loads(values["shards"])

            per = int(size["env"]["MAX_CASES_PER_SHARD"])
            self.assertEqual(shards(0), [])
            self.assertEqual(shards(5, ids=""), [], "nothing touched: no shard starts")
            self.assertEqual(shards(1), [0])
            self.assertEqual(shards(per), [0])
            self.assertEqual(shards(per + 1), [0, 1])
            self.assertEqual(shards(13002, all_="true", ids=""), list(range(17)))
            self.assertEqual(len(shards(10**6, all_="true")), int(size["env"]["MAX_SHARDS"]))

            # A push's full render runs a rotating slice of the full split (Leo, 2026-11-21: "cut stuff now and
            # revisit later"); consecutive runs cover every shard. `all` is the off switch.
            self.assertEqual(size["env"]["PUSH_FULL_SHARDS"], "${{ vars.GALLERY_HEALTH_PUSH_FULL_SHARDS || '2' }}")
            push = {"EVENT": "push", "PUSH_FULL_SHARDS": "2"}
            self.assertEqual(shards(13002, all_="true", ids="", RUN_NUMBER="0", **push), [0, 1])
            self.assertEqual(shards(13002, all_="true", ids="", RUN_NUMBER="8", **push), [16, 0])
            seen = set()
            for run_number in range(9):
                seen.update(shards(13002, all_="true", ids="", RUN_NUMBER=str(run_number), **push))
            self.assertEqual(seen, set(range(17)), "nine consecutive full-render pushes cover all 17 shards")
            self.assertEqual(shards(13002, all_="true", ids="", RUN_NUMBER="3", EVENT="push",
                                    PUSH_FULL_SHARDS="all"), list(range(17)), "the off switch")
            self.assertEqual(shards(13002, all_="true", ids="", RUN_NUMBER="3", EVENT="workflow_dispatch",
                                    PUSH_FULL_SHARDS="2"), list(range(17)), "a dispatch renders everything")
            self.assertEqual(shards(5 * per, RUN_NUMBER="3", **push), list(range(5)),
                             "a push that touched entries renders them all")
            self.assertEqual(shards(per + 1, all_="true", ids="", RUN_NUMBER="3", **push), [0, 1],
                             "a split no wider than the slice renders whole")

            # A bisect probe of one red leg renders that leg alone, at the same split (2026-11-27, Leo: "de facto,
            # im asking for 99% fewer minutes of ci time, period."): 22 legs were ~440 runner-minutes a probe.
            self.assertEqual(size["env"]["PROBE_JOB"], "${{ inputs.job }}")
            self.assertEqual(size["env"]["PROBE_ALL_LEGS"], "${{ vars.GALLERY_HEALTH_PROBE_ALL_LEGS }}")
            probe = {"EVENT": "workflow_dispatch", "PROBE_JOB": "gallery-health / health (8)"}
            self.assertEqual(shards(17000, all_="true", ids="", **probe), [8])
            self.assertEqual(shards(17000, all_="true", ids="", PROBE_ALL_LEGS="1", **probe), list(range(22)),
                             "the off switch")
            self.assertEqual(shards(17000, all_="true", ids="", EVENT="workflow_dispatch",
                                    PROBE_JOB="gallery-health / health"), list(range(22)), "no leg: every leg")
            self.assertEqual(shards(per + 1, all_="true", ids="", **probe), [0, 1],
                             "a leg past the probe's split: every leg")

    def test_a_probe_passes_its_red_job_and_a_batch_none(self) -> None:
        caller = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-post-merge.yml").read_text(encoding="utf-8"))
        self.assertEqual(caller["jobs"]["gallery-health"]["with"]["job"], "${{ needs.plan.outputs.job }}")
        self.assertEqual(caller["jobs"]["plan"]["outputs"]["job"], "${{ inputs.mode == 'probe' && inputs.job || '' }}")
        workflow = _workflow_doc()
        self.assertEqual(workflow[True]["workflow_call"]["inputs"]["job"]["default"], "")

    def test_the_plan_checks_out_what_the_shards_do(self) -> None:
        self.assertEqual(plan_step("Checkout")["with"], step("Checkout")["with"])



def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = pathlib.Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, quota // period))
    except (OSError, ValueError):
        try:
            q = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            p = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if q > 0 and p > 0:
                cpus = min(cpus, max(1, q // p))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: reaps terminated fork workers
        raise
    else:
        pool.close()
        pool.join()  # bounded: reaps finished fork workers


def _run_case_worker(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    stream = io.StringIO()
    runner = unittest.TextTestRunner(stream=stream, verbosity=1)
    result = runner.run(suite)
    failures = [(str(t), tb) for t, tb in result.failures]
    errors = [(str(t), tb) for t, tb in result.errors]
    unexpected = [str(t) for t in result.unexpectedSuccesses]
    return (result.testsRun, len(result.skipped), len(result.expectedFailures), failures, errors, unexpected)


def _run_parallel_or_main() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get('TEST_CI_GALLERY_HEALTH_MERGE_REF_SERIAL') == "1"
        or _available_cpus() <= 1
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        unittest.main()
        return

    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method_name in loader.getTestCaseNames(obj):
                work.append((name, method_name))

    if len(work) <= 1:
        unittest.main()
        return

    _workflow_doc()
    tracked('webviews')
    render_script_closure()
    sparse_patterns()
    workers = min(len(work), min(_available_cpus(), 8))
    t0 = time.monotonic()
    total_run = 0
    total_skipped = 0
    total_expected_failures = 0
    all_failures = []
    all_errors = []
    all_unexpected = []
    with _managed_fork_pool(workers) as pool:
        for tests_run, skipped, exp_fail, failures, errors, unexpected in pool.imap_unordered(
            _run_case_worker, work, chunksize=1
        ):
            total_run += tests_run
            total_skipped += skipped
            total_expected_failures += exp_fail
            all_failures.extend(failures)
            all_errors.extend(errors)
            all_unexpected.extend(unexpected)

    elapsed = time.monotonic() - t0
    for kind, items in (("ERROR", all_errors), ("FAIL", all_failures)):
        for test_id, tb in items:
            sys.stderr.write("=" * 70 + "\n")
            sys.stderr.write(f"{kind}: {test_id}\n")
            sys.stderr.write("-" * 70 + "\n")
            sys.stderr.write(tb + "\n")
    for test_id in all_unexpected:
        sys.stderr.write("=" * 70 + "\n")
        sys.stderr.write(f"UNEXPECTED SUCCESS: {test_id}\n")
    sys.stderr.write("-" * 70 + "\n")
    sys.stderr.write(f"Ran {total_run} tests in {elapsed:.3f}s\n\n")
    if all_failures or all_errors or all_unexpected:
        parts = []
        if all_failures:
            parts.append(f"failures={len(all_failures)}")
        if all_errors:
            parts.append(f"errors={len(all_errors)}")
        if total_skipped:
            parts.append(f"skipped={total_skipped}")
        if total_expected_failures:
            parts.append(f"expected failures={total_expected_failures}")
        if all_unexpected:
            parts.append(f"unexpected successes={len(all_unexpected)}")
        sys.stderr.write(f"FAILED ({', '.join(parts)})\n")
        sys.exit(1)
    infos = []
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_expected_failures:
        infos.append(f"expected failures={total_expected_failures}")
    if infos:
        sys.stderr.write(f"OK ({', '.join(infos)})\n")
    else:
        sys.stderr.write("OK\n")
    sys.exit(0)


if __name__ == "__main__":
    _run_parallel_or_main()
