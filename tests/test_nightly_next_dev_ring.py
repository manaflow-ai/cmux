#!/usr/bin/env python3
"""NIGHTLY_NEXT_DEV_RING is read live at publish time (scripts/ci/nightly_next_dev_ring.sh).

2026-10-27: run 40454745365 was created at 05:20Z with the ring on and published on attempt 2 at
08:39Z, after the ring was turned off at 08:28Z. A re-run keeps its `vars` snapshot, so it tagged
both feeds cmux-next-dev again and the shipped cmux NIGHTLY app was offered nothing new. Every
publish step that tags items now reads the switch live; a refused read is off, loudly.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from nightly_workflow_text import nightly_text, write_out_step_aliases  # noqa: E402
import multiprocessing
import threading
import time

SCRIPT = ROOT / "scripts/ci/nightly_next_dev_ring.sh"
RING = ROOT / "scripts/ci/nightly_next_ring.py"

# A stand-in gh: prints FAKE_VALUE, or fails the way `gh api` does with FAKE_ERROR.
FAKE_GH = """#!/usr/bin/env bash
echo "$GH_TOKEN $*" >> "$FAKE_LOG"
if [ -n "${FAKE_ERROR:-}" ]; then echo "$FAKE_ERROR" >&2; exit 1; fi
if [ -n "${FAKE_FLAKY:-}" ]; then
  n="$(cat "$FAKE_FLAKY")"
  if [ "$n" -gt 0 ]; then echo "$((n - 1))" > "$FAKE_FLAKY"; echo "net/http: TLS handshake timeout" >&2; exit 1; fi
fi
echo "$FAKE_VALUE"
"""


class LiveReadTests(unittest.TestCase):
    def read(self, value="", error="", token="app-token", flaky=0):
        with tempfile.TemporaryDirectory() as tmp:
            gh = Path(tmp) / "gh"
            gh.write_text(FAKE_GH)
            gh.chmod(gh.stat().st_mode | stat.S_IXUSR)
            out, log = Path(tmp) / "out", Path(tmp) / "log"
            out.touch()
            log.touch()
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}", "RING_TOKEN": token,
                   "GITHUB_REPOSITORY": "o/r", "FAKE_VALUE": value, "FAKE_ERROR": error, "FAKE_LOG": str(log),
                   "DEV_RING_READ_BACKOFF_SECONDS": "0 0 0"}
            if flaky:
                (Path(tmp) / "flaky").write_text(str(flaky))
                env["FAKE_FLAKY"] = str(Path(tmp) / "flaky")
            result = subprocess.run(["bash", str(SCRIPT), "--github-output", str(out)],
                                    env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0, result.stderr)
            return out.read_text(), result.stdout, log.read_text()

    def test_on_reads_on(self):
        output, _, calls = self.read("on")
        self.assertEqual(output, "mode=on\n")
        self.assertIn("app-token api repos/o/r/actions/variables/NIGHTLY_NEXT_DEV_RING", calls)

    def test_off_or_anything_else_reads_off(self):
        for value in ("off", "On", "", "yes"):
            self.assertEqual(self.read(value)[0], "mode=off\n", value)
        self.assertEqual(self.read(" on \n")[0], "mode=on\n")

    def test_unset_reads_off_quietly(self):
        output, stdout, _ = self.read(error="gh: Not Found (HTTP 404)")
        self.assertEqual(output, "mode=off\n")
        self.assertNotIn("::warning", stdout)

    def test_a_refused_read_is_off_and_loud(self):
        output, stdout, _ = self.read(error="gh: Resource not accessible by integration (HTTP 403)")
        self.assertEqual(output, "mode=off\n")
        self.assertIn("::warning title=DEV ring::DEV ring: live read refused (gh: Resource not accessible", stdout)
        self.assertIn("using off", stdout)

    def test_a_transient_read_failure_is_read_again(self):
        # Run 46222275131 (2026-11-29): one TLS handshake timeout on a variable read refused a good build.
        output, stdout, calls = self.read("on", flaky=2)
        self.assertEqual(output, "mode=on\n")
        self.assertEqual(calls.count("NIGHTLY_NEXT_DEV_RING"), 3)
        self.assertIn("again in 0s", stdout)
        output, stdout, calls = self.read("on", flaky=9)
        self.assertEqual(output, "mode=off\n")
        self.assertEqual(calls.count("NIGHTLY_NEXT_DEV_RING"), 4)
        self.assertIn("live read refused (net/http: TLS handshake timeout", stdout)

    def test_a_refusal_is_not_read_again(self):
        _, _, calls = self.read(error="gh: Resource not accessible by integration (HTTP 403)")
        self.assertEqual(calls.count("NIGHTLY_NEXT_DEV_RING"), 1)

    def test_no_token_is_off_and_loud_without_a_call(self):
        output, stdout, calls = self.read("on", token="")
        self.assertEqual(output, "mode=off\n")
        self.assertIn("DEV ring: live read refused (no release App token), using off", stdout)
        self.assertEqual(calls, "")


def feed(*items: tuple[str, str]) -> str:
    body = "".join(
        f"<item><sparkle:channel>{channel}</sparkle:channel><sparkle:version>{build}</sparkle:version>"
        f'<enclosure url="https://files-next.cmux.com/nightly-next/next/cmux-nightly-next-macos-arm64-{build}.dmg"/></item>\n'
        for build, channel in items)
    return f'<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel>\n{body}</channel></rss>\n'


class StaleSnapshotTests(unittest.TestCase):
    """A build tagged Dev from a stale snapshot goes out on cmux-next once the live read is off."""

    def retag(self, text: str, mode: str) -> str:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "appcast-arm64.xml"
            path.write_text(text)
            (Path(tmp) / "verdicts").mkdir()
            result = subprocess.run([sys.executable, str(RING), "retag", "--feed", str(path), "--out", str(path),
                                     "--mode", mode, "--verdicts-base", tmp], capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0, result.stderr)
            return path.read_text()

    def test_the_stale_dev_tag_is_replaced_when_the_ring_reads_off(self):
        out = self.retag(feed(("4045474536502", "cmux-next-dev")), "off")
        self.assertEqual(re.findall(r"<sparkle:channel>([^<]*)</sparkle:channel>", out), ["cmux-next"])
        out = self.retag(feed(("4045474536502", "cmux-next")), "on")
        self.assertEqual(re.findall(r"<sparkle:channel>([^<]*)</sparkle:channel>", out), ["cmux-next-dev"])


class WorkflowTests(unittest.TestCase):
    def job(self, name: str) -> str:
        text = write_out_step_aliases(nightly_text())
        start = text.index(f"\n  {name}:")
        following = re.search(r"\n  [a-z0-9-]+:\n", text[start + 1:])
        return text[start:start + 1 + following.start()] if following else text[start:]

    def test_no_publish_step_reads_the_ring_from_the_run_snapshot(self):
        for name in ("publish-nightly", "republish-nightly-deltas"):
            job = self.job(name)
            self.assertNotIn("vars.NIGHTLY_NEXT_DEV_RING", job, name)
            self.assertIn("nightly_next_dev_ring.sh --github-output", job, name)

    def test_publish_nightly_tags_from_the_live_read_before_anything_goes_out(self):
        job = self.job("publish-nightly")
        read = job.index("- name: Read the Dev ring switch live")
        self.assertIn("RING_TOKEN: ${{ steps.writer-token.outputs.token }}", job[read:read + 600])
        tag = job.index("- name: Tag the new build's items from the live Dev ring switch")
        step = job[tag:job.index("\n      - ", tag + 1)]
        self.assertIn("DEV_RING: ${{ steps.ring.outputs.mode || 'off' }}", step)
        self.assertIn('nightly_next_ring.py" retag --feed "nightly-out/$appcast"', step)
        for later in ("- name: Publish the nightly-next download to R2", "- name: Hand the published feed to the GitHub release job",
                      "- name: Upload nightly-next appcasts to R2"):
            self.assertLess(read, tag)
            self.assertLess(tag, job.index(later), later)

    def test_the_delta_feed_uses_the_live_read(self):
        for name in ("republish-nightly-deltas",):
            job = self.job(name)
            self.assertIn("RING_TOKEN: ${{ steps.ring-token.outputs.token }}", job, name)
            self.assertIn("DEV_RING: ${{ steps.ring.outputs.mode || 'off' }}", job, name)
            self.assertLess(job.index("- name: Read the Dev ring switch live"), job.index("DEV_RING: ${{ steps.ring.outputs.mode"))
        # The token step mints the App without a permission filter: its Variables: read stays.
        mint = self.job("republish-nightly-deltas")
        mint = mint[mint.index("name: Mint the release App token that reads the Dev ring switch"):]
        mint = mint[:mint.index("\n      - ")]
        self.assertNotIn("permission-", mint)


    def test_switch_reader_hook_short_circuits_github_api(self):
        with tempfile.TemporaryDirectory() as tmp:
            hook = Path(tmp) / "switch-reader"
            hook.write_text("#!/usr/bin/env bash\nif [ \"$1\" = read ] && [ \"$2\" = dev_ring ]; then echo on; exit 0; fi\nexit 1\n")
            hook.chmod(0o755)
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            calls = Path(tmp) / "gh-calls"
            gh = bin_dir / "gh"
            gh.write_text(f"#!/usr/bin/env bash\necho x >> {calls}\nexit 1\n")
            gh.chmod(0o755)
            out = Path(tmp) / "github-output"
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", NIGHTLY_NEXT_SWITCH_READER=str(hook),
                       GITHUB_REPOSITORY="o/r")
            env.pop("RING_TOKEN", None)
            result = subprocess.run(["bash", str(SCRIPT), "--github-output", str(out)],
                                    env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(out.read_text(), "mode=on\n")
            self.assertFalse(calls.exists())

    def test_switch_reader_hook_exit_3_falls_back_to_github_variable(self):
        with tempfile.TemporaryDirectory() as tmp:
            hook = Path(tmp) / "switch-reader"
            hook.write_text("#!/usr/bin/env bash\nexit 3\n")
            hook.chmod(0o755)
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            gh = bin_dir / "gh"
            gh.write_text("#!/usr/bin/env bash\necho on\n")
            gh.chmod(0o755)
            out = Path(tmp) / "github-output"
            env = dict(os.environ, PATH=f"{bin_dir}:{os.environ['PATH']}", NIGHTLY_NEXT_SWITCH_READER=str(hook),
                       RING_TOKEN="t", GITHUB_REPOSITORY="o/r")
            result = subprocess.run(["bash", str(SCRIPT), "--github-output", str(out)],
                                    env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(out.read_text(), "mode=on\n")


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
        and os.environ.get('TEST_NIGHTLY_NEXT_DEV_RING_SERIAL') != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main())
    unittest.main()
