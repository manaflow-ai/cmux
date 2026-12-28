#!/usr/bin/env python3
"""Keep nightly notarization polling from repeating artifact verification."""

from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

import yaml
import multiprocessing
import threading
import time


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/auto-resume-nightly-notarization.yml"


class NightlyNotarizationPollLoopTests(unittest.TestCase):
    def test_recovery_is_resolved_once_before_status_polling(self) -> None:
        workflow = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
        poll_steps = workflow["jobs"]["poll"]["steps"]
        poll_run = next(step["run"] for step in poll_steps if step.get("id") == "poll")

        resolver = "scripts/ci/resolve-notarization-recovery.py"
        self.assertEqual(poll_run.count(resolver), 1)
        resolve_at = poll_run.index(resolver)
        loop_at = poll_run.index("while :; do")
        self.assertLess(resolve_at, loop_at)
        self.assertIn('--strict "${resolve_args[@]}"', poll_run)
        self.assertIn("recovery-$variant.state-file", poll_run)
        self.assertLess(poll_run.index("state-file", resolve_at), loop_at)
        self.assertGreater(poll_run.index("cat \"$RUNNER_TEMP/recovery-$variant.state-file\"", loop_at), loop_at)

        # Polling remains fail-closed: only an explicit Accepted result admits
        # stapling, while query failures and terminal statuses stop the job.
        self.assertIn("0) ;;", poll_run)
        self.assertIn("2) pending=true ;;", poll_run)
        self.assertIn("*) terminal_failure=true ;;", poll_run)
        self.assertIn('if [ "$terminal_failure" = true ]; then', poll_run)
        self.assertIn('if [ "$pending" = false ]; then', poll_run)

    def test_preflight_uses_metadata_only_when_all_variants_exist(self) -> None:
        workflow = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
        check = workflow["jobs"]["preflight"]["steps"][0]["run"]
        program = re.search(r'<<\'PY\' > "\$RUNNER_TEMP/artifact-check"\n(.*?)\nPY', check, re.S).group(1)
        variants = ("arm64", "x86_64", "universal")
        recovery = [f"cmux-nightly-notarization-recovery-{v}-aaaaaaa" for v in variants]
        metadata = [f"cmux-nightly-notarization-metadata-{v}-aaaaaaa" for v in variants]
        for names, expired, ready, metadata_only in (
            (recovery, (), True, False),
            (recovery + metadata[:2], (), True, False),
            (recovery + metadata, (), True, True),
            (recovery + metadata, (metadata[0],), True, False),
            (metadata, (), False, False),
        ):
            with self.subTest(names=names, expired=expired), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "artifacts.json"
                path.write_text(json.dumps({"artifacts": [{"name": name, "expired": name in expired} for name in names]}))
                result = subprocess.run([sys.executable, "-c", program, str(path), "nightly", "aaaaaaa"],
                                        capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
                outputs = dict(line.split("=", 1) for line in result.stdout.splitlines())
                self.assertEqual(outputs["ready"], str(ready).lower())
                if ready:
                    self.assertEqual(outputs["metadata_only"], str(metadata_only).lower())

    def test_metadata_and_retained_full_artifacts_reach_polling(self) -> None:
        workflow = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
        steps = workflow["jobs"]["poll"]["steps"]
        download_run = next(step["run"] for step in steps if step.get("name") == "Download exact polling inputs")
        poll_run = next(step["run"] for step in steps if step.get("id") == "poll")
        for metadata_only in (True, False):
            with self.subTest(metadata_only=metadata_only), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                (root / "scripts/ci").mkdir(parents=True)
                shutil.copy2(ROOT / "scripts/ci/resolve-notarization-recovery.py", root / "scripts/ci")
                (root / "scripts/ci/poll-notary-submission.py").write_text("print('status=Accepted')\n")
                binaries = root / "bin"
                binaries.mkdir()
                gh = binaries / "gh"
                gh.write_text(f"#!{sys.executable}\n" + """import os, pathlib, shutil, sys
args = sys.argv[1:]
assert args[:3] == ['run', 'download', '123']
name = args[args.index('--name') + 1]
destination = args[args.index('--dir') + 1]
shutil.copytree(pathlib.Path(os.environ['ARTIFACTS']) / name, destination)
""")
                gh.chmod(0o755)
                artifacts = root / "artifacts"
                kind = "metadata" if metadata_only else "recovery"
                for variant in ("arm64", "x86_64", "universal"):
                    artifact = artifacts / f"cmux-nightly-notarization-{kind}-{variant}-aaaaaaa"
                    artifact.mkdir(parents=True)
                    dmg = f"cmux-nightly-macos-{variant}.dmg"
                    digest = hashlib.sha256(b"signed-dmg").hexdigest()
                    manifest = {
                        "schema": 1, "source_run_id": "123", "source_run_attempt": "1",
                        "head_sha": "a" * 40, "short_sha": "aaaaaaa", "should_publish": True,
                        "channel": "nightly", "variant": variant, "release_tag": "nightly",
                        "dmg_prefix": "cmux-nightly-macos", "build": "123", "dmg_path": dmg,
                        "immutable_path": f"cmux-nightly-macos-{variant}-123.dmg",
                        "app_path": "cmux-nightly-notarization-recovery-app/cmux NIGHTLY.app",
                        "app_archive_path": "cmux-nightly-notarization-recovery-app.tar.gz",
                        "state_path": f"{dmg}.notarization.state", "log_path": f"{dmg}.notarization.log",
                        "dmg_sha256": digest, "submission_id": f"submission-{variant}",
                    }
                    (artifact / "cmux-nightly-notarization-recovery.json").write_text(json.dumps(manifest))
                    (artifact / manifest["state_path"]).write_text(f"submission_id=submission-{variant}\ndmg_sha256={digest}\nsubmit_exit=0\n")
                    if not metadata_only:
                        (artifact / dmg).write_bytes(b"signed-dmg")
                        (artifact / manifest["log_path"]).write_text("In Progress\n")
                        with tarfile.open(artifact / manifest["app_archive_path"], "w:gz") as archive:
                            contents = tarfile.TarInfo("cmux NIGHTLY.app/Contents")
                            contents.type = tarfile.DIRTYPE
                            archive.addfile(contents)
                env = dict(os.environ, PATH=f"{binaries}:{os.environ['PATH']}", ARTIFACTS=str(artifacts),
                           SOURCE_RUN_ID="123", SOURCE_RUN_ATTEMPT="1", SOURCE_HEAD_SHA="a" * 40,
                           CHANNEL="nightly", SHORT_SHA="aaaaaaa", GITHUB_REPOSITORY="owner/repo",
                           RECOVERY_METADATA_ONLY=str(metadata_only).lower(), RUNNER_TEMP=str(root),
                           GITHUB_OUTPUT=str(root / "output"))
                for script in (download_run, poll_run):
                    result = subprocess.run(["bash", "-c", script], cwd=root, env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertIn("all_accepted=true", (root / "output").read_text())
                for variant in ("arm64", "x86_64", "universal"):
                    recovered = root / "recovery" / variant
                    self.assertEqual((recovered / "cmux-nightly-notarization-recovery-app").exists(), not metadata_only)
                    self.assertEqual(len(list(recovered.glob("*.dmg"))), 0 if metadata_only else 1)

    def test_staple_job_keeps_final_exact_artifact_resolution(self) -> None:
        workflow = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))
        staple_steps = workflow["jobs"]["wait-and-staple"]["steps"]
        resolve_run = next(
            step["run"] for step in staple_steps if step.get("name") == "Resolve manifest and verify exact DMG"
        )
        self.assertIn("scripts/ci/resolve-notarization-recovery.py", resolve_run)
        self.assertIn("--strict --extract-app", resolve_run)
        self.assertIn('> "$RUNNER_TEMP/recovery.env"', resolve_run)
        staple_run = next(
            step["run"] for step in staple_steps if step.get("name") == "Wait, staple, and validate exact submitted DMG"
        )
        self.assertIn('"$DMG_RELEASE"', staple_run)
        self.assertIn('"verified/$IMMUTABLE_NAME"', staple_run)
        upload = next(step for step in staple_steps if step.get("name") == "Upload accepted variant")
        self.assertEqual(upload["with"]["compression-level"], 0)



def _available_cpus():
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
        pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main():
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                work.append((obj.__name__, method))
    work.sort()
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    elapsed = time.monotonic() - t0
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
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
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
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get('TEST_NIGHTLY_NOTARIZATION_POLL_LOOP_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
