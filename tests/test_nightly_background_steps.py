#!/usr/bin/env python3
"""Two slow nightly steps run in the background, and their result still gates the job.

The cx-f58x scan reads every file of the bundle for browser-data import
targets (about 105 s), and build-nightly-app uploads the dSYMs to Sentry
(38-39 s on the serialized warm slot). Both used to block every step after
them. Each now starts in the background and a later "Finish" step reads its
status from a FIFO: the scan runs on a copy of the bundle taken before the
later steps change it, and its failure still fails the job. build-nightly-app
scans the app it just archived beside its uploads (74-77 s of prepare's
critical path, runs 41416268105 and 41413478144); prepare scans only when that
job did not prove the app (an unsigned resume). The Sentry upload stays
non-fatal, as before. On nightly-next it left build-nightly-app altogether:
Sentry held "Finish the dSYM upload to Sentry" 10.8 and 19.7 min (runs
41471126151, 41466468306) on the path prepare and the signers wait on, so
sentry-dsyms-nightly uploads the build's dSYM artifacts after it, and nothing
waits for that job. It runs in the tail (run_tail), outside the push group: in the
loop run its GitHub-hosted queue (39 min for the oldest job on 2026-11-08) held the
push group, so the next build waited on it. It finds the published build's dSYMs in
the run that compiled it, as keep-published-dsyms does.
"""

from pathlib import Path
import os
import re
import shutil
import sys
import subprocess
import tempfile
import unittest

import yaml


ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from nightly_workflow_text import nightly_source  # noqa: E402  (nightly.yml with build-nightly-app put back)
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location("git_fixture_env", ROOT / "tests/git_fixture_env.py")
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
WORKFLOW = ROOT / ".github/workflows/nightly.yml"
CHECKER = ROOT / "scripts/ci/check-browser-data-import-absent.sh"
APP = "build-universal/Build/Products/Release/cmux.app"

PROOF_START = "Prove the browser-data import is compiled out (cx-f58x notary test)"
PROOF_FINISH = "Finish the browser-data import proof"
SENTRY_START = "Upload dSYMs to Sentry"
SENTRY_FINISH = "Finish the dSYM upload to Sentry"
PREPARE_JOBS = ("prepare-nightly-variant-primary", "prepare-nightly-variant")
APP_JOB = "build-nightly-app"
PROOF_JOBS = (APP_JOB, *PREPARE_JOBS)


def steps(job: str) -> list[dict]:
    return yaml.safe_load(nightly_source())["jobs"][job]["steps"]


def step(job: str, name: str) -> dict:
    return next(s for s in steps(job) if s.get("name") == name)


def index(job: str, name: str) -> int:
    return next(i for i, s in enumerate(steps(job)) if s.get("name") == name)


class BackgroundStepTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.ws = self.tmp / "ws"
        (self.ws / "scripts/ci").mkdir(parents=True)
        (self.ws / APP / "Contents/MacOS").mkdir(parents=True)
        (self.ws / APP / "Contents/MacOS/cmux").write_text("cmux Safe Storage\n")
        shutil.copy(CHECKER, self.ws / "scripts/ci" / CHECKER.name)
        self.runner_temp = self.tmp / "runner-temp"
        self.runner_temp.mkdir()
        self.path = os.environ["PATH"]
        if shutil.which("ditto") is None:
            # This test runs on Linux, where cp -c is not clonefile(2) and
            # ditto, the step's fallback copy, does not exist.
            shim = self.tmp / "bin"
            shim.mkdir()
            (shim / "ditto").write_text('#!/bin/sh\nexec cp -a "$1" "$2"\n')
            (shim / "ditto").chmod(0o755)
            self.path = f"{shim}{os.pathsep}{self.path}"

    def run_step(self, job: str, name: str) -> subprocess.CompletedProcess:
        # Each step is its own shell, as on the runner: the background job
        # outlives the step that started it.
        env = {**os.environ, "PATH": self.path, "RUNNER_TEMP": str(self.runner_temp)}
        run = step(job, name)["run"]
        # A step whose block moved to scripts/ci/nightly-steps/ calls it from the job's checkout.
        for moved in re.findall(r"scripts/ci/nightly-steps/[A-Za-z0-9_.-]+\.sh", run):
            (self.ws / moved).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / moved, self.ws / moved)
        return subprocess.run(["bash", "-e", "-c", run], cwd=self.ws, env=env,
                              text=True, capture_output=True, timeout=60)

    def test_the_proof_finishes_before_the_prepared_app_is_uploaded(self):
        for job in PREPARE_JOBS:
            with self.subTest(job=job):
                start, finish = index(job, PROOF_START), index(job, PROOF_FINISH)
                self.assertLess(start, index(job, "Inject universal Ghostty CLI helper"))
                self.assertLess(index(job, "Package prepared app for signing"), finish)
                self.assertLess(finish, index(job, "Upload prepared app for signing"))
                self.assertEqual(step(job, PROOF_START)["if"], step(job, PROOF_FINISH)["if"])
                self.assertNotIn("continue-on-error", step(job, PROOF_FINISH))

    def test_a_clean_bundle_passes_even_when_later_steps_add_files(self):
        for job in PROOF_JOBS:
            with self.subTest(job=job):
                started = self.run_step(job, PROOF_START)
                self.assertEqual(started.returncode, 0, started.stderr)
                # A later step changes the original; the proof read the bundle as it was.
                added = self.ws / APP / "Contents/MacOS/added"
                added.write_text("Login Data\n")
                finished = self.run_step(job, PROOF_FINISH)
                self.assertEqual(finished.returncode, 0, finished.stdout + finished.stderr)
                self.assertIn("browser-data import targets absent", finished.stdout)
                self.assertFalse((self.runner_temp / "browser-data-proof").exists())
                added.unlink()

    def test_a_bundle_with_a_browser_target_fails_the_finish_step(self):
        (self.ws / APP / "Contents/MacOS/cmux").write_text("Chrome Safe Storage\n")
        for job in PROOF_JOBS:
            with self.subTest(job=job):
                started = self.run_step(job, PROOF_START)
                self.assertEqual(started.returncode, 0, started.stderr)
                finished = self.run_step(job, PROOF_FINISH)
                self.assertNotEqual(finished.returncode, 0, finished.stdout)
                self.assertIn("Chrome Safe Storage", finished.stdout)
                self.assertIn("the browser-data import proof failed", finished.stderr)

    def test_the_proof_scans_the_installed_cmux_tui_client(self):
        # build-nightly-app installs the client before prepare; a browser target
        # list in bin/cmux (or its companions) fails the proof like any other file.
        bin_dir = self.ws / APP / "Contents/Resources/bin"
        for name in ("cmux", "cmux-tui", "cmux-app-host", "cmux-tui-ssh/cmux-tui-x86_64-unknown-linux-musl"):
            with self.subTest(binary=name):
                target = bin_dir / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text("Chrome Safe Storage\n")
                for job in PROOF_JOBS:
                    started = self.run_step(job, PROOF_START)
                    self.assertEqual(started.returncode, 0, started.stderr)
                    finished = self.run_step(job, PROOF_FINISH)
                    self.assertNotEqual(finished.returncode, 0, finished.stdout)
                    self.assertIn(f"Contents/Resources/bin/{name}", finished.stdout)
                target.unlink()

    def test_a_resumed_unsigned_app_is_proven_too(self):
        # A resume (nightly_next_unsigned_run) restores a saved unsigned app,
        # client included, in prepare; the proof scans it like a fresh build.
        for job in PREPARE_JOBS:
            for name in (PROOF_START, PROOF_FINISH):
                with self.subTest(job=job, step=name):
                    self.assertNotIn("nightly_next_unsigned_run", step(job, name)["if"])

    def test_a_finish_without_a_start_fails(self):
        for job in PROOF_JOBS:
            with self.subTest(job=job):
                finished = self.run_step(job, PROOF_FINISH)
                self.assertNotEqual(finished.returncode, 0)
                self.assertIn("never started", finished.stderr)

    def test_the_app_job_proves_the_archived_app_beside_its_uploads(self):
        job = APP_JOB
        start, finish = index(job, PROOF_START), index(job, PROOF_FINISH)
        # The scan reads the bundle as archived, before any upload, and gates the job
        # after the uploads it overlaps.
        self.assertEqual(start, index(job, "Archive unsigned nightly app") + 1)
        self.assertLess(start, index(job, "Upload unsigned nightly app"))
        self.assertLess(index(job, "Upload unsigned nightly app (retry)"), finish)
        self.assertLess(index(job, "Keep the nightly-next dSYMs for publication"), finish)
        self.assertLess(finish, index(job, "Pack the nightly app for reuse"))
        self.assertEqual(step(job, PROOF_START)["if"], step(job, PROOF_FINISH)["if"])
        self.assertIn("needs.decide.outputs.notary_test_browser_data == 'true'", step(job, PROOF_START)["if"])
        self.assertNotIn("continue-on-error", step(job, PROOF_FINISH))
        output = yaml.safe_load(nightly_source())["jobs"][job]["outputs"]["browser_data_proven"]
        self.assertIn(f"steps.{step(job, PROOF_FINISH)['id']}.outcome == 'success'", output)

    def test_prepare_scans_only_an_app_the_app_job_did_not_prove(self):
        for job in PREPARE_JOBS:
            for name in (PROOF_START, PROOF_FINISH):
                with self.subTest(job=job, step=name):
                    self.assertIn("needs.build-nightly-app.outputs.browser_data_proven != 'true'", step(job, name)["if"])
                    self.assertIn("needs.decide.outputs.notary_test_browser_data == 'true'", step(job, name)["if"])
        # An unsigned resume restores a saved app without archiving it: the app job
        # does not prove it, so prepare does.
        self.assertIn("inputs.nightly_next_unsigned_run == ''", step(APP_JOB, PROOF_START)["if"])

    def test_the_sentry_upload_overlaps_the_artifact_uploads_and_stays_non_fatal(self):
        job = "build-nightly-app"
        self.assertLess(index(job, SENTRY_START), index(job, "Archive unsigned nightly app"))
        self.assertLess(index(job, "Keep the nightly-next dSYMs for publication"), index(job, SENTRY_FINISH))
        self.assertEqual(step(job, SENTRY_START)["if"], step(job, SENTRY_FINISH)["if"])
        self.assertIs(step(job, SENTRY_START)["continue-on-error"], True)
        self.assertIs(step(job, SENTRY_FINISH)["continue-on-error"], True)
        uploader = self.ws / "scripts/upload-sentry-dsyms.sh"
        for status, ok in ((0, True), (3, False)):
            with self.subTest(status=status):
                uploader.write_text(f'#!/bin/bash\necho "uploaded $*"\nexit {status}\n')
                uploader.chmod(0o755)
                started = self.run_step(job, SENTRY_START)
                self.assertEqual(started.returncode, 0, started.stderr)
                finished = self.run_step(job, SENTRY_FINISH)
                self.assertIn("uploaded build-universal/Build/Products/Release/", finished.stdout)
                self.assertEqual(finished.returncode == 0, ok, finished.stderr)


    def test_nightly_next_uploads_to_sentry_off_the_build_path(self):
        doc = workflow_jobs.document(nightly_source())
        jobs = doc["jobs"]
        off_track = "needs.decide.outputs.track != 'nightly-next'"
        for name in (SENTRY_START, SENTRY_FINISH):
            with self.subTest(step=name):
                self.assertIn(off_track, step(APP_JOB, name)["if"])
        sentry = jobs["sentry-dsyms-nightly"]
        self.assertEqual(sentry["needs"], ["published-build"])
        for condition in ("needs.published-build.outputs.track == 'nightly-next'",
                          "needs.published-build.outputs.publish_result == 'success'",
                          "needs.published-build.outputs.publish_refused != 'true'",
                          "needs.published-build.outputs.run_tail == 'true'"):
            self.assertIn(condition, sentry["if"])
        self.assertNotIn("always()", sentry["if"])
        self.assertIs(sentry["continue-on-error"], True)
        self.assertLessEqual(sentry["timeout-minutes"], 60)
        self.assertEqual(sentry["permissions"], {"contents": "read", "actions": "read"})
        self.assertNotIn("cancel-in-progress", str(sentry))
        # Nothing waits for it.
        for name, job in jobs.items():
            needs = job.get("needs") or []
            with self.subTest(job=name):
                self.assertNotIn("sentry-dsyms-nightly", [needs] if isinstance(needs, str) else needs)
        # The same token, org and project the build job used; the build's two dSYM artifacts.
        upload = next(item for item in sentry["steps"] if item.get("name") == "Upload the build's dSYMs to Sentry")
        self.assertEqual(upload["env"], {"SENTRY_AUTH_TOKEN": "${{ secrets.SENTRY_AUTH_TOKEN }}",
                                         "SENTRY_ORG": "manaflow", "SENTRY_PROJECT": "cmuxterm-macos"})
        self.assertEqual(step(APP_JOB, SENTRY_START)["env"], upload["env"])
        self.assertIn("scripts/upload-sentry-dsyms.sh", upload["run"])
        download = next(item for item in sentry["steps"] if "download-artifact" in str(item.get("uses")))
        producer = next(item for item in sentry["steps"] if item.get("id") == "producer")
        self.assertIn("dsyms-find-attempt.sh", producer["run"])
        self.assertEqual(download["with"]["artifact-ids"], "${{ steps.producer.outputs.artifacts }}")
        self.assertEqual(download["with"]["run-id"], "${{ steps.producer.outputs.run }}")
        self.assertEqual(workflow_jobs.effective_env(doc, sentry)["BUILD_SHA"], "${{ needs.published-build.outputs.publish_build_sha }}")
        build_sha = "${{ needs.resolve-nightly-cmux-tui-client.outputs.build_sha }}"
        kept = step(APP_JOB, "Keep the nightly-next dSYMs for publication")["with"]["name"]
        rust = step(APP_JOB, "Keep the cmux-tui client dSYMs for Sentry")
        self.assertEqual(kept, f"nightly-next-dsyms-{build_sha}")
        self.assertEqual(rust["with"]["name"], f"nightly-next-cmux-tui-dsyms-{build_sha}")
        # The find step looks up both artifacts by name, the app's first (it must exist), the fast build's Rust one after.
        names = producer["env"]["DSYMS_NAMES"].split()
        self.assertEqual([f"{name}-{build_sha}" for name in names], [kept, rust["with"]["name"]])
        # The Rust client's dSYMs that app-upload-dsyms.sh uploads, only when the fast build made them.
        script = (ROOT / "scripts/ci/nightly-steps/app-upload-dsyms.sh").read_text()
        for dsym in re.findall(r"cmux-tui/target/aarch64-apple-darwin/release/[\w.-]+\.dSYM", script):
            with self.subTest(dsym=dsym):
                self.assertIn(dsym, rust["with"]["path"])
        self.assertIn("env.NIGHTLY_FAST_BUILD == 'true'", rust["if"])
        self.assertIs(rust["continue-on-error"], True)

    def find_dsyms(self, names: str | None, present: dict[str, int]) -> tuple[subprocess.CompletedProcess, str]:
        """Run dsyms-find-attempt.sh with a gh that lists `present` (artifact name prefix -> id) for build 4200103."""
        sha = "a" * 40
        with tempfile.TemporaryDirectory() as temp:
            bin_dir, output = Path(temp) / "bin", Path(temp) / "output"
            bin_dir.mkdir()
            cases = "".join(f'  *"name={name}-{sha}"*) echo {id_} ;;\n' for name, id_ in present.items())
            gh = bin_dir / "gh"
            gh.write_text('#!/bin/bash\ncase "$*" in\n  *attempts/1*) echo 2026-11-08T00:00:00Z ;;\n'
                          f'{cases}  *) echo ;;\nesac\n')
            gh.chmod(0o755)
            env = git_fixture_env.fixture_env({"PATH": f"{bin_dir}:/usr/bin:/bin", "BUILD": "4200101", "BUILD_SHA": sha,
                                               "GITHUB_REPOSITORY": "manaflow-ai/cmux", "GITHUB_OUTPUT": str(output)})
            if names is not None:
                env["DSYMS_NAMES"] = names
            result = subprocess.run(["/bin/bash", str(ROOT / "scripts/ci/nightly-steps/dsyms-find-attempt.sh")],
                                    capture_output=True, text=True, env=env)
            return result, output.read_text() if output.exists() else ""

    def test_find_dsyms_names_every_artifact_it_finds(self):
        both = "nightly-next-dsyms nightly-next-cmux-tui-dsyms"
        result, out = self.find_dsyms(both, {"nightly-next-dsyms": 11, "nightly-next-cmux-tui-dsyms": 12})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(out, "run=42001\nartifact=11\nartifacts=11,12\n")
        # The fast build's Rust dSYMs may be missing; the app's may not.
        result, out = self.find_dsyms(both, {"nightly-next-dsyms": 11})
        self.assertEqual((result.returncode, out), (0, "run=42001\nartifact=11\nartifacts=11\n"))
        result, out = self.find_dsyms(both, {"nightly-next-cmux-tui-dsyms": 12})
        self.assertEqual((result.returncode, out), (1, ""))
        # keep-published-dsyms sets no names: the app's alone, as before.
        result, out = self.find_dsyms(None, {"nightly-next-dsyms": 11, "nightly-next-cmux-tui-dsyms": 12})
        self.assertEqual((result.returncode, out), (0, "run=42001\nartifact=11\nartifacts=11\n"))


ONE_JOB = "nightly-next-one"
# The signer (nightly-next-one) only signs; nightly-next-build compiles the app and runs the notices beside it.
BUILD_JOB = "nightly-next-build"
NOTICES_START = "Start the third-party notices (they need no build output)"
NOTICES_FINISH = "Finish the third-party notices"
NOTICES_STEP = "Generate third-party notices (cmux-next)"


class NoticeCargoTests(unittest.TestCase):
    # test-category: guard why=parallel rustup installs collided on cold release runners
    def test_tree_workers_find_the_shared_toolchain_ready(self):
        generator = (ROOT / "scripts/cmux-next/generate-third-party-notices.sh").read_text()
        start = generator.index('if [[ "$WRITE_TREES" == 1 ]]; then')
        block = generator[start:generator.index('\nfi\n', start) + 4]
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            for path in ("cmux-tui", "first-party-apps/cloud/server", "Native/DiffSidecar",
                         "Native/OptChat/optchat-chief", "cmux-next-ios/rust", "asd", "rbh"):
                (root / path).mkdir(parents=True)
            # A cold rustup proxy must finish installing outside the parallel tree calls.
            cargo = root / "cargo"
            cargo.write_text("""#!/bin/bash
case "$1" in
  --version) touch "$PWD/.ready" ;;
  tree) [[ -f "$PWD/.ready" ]] || exit 7; echo 'fixture v1.0.0' ;;
  *) exit 2 ;;
esac
""")
            cargo.chmod(0o755)
            env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", WRITE_TREES="1",
                       TREES=str(root / "trees"), tui_src=temp, local_src=temp, asd_src=str(root / "asd"),
                       rbh_src=temp, rbh_crate="rbh")
            result = subprocess.run(["bash", "-euc", block], env=env, capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            trees = list((root / "trees").glob("*.txt"))
            self.assertTrue(trees)
            self.assertTrue(all(path.read_text().strip() == "fixture v1.0.0" for path in trees))


class OneJobNoticesInBackgroundTests(unittest.TestCase):
    """nightly-next-build (which compiles for the nightly-next-one signer) generates the notices beside the build.

    "Generate third-party notices (cmux-next)" took 95-134 s serially after the Release build in nightly-next-one
    (runs 43390156751 and 43395323737: git fetches of the pinned crates' sources plus cargo tree), and it reads no
    build output. The one job starts it right after "Install compilation dependencies" (cargo) and joins it before
    that step, which then takes the result as a hand-off (nightly_inputs.py install-notices) and bundles it. The
    background run writes outside the checkout: the Release build copies the committed THIRD_PARTY_LICENSES.md,
    which bundle-notices requires. A failed background run leaves no hand-off, and the step generates as before.
    """

    def test_it_starts_after_cargo_and_joins_before_the_notices_step(self):
        start, finish = index(BUILD_JOB, NOTICES_START), index(BUILD_JOB, NOTICES_FINISH)
        self.assertLess(index(BUILD_JOB, "Install compilation dependencies"), start)
        self.assertLess(start, index(BUILD_JOB, "Build nightly app (Release)"))
        self.assertLess(finish, index(BUILD_JOB, NOTICES_STEP))
        self.assertLess(index(BUILD_JOB, "Build nightly app (Release)"), finish)
        self.assertIs(step(BUILD_JOB, NOTICES_FINISH).get("continue-on-error"), True)
        self.assertEqual(step(BUILD_JOB, NOTICES_START)["env"].get("CMUX_NOTICES_ALLOW_CARGO"), "1")
        self.assertIn("app-third-party-notices.sh start", step(BUILD_JOB, NOTICES_START)["run"])
        self.assertIn("background_build.py join", step(BUILD_JOB, NOTICES_FINISH)["run"])
        # When taking a prebuilt app from nightly-next-build, notices are already bundled in the app; skip regenerating them.
        self.assertIn("steps.nightly-product.outputs.hit != 'true'", step(BUILD_JOB, NOTICES_START)["if"])
        self.assertIn("steps.nightly-product.outputs.hit != 'true'", step(BUILD_JOB, NOTICES_FINISH)["if"])
        # A job that fails before the join leaves nothing running.
        self.assertIn("Stop the helper builds still running", [s.get("name") for s in steps(ONE_JOB)])

    def test_the_split_build_job_is_unchanged(self):
        names = [s.get("name") for s in steps(APP_JOB)]
        self.assertNotIn(NOTICES_START, names)
        self.assertNotIn(NOTICES_FINISH, names)

    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.ws = self.tmp / "ws"
        for rel in ("scripts/ci/background_build.py", "scripts/ci/nightly_inputs.py",
                    "scripts/ci/nightly-steps/app-third-party-notices.sh", "scripts/cmux-next/safe_log.py"):
            (self.ws / rel).parent.mkdir(parents=True, exist_ok=True)
            shutil.copy(ROOT / rel, self.ws / rel)
        (self.ws / "THIRD_PARTY_LICENSES.md").write_text("committed\n")
        self.app = self.ws / "build-universal/Build/Products/Release/cmux.app/Contents/Resources"
        self.app.mkdir(parents=True)
        (self.app / "THIRD_PARTY_LICENSES.md").write_text("committed\n")
        git_fixture_env.init_repo(self.ws)
        git = ["git", "-C", str(self.ws), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        env = git_fixture_env.fixture_env()
        subprocess.run([*git, "add", "THIRD_PARTY_LICENSES.md"], check=True, env=env)
        subprocess.run([*git, "commit", "-q", "-m", "x"], check=True, env=env)
        self.runner_temp = self.tmp / "runner-temp"
        self.runner_temp.mkdir()

    def generator(self, body: str) -> None:
        gen = self.ws / "scripts/cmux-next/generate-third-party-notices.sh"
        gen.parent.mkdir(parents=True, exist_ok=True)
        gen.write_text("#!/bin/bash\nset -e\n" + body)
        gen.chmod(0o755)

    def run_step(self, name: str, job: str = BUILD_JOB) -> subprocess.CompletedProcess:
        env = git_fixture_env.fixture_env({**os.environ, "RUNNER_TEMP": str(self.runner_temp),
                                           **(step(job, name).get("env") or {})})
        return subprocess.run(["bash", "-e", "-c", step(job, name)["run"]], cwd=self.ws, env=env,
                              text=True, capture_output=True, timeout=60)

    def test_the_background_notices_are_bundled_and_the_checkout_keeps_the_committed_file(self):
        self.generator('out="${CMUX_NOTICES_OUT:-THIRD_PARTY_LICENSES.md}"\necho "tree notices" > "$out"\n'
                       'echo "$CMUX_NOTICES_CACHE" > "$RUNNER_TEMP/cache-seen"\n')
        started = self.run_step(NOTICES_START)
        self.assertEqual(started.returncode, 0, started.stdout + started.stderr)
        finished = self.run_step(NOTICES_FINISH)
        self.assertEqual(finished.returncode, 0, finished.stdout + finished.stderr)
        # The Release build copies the committed file: the background run never wrote over it.
        self.assertEqual((self.ws / "THIRD_PARTY_LICENSES.md").read_text(), "committed\n")
        bundled = self.run_step(NOTICES_STEP, APP_JOB)
        self.assertEqual(bundled.returncode, 0, bundled.stdout + bundled.stderr)
        self.assertNotIn("generating them here", bundled.stdout + bundled.stderr)
        self.assertEqual((self.app / "THIRD_PARTY_LICENSES.md").read_text(), "tree notices\n")

    def test_a_failed_background_run_falls_back_to_the_serial_generation(self):
        self.generator('if [ -n "${CMUX_NOTICES_OUT:-}" ]; then echo half > "$CMUX_NOTICES_OUT"; exit 1; fi\n'
                       'echo "serial notices" > THIRD_PARTY_LICENSES.md\n')
        self.assertEqual(self.run_step(NOTICES_START).returncode, 0)
        self.assertNotEqual(self.run_step(NOTICES_FINISH).returncode, 0)
        bundled = self.run_step(NOTICES_STEP, APP_JOB)
        self.assertEqual(bundled.returncode, 0, bundled.stdout + bundled.stderr)
        self.assertEqual((self.app / "THIRD_PARTY_LICENSES.md").read_text(), "serial notices\n")


if __name__ == "__main__":
    unittest.main()
