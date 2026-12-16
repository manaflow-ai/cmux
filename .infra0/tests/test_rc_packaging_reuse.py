#!/usr/bin/env python3
"""Packaging-only RC reuse (Piece #2):

- Icon swap during packaging (inject-nightly-identities.sh: actool --app-icon "$CHANNEL_ICON_NAME")
- Identity-neutral arm64 product key (job_input_fingerprint.py nightly-arm64-product)
- arm64 product record/lookup trust rules (nightly_arm64_product_reuse.py)
- Universal lipo merge (lipo_merge_app_bundles.py)
- RC x86_64-only compile + fallback and -DCMUX_BLOCKING_CHECKS (app-build-release.sh)
"""

from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
import plistlib
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock
from contextlib import redirect_stdout

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
sys.path.insert(0, str(ROOT / "tests"))

import dev_release_product_reuse as dev_reuse  # noqa: E402
import job_input_fingerprint as fingerprint  # noqa: E402
import lipo_merge_app_bundles as lipo_merge  # noqa: E402
import nightly_arm64_product_reuse as arm64_reuse  # noqa: E402
import nightly_release_product_reuse as nightly_pack  # noqa: E402


def git(root: Path, *args: str) -> str:
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": "Test",
        "GIT_AUTHOR_EMAIL": "test@example.com",
        "GIT_COMMITTER_NAME": "Test",
        "GIT_COMMITTER_EMAIL": "test@example.com",
    }
    for key in list(env):
        if key.startswith(("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")):
            env.pop(key, None)
    return subprocess.run(
        ["git", "-C", str(root), *args],
        check=True,
        capture_output=True,
        text=True,
        env=env,
    ).stdout


def zip_bytes(entries: dict[str, bytes]) -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as zf:
        for name, data in entries.items():
            zf.writestr(name, data)
    return buf.getvalue()


class FakeApi:
    def __init__(self, runs: dict[int, dict], artifacts: list[dict], files: dict[str, bytes], run_artifacts: dict[int, list[dict]]):
        self.base = "https://fixture.invalid"
        self.runs = runs
        self.artifacts = artifacts
        self.files = files
        self.run_artifacts = run_artifacts
        self.calls: list[str] = []

    def json(self, path: str) -> dict:
        self.calls.append(path)
        if path.startswith("actions/workflows/nightly.yml/runs?"):
            return {"workflow_runs": list(self.runs.values()), "total_count": len(self.runs)}
        if path.startswith("actions/artifacts?"):
            return {"artifacts": self.artifacts}
        if path.startswith("actions/runs/"):
            rest = path[len("actions/runs/"):]
            run_id = int(rest.split("/", 1)[0])
            if "/jobs?" in rest:
                jobs = self.runs[run_id]["jobs"]
                if "/attempts/" in rest:
                    attempt = int(rest.split("/attempts/")[1].split("/")[0])
                    jobs = self.runs[run_id].get("attempt_jobs", {}).get(attempt, jobs)
                return {"jobs": jobs, "total_count": self.runs[run_id].get("job_count", len(jobs))}
            if "/artifacts?" in rest:
                return {"artifacts": self.run_artifacts.get(run_id, []), "total_count": len(self.run_artifacts.get(run_id, []))}
            return self.runs[run_id]
        raise AssertionError(f"unexpected path: {path}")

    def download(self, url: str, dest: Path) -> None:
        self.calls.append(f"download:{url}")
        dest.write_bytes(self.files[url])


def make_fake_lipo(directory: Path) -> Path:
    """Fake lipo binary operating on tiny Mach-O-magic tag files (`\\xcf\\xfa\\xed\\xfeARCH:arm64`)."""
    lipo = directory / "fake-lipo"
    lipo.write_text(
        """#!/usr/bin/env python3
import sys
from pathlib import Path

MAGIC = b"\\xcf\\xfa\\xed\\xfe"

def read_archs(path):
    raw = Path(path).read_bytes()
    if not raw.startswith(MAGIC):
        sys.exit(1)
    text = raw[4:].decode("utf-8", "ignore")
    if not text.startswith("ARCH:"):
        sys.exit(1)
    return text[5:].strip().split()

args = sys.argv[1:]
if len(args) == 2 and args[0] == "-archs":
    print(" ".join(read_archs(args[1])))
    sys.exit(0)
if "-thin" in args and "-output" in args:
    src = args[0]
    arch = args[args.index("-thin") + 1]
    out = args[args.index("-output") + 1]
    if arch not in read_archs(src):
        sys.stderr.write(f"missing arch {arch}\\n")
        sys.exit(1)
    Path(out).write_bytes(MAGIC + f"ARCH:{arch}\\n".encode())
    sys.exit(0)
if args and args[0] == "-create" and "-output" in args:
    out_idx = args.index("-output")
    inputs = args[1:out_idx]
    out = args[out_idx + 1]
    combined = []
    for item in inputs:
        for a in read_archs(item):
            if a in combined:
                sys.stderr.write(f"duplicate arch {a}\\n")
                sys.exit(1)
            combined.append(a)
    Path(out).write_bytes(MAGIC + ("ARCH:" + " ".join(sorted(combined)) + "\\n").encode())
    sys.exit(0)
sys.stderr.write(f"unsupported fake-lipo args: {args}\\n")
sys.exit(2)
"""
    )
    lipo.chmod(0o755)
    return lipo


def write_fake_macho(path: Path, *archs: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b"\xcf\xfa\xed\xfe" + f"ARCH:{' '.join(archs)}\n".encode())
    path.chmod(0o755)


class Arm64ProductKeyTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        git(self.root, "init", "-q")
        files = {
            "Packages/macOS/CmuxNext/Sources/App/App.swift": "print(1)\n",
            "Packages/macOS/CmuxNext/Tests/AppTests/AppTests.swift": "func t() {}\n",
            "cmux.xcodeproj/project.pbxproj": "/* pbx */\n",
            "scripts/cmux-next/web-bundle-key.py": "INPUTS = ('webviews/src',)\n",
            "webviews/src/app.ts": "export const x = 1;\n",
            ".github/workflows/nightly.yml": "name: Nightly\n",
            "docs/readme.md": "docs\n",
        }
        for rel, text in files.items():
            path = self.root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", "init")

    def tearDown(self):
        self.tmp.cleanup()

    def key_for(self, track: str = "nightly-next", **overrides) -> str:
        values = {
            "xcode": "Xcode 26.6 Build version 17F45",
            "sdk": "26.5 25F70",
            "arch": "arm64",
            "recipe": arm64_reuse.RECIPE,
            "compile_track": arm64_reuse.compile_track(track),
            "compile_archs": "arm64",
            "import_variant": "full",
            "swift_import_flags": "",
            "empty_browser_sources": "false",
            "password_readers_out": "false",
            **overrides,
        }
        extra = [f"{k}={v}" for k, v in values.items()]
        # Use this fixture's product input catalog, including in the infra-only checkout.
        with mock.patch.object(fingerprint, "HERE", self.root / "scripts/ci"):
            return fingerprint.fingerprint(str(self.root), "HEAD", "nightly-arm64-product", extra)[0]

    def test_handoff_uses_actual_compile_key_and_pack_source(self):
        # The same checkout, fixture tools, and normal import flags as the RC lookup.
        ci = self.root / "scripts/ci"
        ci.mkdir()
        for name in ("nightly-arm64-product.sh", "nightly_arm64_product_reuse.py",
                     "cmux_next_route.py", "ci_process_tree.py"):
            (ci / name).symlink_to(ROOT / "scripts/ci" / name)
        shutil.copy(ROOT / "scripts/ci/job_input_fingerprint.py", ci)
        for name, content in (("xcodebuild", "echo 'Xcode 26.6 Build version 17F45'"),
                              ("xcrun", 'case "$3" in --show-sdk-version) echo 26.5;; *) echo 25F70;; esac')):
            tool = ci / name
            tool.write_text("#!/bin/sh\n" + content + "\n")
            tool.chmod(0o755)
        source = git(self.root, "rev-parse", "HEAD").strip()
        output = self.root / "output"
        env = dict(PATH=f"{ci}:{os.environ['PATH']}", GITHUB_ENV=str(output), GITHUB_EVENT_NAME="push",
                   GITHUB_REF="refs/heads/nightly-next", BUILD_TRACK="nightly-next", NIGHTLY_COMPILE_ARCHS="arm64",
                   IMPORT_VARIANT="full", EMPTY_BROWSER_SOURCES="false", GITHUB_SHA=source, GITHUB_WORKFLOW_SHA=source)
        for change in ({"IMPORT_VARIANT": "no-passwords"}, {"GITHUB_SHA": "9" * 40}, {}):
            proc = subprocess.run(["bash", str(ci / "nightly-arm64-product.sh"), "handoff-key"],
                                  cwd=self.root, env={**env, **change}, capture_output=True, text=True)
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(output.exists(), not change, proc.stderr)
        key = self.key_for("rc")
        self.assertEqual(output.read_text().strip(), f"CMUX_ARM64_COMPILE_KEY={source}:{key}")
        archive = self.root / "app.tar.gz"
        archive.write_bytes(b"fixture")
        with mock.patch.dict(os.environ, {"CMUX_ARM64_COMPILE_KEY": f"{source}:{key}", "NIGHTLY_BUILD_SHA": source}):
            self.assertEqual(arm64_reuse.prebuild.write_manifest(archive)["arm64_product_key"], key)
            os.environ["NIGHTLY_BUILD_SHA"] = "9" * 40
            self.assertNotIn("arm64_product_key", arm64_reuse.prebuild.write_manifest(archive))

    def test_nightly_next_and_rc_share_identical_arm64_key(self):
        self.assertEqual(arm64_reuse.compile_track("nightly-next"), "cmux-next")
        self.assertEqual(arm64_reuse.compile_track("rc"), "cmux-next")
        self.assertEqual(self.key_for("nightly-next"), self.key_for("rc"))

    def test_classic_nightly_does_not_share_key_with_cmux_next(self):
        self.assertEqual(arm64_reuse.compile_track("nightly"), "nightly")
        self.assertNotEqual(self.key_for("nightly"), self.key_for("nightly-next"))

    def test_compile_inputs_and_flags_invalidate_key_but_docs_do_not(self):
        base = self.key_for("rc")
        for field, val in (
            ("xcode", "Xcode 27.0"),
            ("sdk", "27.0 26A1"),
            ("arch", "x86_64"),
            ("compile_archs", "arm64 x86_64"),
            ("import_variant", "no-browser-data"),
            ("swift_import_flags", "-DCMUX_NO_BROWSER_DATA_IMPORT"),
            ("empty_browser_sources", "true"),
            ("password_readers_out", "true"),
        ):
            with self.subTest(field=field):
                self.assertNotEqual(self.key_for("rc", **{field: val}), base)

        # Docs / tests do not invalidate.
        (self.root / "docs/readme.md").write_text("docs changed\n")
        (self.root / "Packages/macOS/CmuxNext/Tests/AppTests/AppTests.swift").write_text("func t2() {}\n")
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", "docs+tests")
        self.assertEqual(self.key_for("rc"), base)

        # App source change invalidates.
        (self.root / "Packages/macOS/CmuxNext/Sources/App/App.swift").write_text("print(2)\n")
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", "swift")
        self.assertNotEqual(self.key_for("rc"), base)

        base = self.key_for("rc")
        (self.root / "cmux-tui").mkdir()
        (self.root / "cmux-tui/Cargo.lock").write_text("dependency = 'new-version'\n")
        git(self.root, "add", "-A")
        git(self.root, "commit", "-q", "-m", "dependency")
        self.assertNotEqual(self.key_for("rc"), base)


class Arm64ProductTrustTests(unittest.TestCase):
    REPO = "manaflow-ai/cmux"
    REPO_ID = "12345"
    KEY = "a" * 64
    SHA = "b" * 40
    WORKFLOW_SHA = "d" * 40  # The workflow may resolve a different build commit.

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)

    def tearDown(self):
        self.tmp.cleanup()

    def make_archive(self) -> Path:
        archive = self.dir / "cmux-prebuilt-app.tar.gz"
        if archive.is_file():
            return archive
        products = self.dir / "built"
        shutil.rmtree(products, ignore_errors=True)
        app = products / "cmux.app/Contents"
        (app / "MacOS").mkdir(parents=True)
        (app / "Info.plist").write_text("<plist/>")
        write_fake_macho(app / "MacOS/cmux", "arm64")
        fw = app / "Frameworks/Chromium Embedded Framework.framework/Versions/A"
        fw.mkdir(parents=True)
        write_fake_macho(fw / "Chromium Embedded Framework", "arm64")
        (app / "Helpers/cmux-remote-browser-host.app/Contents").mkdir(parents=True)
        packed = nightly_pack.pack(products, archive)
        self.assertEqual(packed["archive"], str(archive))
        return archive

    def make_setup(self, run_id: int = 99, manifest_overrides: dict | None = None,
                   run_overrides: dict | None = None, handoff_overrides: dict | None = None,
                   split: bool = False):
        archive = self.make_archive()
        data = archive.read_bytes()
        manifest = {
            "schema": arm64_reuse.SCHEMA,
            "recipe": arm64_reuse.RECIPE,
            "key": self.KEY,
            "source_sha": self.SHA,
            "run_id": run_id,
            "run_attempt": 1,
            "producer_job": "nightly-next-build",
            "producer_runner": "mac-mini-1",
            "product_artifact": f"cmux-nightly-prebuilt-app-{run_id}",
            "archive_name": "cmux-prebuilt-app.tar.gz",
            "archive_bytes": len(data),
            "archive_sha256": hashlib.sha256(data).hexdigest(),
            "ref": "refs/heads/nightly-next",
            "clean_env": "trusted-only-runner",
            "cache_trust": "trusted-writes-only",
        }
        entries = {archive.name: data}
        if split:
            manifest["producer_job"] = "build-nightly-app"
            manifest["product_artifact"] = dev_reuse.NIGHTLY_NEXT.product_prefix + self.SHA
        else:
            handoff = {
                "schema": "cmux-signer-handoff/1",
                "run_id": str(run_id),
                "run_attempt": "1",
                "archive": archive.name,
                "sha256": manifest["archive_sha256"],
                "bytes": len(data),
                **{k: manifest[k] for k in ("source_sha", "producer_job", "producer_runner", "ref", "clean_env", "cache_trust")},
                **(handoff_overrides or {}),
            }
            entries["cmux-prebuilt-app.json"] = json.dumps(handoff).encode()
        if manifest_overrides:
            manifest.update(manifest_overrides)
        record_item = {
            "id": 100,
            "name": arm64_reuse.record_name(self.KEY),
            "expired": False,
            "created_at": "2026-12-11T10:00:00Z",
            "archive_download_url": "rec-url",
            "workflow_run": {
                "id": run_id,
                "repository_id": int(self.REPO_ID),
                "head_repository_id": int(self.REPO_ID),
                "head_branch": "nightly-next",
                "head_sha": self.WORKFLOW_SHA,
            },
        }
        prod_item = {
            "id": 101,
            "name": manifest["product_artifact"],
            "expired": False,
            "archive_download_url": "prod-url",
            "workflow_run": record_item["workflow_run"].copy(),
        }
        run = {
            "id": run_id,
            "event": "push",
            "path": ".github/workflows/nightly.yml",
            "head_branch": "nightly-next",
            "repository": {"full_name": self.REPO},
            "head_repository": {"full_name": self.REPO},
            "head_sha": self.WORKFLOW_SHA,
            "jobs": [{"name": manifest["producer_job"], "status": "completed", "conclusion": "success",
                      "run_id": run_id, "run_attempt": 1, "head_sha": self.WORKFLOW_SHA}],
        }
        if run_overrides:
            run.update(run_overrides)
        files = {
            "rec-url": zip_bytes({"manifest.json": json.dumps(manifest).encode()}),
            "prod-url": zip_bytes(entries),
        }
        return FakeApi({run_id: run}, [record_item], files, {run_id: [prod_item]})

    def rc_env(self, ref: str = "refs/heads/rc/v2.0.0") -> dict[str, str]:
        return {
            "CMUX_LIPO_TOOL": str(make_fake_lipo(self.dir)),
            "GITHUB_REPOSITORY": self.REPO,
            "GITHUB_REPOSITORY_ID": self.REPO_ID,
            "GITHUB_WORKFLOW_REF": f"{self.REPO}/.github/workflows/nightly.yml@{ref}",
        }

    def unindexed(self, **changes):
        api = self.make_setup(handoff_overrides={"arm64_product_key": self.KEY, **changes})
        api.artifacts.clear()
        run = api.runs[99]
        run["head_sha"] = self.SHA
        run["jobs"][0].update(head_sha=self.SHA, started_at="2026-12-11T10:00:00Z", completed_at="2026-12-11T10:10:00Z")
        run["jobs"][0]["steps"] = [dict(name="Upload the prebuilt app", conclusion="success",
                                        started_at="2026-12-11T10:04:00Z", completed_at="2026-12-11T10:05:00Z")]
        item = api.run_artifacts[99][0]
        item["workflow_run"]["head_sha"] = self.SHA
        payload = api.files["prod-url"]
        item.update(created_at="2026-12-11T10:05:00Z", size_in_bytes=len(payload),
                    digest="sha256:" + hashlib.sha256(payload).hexdigest())
        api.files[f"{api.base}/repos/{self.REPO}/actions/artifacts/101/zip"] = payload
        return api

    def test_rc_cli_restores_verified_prebuild_without_product_record(self):
        api = self.unindexed()
        api.token = "fixture"
        products = self.dir / "restored"
        out = io.StringIO()
        with mock.patch.dict(os.environ, self.rc_env(), clear=True), mock.patch.object(dev_reuse, "Api", return_value=api), redirect_stdout(out):
            code = arm64_reuse.main(["lookup", "--key", self.KEY, "--source-sha", self.SHA,
                                     "--out", str(self.dir / "dl"), "--products", str(products)])
        self.assertEqual(code, 0)
        self.assertIn("hit=true", out.getvalue())
        self.assertIn(f"products_dir={products}", out.getvalue())
        self.assertIn("actions/runs/99/attempts/1/jobs?per_page=100", api.calls)
        self.assertIn("head_sha=" + self.SHA, api.calls[1])
        self.assertEqual((products / "cmux.app/Contents/MacOS/cmux").read_bytes(),
                         (self.dir / "built/cmux.app/Contents/MacOS/cmux").read_bytes())

    def test_unindexed_requires_both_digests_source_inputs_attempt_provenance_and_arm_bytes(self):
        for label, change in (
            ("legacy", {"arm64_product_key": None}), ("flags", {"arm64_product_key": "f" * 64}),
            ("source", {"source_sha": "e" * 40}), ("tar", {"sha256": "0" * 64}),
            ("attempt", {"run_attempt": "2"}), ("untrusted", {"clean_env": "unknown"}),
            ("workflow", {}), ("fork", {}), ("expired", {}), ("ambiguous", {}),
            ("zip", {}), ("replaced", {}), ("failed job", {}), ("arch", {}),
        ):
            with self.subTest(label=label):
                api = self.unindexed(**change)
                item = api.run_artifacts[99][0]
                env = self.rc_env()
                if label == "workflow":
                    api.runs[99]["event"] = "workflow_dispatch"
                if label == "fork":
                    item["workflow_run"]["head_repository_id"] = 10
                if label == "expired":
                    item["expired"] = True
                if label == "ambiguous":
                    api.run_artifacts[99].append(item.copy())
                if label == "zip":
                    item["digest"] = "sha256:" + "1" * 64
                if label == "replaced":
                    item["created_at"] = "2026-12-11T10:05:01Z"
                if label == "failed job":
                    api.runs[99]["jobs"][0]["conclusion"] = "failure"
                if label == "arch":
                    Path(env["CMUX_LIPO_TOOL"]).write_text("#!/bin/sh\necho x86_64\n")
                products = self.dir / "restored"
                with self.assertRaises(dev_reuse.Miss):
                    arm64_reuse.lookup(api, self.KEY, self.SHA, env, self.dir / "dl", products)
                self.assertFalse(products.exists())

    def test_index_for_other_source_is_not_replaced_by_weaker_evidence(self):
        api = self.make_setup()
        with self.assertRaisesRegex(dev_reuse.Miss, "source differs"):
            arm64_reuse.lookup(api, self.KEY, "0" * 40, self.rc_env(), self.dir / "dl", self.dir / "restored")
        self.assertNotIn("download:prod-url", api.calls)
        self.assertFalse(any("actions/workflows/" in call for call in api.calls))

    def test_rc_lookup_hits_and_unpacks_verified_nightly_next_arm64_app(self):
        api = self.make_setup()
        products = self.dir / "restored"
        result = arm64_reuse.lookup(api, self.KEY, self.SHA, self.rc_env(), self.dir / "dl", products)
        self.assertEqual(result["hit"], "true")
        self.assertEqual(result["source_sha"], self.SHA)
        self.assertEqual(result["producer_job"], "nightly-next-build")
        self.assertTrue((products / "cmux.app/Contents/MacOS/cmux").is_file())

    def test_rc_dry_lookup_also_hits(self):
        api = self.make_setup()
        result = arm64_reuse.lookup(api, self.KEY, self.SHA, self.rc_env("refs/heads/rc-dry/smoke"), self.dir / "dl2", self.dir / "restored2")
        self.assertEqual(result["hit"], "true")

    def test_cli_recovers_successful_recorded_attempt_after_failed_rerun(self):
        # test-category: guard why=latest jobs must not erase a completed Nightly checkpoint
        api = self.make_setup()
        api.token = "fixture"
        api.runs[99]["attempt_jobs"] = {1: api.runs[99]["jobs"]}
        api.runs[99]["jobs"] = [dict(api.runs[99]["jobs"][0], run_attempt=2, conclusion="failure")]
        out = io.StringIO()
        with mock.patch.dict(os.environ, self.rc_env(), clear=True), mock.patch.object(dev_reuse, "Api", return_value=api), redirect_stdout(out):
            code = arm64_reuse.main(["lookup", "--key", self.KEY, "--source-sha", self.SHA, "--out", str(self.dir / "dl"), "--products", str(self.dir / "restored")])
        self.assertEqual(code, 0)
        self.assertIn("hit=true", out.getvalue())
        self.assertIn("source_run_attempt=1", out.getvalue())
        self.assertIn("actions/runs/99/attempts/1/jobs?per_page=100", api.calls)
        self.assertFalse(any("filter=latest" in call for call in api.calls))

    def test_cli_failed_recorded_attempt_falls_back_despite_latest_success(self):
        api = self.make_setup()
        api.token = "fixture"
        api.runs[99]["attempt_jobs"] = {1: [dict(api.runs[99]["jobs"][0], conclusion="failure")]}
        api.runs[99]["jobs"][0]["run_attempt"] = 2
        out = io.StringIO()
        with mock.patch.dict(os.environ, self.rc_env(), clear=True), mock.patch.object(dev_reuse, "Api", return_value=api), redirect_stdout(out):
            self.assertEqual(arm64_reuse.main(["lookup", "--key", self.KEY, "--source-sha", self.SHA, "--out", str(self.dir / "dl"), "--products", str(self.dir / "restored")]), 0)
        self.assertIn("hit=false", out.getvalue())
        self.assertIn("did not succeed", out.getvalue())
        self.assertNotIn("download:prod-url", api.calls)

    def test_lookup_rejects_incomplete_attempt_or_mismatched_workflow_before_download(self):
        for target, changes in (
            ("run", {"job_count": 2}),
            ("run", {"id": 100}),
            ("run", {"path": ".github/workflows/other.yml"}),
            ("job", {"run_attempt": 2}),
            ("job", {"run_attempt": True}),
            ("job", {"run_id": 100}),
            ("job", {"head_sha": self.SHA}),
            ("product", {"id": 100}),
            ("product", {"head_sha": self.SHA}),
            ("product", {"head_repository_id": 56789}),
            ("record", {"head_sha": self.SHA}),
        ):
            with self.subTest(target=target, changes=changes):
                api = self.make_setup()
                run = api.runs[99]
                objects = {"run": run, "job": run["jobs"][0],
                           "product": api.run_artifacts[99][0]["workflow_run"],
                           "record": api.artifacts[0]["workflow_run"]}
                objects[target].update(changes)
                with self.assertRaises(dev_reuse.Miss):
                    arm64_reuse.lookup(api, self.KEY, self.SHA, self.rc_env(), self.dir / "dl", self.dir / "restored")
                self.assertNotIn("download:prod-url", api.calls)

    def test_lookup_rejects_replaced_prebuilt_handoff_even_for_identical_archive(self):
        # The run-scoped artifact can be overwritten by a rerun with identical app bytes.
        for field, value in (
            ("run_id", "100"), ("run_attempt", "2"), ("source_sha", "e" * 40),
            ("producer_job", "nightly-next-prebuild"), ("schema", "unknown"),
            ("archive", "other.tar.gz"), ("bytes", 1), ("sha256", "f" * 64),
            ("ref", "refs/heads/main"), ("clean_env", "fresh-clone"), ("cache_trust", "off"),
        ):
            with self.subTest(field=field):
                api = self.make_setup(handoff_overrides={field: value})
                with self.assertRaises(dev_reuse.Miss):
                    arm64_reuse.lookup(api, self.KEY, self.SHA, self.rc_env(), self.dir / "dl", self.dir / "restored")
                self.assertIn("download:prod-url", api.calls)
                self.assertFalse((self.dir / "restored").exists())

    def test_only_split_release_archive_can_omit_handoff(self):
        api = self.make_setup()
        archive = self.make_archive()
        api.files["prod-url"] = zip_bytes({archive.name: archive.read_bytes()})
        with self.assertRaises(dev_reuse.Miss):
            arm64_reuse.lookup(api, self.KEY, self.SHA, self.rc_env(), self.dir / "dl", self.dir / "restored")
        mismatched = self.make_setup(split=True, manifest_overrides={"producer_job": "nightly-next-build"})
        with self.assertRaises(dev_reuse.Miss):
            arm64_reuse.lookup(mismatched, self.KEY, self.SHA, self.rc_env(), self.dir / "dl", self.dir / "restored")
        self.assertNotIn("download:prod-url", mismatched.calls)
        split = self.make_setup(split=True)
        result = arm64_reuse.lookup(split, self.KEY, self.SHA, self.rc_env(), self.dir / "dl", self.dir / "restored")
        self.assertEqual(result["producer_job"], "build-nightly-app")
        self.assertEqual(result["hit"], "true")

    def test_non_rc_consumer_is_refused_without_api_calls(self):
        for ref in ("refs/heads/main", "refs/heads/nightly-next", "refs/pull/99/merge"):
            with self.subTest(ref=ref):
                api = self.make_setup()
                with self.assertRaises(dev_reuse.Miss):
                    arm64_reuse.lookup(api, self.KEY, self.SHA, self.rc_env(ref), self.dir / "dl", self.dir / f"r-{ref.replace('/', '_')}")
                self.assertEqual(api.calls, [])

    def test_untrusted_provenance_or_failed_job_or_bad_digest_is_refused(self):
        cases = [
            ("missing attempt", {"run_attempt": None}, None),
            ("invalid attempt", {"run_attempt": True}, None),
            ("wrong dependency key", {"key": "c" * 64}, None),
            ("invalid source", {"source_sha": "bad"}, None),
            ("wrong ref", {"ref": "refs/heads/rc/v2.0.0"}, None),
            ("bad clean_env", {"clean_env": "unknown"}, None),
            ("bad cache_trust", {"cache_trust": "pr-writable"}, None),
            ("bad sha256", {"archive_sha256": "f" * 64}, None),
            ("bad product_artifact", {"product_artifact": "evil-artifact"}, None),
            ("workflow_dispatch run", None, {"event": "workflow_dispatch"}),
            ("failed producer job", None, {"jobs": [{"name": "nightly-next-build", "status": "completed", "conclusion": "failure"}]}),
        ]
        for label, m_ov, r_ov in cases:
            with self.subTest(case=label):
                api = self.make_setup(manifest_overrides=m_ov, run_overrides=r_ov)
                with self.assertRaises(dev_reuse.Miss):
                    arm64_reuse.lookup(api, self.KEY, self.SHA, self.rc_env(), self.dir / f"dl-{label}", self.dir / f"r-{label}")

    def test_record_from_prebuilt_manifest_enforces_provenance(self):
        prebuilt_manifest = self.dir / "cmux-prebuilt-app.json"
        env = {
            "GITHUB_RUN_ID": "42", "GITHUB_RUN_ATTEMPT": "1", "GITHUB_JOB": "nightly-next-build",
            "GITHUB_REF": "refs/heads/nightly-next", "NIGHTLY_BUILD_SHA": self.SHA,
            "CMUX_BUILD_CLEAN_ENV": "trusted-only-runner", "CMUX_CACHE_TRUST": "trusted-writes-only",
        }
        archive = self.make_archive()
        with mock.patch.dict(os.environ, env, clear=True):
            handoff = arm64_reuse.prebuild.write_manifest(archive)
        out = self.dir / "manifest.json"
        args = argparse.Namespace(
            key=self.KEY,
            sha=self.SHA,
            out=str(out),
            prebuilt_manifest=str(prebuilt_manifest),
            archive="",
            product_artifact="",
            producer_job="nightly-next-build",
        )
        manifest = arm64_reuse.record(args, env)
        self.assertEqual(manifest["product_artifact"], "cmux-nightly-prebuilt-app-42")
        self.assertEqual(manifest["archive_sha256"], hashlib.sha256(archive.read_bytes()).hexdigest())

        for field, value in (("ref", "refs/heads/rc/v2.0.0"), ("run_id", "43"), ("run_attempt", "2"),
                             ("source_sha", "e" * 40), ("producer_job", "nightly-next-prebuild")):
            with self.subTest(field=field):
                prebuilt_manifest.write_text(json.dumps({**handoff, field: value}))
                with self.assertRaises(dev_reuse.Miss):
                    arm64_reuse.record(args, env)


class LipoMergeAppBundlesTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.lipo = str(make_fake_lipo(self.dir))

    def tearDown(self):
        self.tmp.cleanup()

    def build_pair(self) -> tuple[Path, Path]:
        arm = self.dir / "arm64-products"
        x86 = self.dir / "x86-products"
        arm_app = arm / "cmux.app/Contents"
        x86_app = x86 / "cmux.app/Contents"

        for rel in (
            "MacOS/cmux",
            "Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp",
            "Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework",
            "Frameworks/libcmux_cef_shim.dylib",
            "Frameworks/cmux Helper.app/Contents/MacOS/cmux Helper",
            "Frameworks/MediaRemoteAdapter.framework/Versions/A/MediaRemoteAdapter",
            "PlugIns/CmuxShare.appex/Contents/MacOS/CmuxShare",
            "Resources/bin/cmux-diff-sidecar",
        ):
            write_fake_macho(arm_app / rel, "arm64")
            write_fake_macho(x86_app / rel, "x86_64")

        # Already universal xcframework in both.
        write_fake_macho(arm_app / "Frameworks/Sparkle.framework/Versions/B/Sparkle", "arm64", "x86_64")
        write_fake_macho(x86_app / "Frameworks/Sparkle.framework/Versions/B/Sparkle", "arm64", "x86_64")

        # Arch-specific CEF snapshots.
        (arm_app / "Frameworks/Chromium Embedded Framework.framework/Versions/A/Resources").mkdir(parents=True)
        (arm_app / "Frameworks/Chromium Embedded Framework.framework/Versions/A/Resources/v8_context_snapshot.arm64.bin").write_bytes(b"arm-v8")
        (x86_app / "Frameworks/Chromium Embedded Framework.framework/Versions/A/Resources").mkdir(parents=True)
        (x86_app / "Frameworks/Chromium Embedded Framework.framework/Versions/A/Resources/v8_context_snapshot.x86_64.bin").write_bytes(b"x86-v8")

        # arm64-only remote browser host (with relative CEF symlink).
        rbh = arm_app / "Helpers/cmux-remote-browser-host.app/Contents"
        write_fake_macho(rbh / "MacOS/cmux-remote-browser-host", "arm64")
        (rbh / "Frameworks").mkdir(parents=True)
        (rbh / "Frameworks/Chromium Embedded Framework.framework").symlink_to("../../../../Frameworks/Chromium Embedded Framework.framework")

        # Iroh stub present only in freshly compiled x86_64 app (dropped later).
        write_fake_macho(x86_app / "Frameworks/Iroh.framework/Versions/A/Iroh", "x86_64")

        # Non-Mach-O RC icon stays from x86_64 app.
        (x86_app / "Resources").mkdir(parents=True, exist_ok=True)
        (x86_app / "Resources/AppIcon-RC.icns").write_bytes(b"rc-icon")
        (arm_app / "Resources").mkdir(parents=True, exist_ok=True)
        (arm_app / "Resources/AppIcon-Nightly.icns").write_bytes(b"nightly-icon")

        # dSYMs beside cmux.app.
        write_fake_macho(arm / "cmux.app.dSYM/Contents/Resources/DWARF/cmux", "arm64")
        write_fake_macho(x86 / "cmux.app.dSYM/Contents/Resources/DWARF/cmux", "x86_64")
        return arm, x86

    def test_merges_all_macho_slices_arm64_payloads_and_dsyms(self):
        arm, x86 = self.build_pair()
        stats = lipo_merge.merge_products(arm, x86, lipo=self.lipo)
        self.assertEqual(stats["merged_macho"], 8)
        self.assertEqual(stats["already_universal"], 1)
        self.assertTrue(stats["copied_remote_browser_host"])
        self.assertEqual(stats["copied_cef_arm64_files"], 1)
        self.assertEqual(stats["merged_dsyms"], 1)
        self.assertEqual(stats["verified_macho"], 9)

        x86_app = x86 / "cmux.app/Contents"
        self.assertEqual(lipo_merge.lipo_archs(self.lipo, x86_app / "MacOS/cmux"), ["arm64", "x86_64"])
        self.assertEqual(
            lipo_merge.lipo_archs(self.lipo, x86_app / "Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp"),
            ["arm64", "x86_64"],
        )
        self.assertEqual(
            lipo_merge.lipo_archs(self.lipo, x86 / "cmux.app.dSYM/Contents/Resources/DWARF/cmux"),
            ["arm64", "x86_64"],
        )
        self.assertTrue((x86_app / "Helpers/cmux-remote-browser-host.app/Contents/Frameworks/Chromium Embedded Framework.framework").is_symlink())
        self.assertTrue((x86_app / "Frameworks/Chromium Embedded Framework.framework/Versions/A/Resources/v8_context_snapshot.arm64.bin").is_file())
        self.assertTrue((x86_app / "Frameworks/Chromium Embedded Framework.framework/Versions/A/Resources/v8_context_snapshot.x86_64.bin").is_file())
        self.assertTrue((x86_app / "Resources/AppIcon-RC.icns").is_file())
        self.assertFalse((x86_app / "Resources/AppIcon-Nightly.icns").exists())

    def test_missing_arm64_counterpart_raises_merge_error(self):
        arm, x86 = self.build_pair()
        (arm / "cmux.app/Contents/PlugIns/CmuxShare.appex/Contents/MacOS/CmuxShare").unlink()
        with self.assertRaises(lipo_merge.MergeError):
            lipo_merge.merge_products(arm, x86, lipo=self.lipo)


class AppBuildReleaseRcTests(unittest.TestCase):
    def _run_build(self, extra_env: dict[str, str], lipo_exit: int = 0) -> tuple[int, list[str], str]:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / "repo"
            runner_temp = Path(tmp) / "temp"
            runner_temp.mkdir()
            (root / "scripts/ci/nightly-steps").mkdir(parents=True)
            (root / "scripts/ci/lib").mkdir(parents=True)
            (root / "scripts/cmux-next/lib").mkdir(parents=True)
            shutil.copy(ROOT / "scripts/ci/nightly-steps/app-build-release.sh", root / "scripts/ci/nightly-steps/")
            shutil.copy(ROOT / "scripts/ci/nightly-steps/build-phase.sh", root / "scripts/ci/nightly-steps/")

            stubs = {
                "scripts/cmux-next/lib/nightly-swift-defines.sh": 'CMUX_NIGHTLY_NEXT_SWIFT_DEFINES="-DCMUX_BLOCKING_CHECKS"\n',
                "scripts/cmux-next/lib/swift-size-opt.sh": "swift_size_opt_xcodebuild_args() { echo SWIFT_OPTIMIZATION_LEVEL=-Osize; }\n",
                "scripts/cmux-next/lib/compilation-cache.sh": "cmux_next_runtime_cas_failed() { return 1; }\ncmux_next_build_service_crashed() { return 1; }\n",
                "scripts/cmux-next/cef-cache-root.sh": "#!/bin/sh\necho /tmp/cef\n",
                "scripts/ci/fleet-compilation-cache.sh": "#!/bin/sh\nexit 0\n",
                "scripts/ci/nightly-steps/app-host-build-root.sh": 'host_root=""\nbuild_root="$PWD"\nderived_data="build-universal"\n',
                "scripts/ci/github-egress-direct.sh": "github_egress_probe() { :; }\ngithub_egress_retry_direct() { return 1; }\n",
                "scripts/ci/spm_artifact_preflight.py": "import sys; sys.exit(0)\n",
                "scripts/ci/lib/compile-output-cache.sh": 'cmux_compile_cache_run() { shift 5; "$@"; }\n',
                "scripts/ci/run-with-helper-prebuild.py": "import subprocess, sys; i = sys.argv.index('--'); sys.exit(subprocess.call(sys.argv[i+1:]))\n",
                "scripts/ci/run-xcodebuild-with-diagnostics.sh": '#!/bin/sh\nshift\nexec "$@"\n',
                "scripts/ci/lipo_merge_app_bundles.py": f"import sys; print('FAKE_LIPO_MERGE', sys.argv[1:]); sys.exit({lipo_exit})\n",
            }
            for rel, content in stubs.items():
                p = root / rel
                p.parent.mkdir(parents=True, exist_ok=True)
                p.write_text(content)
                p.chmod(0o755)

            log_args = runner_temp / "xcodebuild-calls.log"
            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            xc = bin_dir / "xcodebuild"
            xc.write_text(
                f"""#!/bin/sh
printf '%s\\n' "$*" >> "{log_args}"
mkdir -p build-universal/Build/Products/Release/cmux.app/Contents/MacOS
printf 'bin' > build-universal/Build/Products/Release/cmux.app/Contents/MacOS/cmux
exit 0
"""
            )
            xc.chmod(0o755)

            env = {
                **os.environ,
                "PATH": f"{bin_dir}:{os.environ['PATH']}",
                "RUNNER_TEMP": str(runner_temp),
                "IMPORT_VARIANT": "full",
                "SWIFT_IMPORT_FLAGS": "",
                "EMPTY_BROWSER_SOURCES": "false",
                "BUILD_TRACK": "rc",
                "NIGHTLY_COMPILE_ARCHS": "arm64 x86_64",
                "CHANNEL_ICON_NAME": "AppIcon-RC",
                "DECIDE_COLD_CACHE_DISABLE": "",
                "CMUX_SKIP_APP_FFI_OP_PIN": "1",
                **extra_env,
            }
            proc = subprocess.run(
                ["bash", "scripts/ci/nightly-steps/app-build-release.sh"],
                cwd=root,
                env=env,
                capture_output=True,
                text=True,
                check=False, stdin=subprocess.DEVNULL,
            )
            calls = log_args.read_text().splitlines() if log_args.exists() else []
            return proc.returncode, calls, proc.stdout + proc.stderr

    def test_rc_compiles_with_blocking_checks_and_uses_x86_64_only_when_arm64_reused(self):
        with tempfile.TemporaryDirectory() as tmp:
            reuse_dir = Path(tmp) / "arm64-products"
            write_fake_macho(reuse_dir / "cmux.app/Contents/MacOS/cmux", "arm64")
            rc, calls, output = self._run_build({"RC_ARM64_REUSE_DIR": str(reuse_dir)}, lipo_exit=0)
            self.assertEqual(rc, 0, output)
            self.assertEqual(len(calls), 1)
            self.assertIn("ARCHS=x86_64", calls[0])
            self.assertIn("-DCMUX_BLOCKING_CHECKS", calls[0])
            self.assertIn("FAKE_LIPO_MERGE", output)

    def test_rc_falls_back_to_universal_build_when_lipo_merge_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            reuse_dir = Path(tmp) / "arm64-products"
            write_fake_macho(reuse_dir / "cmux.app/Contents/MacOS/cmux", "arm64")
            rc, calls, output = self._run_build({"RC_ARM64_REUSE_DIR": str(reuse_dir)}, lipo_exit=1)
            self.assertEqual(rc, 0, output)
            self.assertEqual(len(calls), 2)
            self.assertIn("ARCHS=x86_64", calls[0])
            self.assertIn("ARCHS=arm64 x86_64", calls[1])
            self.assertIn("RC arm64 reuse fallback", output)


class InjectIconSwapTests(unittest.TestCase):
    def test_shell_scripts_parse_with_bash(self):
        for rel in (
            "scripts/ci/nightly-steps/inject-nightly-identities.sh",
            "scripts/ci/nightly-steps/app-build-release.sh",
            "scripts/ci/nightly-arm64-product.sh",
        ):
            proc = subprocess.run(["/bin/bash", "-n", str(ROOT / rel)], capture_output=True, text=True, check=False, stdin=subprocess.DEVNULL)
            self.assertEqual(proc.returncode, 0, f"{rel}: {proc.stderr}")

    @unittest.skipUnless(Path("/usr/libexec/PlistBuddy").is_file(), "requires macOS PlistBuddy")
    def test_inject_identities_swaps_icon_only_when_needed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            app = root / "build-universal/Build/Products/Release/cmux.app/Contents"
            (app / "Resources").mkdir(parents=True)
            (app / "Resources/AppIcon-Nightly.icns").write_bytes(b"nightly-icns")
            (app / "Resources/Assets.car").write_bytes(b"old-car")
            plist = {
                "CFBundleName": "cmux",
                "CFBundleDisplayName": "cmux",
                "CFBundleIdentifier": "com.cmuxterm.app",
                "CFBundleIconFile": "AppIcon-Nightly",
                "CFBundleIconName": "AppIcon-Nightly",
                "CFBundleShortVersionString": "0.1.0",
                "CFBundleVersion": "1",
                "CFBundleURLTypes": [
                    {"CFBundleURLName": "cmux", "CFBundleURLSchemes": ["cmux"]},
                    {"CFBundleURLName": "com.cmuxterm.app.auth", "CFBundleURLSchemes": ["cmux-auth"]},
                ],
            }
            with (app / "Info.plist").open("wb") as handle:
                plistlib.dump(plist, handle)

            # Fake actool that records its args and writes Assets.car + AppIcon-RC.icns.
            actool_log = root / "actool.log"
            fake_actool = root / "fake-actool"
            fake_actool.write_text(
                f"""#!/bin/sh
echo "$*" >> "{actool_log}"
out=""
icon=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --compile) out="$2"; shift 2 ;;
    --app-icon) icon="$2"; shift 2 ;;
    *) shift ;;
  esac
done
printf 'compiled-car-%s' "$icon" > "$out/Assets.car"
printf 'compiled-icns-%s' "$icon" > "$out/${{icon}}.icns"
"""
            )
            fake_actool.chmod(0o755)
            (root / "Assets.xcassets").mkdir()
            gh_env = root / "github.env"
            gh_env.write_text("")

            base_env = {
                **os.environ,
                "GITHUB_ENV": str(gh_env),
                "BUILD_SHORT_SHA": "1234567",
                "NIGHTLY_BUILD": "42",
                "NIGHTLY_MARKETING_VERSION": "2.0.0-rc.1",
                "NIGHTLY_VARIANT": "universal",
                "CHANNEL": "rc",
                "TRACK": "rc",
                "CHANNEL_BUNDLE_ID": "com.cmuxterm.app.rc",
                "CHANNEL_APP_NAME": "cmux RC",
                "CHANNEL_URL_SCHEME": "cmux-rc",
                "CHANNEL_DMG_PREFIX": "cmux-rc-macos",
                "CHANNEL_FEED_BASE": "https://files.cmux.com/rc",
                "CHANNEL_ICON_NAME": "AppIcon-RC",
                "NOTARY_PROBE": "false",
                "SPARKLE_PUBLIC_KEY": "test-key",
                "CMUX_ACTOOL_BIN": str(fake_actool),
                "CMUX_ASSETS_XCASSETS": str(root / "Assets.xcassets"),
            }
            proc = subprocess.run(
                ["bash", str(ROOT / "scripts/ci/nightly-steps/inject-nightly-identities.sh")],
                cwd=root,
                env=base_env,
                capture_output=True,
                text=True,
                check=False, stdin=subprocess.DEVNULL,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            rc_app = root / "build-universal/Build/Products/Release/cmux RC.app/Contents"
            updated = plistlib.loads((rc_app / "Info.plist").read_bytes())
            self.assertEqual(updated["CFBundleIconName"], "AppIcon-RC")
            self.assertEqual(updated["CFBundleIconFile"], "AppIcon-RC")
            self.assertEqual((rc_app / "Resources/AppIcon-RC.icns").read_bytes(), b"compiled-icns-AppIcon-RC")
            self.assertEqual((rc_app / "Resources/Assets.car").read_bytes(), b"compiled-car-AppIcon-RC")
            self.assertFalse((rc_app / "Resources/AppIcon-Nightly.icns").exists())
            self.assertIn("--app-icon AppIcon-RC", actool_log.read_text())

            # Re-running when icon already matches is a no-op (actool is NOT called again).
            shutil.move(rc_app.parent, root / "build-universal/Build/Products/Release/cmux.app")
            actool_log.unlink()
            proc2 = subprocess.run(
                ["bash", str(ROOT / "scripts/ci/nightly-steps/inject-nightly-identities.sh")],
                cwd=root,
                env=base_env,
                capture_output=True,
                text=True,
                check=False, stdin=subprocess.DEVNULL,
            )
            self.assertEqual(proc2.returncode, 0, proc2.stderr + proc2.stdout)
            self.assertFalse(actool_log.exists(), "actool must not run when icon already matches")


if __name__ == "__main__":
    unittest.main()
