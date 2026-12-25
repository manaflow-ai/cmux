#!/usr/bin/env python3
"""The warm nightly-next checkout reads GitHub only with the release App's token, never anonymously.

Run 45744507889 (11-26, job "nightly-next-one") failed in "Checkout build ref (warm nightly-next
builder)": its anonymous curl of raw.githubusercontent.com for git_fetch_retry.py got 429 four times and
its anonymous `git fetch` got 403, GitHub's unauthenticated per-IP limit, shared by every job on the Mac.

So the step takes the helper from local objects only, and every github.com transfer it still makes (the
build commit the mirror lacks, submodules a warm slot lacks) carries a read-only installation token of the
release App, minted for this checkout alone in nightly-next-one after the signing-runner claim. Never the
shared cmux-bot token, never the job's GITHUB_TOKEN, never anonymous: a job with no token (build-nightly-app,
whose environment holds no release App key) reads the mirror and refuses the GitHub fetch.

This test reads the steps from nightly.yml and runs the warm step's own `run:` text with the harness of
tests/test_nightly_warm_checkout_borrows_mirror.py (temp mirror, empty slot, local origin). Run it after
changing that step or the mint step: python3 tests/test_nightly_warm_checkout_app_token.py (a few seconds,
git only, no network, no Mac).
"""
from __future__ import annotations

import base64
import importlib.util
import os
import re
import unittest
import multiprocessing
import sys
import threading
import time
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("warm_borrows_mirror", HERE / "test_nightly_warm_checkout_borrows_mirror.py")
harness = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(harness)

JOBS, WARM_STEP, step = harness.JOBS, harness.WARM_STEP, harness.step
MINT_STEP = "Mint the release App token for the warm checkout"
CLAIM = "bash .publish-tooling/scripts/ci/signing-runner-claim.sh"

# Ahead of git: log the auth header every top-level fetch from origin carries, then run git.
HEADER_LOG_GIT = """#!/bin/sh
case " $* " in *" fetch "*" origin "*) echo "origin-fetch: ${GIT_CONFIG_KEY_0:-none} ${GIT_CONFIG_VALUE_0:-none}" >> "$HEADER_LOG" ;; esac
exec "$INNER_GIT" "$@"
"""


class MintStep(unittest.TestCase):
    def steps(self) -> list[dict]:
        return JOBS["nightly-next-one"]["steps"]

    def test_the_helper_never_comes_from_raw_githubusercontent(self) -> None:
        for job in ("build-nightly-app", "nightly-next-one"):
            with self.subTest(job=job):
                script = "\n".join(line for line in step(job, WARM_STEP)["run"].splitlines()
                                    if not line.lstrip().startswith("#"))
                self.assertNotIn("raw.githubusercontent.com", script)
                self.assertNotIn("curl", script)

    def test_the_warm_checkout_reads_only_the_minted_token(self) -> None:
        self.assertEqual(step("build-nightly-app", WARM_STEP)["env"]["FETCH_TOKEN"], "${{ github.token }}")
        env = step("nightly-next-one", WARM_STEP)["env"]
        # The release App's token; the job's own only where no step minted one, never anonymous.
        self.assertEqual(env["FETCH_TOKEN"], "${{ steps.warm-fetch-token.outputs.token || github.token }}")
        for key, value in ((k, str(v)) for k, v in env.items() if k != "FETCH_TOKEN"):
            self.assertNotIn("GITHUB_TOKEN", value)
            self.assertNotIn("github.token", value)
            self.assertNotIn("CMUX_BOT", value.upper())

    def test_the_token_is_the_release_apps_read_only_one(self) -> None:
        mint = step("nightly-next-one", MINT_STEP)
        self.assertEqual(mint["id"], "warm-fetch-token")
        self.assertTrue(mint["uses"].startswith("actions/create-github-app-token@"))
        self.assertEqual(mint["with"]["app-id"], "${{ secrets.CMUX_RELEASE_APP_ID }}")
        self.assertEqual(mint["with"]["private-key"], "${{ secrets.CMUX_RELEASE_APP_KEY }}")
        self.assertEqual(mint["with"]["permission-contents"], "read")
        self.assertEqual(set(k for k in mint["with"] if k.startswith("permission-")), {"permission-contents"})

    def test_the_mint_comes_after_the_claim_and_before_the_checkout(self) -> None:
        names = [s.get("name") for s in self.steps()]
        claim = next(i for i, s in enumerate(self.steps()) if CLAIM in str(s.get("run", "")))
        self.assertLess(claim, names.index(MINT_STEP))
        self.assertEqual(names.index(MINT_STEP) + 1, names.index(WARM_STEP))
        # The claim's tooling checkout survives the warm step's clean.
        self.assertIn("-e /.publish-tooling/", step("nightly-next-one", WARM_STEP)["run"])

    def test_submodules_try_local_objects_with_https_refused_first(self) -> None:
        script = step("nightly-next-one", WARM_STEP)["run"]
        # The first submodule update of the script: other git settings (a low-speed limit) may stand between.
        first = re.search(r"git(?: -c \S+)+ submodule update [^\n]*", script)
        self.assertIsNotNone(first)
        for flag in ("-c protocol.https.allow=never ", "-c core.hooksPath=/dev/null ", " --init --force --no-fetch"):
            self.assertIn(flag, first[0])
        local = first.start()
        self.assertLess(local, script.index("submodule update --init --force --depth=1"))
        self.assertLess(script.index('elif [ -n "${FETCH_TOKEN:-}" ]; then'),
                        script.index("submodule update --init --force --depth=1"))


class WarmCheckoutAppToken(unittest.TestCase):
    setUp = harness.WarmCheckoutBorrowsMirrorTest.setUp
    git = harness.WarmCheckoutBorrowsMirrorTest.git
    commit = harness.WarmCheckoutBorrowsMirrorTest.commit
    commit_after_mirror = harness.WarmCheckoutBorrowsMirrorTest.commit_after_mirror
    fetches = harness.WarmCheckoutBorrowsMirrorTest.fetches
    _run_warm_step = harness.WarmCheckoutBorrowsMirrorTest.run_warm_step

    def run_warm_step(self, **kwargs):
        self.header_log = self.temp / "headers.log"
        wrapper = self.temp / "header-git"
        wrapper.write_text(HEADER_LOG_GIT)
        wrapper.chmod(0o755)
        self.env = {**self.env, "HEADER_LOG": str(self.header_log), "INNER_GIT": harness.REAL_GIT}
        with mock.patch.object(harness, "REAL_GIT", str(wrapper)):
            return self._run_warm_step(**kwargs)

    def headers(self) -> list[str]:
        return self.header_log.read_text().splitlines() if self.header_log.exists() else []

    def test_a_fetch_from_github_carries_the_app_token(self) -> None:
        sha = self.commit_after_mirror()
        result = self.run_warm_step(sha=sha, FETCH_TOKEN="app-token-123")
        expected = base64.b64encode(b"x-access-token:app-token-123").decode()
        self.assertEqual(self.headers(), [f"origin-fetch: http.https://github.com/.extraheader AUTHORIZATION: basic {expected}"])
        encoded = base64.b64encode(b"x-access-token:app-token-123").decode()
        self.assertIn(f"::add-mask::{encoded}", result.stdout)
        self.assertIn(f"commit={sha} source=github", result.stdout)

    def test_without_a_token_the_step_refuses_github_instead_of_fetching_anonymously(self) -> None:
        result = self.run_warm_step(sha=self.commit_after_mirror(), FETCH_TOKEN="", check=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("refusing an anonymous fetch from GitHub", result.stdout)
        self.assertEqual(self.fetches(), [], "the step fetched from origin with no token")

    def test_without_a_token_a_build_the_mirror_holds_still_checks_out(self) -> None:
        result = self.run_warm_step(FETCH_TOKEN="")
        self.assertEqual(self.fetches(), [])
        self.assertEqual(self.headers(), [])
        self.assertIn("source=mirror", result.stdout)

    def test_the_helper_comes_from_the_mirror_when_the_slot_lacks_the_workflow_commit(self) -> None:
        # curl is a stub that fails: a helper that still loads came from local objects.
        result = self.run_warm_step(sha=self.commit_after_mirror(), FETCH_TOKEN="t")
        self.assertNotIn("git_fetch_retry.py unavailable", result.stdout + result.stderr)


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
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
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


def _run_parallel_main(priority_classes=(), serial_methods=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    all_work = []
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
                all_work.append((obj.__name__, method))
    serial_set = set(serial_methods)
    unknown = serial_set - set(all_work)
    if unknown:
        raise ValueError(f"unknown serial_methods: {sorted(unknown)}")
    work = [item for item in all_work if item not in serial_set]
    serial_work = sorted(item for item in all_work if item in serial_set)
    prio = set(priority_classes)
    work.sort(key=lambda item: (0 if item[0] in prio else 1, item[0], item[1]))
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

    for item in serial_work:
        ran, fails, errs, sk, xf, xp = _run_one_parallel_test(item)
        total_run += ran
        all_failures.extend(fails)
        all_errors.extend(errs)
        total_skipped += sk
        total_xfail += xf
        total_xpass += xp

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
        and os.environ.get("TEST_NIGHTLY_WARM_CHECKOUT_APP_TOKEN_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('WarmCheckoutAppToken',), ()))
    unittest.main()
