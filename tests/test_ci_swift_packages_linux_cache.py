#!/usr/bin/env python3
"""Keep the Linux SwiftPM build cache rolling instead of per-commit."""

from pathlib import Path
import json
import os
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/swift-linux-packages.yml"
JOB = "swift-linux-packages"
sys.path.insert(0, str(ROOT / "scripts/ci"))
from pr_test_lanes import Expression, load_yaml


class SwiftLinuxPackagesCacheTests(unittest.TestCase):
    def test_restore_and_save_use_one_rolling_key(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        key_lines = [line.strip() for line in text.splitlines() if line.strip().startswith("key: swift-linux-packages-")]
        self.assertEqual(len(key_lines), 2)
        self.assertEqual(key_lines[0], key_lines[1])
        self.assertNotIn("${{ github.sha }}", key_lines[0])
        for part in ("steps.key.outputs.week", "steps.key.outputs.toolchain", "runner.arch", "matrix.group",
                     "steps.key.outputs.inputs"):
            self.assertIn("${{ %s }}" % part, key_lines[0])

    def test_key_snapshots_checkout_manifests_without_reading_git_metadata(self):
        steps = load_yaml(WORKFLOW)["jobs"][JOB]["steps"]
        command = next(step["run"] for step in steps if step.get("id") == "key")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            package = root / "Packages/Test package"
            package.mkdir(parents=True)
            manifest, resolved = package / "Package.swift", package / "Package.resolved"
            manifest.write_text("manifest v1")
            resolved.write_text("resolved v1")
            sdk = root / "vendor/stack-auth-swift-sdk-prerelease"
            sdk.mkdir(parents=True)
            (root / "cmux-next-ios").mkdir()
            (root / "scripts/ci").mkdir(parents=True)
            listed = root / "scripts/ci/swift-linux-packages.txt"
            listed.write_text("list v1")
            (root / "scripts/ci/swift-test-debug-info.sh").write_text("flags v1")
            tools = root / "bin"
            tools.mkdir()
            swift = tools / "swift"
            swift.write_text("#!/bin/sh\nprintf 'Swift version 6.2\\n'\n")
            swift.chmod(0o755)
            date = tools / "date"
            date.write_text("#!/bin/sh\nif [ \"$*\" = '-u +%F' ]; then echo 2027-01-04; "
                            "else exec /usr/bin/date \"$@\"; fi\n")
            date.chmod(0o755)
            git = tools / "git"
            git.write_text("#!/bin/sh\nprintf 'fatal: detected dubious ownership\\n' >&2\nexit 128\n")
            git.chmod(0o755)
            output = root / "output"
            env = {**os.environ, "PATH": str(tools) + os.pathsep + os.environ["PATH"],
                   "GITHUB_OUTPUT": str(output)}

            def key():
                output.write_text("")
                subprocess.run(["bash", "-e", "-o", "pipefail", "-c", command],
                               cwd=root, env=env, check=True, capture_output=True)
                values = dict(line.split("=", 1) for line in output.read_text().splitlines())
                self.assertIn("inputs", values)
                self.assertEqual(values["week"], "2027-W01")
                self.assertEqual(values["previous_week"], "2026-W53")
                return values["inputs"]

            before = key()
            generated = package / ".build/checkouts/Dependency/Package.swift"
            generated.parent.mkdir(parents=True)
            generated.write_text("generated manifest")
            self.assertEqual(key(), before)
            (package / "source.swift").write_text("unrelated source")
            self.assertEqual(key(), before)
            manifest.write_text("manifest v2")
            changed = key()
            self.assertNotEqual(changed, before)
            resolved.write_text("resolved v2")
            self.assertNotEqual(key(), changed)
            changed = key()
            listed.write_text("list v2")
            self.assertNotEqual(key(), changed)
            sdk_manifest = sdk / "Package.swift"
            sdk_manifest.write_text("SDK manifest v1")
            sdk_key = key()
            sdk_manifest.write_text("SDK manifest v2")
            self.assertNotEqual(key(), sdk_key)
            generated = sdk / ".build/checkouts/Dependency/Package.swift"
            generated.parent.mkdir(parents=True)
            generated.write_text("generated SDK dependency")
            unchanged = key()
            generated.write_text("generated SDK dependency v2")
            self.assertEqual(key(), unchanged)


    def test_shared_sparse_checkout_bootstraps_without_an_overlay(self):
        """A missing overlay must leave the checkout's toolchain and dependency usable."""
        job = load_yaml(WORKFLOW)["jobs"][JOB]
        toolchain = next(s["run"] for s in job["steps"] if s.get("name") == "Swift 6.2 toolchain")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)

            def git(*args):
                return subprocess.check_output(["git", "-C", str(root), *args], text=True).strip()

            git("init", "--quiet")
            for name in ("ensure-swift.sh", "apt-retry.sh", "timeout.sh"):
                target = root / "scripts/ci" / name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes((ROOT / "scripts/ci" / name).read_bytes())
            (root / "excluded").write_text("not a shared input")
            git("add", ".")
            tree = git("write-tree")
            git("config", "core.sparseCheckout", "true")
            (root / ".git/info/sparse-checkout").write_text(job["env"]["SHARED_SPARSE_CHECKOUT"])
            git("read-tree", "--reset", "-u", tree)
            self.assertFalse((root / "excluded").exists())

            # No overlay is laid down. A cached compiler avoids downloads, while missing system
            # packages exercise the bootstrap's apt and timeout helpers through harmless stubs.
            tools = root / "bin"
            tools.mkdir()
            calls = root / "apt-calls"
            stubs = {"dpkg": "exit 1", "dpkg-query": "exit 1", "id": "echo 0",
                     "apt-get": 'echo "$*" >> "$APT_CALLS"',
                     "curl": "exit 99"}
            for name, body in stubs.items():
                path = tools / name
                path.write_text("#!/bin/sh\n" + body + "\n")
                path.chmod(0o755)
            source = (ROOT / "scripts/ci/ensure-swift.sh").read_text()
            version = next(line.split("=", 1)[1].split()[0] for line in source.splitlines()
                           if line.startswith("SWIFT_VERSION="))
            cache = root / "toolcache"
            swift = cache / f"swift-{version}/usr/bin/swift"
            swift.parent.mkdir(parents=True)
            swift.write_text(f"#!/bin/sh\necho 'Swift version {version} (fixture)'\n")
            swift.chmod(0o755)
            output = root / "github-path"
            env = {**os.environ, "PATH": str(tools) + os.pathsep + os.environ["PATH"],
                   "RUNNER_TOOL_CACHE": str(cache), "GITHUB_PATH": str(output),
                   "APT_CALLS": str(calls)}
            env.pop("BASH_ENV", None)
            result = subprocess.run(["bash", "-e", "-o", "pipefail", "-c", toolchain],
                                    cwd=root, env=env, text=True, capture_output=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Swift version " + version, result.stderr)
            self.assertTrue(output.read_text().strip().endswith("/usr/bin"))
            self.assertIn("update", calls.read_text())
            self.assertIn("install", calls.read_text())

    def test_comment_documents_immutable_seed_semantics(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("immutable entry", text)
        self.assertNotIn("restore the newest entry", text)


class SwiftLinuxPackagesListedCacheTests(unittest.TestCase):
    """Every local group restores before it builds and saves after."""

    LISTED = WORKFLOW

    def steps(self):
        return load_yaml(self.LISTED)["jobs"][JOB]["steps"]

    def test_restore_and_save_share_one_key_without_the_commit(self):
        steps = self.steps()
        restore = next(s for s in steps if s.get("id") == "build_cache")
        save = next(s for s in steps if s.get("name") == "Save .build")
        self.assertIn("actions/cache/restore@", restore["uses"])
        self.assertIn("actions/cache/save@", save["uses"])
        self.assertEqual(restore["with"]["key"], save["with"]["key"])
        self.assertEqual(restore["with"]["path"], save["with"]["path"])
        for part in ("week", "toolchain", "inputs"):
            self.assertIn("${{ steps.key.outputs.%s }}" % part, restore["with"]["key"])
        self.assertNotIn("github.sha", restore["with"]["key"])
        self.assertTrue(restore["with"]["restore-keys"].strip())
        names = [s.get("name") or s.get("uses") for s in steps]
        build = next(i for i, s in enumerate(steps) if "package-test-lane.sh" in s.get("run", ""))
        self.assertLess(steps.index(restore), build, names)
        self.assertGreater(steps.index(save), build, names)

    def test_cache_waits_for_the_execution_route(self):
        steps = self.steps()
        fetch = next(s for s in steps if s.get("id") == "fleet")
        key = next(s for s in steps if s.get("id") == "key")
        restore = next(s for s in steps if s.get("id") == "build_cache")
        local = next(s for s in steps if s.get("name") == "package-test-lane.sh suite, every listed package")
        portable = next(s for s in steps if s.get("name") == "Build and test")
        self.assertLess(steps.index(fetch), steps.index(key))
        self.assertLess(steps.index(key), steps.index(restore))
        self.assertLess(steps.index(restore), steps.index(local))
        self.assertLess(steps.index(restore), steps.index(portable))
        for reached in ("0", "1"):
            for group in ("listed", "shared", "stack-auth"):
                for client in ("", "/tmp/client"):
                    with self.subTest(reached=reached, group=group, client=client):
                        context = {"env.REACHED": reached, "matrix.group": group,
                                   "steps.fleet.outputs.client": client}
                        expected = reached == "1" and (group != "listed" or not client)
                        for step in (key, restore):
                            self.assertIs(Expression(step["if"], context).evaluate(), expected)

    def test_previous_week_fallback_keeps_exact_input_identity(self):
        restore = next(s for s in self.steps() if s.get("id") == "build_cache")
        key = restore["with"]["key"]
        previous = key.replace("steps.key.outputs.week", "steps.key.outputs.previous_week")
        current_prefix = key.rsplit("-", 1)[0] + "-"
        self.assertEqual(restore["with"]["restore-keys"].splitlines(), [current_prefix, previous])
        self.assertNotEqual(previous, key)

    def test_key_covers_the_list_and_build_flags(self):
        command = next(s["run"] for s in self.steps() if s.get("id") == "key")
        for needed in ("Package.swift", "Package.resolved", "scripts/ci/swift-linux-packages.txt",
                       "scripts/ci/swift-test-debug-info.sh"):
            self.assertIn(needed, command)

    def test_only_successful_feat_pushes_save(self):
        condition = next(s["if"] for s in self.steps() if s.get("name") == "Save .build")

        class WithJobStatus(Expression):
            def call(self, name, args):
                if name.lower() == "success":
                    return self.context["job_succeeded"]
                return super().call(name, args)

        for event, ref, succeeded, expected in [
                ("push", "refs/heads/feat-cmux-next", True, True),
                ("push", "refs/heads/feat-cmux-next", False, False),
                ("push", "refs/heads/other", True, False),
                ("pull_request", "refs/pull/1/merge", True, False),
                ("workflow_dispatch", "refs/heads/feat-cmux-next", True, False)]:
            for hit in ["true", "false", ""]:
                # A run whose failures went to the Mac fallback (steps.handoff) passed only by handing them off;
                # a run whose suites ran as fleet requests (steps.fleet-suites) built nothing here to save.
                for handed in ["", "1"]:
                    for fleet in ["", "success", "failure"]:
                        with self.subTest(event=event, ref=ref, job_succeeded=succeeded, cache_hit=hit, handed=handed,
                                          fleet=fleet):
                            context = {"github.event_name": event, "github.ref": ref, "job_succeeded": succeeded,
                                       "steps.build_cache.outputs.cache-hit": hit, "steps.handoff.outputs.handed": handed,
                                       "steps.fleet-suites.outcome": fleet, "steps.key.outcome": "success"}
                            self.assertIs(WithJobStatus(condition, context).evaluate(),
                                          expected and hit != "true" and handed != "1" and fleet != "success")

    def test_skipped_local_cache_cannot_save(self):
        condition = next(s["if"] for s in self.steps() if s.get("name") == "Save .build")
        context = {"github.event_name": "push", "github.ref": "refs/heads/feat-cmux-next",
                   "steps.build_cache.outputs.cache-hit": "", "steps.handoff.outputs.handed": "",
                   "steps.fleet-suites.outcome": "skipped", "steps.key.outcome": "skipped"}
        self.assertIs(Expression(condition, context).evaluate(), False)

    def test_listed_base_spill_leaves_time_for_the_rest_of_the_list(self):
        fleet = next(step for step in self.steps() if step.get("id") == "fleet-suites")
        # Replay the base job with a full list, then a small PR. The client records
        # actual arguments, so the test exercises the shell's priority and clock.
        for event, selected in [("push", "*"), ("pull_request", "Pkg0")]:
            with self.subTest(event=event), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                packages = root / "scripts/ci/swift-linux-packages.txt"
                packages.parent.mkdir(parents=True)
                packages.write_text("".join(f"Pkg{i} Target{i}\n" for i in range(36)))
                (root / "ci-client.py").write_text(
                    "import json, sys\n"
                    "print(json.dumps(sys.argv[1:]))\n")
                # The real step trusts the checkout for later commands. Keep that
                # write in the temporary repo. The fixture uses no network or Git data.
                env = {**os.environ, "RUNNER_TEMP": tmp, "CLIENT": tmp, "GITHUB_WORKSPACE": tmp,
                       "GIT_CONFIG_GLOBAL": str(root / "gitconfig"),
                       "EVENT_NAME": event, "HEAD_SHA": "a" * 40, "LISTED_ROWS": selected,
                       "JOB_MINUTES": str(fleet["env"]["JOB_MINUTES"]),
                       "GITHUB_STEP_SUMMARY": str(root / "summary")}
                env.pop("JOB_STARTED_AT", None)
                # The fake client returns immediately. Use the subprocess deadline
                # on systems without GNU timeout. Skip its signal, grace and duration.
                script = 'command -v timeout >/dev/null || timeout() { shift 5; "$@"; }\n' + fleet["run"]
                result = subprocess.run(["bash", "-c", script], cwd=root, env=env,
                                        capture_output=True, text=True, timeout=20)
                self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
                logs = list((root / "fleet-suites").glob("*.log"))
                self.assertEqual(len(logs), 36 if event == "push" else 1)
                for log in logs:
                    args = json.loads(log.read_text())
                    priority = args[args.index("--priority") + 1]
                    spill = int(args[args.index("--spill-after") + 1])
                    if event == "push":
                        self.assertEqual(priority, "base-verdict")
                        # Five waves at eight concurrent requests. Leave at least
                        # the workflow's minimum run window in each wave.
                        budget = int(args[args.index("--timeout") + 1])
                        self.assertLessEqual((spill + 300) * 5, budget)
                    else:
                        self.assertEqual(priority, "pr")
                        self.assertEqual(spill, 1800)

    def test_our_listed_suites_are_one_linux_then_mac_fleet_request_each(self):
        steps = self.steps()
        fetch = next(s for s in steps if s.get("id") == "fleet")
        fleet = next(s for s in steps if s.get("id") == "fleet-suites")
        local = next(s for s in steps if s.get("name") == "package-test-lane.sh suite, every listed package")
        # Only our own runs (MAC_FALLBACK) ask the fleet; a fetch that fails keeps the run on this container.
        self.assertIn("env.MAC_FALLBACK == '1'", fetch["if"])
        self.assertTrue(fetch.get("continue-on-error"))
        self.assertIn("--kinds", fetch["run"])
        self.assertIn("steps.fleet.outputs.client != ''", fleet["if"])
        self.assertIn("steps.fleet.outputs.client == ''", local["if"])
        for needed in ("--kinds linux,mac", "--spill-after", "scripts/ci/package-test-lane.sh", "--arg=suite",
                       "scripts/ci/swift-linux-packages.txt", 'exit "$status"'):
            self.assertIn(needed, fleet["run"])
        # The controller owns this path's Mac fallback: nothing from it goes to the handoff.
        self.assertNotIn("linux-failed.tsv", fleet["run"])
        self.assertIn("linux-failed.tsv", local["run"])

    def test_push_runs_are_not_cancelled_before_they_seed(self):
        cancel = load_yaml(self.LISTED)["concurrency"]["cancel-in-progress"]
        self.assertTrue(cancel.startswith("${{") and cancel.endswith("}}"), cancel)
        cancel = cancel[3:-2]
        for event, expected in [("push", False), ("pull_request", True)]:
            with self.subTest(event=event):
                self.assertIs(Expression(cancel, {"github.event_name": event}).evaluate(), expected)


class SwiftPackagesLinuxExecutionTests(unittest.TestCase):
    def run_packages(self, packages, test_filter="", timed_out="", mac_fallback=""):
        job = load_yaml(WORKFLOW)["jobs"][JOB]
        step = next(s for s in job["steps"] if s.get("name") == "Build and test")
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            for package in packages:
                (root / package / "Tests").mkdir(parents=True)
            tools = root / "bin"
            tools.mkdir()
            swift = tools / "swift"
            swift.write_text("#!/usr/bin/env python3\nimport json, os, sys\n"
                             "with open(os.environ['CALLS'], 'a') as log:\n"
                             "    log.write(json.dumps(sys.argv[1:]) + '\\n')\n")
            swift.chmod(0o755)
            timeout = tools / "timeout"
            timeout.write_text("#!/bin/bash\n"
                               "[[ $1 == --kill-after=30 && $2 == 600 ]] || exit 99\n"
                               "shift 2\n"
                               "if [[ $* == *\"$TIMED_OUT\"* && -n $TIMED_OUT ]]; then exit 124; fi\n"
                               'exec "$@"\n')
            timeout.chmod(0o755)
            calls, summary = root / "calls", root / "summary"
            env = {**os.environ, "PATH": str(tools) + os.pathsep + os.environ["PATH"],
                   "PACKAGES": " ".join(packages), "TEST_FILTER": test_filter,
                   "TIMED_OUT": timed_out, "CALLS": str(calls), "GITHUB_STEP_SUMMARY": str(summary),
                   "RUNNER_TEMP": str(root), "MAC_FALLBACK": mac_fallback}
            result = subprocess.run(["bash", "-e", "-o", "pipefail", "-c", step["run"]],
                                    cwd=root, env=env, text=True, capture_output=True, timeout=10)
            handed = (root / "linux-failed.tsv").read_text() if (root / "linux-failed.tsv").exists() else ""
            self.handed = handed
            return result, [json.loads(line) for line in calls.read_text().splitlines()], summary.read_text()

    def test_sdk_matrix_runs_only_the_credential_free_fixture_suites(self):
        groups = load_yaml(WORKFLOW)["jobs"][JOB]["strategy"]["matrix"]["include"]
        sdk = next((g for g in groups if g["group"] == "stack-auth"), None)
        self.assertIsNotNone(sdk, "Stack Auth fixture coverage is absent on Linux")
        result, calls, _ = self.run_packages(sdk["packages"].split(), sdk["test_filter"])
        self.assertEqual(result.returncode, 0, result.stderr)
        tests = next(call for call in calls if call[0] == "test")
        self.assertEqual(tests[tests.index("--filter") + 1], sdk["test_filter"])
        self.assertIn("RefreshLifecycleTests", sdk["test_filter"])
        self.assertIn("PublishableKeyOptionalTests", sdk["test_filter"])
        self.assertNotIn("AuthenticationTests", sdk["test_filter"])

    def test_one_package_timeout_reports_its_name_and_keeps_the_next_package(self):
        result, calls, summary = self.run_packages(["Packages/Slow", "Packages/Healthy"],
                                                  timed_out="Packages/Slow")
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("::error title=Packages/Slow::tests failed or timed out", result.stdout)
        self.assertIn("| `Packages/Healthy` | pass |", summary)
        self.assertTrue(any(call[0] == "test" and "Packages/Healthy" in call for call in calls))
        self.assertEqual(self.handed, "whole\tPackages/Slow\t\n")

    def test_a_failure_goes_to_the_mac_fallback_on_our_runs(self):
        result, _, summary = self.run_packages(["Packages/Slow", "Packages/Healthy"], test_filter="Fresh",
                                               timed_out="Packages/Slow", mac_fallback="1")
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertIn("::error title=Packages/Slow::tests failed or timed out", result.stdout)
        self.assertEqual(self.handed, "whole\tPackages/Slow\tFresh\n")

    def test_the_mac_fallback_reruns_only_what_linux_handed_and_logs_it(self):
        jobs = load_yaml(WORKFLOW)["jobs"]
        plan, mac = jobs["fallback-plan"], jobs["mac-fallback"]
        self.assertEqual(plan["needs"], JOB)
        self.assertIn("needs.fallback-plan.outputs.needed == '1'", mac["if"])
        # #70818 (linux-pickers-gone): our runs wait on cmux-linux and hand each row to the build fleet as a Mac
        # step; no repository variable moves the job back to a Mac runner.
        self.assertTrue(mac["runs-on"].rstrip().endswith("|| 'cmux-linux' }}"), mac["runs-on"])
        # #78319: no overflow switch either; the job's work is the tailnet-only controller, which an overflow VM
        # cannot reach (run 48241880444).
        self.assertNotIn("CI_OVERFLOW_LINUX", mac["runs-on"])
        handoff = next(s for s in jobs[JOB]["steps"] if s.get("id") == "handoff")
        self.assertIn("env.MAC_FALLBACK == '1'", handoff["if"])
        self.assertIn("::warning title=linux-fallback::", handoff["run"])
        rerun = next(s for s in mac["steps"] if s.get("name") == "Rerun the Linux failures on the Mac")
        self.assertIn("::warning title=linux-fallback::", rerun["run"])
        self.assertIn('exit "$status"', rerun["run"])


if __name__ == "__main__":
    unittest.main()
