#!/usr/bin/env python3
"""scripts/ci/app_build_manifest.py: manifest/item fields, write-once, and every error exits 0."""
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
import multiprocessing
import threading
import time

HERE = Path(__file__).resolve().parent
SCRIPT = HERE.parent / "scripts" / "ci" / "app_build_manifest.py"
DIGEST = "ab" * 32
# A fake store: a directory; the fake uploader writes the key only if absent, exit 3 if present.
FAKE = """import sys, os
src, key = sys.argv[1], sys.argv[2]
dest = os.path.join(os.environ["STORE"], key.replace("/", "__"))
if os.path.exists(dest): sys.exit(3)
open(dest, "wb").write(open(src, "rb").read())
"""


class ManifestTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        root = Path(self.tmp.name)
        self.store = root / "store"
        self.store.mkdir()
        (root / "fake.py").write_text(FAKE)
        self.out = root / "nightly-out"
        self.out.mkdir()
        self.dmg = self.out / "cmux-nightly-next-macos-arm64-7.dmg"
        self.dmg.write_bytes(b"dmg bytes")
        self.item = b"<item>\n  <sparkle:version>7</sparkle:version>\n  <enclosure url=\"https://x/cmux-nightly-next-macos-arm64-7.dmg\" sparkle:edSignature=\"sig\"/>\n</item>"
        (self.out / "appcast-arm64.xml").write_bytes(b"<rss><channel>" + self.item + b"</channel></rss>")
        self.env = {**os.environ, "STORE": str(self.store), "APP_INPUT_DIGEST": DIGEST, "HEAD_SHA": "c" * 40,
                    "BUILD_SHA": "c" * 40, "DMG": str(self.dmg), "RUN_ID": "99",
                    "NIGHTLY_NEXT_R2_PREFIX": "nightly-next/",
                    "MANIFEST_UPLOADER": f"{sys.executable} {root / 'fake.py'}"}

    def run_script(self, **override):
        env = {**self.env, **override}
        return subprocess.run([sys.executable, str(SCRIPT)], env=env, capture_output=True, text=True, timeout=60)

    def stored(self):
        return self.store / f"nightly-next__builds__app__{DIGEST}__manifest.json"

    def stored_item(self):
        return self.store / f"nightly-next__builds__app__{DIGEST}__item.xml"

    def one_job(self):
        self.dmg = self.dmg.with_name("cmux-nightly-next-macos-arm64-9901.dmg")
        self.dmg.write_bytes(b"published fixture")
        self.env.update(DMG=str(self.dmg), NOTARY_SUBMISSION_ID="", GITHUB_RUN_ID="99", GITHUB_RUN_ATTEMPT="1",
                        GITHUB_JOB="nightly-next-one", GITHUB_EVENT_NAME="push", GITHUB_REF="refs/heads/nightly-next",
                        GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_SHA=self.env["BUILD_SHA"],
                        NIGHTLY_BUILD="9901", RUNNER_TEMP=self.tmp.name)
        return Path(self.tmp.name) / "accepted-dmg-9901"

    def test_one_job_reports_its_accepted_dmg_receipt(self):
        receipt = self.one_job()
        submission = "05b42118-ef2d-420f-a033-47839bb7d710"
        receipt.write_text(submission + "\n")
        self.assertEqual(self.run_script().returncode, 0)
        self.assertEqual(json.loads(self.stored().read_text())["notarization_submission_id"], submission)

    def test_receipt_is_optional_and_bound_to_one_fresh_push(self):
        receipt = self.one_job()
        receipt.write_text("05b42118-ef2d-420f-a033-47839bb7d710\n")
        for override in ({"GITHUB_RUN_ATTEMPT": "2"}, {"GITHUB_RUN_ID": "98"}, {"NIGHTLY_BUILD": "9801"},
                         {"GITHUB_JOB": "publish-nightly"}, {"GITHUB_SHA": "d" * 40},
                         {"GITHUB_EVENT_NAME": "workflow_dispatch"}, {"GITHUB_REF": "refs/heads/main"},
                         {"DMG": str(receipt.parent / "cmux-arm64-7.dmg")}, {"RUNNER_TEMP": ""}):
            with self.subTest(override=override):
                self.assertEqual(self.run_script(**override).returncode, 0)
                if "DMG" in override:
                    self.assertFalse(self.stored().exists())
                    continue
                self.assertIsNone(json.loads(self.stored().read_text())["notarization_submission_id"])
                self.stored().unlink()
        receipt.write_text("invalid receipt")
        self.assertEqual(self.run_script().returncode, 0)
        self.assertIsNone(json.loads(self.stored().read_text())["notarization_submission_id"])
        self.stored().unlink()
        receipt.unlink()
        self.assertEqual(self.run_script().returncode, 0)
        self.assertIsNone(json.loads(self.stored().read_text())["notarization_submission_id"])

    def test_fields(self):
        result = self.run_script(NOTARY_SUBMISSION_ID="sub-1")
        self.assertEqual(result.returncode, 0, result.stderr)
        manifest = json.loads(self.stored().read_text())
        import hashlib
        self.assertEqual(manifest["schema"], 1)
        self.assertEqual(manifest["app_input_digest"], DIGEST)
        self.assertEqual(manifest["commit"], "c" * 40)
        self.assertEqual(manifest["bundle_sha256"], hashlib.sha256(b"dmg bytes").hexdigest())
        self.assertEqual(manifest["notarization_submission_id"], "sub-1")
        self.assertEqual(manifest["run_id"], "99")
        self.assertRegex(manifest["built_at"], r"^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$")

    def test_publishes_the_exact_signed_item(self):
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.stored_item().read_bytes(), self.item)

    def test_write_once(self):
        self.run_script(RUN_ID="1")
        first = self.stored().read_text()
        first_item = self.stored_item().read_bytes()
        result = self.run_script(RUN_ID="2")
        self.assertEqual(result.returncode, 0)
        self.assertIn("exists", result.stdout)
        self.assertEqual(self.stored().read_text(), first)
        self.assertEqual(self.stored_item().read_bytes(), first_item)

    def test_missing_signed_item_does_not_block_the_manifest(self):
        (self.out / "appcast-arm64.xml").unlink()
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.stored().exists())
        self.assertFalse(self.stored_item().exists())

    def test_errors_exit_zero(self):
        for override in ({"MANIFEST_UPLOADER": f"{sys.executable} -c raise SystemExit(7)"},
                         {"MANIFEST_UPLOADER": "/nonexistent/uploader"},
                         {"DMG": "/nonexistent.dmg"}, {"APP_INPUT_DIGEST": "unknown"},
                         {"BUILD_SHA": "d" * 40}):
            result = self.run_script(**override)
            self.assertEqual(result.returncode, 0, (override, result.stderr))
            self.assertIn("skipped", result.stdout)
        self.assertFalse(self.stored().exists())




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
        and os.environ.get('TEST_CI_APP_BUILD_MANIFEST_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
