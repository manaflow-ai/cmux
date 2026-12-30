#!/usr/bin/env python3
"""cmux-tui-build-package.yml's build legs reuse a stored green result only when every byte matches.

scripts/ci/build_result.py keys a leg on its source tree (the commit only without a tree key or on a leg that
packages the commit), inputs, matrix leg, runner and compiled-in variables, so two feat-cmux-next pushes with the
same tree share a result; a hit restores files whose sha256 all match the stored manifest and skips every build step. Any tampered, missing
or extra file, or a result stored for another key, is a miss and the leg builds.
"""
from __future__ import annotations

import importlib.util
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-build-package.yml"
SPEC = importlib.util.spec_from_file_location("build_result", ROOT / "scripts" / "ci" / "build_result.py")
build_result = importlib.util.module_from_spec(SPEC)
sys.modules["build_result"] = build_result
SPEC.loader.exec_module(build_result)

COMMIT = "0123456789abcdef0123456789abcdef01234567"
OTHER_COMMIT = "89abcdef0123456789abcdef0123456789abcdef"
TREE = "f713929fd88c2a27c2039c688ca5574ee8e7b304"
BASE_ENV = {
    "BUILD_RESULT_JOB": "build",
    "BUILD_RESULT_COMMIT": COMMIT,
    "BUILD_RESULT_TREE_KEY": TREE,
    "BUILD_RESULT_WORKFLOW_SHA": COMMIT,
    "BUILD_RESULT_INPUTS": json.dumps({"lto": "fat", "artifact_prefix": "a", "retention_days": 3,
                                       "version": f"0.0.0-r2.sha-{COMMIT}", "package_npm": False,
                                       "reuse_by_tree": True}),
    "BUILD_RESULT_MATRIX": json.dumps({"target": "x86_64-unknown-linux-musl", "runner": "linux"}),
    "BUILD_RESULT_VARS": "keys",
    "RUNNER_OS": "Linux",
    "RUNNER_ARCH": "X64",
}
# Steps after the lookup that run on a hit too: they verify or publish the restored bytes.
RUN_ON_HIT = {
    "Reuse the stored build result",
    "Verify non-npm binaries disable SSH auto-install",
    "Upload macOS debug symbols artifact",
    "Upload binary artifact",
    "Upload relay binary artifact",
    "Upload chatmux relay binary artifact",
    "Upload agent screen-detection plugin artifact",
}


class KeyTests(unittest.TestCase):
    def test_artifact_naming_inputs_do_not_change_the_key(self):
        inputs = json.loads(BASE_ENV["BUILD_RESULT_INPUTS"]) | {"retention_days": 9, "artifact_prefix": "b"}
        other = dict(BASE_ENV, BUILD_RESULT_INPUTS=json.dumps(inputs))
        self.assertEqual(build_result.key(BASE_ENV), build_result.key(other))

    def test_every_byte_input_changes_the_key(self):
        changes = {
            "BUILD_RESULT_JOB": "cross-build-windows",
            "BUILD_RESULT_TREE_KEY": "1" * 40,
            "BUILD_RESULT_WORKFLOW_SHA": "e" * 40,
            "BUILD_RESULT_INPUTS": json.dumps({"lto": "thin"}),
            "BUILD_RESULT_MATRIX": json.dumps({"target": "aarch64-unknown-linux-musl", "runner": "linux"}),
            "BUILD_RESULT_VARS": "other",
            "RUNNER_OS": "macOS",
            "RUNNER_ARCH": "ARM64",
            "RUNNER_ENVIRONMENT": "self-hosted",
            "ImageVersion": "2",
        }
        base = build_result.key(BASE_ENV)
        for name, value in changes.items():
            with self.subTest(name=name):
                self.assertNotEqual(base, build_result.key(dict(BASE_ENV, **{name: value})))

    def test_another_commit_with_the_same_tree_shares_the_key(self):
        other = dict(BASE_ENV, BUILD_RESULT_COMMIT=OTHER_COMMIT, BUILD_RESULT_WORKFLOW_SHA=OTHER_COMMIT,
                     BUILD_RESULT_INPUTS=BASE_ENV["BUILD_RESULT_INPUTS"].replace(COMMIT, OTHER_COMMIT))
        self.assertEqual(build_result.key(BASE_ENV), build_result.key(other))

    def test_the_commit_keys_a_leg_without_a_tree_key(self):
        for tree in ("", "not-a-key"):
            with self.subTest(tree=tree):
                bare = dict(BASE_ENV, BUILD_RESULT_TREE_KEY=tree)
                self.assertNotEqual(build_result.key(bare), build_result.key(dict(bare, BUILD_RESULT_COMMIT=OTHER_COMMIT)))

    def test_only_listed_callers_reuse_by_tree(self):
        # Every caller that ships a commit-identified binary (npm, PyPI, attestations, artifacts, release) stays off.
        callers = {}
        for path in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            for name, job in (_safe_load_yaml(path.read_text(encoding="utf-8")).get("jobs") or {}).items():
                if str(job.get("uses", "")).endswith("cmux-tui-build-package.yml"):
                    callers[f"{path.name}:{name}"] = (job.get("with") or {}).get("reuse_by_tree", False)
        self.assertEqual({c for c, on in callers.items() if on},
                         {"cmux-tui.yml:build-artifacts", "macos-cross-parity.yml:mac-build",
                          "cmux-machine-channel.yml:build-x86_64", "cmux-machine-channel.yml:build-aarch64"})

    def test_a_leg_that_packages_the_commit_keeps_it(self):
        for name in build_result.COMMIT_BOUND:
            with self.subTest(name=name):
                inputs = json.loads(BASE_ENV["BUILD_RESULT_INPUTS"]) | {name: True}
                leg = dict(BASE_ENV, BUILD_RESULT_INPUTS=json.dumps(inputs))
                moved = dict(leg, BUILD_RESULT_COMMIT=OTHER_COMMIT, BUILD_RESULT_WORKFLOW_SHA=OTHER_COMMIT)
                self.assertNotEqual(build_result.key(leg), build_result.key(moved))

    def test_two_jobs_never_share_a_result(self):
        # Same tree, commit, inputs and no matrix: only the job tells them apart.
        for tree in (TREE, ""):
            with self.subTest(tree=tree):
                leg = dict(BASE_ENV, BUILD_RESULT_TREE_KEY=tree, BUILD_RESULT_MATRIX="{}")
                self.assertNotEqual(build_result.key(leg),
                                    build_result.key(dict(leg, BUILD_RESULT_JOB="cross-build-windows")))

    def test_another_commits_workflow_is_keyed(self):
        self.assertNotEqual(build_result.key(BASE_ENV),
                            build_result.key(dict(BASE_ENV, BUILD_RESULT_WORKFLOW_SHA=OTHER_COMMIT)))

    def test_a_missing_commit_is_refused(self):
        for bad in ("", "HEAD", "0" * 39):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                build_result.key(dict(BASE_ENV, BUILD_RESULT_COMMIT=bad))


class PackUnpackTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.src, self.store, self.dest = base / "src", base / "store", base / "dest"
        (self.src / "dist").mkdir(parents=True)
        (self.src / "dist" / "cmux-tui-linux").write_bytes(b"\x7fELF binary")
        (self.src / "dist" / "cmux-tui-linux").chmod(0o755)
        (self.src / "dist" / "sub").mkdir()
        (self.src / "dist" / "sub" / "notes.txt").write_text("plain\n")
        self.key = build_result.key(BASE_ENV)
        build_result.pack(self.store, self.key, ["dist"], self.src, BASE_ENV)
        self.dest.mkdir()

    def tearDown(self):
        self.tmp.cleanup()

    def test_round_trip_restores_identical_bytes_and_modes(self):
        hit, line, commit = build_result.unpack(self.store, self.key, self.dest)
        self.assertTrue(hit, line)
        self.assertEqual(commit, COMMIT, "a hit names the commit that built the bytes")
        for rel in ("dist/cmux-tui-linux", "dist/sub/notes.txt"):
            self.assertEqual((self.src / rel).read_bytes(), (self.dest / rel).read_bytes())
        self.assertTrue(os.access(self.dest / "dist" / "cmux-tui-linux", os.X_OK))
        self.assertFalse(os.access(self.dest / "dist" / "sub" / "notes.txt", os.X_OK))
        self.assertIn("every sha256 matched", line)

    def assertMiss(self, result_key=None):
        hit, _, _ = build_result.unpack(self.store, result_key or self.key, self.dest)
        self.assertFalse(hit)
        self.assertEqual(list(self.dest.iterdir()), [], "a miss places nothing")

    def test_a_tampered_file_is_a_miss(self):
        (self.store / "files" / "dist" / "cmux-tui-linux").write_bytes(b"\x7fELF other")
        self.assertMiss()

    def test_an_extra_file_is_a_miss(self):
        (self.store / "files" / "dist" / "planted").write_text("x")
        self.assertMiss()

    def test_a_missing_file_is_a_miss(self):
        (self.store / "files" / "dist" / "sub" / "notes.txt").unlink()
        self.assertMiss()

    def test_another_key_is_a_miss(self):
        self.assertMiss("0" * 64)

    def test_a_result_with_no_build_commit_is_a_miss(self):
        manifest = json.loads((self.store / "manifest.json").read_text())
        manifest["commit"] = ""
        (self.store / "manifest.json").write_text(json.dumps(manifest))
        self.assertMiss()

    def test_no_manifest_is_a_miss(self):
        (self.store / "manifest.json").unlink()
        self.assertMiss()

    def test_an_escaping_manifest_path_is_a_miss(self):
        manifest = json.loads((self.store / "manifest.json").read_text())
        manifest["files"]["../escape"] = manifest["files"].pop("dist/sub/notes.txt")
        (self.store / "manifest.json").write_text(json.dumps(manifest))
        self.assertMiss()

    def test_a_symlink_is_never_stored(self):
        (self.src / "dist" / "link").symlink_to(self.src / "dist" / "sub" / "notes.txt")
        with self.assertRaises(ValueError):
            build_result.pack(self.store, self.key, ["dist"], self.src, BASE_ENV)

    def test_a_named_link_into_the_root_is_stored_as_its_target(self):
        # cargo: release/<bin>.dSYM -> deps/<bin>-<hash>.dSYM (run 49098429344 failed its pack on it).
        deps = self.src / "deps" / "bin-1234.dSYM" / "Contents"
        deps.mkdir(parents=True)
        (deps / "Info.plist").write_text("plist\n")
        (self.src / "bin.dSYM").symlink_to(self.src / "deps" / "bin-1234.dSYM")
        build_result.pack(self.store, self.key, ["dist", "bin.dSYM"], self.src, BASE_ENV)
        hit, line, _ = build_result.unpack(self.store, self.key, self.dest)
        self.assertTrue(hit, line)
        restored = self.dest / "bin.dSYM" / "Contents" / "Info.plist"
        self.assertFalse((self.dest / "bin.dSYM").is_symlink())
        self.assertEqual(restored.read_text(), "plist\n")

    def test_a_named_link_out_of_the_root_is_refused(self):
        outside = Path(self.tmp.name) / "outside"
        outside.mkdir()
        (outside / "f").write_text("x")
        (self.src / "out.dSYM").symlink_to(outside)
        with self.assertRaises(ValueError):
            build_result.pack(self.store, self.key, ["out.dSYM"], self.src, BASE_ENV)


# Steps after the lookup that run on a hit too, per job: they verify or publish the restored bytes.
JOBS = {
    "build": RUN_ON_HIT,
    "cross-build-windows": {
        "Reuse the stored build result",
        "Upload binary artifact",
        "Upload the Windows test binary",
    },
}


# Not a job's own steps: RFD 0284's lay, and the repair of a reused checkout, which has to come before the lay.
BEFORE_LOOKUP = ("Repair a reused self-hosted checkout", "Lay ci-stable scripts/ci (RFD 0284)")


class WorkflowTests(unittest.TestCase):
    def setUp(self):
        self.jobs = {name: dict(job, steps=[step for step in job["steps"] if step.get("name") not in BEFORE_LOOKUP])
                     for name, job in _safe_load_yaml(WORKFLOW.read_text(encoding="utf-8"))["jobs"].items()}
        self.steps = self.jobs["build"]["steps"]
        self.names = [step.get("name") for step in self.steps]

    def each_job(self):
        for job, run_on_hit in JOBS.items():
            steps = self.jobs[job]["steps"]
            with self.subTest(job=job):
                yield job, steps, [step.get("name") for step in steps], run_on_hit

    def test_the_lookup_follows_checkout_and_precedes_every_build_step(self):
        for _, steps, names, _ in self.each_job():
            lookup = names.index("Key the stored build result")
            self.assertEqual(names[lookup - 1], "Retry checkout caller or requested ref after a stalled fetch")
            self.assertEqual(names[lookup + 1:lookup + 4], [
                "Restore the stored build result", "Check the stored build result", "Reuse the stored build result"])

    def test_the_key_names_its_job(self):
        for job, steps, names, _ in self.each_job():
            env = steps[names.index("Key the stored build result")]["env"]
            self.assertEqual(env["BUILD_RESULT_JOB"], "${{ github.job }}")

    def test_every_build_step_after_the_lookup_is_skipped_on_a_hit(self):
        stores = {"Pack the build result for the store", "Save the build result to the store"}
        for _, steps, names, run_on_hit in self.each_job():
            for step in steps[names.index("Reuse the stored build result"):]:
                name = step.get("name")
                if name in run_on_hit or name in stores:
                    continue
                with self.subTest(step=name):
                    self.assertIn("steps.stored.outputs.hit != 'true'", str(step.get("if", "")))

    def test_publish_steps_run_on_a_hit(self):
        for _, steps, _, run_on_hit in self.each_job():
            for step in steps:
                if step.get("name") in run_on_hit - {"Reuse the stored build result"}:
                    with self.subTest(step=step["name"]):
                        self.assertNotIn("steps.stored.outputs", str(step.get("if", "")))

    def test_only_a_green_run_of_the_base_stores_its_result(self):
        for _, steps, names, _ in self.each_job():
            pack = steps[names.index("Pack the build result for the store")]
            save = steps[names.index("Save the build result to the store")]
            for part in ("success()", "steps.stored.outputs.hit != 'true'", "refs/heads/feat-cmux-next",
                         "github.event_name != 'pull_request'"):
                self.assertIn(part, pack["if"])
            self.assertIn("steps.stored-pack.outcome == 'success'", save["if"])
            restore = steps[names.index("Restore the stored build result")]
            self.assertEqual(save["with"]["key"], restore["with"]["key"])
            self.assertEqual(save["with"]["path"], restore["with"]["path"])
            # The store comes after every upload, so it holds exactly what the job published.
            last_upload = max(i for i, n in enumerate(names) if str(n).startswith("Upload "))
            self.assertGreater(names.index("Pack the build result for the store"), last_upload)

    def test_the_windows_store_holds_exactly_what_it_uploads(self):
        steps = self.jobs["cross-build-windows"]["steps"]
        names = [step.get("name") for step in steps]
        uploaded = set()
        for step in steps:
            if str(step.get("name")).startswith("Upload "):
                uploaded |= {p.strip() for p in step["with"]["path"].split() if p.strip()}
        packed = steps[names.index("Pack the build result for the store")]["run"]
        self.assertEqual({p for p in packed.replace("\\", " ").split() if p.startswith(("dist/", "dist-tests/"))}, uploaded)

    def test_the_key_and_the_stored_result_carry_the_tree(self):
        keyed = self.steps[self.names.index("Key the stored build result")]
        self.assertIn("cmux_tui_tree_key.py key --version v1 HEAD", keyed["run"])
        pack = self.steps[self.names.index("Pack the build result for the store")]
        self.assertEqual(pack["env"]["BUILD_RESULT_TREE_KEY"], "${{ steps.stored-key.outputs.tree }}")

    def test_a_reused_binary_is_checked_against_the_commit_that_built_it(self):
        verify = self.steps[self.names.index("Verify non-npm binaries disable SSH auto-install")]
        self.assertIn("steps.stored.outputs.commit", verify["env"]["STORED_BUILD_COMMIT"])
        self.assertIn("steps.stored.outputs.hit == 'true'", verify["env"]["STORED_BUILD_COMMIT"])
        self.assertIn('"${STORED_BUILD_COMMIT:-$(git rev-parse HEAD)}"', verify["run"])


if __name__ == "__main__":
    unittest.main()
