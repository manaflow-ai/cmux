#!/usr/bin/env python3
"""Nightly app reuse, both ways: the inputs that must rebuild it and the edits that must not.

Leo, 2026-12-05: "Imagine two commits that differ only in documentation or unrelated tooling. Their
application build inputs may be identical. We should reuse the existing eligible build instead of
compiling the application again." and "Add regression tests for both unnecessary invalidation and
incorrect reuse."

Two keys name a nightly app build: job_input_fingerprint.py nightly-release-product (the lookup and
record key in nightly-release-product.sh) and app_input_digest.py (the write-once build manifest's
key). Both are checked here against the same edits:

- Unnecessary invalidation: each edit below is one a real nightly-next push made on its own between
  2026-11-29 and 2026-12-05 (a measurement script, a package's test target, an unrelated workflow,
  a repo test), plus a commit that only restores an earlier tree. None reaches the app bundle, so
  neither key may change.
- Incorrect reuse: an edit that changes what the build reads must change both keys, including the
  ones a path-and-blob list can miss: a submodule bump, an executable bit, a rename that keeps the
  bytes, a lockfile, the Xcode pin, the model catalog the app bundles from web/.
"""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import concurrent.futures
import math
import multiprocessing
import threading
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(ROOT / "tests"))
import app_build_manifest  # noqa: E402
import nightly_mobile_host_reuse as host  # noqa: E402
import shadow_release_publisher as publisher  # noqa: E402
import job_input_fingerprint as fingerprint  # noqa: E402
from test_nightly_release_product_key import FLAGS, NIGHTLY_FILES, TOOLCHAIN, git, git_fixture_env  # noqa: E402

DIGEST = ROOT / "scripts/ci/app_input_digest.py"
FILES = {
    **NIGHTLY_FILES,
    # The real workflow names the Xcode pin, so it is in the digest's CI closure too.
    ".github/workflows/nightly.yml": "name: Nightly macOS build\n# scripts/ci/xcode-pins.txt\n# python3 scripts/ci/pack_app.py\n",
    # The real list reaches outside the app's trees: the cmux-vm CLI the client build bundles and a gate script.
    "scripts/cmux-next/cmux-tui-tree-inputs.txt": ("tree cmux-tui\nblob backend/catalog/ops.json\ntree workers/cmux-vm/cli\n"
                                                   "blob scripts/cmux-next/tests/run-v2-gates.test.sh\n"),
    "workers/cmux-vm/cli/src/lib.rs": "pub fn cli() {}\n",
    "workers/site/index.ts": "site\n",
    "scripts/cmux-next/tests/run-v2-gates.test.sh": "gates\n",
    "scripts/cmux-next/tests/other.test.sh": "other\n",
    # A CI script that imports a sibling by module name only.
    "scripts/ci/pack_app.py": "import sys\nsys.path.insert(0, '.')\nimport pack_helpers\n",
    "scripts/ci/pack_helpers.py": "LEVEL = 1\n",
    "README.ja.md": "readme\n",
    "scripts/measure/newtab-chat-view-nightly.py": "print('measure')\n",
    "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/EditKeysTests.swift": "let t = 1\n",
    ".github/workflows/cmux-next-ios-kit.yml": "name: ios kit\n",
    "tests/test_ci_owned_mac_jobs_no_sudo.py": "x = 1\n",
    "scripts/ci/xcode-pins.txt": "17F45\n",
    "Packages/macOS/CmuxNext/Package.resolved": "{}\n",
    "cmux-tui/Cargo.lock": "# lock\n",
    "scripts/cmux-next/build-step.sh": "echo build\n",
}


class NightlyFixture(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        git_fixture_env.init_repo(self.root)
        for name, text in FILES.items():
            self.write(name, text)
        self.commit()

    def tearDown(self):
        self.tmp.cleanup()

    def write(self, name: str, text: str) -> None:
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def append(self, name: str, text: str = "// changed\n") -> None:
        path = self.root / name
        self.write(name, (path.read_text() if path.exists() else "") + text)

    def commit(self, message: str = "c") -> None:
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "--allow-empty", "-m", message)


class BothWays(NightlyFixture):
    def keys(self) -> tuple[str, str]:
        extra = [f"{name}={value}" for name, value in {**TOOLCHAIN, **FLAGS}.items()]
        product = fingerprint.fingerprint(str(self.root), "HEAD", "nightly-release-product", extra)[0]
        env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        digest = subprocess.run([sys.executable, "-I", str(DIGEST), "--ref", "HEAD"], cwd=self.root, env=env,
                                check=True, capture_output=True, text=True).stdout.strip()
        return product, digest

    def assertKeysSame(self, before: tuple[str, str], what: str) -> tuple[str, str]:
        after = self.keys()
        self.assertEqual(after[0], before[0], f"product key rebuilt the app for {what}")
        self.assertEqual(after[1], before[1], f"app input digest rebuilt the app for {what}")
        return after

    def assertKeysChanged(self, before: tuple[str, str], what: str) -> tuple[str, str]:
        after = self.keys()
        self.assertNotEqual(after[0], before[0], f"product key would reuse an app built without {what}")
        self.assertNotEqual(after[1], before[1], f"app input digest would reuse an app built without {what}")
        return after

    # Unnecessary invalidation.

    def test_measured_non_input_pushes_keep_both_keys(self):
        before = self.keys()
        for name in ("scripts/measure/newtab-chat-view-nightly.py",
                     "Packages/macOS/CmuxNext/Tests/CmuxNextAppTests/EditKeysTests.swift",
                     ".github/workflows/cmux-next-ios-kit.yml", "tests/test_ci_owned_mac_jobs_no_sudo.py",
                     "docs/guide.md", "README.md", "README.ja.md", "scripts/cmux-next/tests/other.test.sh"):
            with self.subTest(path=name):
                self.append(name, "# changed\n")
                self.commit()
                before = self.assertKeysSame(before, name)

    def test_a_commit_that_restores_an_earlier_tree_keys_like_it(self):
        before = self.keys()
        self.append("Packages/macOS/CmuxNext/Sources/App/App.swift")
        self.commit("change")
        git(self.root, "revert", "--no-edit", "HEAD")
        self.assertKeysSame(before, "a revert to an earlier tree")

    def test_another_commit_message_and_author_key_the_same(self):
        before = self.keys()
        git(self.root, "-c", "user.name=Other", "-c", "user.email=o@example.com", "commit", "-q",
            "--allow-empty", "-m", "another message")
        self.assertKeysSame(before, "a commit with the same tree")

    # Incorrect reuse.

    def test_app_build_inputs_change_both_keys(self):
        before = self.keys()
        for name in ("Packages/macOS/CmuxNext/Sources/App/App.swift", "cmux.xcodeproj/project.pbxproj",
                     "cmux-tui/src/main.rs", "webviews/src/app.ts", "scripts/ci/xcode-pins.txt",
                     "Packages/macOS/CmuxNext/Package.resolved", "cmux-tui/Cargo.lock",
                     "scripts/cmux-next/build-step.sh", ".github/workflows/nightly.yml",
                     "web/data/model-catalog/models.json", "workers/cmux-vm/cli/src/lib.rs",
                     "plans/cmux-next/daemon-capabilities.json", "scripts/cmux-next/tests/run-v2-gates.test.sh",
                     "scripts/ci/pack_helpers.py"):
            with self.subTest(path=name):
                self.append(name)
                self.commit()
                before = self.assertKeysChanged(before, name)

    def test_an_executable_bit_changes_both_keys(self):
        before = self.keys()
        os.chmod(self.root / "scripts/cmux-next/build-step.sh", 0o755)
        self.commit()
        self.assertKeysChanged(before, "the build script's executable bit")

    def test_a_rename_that_keeps_the_bytes_changes_both_keys(self):
        before = self.keys()
        git(self.root, "mv", "Packages/macOS/CmuxNext/Sources/App/App.swift",
            "Packages/macOS/CmuxNext/Sources/App/Main.swift")
        self.commit()
        self.assertKeysChanged(before, "a renamed app source")

    def test_a_submodule_bump_changes_both_keys(self):
        def gitlink(oid: str) -> None:
            git(self.root, "update-index", "--add", "--cacheinfo", f"160000,{oid},ghostty")
            git(self.root, "commit", "-q", "-m", "bump ghostty")
        gitlink("1" * 40)
        before = self.keys()
        gitlink("2" * 40)
        self.assertKeysChanged(before, "a ghostty submodule bump")


PLANNER = ROOT / "scripts/measure/nightly-evidence-plan.py"
HOST_TOOLCHAIN = "a" * 64


class EvidencePlan(NightlyFixture):
    def setUp(self):
        super().setUp()
        snapshot = tempfile.TemporaryDirectory()
        self.addCleanup(snapshot.cleanup)
        self.store = Path(snapshot.name)
        self.original = self.edit("cmux-next-ios/rust/src.rs")
        planned = self.plan()
        self.digest = planned["app_input_digest"]
        self.dmg = self.store / "cmux-nightly-next-macos-arm64-7701.dmg"
        self.dmg.write_bytes(b"fixture")
        _, self.record = app_build_manifest.build_manifest(dict(
            APP_INPUT_DIGEST=self.digest, HEAD_SHA=self.original, BUILD_SHA=self.original,
            DMG=str(self.dmg), RUN_ID="77", NOTARY_SUBMISSION_ID="submission"))
        self.manifest = self.store / "builds/app" / self.digest / "manifest.json"
        self.manifest.parent.mkdir(parents=True)
        self.manifest.write_text(json.dumps(self.record))
        source = planned["mobile_host"]["source"]
        key = "b" * 64
        (self.store / "host.env").write_text(f"source={source}\nkey={key}\ntoolchain={HOST_TOOLCHAIN}\n")
        cache = self.store / ".nightly-mobile-host"
        cache.mkdir()
        self.binary = cache / host.BINARY
        self.binary.write_bytes(b"mobile")
        (cache / (host.BINARY + ".ref")).write_text(self.original)
        (cache / "manifest.json").write_text(json.dumps(dict(
            key=key, sha256=host.digest(b"mobile"), ref_sha256=host.digest(self.original.encode()))))

    def edit(self, name):
        self.append(name, "# change\n")
        self.commit(name)
        return git(self.root, "rev-parse", "HEAD").strip()

    def plan(self, *options, code=0, candidate="HEAD"):
        sha = git(self.root, "rev-parse", candidate).strip()
        result = subprocess.run([sys.executable, "-IB", PLANNER, self.store, "--candidate", sha,
                                 "--toolchain", HOST_TOOLCHAIN, *options], cwd=self.root, timeout=20,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return json.loads(result.stdout)

    def test_docs_reuse_complete_output_and_package_edit_keeps_host(self):
        docs = self.edit("docs/guide.md")
        self.edit("scripts/ci/pack_helpers.py")
        decision = self.store / "decision.env"
        decision.write_text(f"app_input_digest_sha={docs}\napp_input_digest={self.digest}\nskip_unchanged=true\n"
                            f"published_sha={self.original}\nwould_reuse=true\n")
        plan = self.plan("--decision", decision, candidate=docs)
        self.assertTrue(plan["agrees_with_skip"])
        self.assertTrue(plan["agrees_with_inputs"])
        self.assertEqual(plan["app"]["producer"], self.original)
        self.assertEqual(plan["would_run"], [])
        package = self.plan()
        self.assertNotEqual(package["app_input_digest"], self.digest)
        self.assertEqual(package["app"]["status"], "missing")
        self.assertEqual(package["mobile_host"]["status"], "completed")
        self.assertEqual(package["would_run"], ["build-nightly-app"])
        self.edit("cmux-next-ios/rust/src.rs")
        self.assertEqual(self.plan()["would_run"], ["build-mobile-host", "build-nightly-app"])

    def test_saved_input_plan_keeps_attempt_and_distinguishes_forced_build(self):
        docs = self.edit("docs/guide.md")
        decision = self.store / "plan.json"
        row = dict(schema=1, mode="observe", head=docs, app_input_digest=self.digest,
                   published_sha=self.original, published_digest=self.digest,
                   skip_unchanged=False, run_id="77", run_attempt=2, next="check_published_artifact")
        decision.write_text(json.dumps(row))
        plan = self.plan("--decision", decision)
        self.assertEqual((plan["run_id"], plan["run_attempt"]), ("77", 2))
        self.assertTrue(plan["agrees_with_inputs"])
        self.assertFalse(plan["agrees_with_skip"])
        self.assertEqual(plan["would_run"], [])
        decision.write_text(json.dumps(dict(row, run_attempt=True)))
        self.assertEqual(self.plan("--decision", decision, code=2)["status"], "invalid")

    def comparison(self, head):
        pick = publisher.pick([head], lambda _: self.digest, lambda _: self.manifest.read_bytes(), "")
        real = dict(source_commit=head, digest=self.digest, build=7701, bundle_sha256=self.record["bundle_sha256"])
        row = publisher.compare(pick, real, head, "77", "2026-01-01T00:00:00Z")
        row.update(comparison_target="publication", plan=dict(
            schema=1, mode="observe", head=head, app_input_digest=self.digest, candidate_build=7701,
            published_build=7701, next="verify_artifact" if pick["notarization_submission_id"] else "locate_notarization"))
        return row

    def audit(self, row, *args, code=0):
        path = self.store / "publication.json"
        path.write_text(json.dumps(row))
        return self.plan("--comparison", path, *args, code=code)

    def test_publication_keeps_producer_and_requires_bytes_and_attempt(self):
        landing = self.edit("docs/guide.md")
        row = self.comparison(landing)
        self.assertEqual(self.audit(row)["publication"]["next"], "resolve_attempt")
        row["run_attempt"] = 2
        audit = self.audit(row)["publication"]
        self.assertEqual((audit["built_commit"], audit["source_commit"]), (self.original, landing))
        self.assertEqual((audit["next"], audit["run_attempt"]), ("verify_artifact", 2))
        self.dmg.write_bytes(b"other")
        damaged = self.audit(row)
        self.assertEqual(damaged["app"]["status"], "invalid")
        self.assertEqual(damaged["publication"]["next"], "locate_head_artifact")

    def test_publication_with_no_notary_or_local_bytes_stops_before_verification(self):
        self.manifest.write_text(json.dumps(dict(self.record, notarization_submission_id=None)))
        row = self.comparison(self.original)
        self.manifest.unlink()
        self.dmg.unlink()
        plan = self.audit(row)
        self.assertEqual(plan["app"]["status"], "missing")
        self.assertEqual(plan["publication"]["next"], "locate_notarization")
        self.assertIsNone(plan["publication"]["run_attempt"])
        row["plan"]["next"] = "verify_artifact"
        self.assertEqual(self.audit(row, code=2)["status"], "invalid")

    def test_reject_conflicting_publication_and_cross_attempt_join(self):
        row = dict(self.comparison(self.original), run_attempt=1)
        for patch in (dict(comparison_target="current_feed"), dict(schema=True), dict(match_by="build"),
                      dict(plan=dict(row["plan"], candidate_build=7702)), dict(run_attempt=0),
                      dict(real=dict(row["real"], source_commit=[])),
                      dict(real=dict(row["real"], bundle_sha256="e" * 64))):
            with self.subTest(patch=patch):
                self.assertEqual(self.audit(dict(row, **patch), code=2)["status"], "invalid")
        path = self.store / "decision.json"
        path.write_text(json.dumps(dict(schema=1, mode="observe", head=self.original, app_input_digest=self.digest,
                                        skip_unchanged=False, run_id="77", run_attempt=2)))
        self.assertEqual(self.audit(row, "--decision", path, code=2)["status"], "invalid")
        path.write_text(json.dumps(dict(schema=1, mode="observe", head=self.original, app_input_digest=self.digest,
                                        skip_unchanged=False)))
        self.assertEqual(self.audit(row, "--decision", path, code=2)["status"], "invalid")

    def test_incomplete_evidence_cannot_skip_work(self):
        self.manifest.write_text(json.dumps(dict(self.record, notarization_submission_id=None)))
        self.assertEqual(self.plan()["would_run"], ["locate-notarization"])
        self.dmg.write_bytes(b"corrupted")
        self.binary.write_bytes(b"corrupted")
        bad = self.plan()
        self.assertEqual([bad[k]["status"] for k in ("app", "mobile_host")], ["invalid"] * 2)
        self.assertEqual(bad["would_run"], ["build-mobile-host", "build-nightly-app"])
        self.manifest.unlink()
        self.manifest.symlink_to(self.store / "unreadable")
        self.assertEqual(self.plan()["app"]["status"], "unavailable")

    def test_missing_local_inputs_and_read_only_snapshot(self):
        def inventory():
            return {p: p.read_bytes() for p in self.store.rglob("*") if p.is_file()}

        before = inventory()
        self.assertEqual(self.plan()["app"]["status"], "completed")
        self.assertEqual(inventory(), before)
        self.assertEqual(git(self.root, "status", "--porcelain"), "")
        self.assertEqual(self.plan(candidate="0" * 40, code=2)["status"], "unavailable")
        self.manifest.write_text('{"schema": 1, "schema": 1}')
        self.assertEqual(self.plan()["app"]["status"], "invalid")

    def test_wrong_digest_producer_and_toolchain(self):
        other = self.edit("scripts/ci/pack_helpers.py")
        self.manifest.write_text(json.dumps(dict(self.record, commit=other)))
        plan = self.plan("--toolchain", "c" * 64, candidate=self.original)
        self.assertEqual(plan["app"]["status"], "invalid")
        self.assertEqual(plan["mobile_host"]["status"], "missing")
        decision = self.store / "decision.env"
        decision.write_text(f"app_input_digest_sha={other}\napp_input_digest={self.digest}\nskip_unchanged=true\n")
        self.assertEqual(self.plan("--decision", decision, code=2)["status"], "invalid")
        self.assertEqual(self.plan("--decision", decision, code=2, candidate=self.original)["status"], "invalid")


class KeysAgree(unittest.TestCase):
    """At this checkout, the digest hashes every file the nightly product key lists by name (the bundled
    cmux-tui tree's inputs, the bundled release notes, the files the Xcode project names, the Release
    compile's list): a listed file only one key reads is one the other would reuse a stale app across."""

    def test_the_digest_reads_every_file_the_product_key_lists(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("app_input_digest", DIGEST)
        digest = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(digest)
        cwd = os.getcwd()
        os.chdir(ROOT)
        try:
            entries = digest.tree_entries("HEAD")
            keeps = fingerprint.product_keeps(str(ROOT), "HEAD")
        finally:
            os.chdir(cwd)
        # A listed entry inside a tree the digest denies (workers/cmux-vm/cli in workers/) is the case a
        # deny list gets wrong; inside the app's own trees the digest may be finer than the product key
        # (package tests, scripts/cmux-next/tests). Markdown inside a listed tree is not compiled.
        reaches = {keep for keep in keeps if digest.deny_root(keep) not in (None, keep)}
        self.assertIn("workers/cmux-vm/cli", reaches)
        files = [path for path in entries if any(path == keep or path.startswith(keep + "/") for keep in reaches)
                 and not path.endswith(".md")]
        missed = [path for path in files if not digest.digest_reads(path, keeps, set())]
        self.assertGreater(len(files), 10)
        self.assertEqual(missed[:20], [], f"{len(missed)} listed product inputs the digest skips")


def _available_cpus() -> int:
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                return max(1, math.ceil(quota / period))
    except OSError:
        pass
    try:
        if hasattr(os, "sched_getaffinity"):
            return max(1, len(os.sched_getaffinity(0)))
    except OSError:
        pass
    return max(1, os.cpu_count() or 1)


def _run_one_case(item: tuple[str, str]):
    cls_name, method_name = item
    cls = globals()[cls_name]
    case = cls(method_name)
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
    if (
        len(sys.argv) != 1
        or os.environ.get("TEST_NIGHTLY_REUSE_BOTH_WAYS_SERIAL") == "1"
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        return
    loader = unittest.defaultTestLoader
    work: list[tuple[str, str]] = []
    for name, obj in list(globals().items()):
        if isinstance(obj, type) and issubclass(obj, unittest.TestCase) and obj is not unittest.TestCase:
            if obj.__module__ != __name__:
                continue
            for method in loader.getTestCaseNames(obj):
                work.append((name, method))
    workers = min(_available_cpus(), 8, len(work))
    if workers <= 1 or len(work) < 4:
        return
    started = time.monotonic()
    total_run = 0
    all_failures: list[tuple[str, str]] = []
    all_errors: list[tuple[str, str]] = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0
    ctx = multiprocessing.get_context("fork")
    with concurrent.futures.ProcessPoolExecutor(max_workers=workers, mp_context=ctx) as pool:
        for ran, fails, errs, sk, xf, xp in pool.map(_run_one_case, work):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    elapsed = time.monotonic() - started
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err + ("" if err.endswith("\n") else "\n"))
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    if ok:
        out.write("OK")
    else:
        out.write("FAILED")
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
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    _maybe_run_parallel()
    unittest.main()
