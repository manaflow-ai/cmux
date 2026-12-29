#!/usr/bin/env python3
"""Exercise Nightly's real cleanup with no signing keys or publisher."""
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import patch
import sys
import errno
import os
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/ci/nightly-steps/one-job.sh"


CI = SCRIPT.parents[1]
sys.path.insert(0, str(CI))


def kept(root, run, hours, job="nightly"):
    dest = root / f"{run}-1-{job}"
    dest.mkdir(parents=True)
    (dest / "signed").mkdir()
    stamp = datetime.now(timezone.utc) - timedelta(hours=hours)
    (dest / "kept.txt").write_text(
        f"run={run} attempt=1 job={job} build_sha={'a'*40} build=123 kept={stamp:%Y-%m-%dT%H:%M:%SZ}\n"
    )
    # Make directory times untrustworthy. Only completed receipts set the clock.
    os.utime(dest, (1, 1))
    return dest


class NightlyRetention(unittest.TestCase):
    def wipe(self, *, failed_move="", available_kb=40 * 1048576, previous=False, fail_df=False,
             seed=None, recover_after=None, build_sha="a" * 40):
        scratch = Path(self.enterContext(tempfile.TemporaryDirectory()))
        tree = scratch / "source"
        work = scratch / "products"
        temp = scratch / "runner-temp"
        keep = scratch / "kept"
        bins = scratch / "bin"
        for directory in (tree, work, temp, bins):
            directory.mkdir()
        (tree / "nightly-steps").mkdir()
        (tree / "nightly_build_state.py").write_text("import sys\nassert sys.argv[1:] == ['release']\n")
        script = tree / "nightly-steps/one-job.sh"
        shutil.copyfile(SCRIPT, script)
        shutil.copyfile(CI / "builder_products.py", tree / "builder_products.py")
        if seed:
            seed(keep)
        for name in ("signed", "final-dmg", "tested"):
            (work / name).mkdir()
            (work / name / "product").write_text(name)
        (temp / "fake-keychain").write_text("fixture only")
        (work / "signed-app-handoff").mkdir()
        destination = keep / "100-1-nightly"
        if previous:
            destination.mkdir(parents=True)
            (destination / "kept.txt").write_text("older receipt")
        recover = (f'[ -d "$CMUX_NIGHTLY_KEEP_DIR/{recover_after}" ] || free={40 * 1048576}\n'
                   if recover_after else "")
        (bins / "df").write_text(
            "#!/bin/sh\nexit 1\n" if fail_df else
            f"#!/bin/sh\nfree={available_kb}\n{recover}"
            'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\\nfixture 0 0 %s 0%% /\\n" "$free"\n'
        )
        (bins / "git").write_text("#!/bin/sh\n[ \"$*\" = 'rev-parse HEAD' ] || exit 1\necho " + "b" * 40 + "\n")
        (bins / "mv").write_text(
            '#!/bin/sh\n[ "$1" != "$FAIL_MOVE" ] || exit 1\nexec "$REAL_MV" "$@"\n'
        )
        for path in bins.iterdir():
            path.chmod(0o755)
        result = subprocess.run(
            ["bash", str(script), "wipe"], cwd=work, text=True, capture_output=True, timeout=15,
            env={
                "PATH": f"{bins}:{os.defpath}:/sbin", "REAL_MV": shutil.which("mv") or "/bin/mv",
                "HOME": str(scratch), "RUNNER_TEMP": str(temp), "CMUX_NIGHTLY_KEEP_DIR": str(keep),
                "GITHUB_RUN_ID": "100", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_JOB": "nightly",
                "BUILD_SHA": build_sha, "NIGHTLY_BUILD": "10001", "FAIL_MOVE": failed_move,
                "GITHUB_SHA": "c" * 40,
            },
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((temp / "fake-keychain").exists())
        self.assertFalse((work / "signed-app-handoff").exists())
        return work, destination, result.stdout

    def test_failed_move_preserves_original_and_withholds_receipt(self):
        work, dest, log = self.wipe(failed_move="final-dmg")
        self.assertTrue((work / "final-dmg/product").is_file(), "cleanup erased the only DMG")
        self.assertEqual((work / "final-dmg/product").read_text(), "final-dmg")
        self.assertEqual((dest / "signed/product").read_text(), "signed")
        self.assertFalse((dest / "kept.txt").exists())
        self.assertIn("could not confirm final-dmg", log)

    def test_success_records_exact_build(self):
        work, dest, _ = self.wipe()
        self.assertEqual((dest / "final-dmg/product").read_text(), "final-dmg")
        self.assertFalse((work / "final-dmg").exists())
        self.assertIn("build_sha=" + "a" * 40 + " build=10001", (dest / "kept.txt").read_text())

    def test_step_local_build_sha_falls_back_to_build_checkout_instead_of_trigger(self):
        _, dest, _ = self.wipe(build_sha="")
        self.assertIn("build_sha=" + "b" * 40, (dest / "kept.txt").read_text())

    def test_existing_destination_does_not_overwrite_or_destroy(self):
        work, dest, _ = self.wipe(previous=True)
        self.assertTrue((work / "final-dmg/product").is_file())
        self.assertEqual((dest / "kept.txt").read_text(), "older receipt")
        self.assertFalse((dest / "final-dmg").exists())

    def test_confirmed_low_disk_keeps_existing_prune_policy(self):
        work, dest, _ = self.wipe(available_kb=29 * 1048576)
        self.assertFalse((work / "final-dmg").exists())
        self.assertFalse(dest.exists())

    def test_missing_disk_read_does_not_discard_product(self):
        work, dest, _ = self.wipe(fail_df=True)
        self.assertEqual((dest / "final-dmg/product").read_text(), "final-dmg")
        self.assertFalse((work / "final-dmg").exists())

    def test_pressure_reclaims_oldest_then_stops_even_inside_newest_three(self):
        def seed(root):
            kept(root, 1, 25)
            kept(root, 2, 48)
            kept(root, 3, 2)

        _, dest, _ = self.wipe(available_kb=29 * 1048576, seed=seed, recover_after="2-1-nightly")
        self.assertFalse((dest.parent / "2-1-nightly").exists())
        self.assertTrue((dest.parent / "1-1-nightly").is_dir())
        self.assertTrue((dest.parent / "3-1-nightly").is_dir())
        self.assertTrue((dest / "final-dmg/product").is_file())

    def test_pressure_never_follows_links_or_reaps_incomplete_mismatched_or_young(self):
        def seed(root):
            kept(root, 1, 23)
            kept(root, 2, 50).rename(root / "3-1-nightly")
            (root / "4-1-nightly").mkdir()
            (root / "5-1-nightly").symlink_to(kept(root.parent / "external", 5, 72))
            entry = kept(root, 6, 80)
            receipt = entry / "kept.txt"
            receipt.rename(root.parent / "record")
            receipt.symlink_to(root.parent / "record")
            (kept(root, 7, 72) / "kept.txt").write_text("broken")
            for path in root.iterdir():
                os.utime(path, (1, 1))

        _, dest, _ = self.wipe(available_kb=1048576, seed=seed)
        self.assertFalse(dest.exists())
        for run in (1, 3, 4, 5, 6, 7):
            self.assertTrue((dest.parent / f"{run}-1-nightly").is_dir(), run)
        self.assertTrue((dest.parent.parent / "external/5-1-nightly/kept.txt").is_file())

    def test_healthy_disk_keeps_newest_three_and_any_younger_than_a_day(self):
        def seed(root):
            for run, hours in enumerate((48, 28, 23, 22, 21), 1):
                kept(root, run, hours)

        _, dest, _ = self.wipe(seed=seed)
        self.assertEqual(sorted(p.name for p in dest.parent.iterdir() if p.is_dir()),
                         ["100-1-nightly", "3-1-nightly", "4-1-nightly", "5-1-nightly"])

    def test_reclaim_before_evicting_active_compilation_cache(self):
        import nightly_build_state as state

        home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        old = kept(home / ".cmux-nightly-kept", 4, 36)
        kept(home / ".cmux-nightly-kept", 5, 25)
        cache = home / "host/CompilationCache"
        cache.mkdir(parents=True)
        (cache / "blob").write_text("warm")
        with patch.dict(os.environ, {"HOME": str(home)}, clear=True), \
                patch.object(state, "disk_used_percent", return_value=97), \
                patch.object(state, "disk_free_gib", side_effect=lambda _: 33 if old.exists() else 45):
            self.assertEqual(state.prune_host(cache.parent), "")
        self.assertFalse(old.exists())
        self.assertTrue((home / ".cmux-nightly-kept/5-1-nightly").is_dir())
        self.assertTrue((cache / "blob").is_file())


class DevRetention(unittest.TestCase):
    def compile(self, job, *, status=0):
        home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        temp = home / "temp"
        temp.mkdir()
        (temp / "fake-keychain").write_text("fixture")
        compiler = home / "scripts/cmux-next/compile-dev-release.sh"
        compiler.parent.mkdir(parents=True)
        compiler.write_text(f'#!/bin/bash\nprintf product > "$1"\nexit {status}\n')
        compiler.chmod(0o755)
        (home / "scripts/ci").symlink_to(CI)
        script = CI / "cmux-next-steps" / f"{job}-compile-the-cmux-next-dev-release-app.sh"
        output = home / "output"
        env = {"HOME": str(home), "RUNNER_TEMP": str(temp), "GITHUB_OUTPUT": str(output),
               "PATH": os.defpath, "CMUX_NEXT_RUNNER": "fixture", "REUSED_ARCHIVE": "",
               "GITHUB_RUN_ID": "200", "GITHUB_JOB": job, "GITHUB_RUN_ATTEMPT": "2",
               "GITHUB_SHA": "c" * 40, "DEV_DAILY_SHA": "b" * 40, "CMUX_NIGHTLY_KEEP_MIN_FREE_GB": "0"}
        result = subprocess.run(["bash", str(script)], cwd=home, text=True, capture_output=True,
                                env=env, timeout=15)
        self.assertEqual(result.returncode, status, result.stdout + result.stderr)
        return output, home / ".cmux-nightly-kept" / f"200-2-{job}"

    def test_successful_dev_zip_survives_scratch_cleanup_without_copying(self):
        for job, sha in (("cmux-scheme-compile", "b"), ("dev-landing-compile", "c")):
            with self.subTest(job=job):
                output, dest = self.compile(job)
                archive = Path(output.read_text().strip().removeprefix("archive="))
                self.assertEqual(archive.read_text(), "product")
                self.assertIn("build_sha=" + sha * 40, (dest / "kept.txt").read_text())
                self.assertTrue((dest / archive.name).samefile(archive))
                shutil.rmtree(archive.parent)  # runner teardown after upload
                self.assertEqual((dest / archive.name).read_text(), "product")
                self.assertEqual({p.name for p in dest.iterdir()}, {archive.name, "kept.txt"})

    def test_isolated_fleet_step_keeps_the_upload_on_the_builder(self):
        home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        (home / "temp").mkdir()
        scripts = home / "scripts"
        (scripts / "ci/cmux-next-steps").mkdir(parents=True)
        (scripts / "cmux-next/lib").mkdir(parents=True)
        shutil.copyfile(CI / "builder_products.py", scripts / "ci/builder_products.py")
        fleet_step = "cmux-next-steps/dev-release-fleet-step.sh"
        shutil.copyfile(CI / fleet_step, scripts / "ci" / fleet_step)
        for name, body in {
            "git": 'if [ "$2" = --show-toplevel ]; then pwd; else echo "$DEV_DAILY_SHA"; fi',
            "scripts/cmux-next/lib/build-scratch.sh":
                'cmux_next_build_scratch_dir() { mkdir "$HOME/scratch"; echo "$HOME/scratch"; }',
            "scripts/ci/timeout.sh":
                'shift 2; if [[ "$1" == */compile-dev-release.sh ]]; then printf built > "$2"; fi',
            "client": 'if [ "$1" = artifact ]; then cp .build/artifacts/*.zip "$3"; exit; fi\n'
                      'unset GITHUB_RUN_ID GITHUB_RUN_ATTEMPT\n'
                      'while (( $# )); do if [ "$1" = --env ]; then shift; export "$1"; fi; shift; done\n'
                      'echo "step 0123456789abcdef01234567"\n'
                      'exec bash scripts/ci/cmux-next-steps/dev-release-fleet-step.sh',
        }.items():
            (home / name).write_text("#!/bin/bash\nset -eu\n" + body + "\n")
            (home / name).chmod(0o755)
        env = {"HOME": str(home), "PATH": f"{home}:{os.defpath}", "GITHUB_OUTPUT": str(home / "output"),
               "GITHUB_RUN_ID": "300", "GITHUB_RUN_ATTEMPT": "3", "CMUX_CI_CLIENT": str(home / "client"),
               "RUNNER_TEMP": str(home / "temp"), "REF": "d" * 40, "CMUX_NIGHTLY_KEEP_MIN_FREE_GB": "0"}
        result = subprocess.run(["bash", str(CI / "cmux-next-steps/dev-release-fleet-wait.sh")], cwd=home,
                                text=True, capture_output=True, env=env, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("verdict=pass", (home / "output").read_text(), result.stdout + result.stderr)
        self.assertFalse((home / "scratch").exists())
        dest = home / ".cmux-nightly-kept/300-3-dev-release-fleet"
        self.assertIn("build_sha=" + "d" * 40, (dest / "kept.txt").read_text())
        shutil.rmtree(home / ".build")
        self.assertEqual((dest / "cmux-next-dev-release.app.zip").read_text(), "built")

    def test_separate_dev_scratch_volume_does_not_spend_the_free_space_floor(self):
        import builder_products as products

        home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        archive = home / "cmux-next-dev-release.app.zip"
        archive.write_text("dev")
        dest = home / "dest"
        dest.mkdir()
        with patch.dict(os.environ, {"CMUX_NIGHTLY_KEEP_MIN_FREE_GB": "30"}), \
                patch.object(products.os, "link", side_effect=OSError(errno.EXDEV, "another device")), \
                patch.object(products.shutil, "disk_usage") as usage:
            usage.return_value.free = 30 * 2**30
            with self.assertRaisesRegex(OSError, "insufficient headroom"):
                products.keep_dev(archive, dest)
            self.assertFalse((dest / archive.name).exists())
            usage.return_value.free += archive.stat().st_size
            products.keep_dev(archive, dest)
            self.assertEqual((dest / archive.name).read_text(), archive.read_text())

    def test_failed_dev_build_never_keeps_a_partial_archive(self):
        _, dest = self.compile("dev-landing-compile", status=1)
        self.assertFalse(dest.exists())




def _run_one_parallel_case(item):
    cls_name, method_name = item
    case = globals()[cls_name](method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _maybe_run_parallel() -> None:
    import concurrent.futures as _cf
    import multiprocessing as _mp
    import os as _os
    import sys as _sys
    import threading as _th
    import time as _time

    if (
        len(_sys.argv) != 1
        or _os.environ.get("CMUX_TEST_NIGHTLY_PRODUCT_RETENTION_SERIAL") == "1"
        or _th.active_count() != 1
        or _mp.current_process().daemon
        or not hasattr(_os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_os.cpu_count() or 1, 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = _time.monotonic()
    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = total_xfail = total_xpass = 0
    ctx = _mp.get_context("fork")
    with _cf.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_parallel_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = _time.monotonic() - started
    out = _sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nERROR: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\nFAIL: " + desc + "\n" + "-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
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
    _sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
