#!/usr/bin/env python3
"""Unit tests for RC cmux-tui reuse, x86_64-only builds, and manifest-universal.json supplement."""
from __future__ import annotations

import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-tui-artifacts.yml"

_spec = importlib.util.spec_from_file_location("rc_tui_reuse", ROOT / "scripts/cmux-next/rc_tui_reuse.py")
rc_tui_reuse = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(rc_tui_reuse)


def _sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _make_prefix_manifests(
    commit: str, targets: tuple[str, ...], *, base_url: str = "https://files.cmux.com", manifest_name: str = "manifest.json"
) -> dict[str, dict]:
    tui_bins: dict[str, str] = {}
    relay_bins: dict[str, str] = {}
    chatmux_arts: dict[str, dict] = {}
    for target in targets:
        prefixes = (
            rc_tui_reuse.DARWIN_REQUIRED_PREFIXES
            if target.endswith("-apple-darwin")
            else rc_tui_reuse.LINUX_REQUIRED_PREFIXES
        )
        for prefix in prefixes:
            name = f"{prefix}{target}"
            tui_bins[name] = _sha(f"{commit}:{name}".encode())
        relay_name = f"cmux-relay-{target}"
        relay_bins[relay_name] = _sha(f"{commit}:{relay_name}".encode())
        chatmux_name = f"chatmux-relay-{target}"
        chatmux_arts[target] = {
            "chatmux-relay": {"name": chatmux_name, "sha256": _sha(f"{commit}:{chatmux_name}".encode())},
            "cmux-tui": {"name": f"cmux-tui-{target}", "sha256": tui_bins[f"cmux-tui-{target}"]},
        }
    return {
        f"{base_url}/cmux-tui/{commit}/{manifest_name}": {"commit": commit, "sourceCommit": commit, "binaries": tui_bins},
        f"{base_url}/cmux-relay/{commit}/{manifest_name}": {"commit": commit, "sourceCommit": commit, "binaries": relay_bins},
        f"{base_url}/chatmux-relay/{commit}/{manifest_name}": {"sourceCommit": commit, "artifacts": chatmux_arts},
    }


def _write_exec(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


class TestRcTuiReuseInspect(unittest.TestCase):
    TREE_KEY = "1" * 40
    BASE_SHA = "a" * 40
    RC_SHA = "b" * 40
    UNIV_SHA = "c" * 40

    def _fetcher(self, store: dict[str, dict]):
        def fetch(url: str):
            return store.get(url.split("?", 1)[0])
        return fetch

    def test_unpublished_tree_falls_back_to_full_build(self) -> None:
        out = rc_tui_reuse.inspect_rc_reuse(
            tree_key=self.TREE_KEY, sha=self.RC_SHA, tree_ready=False, fetch_json=self._fetcher({})
        )
        self.assertEqual(out["rc_build_mode"], "full")
        self.assertEqual(out["rc_target_set"], "")
        self.assertEqual(out["rc_supplement_manifest"], "false")

    def test_ready_arm64_linux_tree_builds_only_x86_64(self) -> None:
        store = _make_prefix_manifests(self.BASE_SHA, rc_tui_reuse.BASE_TARGETS)
        store[f"https://files.cmux.com/cmux-tui/tree/{self.TREE_KEY}/source.json"] = {
            "key": self.TREE_KEY,
            "commit": self.BASE_SHA,
        }
        out = rc_tui_reuse.inspect_rc_reuse(
            tree_key=self.TREE_KEY, sha=self.RC_SHA, tree_ready=True, fetch_json=self._fetcher(store)
        )
        self.assertEqual(out["rc_build_mode"], "x86_64-only")
        self.assertEqual(out["rc_target_set"], "macos-x86_64")
        self.assertEqual(out["rc_reuse_commit"], self.BASE_SHA)
        self.assertEqual(out["rc_reuse_manifest"], "manifest.json")
        self.assertEqual(out["rc_supplement_manifest"], "false")

    def test_ready_universal_tree_marker_skips_all_four_builds(self) -> None:
        store = _make_prefix_manifests(self.UNIV_SHA, rc_tui_reuse.ALL_TARGETS)
        store[f"https://files.cmux.com/cmux-tui/tree/{self.TREE_KEY}/universal.json"] = {
            "key": self.TREE_KEY,
            "commit": self.UNIV_SHA,
            "manifest": "manifest.json",
        }
        out = rc_tui_reuse.inspect_rc_reuse(
            tree_key=self.TREE_KEY, sha=self.RC_SHA, tree_ready=True, fetch_json=self._fetcher(store)
        )
        self.assertEqual(out["rc_build_mode"], "reuse-universal")
        self.assertEqual(out["rc_target_set"], "")
        self.assertEqual(out["rc_reuse_commit"], self.UNIV_SHA)
        self.assertEqual(out["rc_reuse_x86_64_commit"], self.UNIV_SHA)

    def test_versioned_rc_builds_both_slices_before_first_publication(self) -> None:
        store = _make_prefix_manifests(self.UNIV_SHA, rc_tui_reuse.ALL_TARGETS)
        store[f"https://files.cmux.com/cmux-tui/tree/{self.TREE_KEY}/universal.json"] = {
            "key": self.TREE_KEY, "commit": self.UNIV_SHA, "manifest": "manifest.json",
        }
        for ref, mode in (
            ("refs/heads/rc/v2.0.0-rc6", "full"),
            ("refs/heads/rc/v2.0.0", "full"),
            ("refs/heads/rc-dry/v2.0.0-rc6", "reuse-universal"),
            ("refs/heads/feat-cmux-next", "reuse-universal"),
        ):
            with self.subTest(ref=ref):
                out = rc_tui_reuse.inspect_rc_reuse(
                    tree_key=self.TREE_KEY, sha=self.RC_SHA, tree_ready=True, ref=ref, fetch_json=self._fetcher(store)
                )
                self.assertEqual(out["rc_build_mode"], mode)
                if mode == "full":
                    self.assertEqual(out["rc_target_set"], "")
                    self.assertEqual(out["rc_reuse_commit"], "")
                    self.assertEqual(out["rc_reuse_x86_64_commit"], "")

    def test_versioned_rc_preserves_write_once_manifest(self) -> None:
        for targets, mode in ((rc_tui_reuse.BASE_TARGETS, "x86_64-only"), (rc_tui_reuse.ALL_TARGETS, "skip")):
            with self.subTest(mode=mode):
                out = rc_tui_reuse.inspect_rc_reuse(
                    tree_key=self.TREE_KEY, sha=self.RC_SHA, tree_ready=True, ref="refs/heads/rc/v2.0.0-rc5",
                    fetch_json=self._fetcher(_make_prefix_manifests(self.RC_SHA, targets)),
                )
                self.assertEqual(out["rc_build_mode"], mode)

    def test_arm64_only_commit_manifest_supplements_with_x86_64_only(self) -> None:
        # Run 48672197757 race: feat-cmux-next already wrote arm64-only cmux-tui/$SHA/manifest.json.
        store = _make_prefix_manifests(self.BASE_SHA, rc_tui_reuse.BASE_TARGETS)
        out = rc_tui_reuse.inspect_rc_reuse(
            tree_key=self.TREE_KEY, sha=self.BASE_SHA, tree_ready=True, fetch_json=self._fetcher(store)
        )
        self.assertEqual(out["commit_manifest_ready"], "true")
        self.assertEqual(out["commit_manifest_has_x86_64"], "false")
        self.assertEqual(out["rc_supplement_manifest"], "true")
        self.assertEqual(out["rc_build_mode"], "x86_64-only")
        self.assertEqual(out["rc_target_set"], "macos-x86_64")
        self.assertEqual(out["rc_reuse_commit"], self.BASE_SHA)

    def test_arm64_only_commit_manifest_reuses_universal_tree_x86_64_with_zero_builds(self) -> None:
        store = {}
        store.update(_make_prefix_manifests(self.BASE_SHA, rc_tui_reuse.BASE_TARGETS))
        store.update(_make_prefix_manifests(self.UNIV_SHA, rc_tui_reuse.ALL_TARGETS))
        store[f"https://files.cmux.com/cmux-tui/tree/{self.TREE_KEY}/universal.json"] = {
            "key": self.TREE_KEY,
            "commit": self.UNIV_SHA,
            "manifest": "manifest.json",
        }
        out = rc_tui_reuse.inspect_rc_reuse(
            tree_key=self.TREE_KEY, sha=self.BASE_SHA, tree_ready=True, fetch_json=self._fetcher(store)
        )
        self.assertEqual(out["rc_supplement_manifest"], "true")
        self.assertEqual(out["rc_build_mode"], "reuse-universal")
        self.assertEqual(out["rc_reuse_commit"], self.BASE_SHA)
        self.assertEqual(out["rc_reuse_x86_64_commit"], self.UNIV_SHA)

    def test_already_supplemented_commit_skips(self) -> None:
        store = {}
        store.update(_make_prefix_manifests(self.BASE_SHA, rc_tui_reuse.BASE_TARGETS))
        store.update(
            _make_prefix_manifests(self.BASE_SHA, rc_tui_reuse.ALL_TARGETS, manifest_name="manifest-universal.json")
        )
        out = rc_tui_reuse.inspect_rc_reuse(
            tree_key=self.TREE_KEY, sha=self.BASE_SHA, tree_ready=True, fetch_json=self._fetcher(store)
        )
        self.assertEqual(out["commit_manifest_has_x86_64"], "true")
        self.assertEqual(out["rc_build_mode"], "skip")

    def test_only_complete_base_sets_enable_supplement_at_both_stages(self) -> None:
        manifests = _make_prefix_manifests(self.RC_SHA, rc_tui_reuse.BASE_TARGETS)
        for mask in range(8):
            store = {url: doc for index, (url, doc) in enumerate(manifests.items()) if mask & (1 << index)}
            with self.subTest(present=list(store)):
                self._check_base_set(store, complete=mask == 7)

        for url in manifests:
            with self.subTest(missing_target=url):
                store = dict(manifests)
                store[url] = _make_prefix_manifests(self.RC_SHA, rc_tui_reuse.BASE_TARGETS[:-1])[url]
                self._check_base_set(store, complete=False)

    def _check_base_set(self, store: dict[str, dict], *, complete: bool) -> None:
        def download(uploader, endpoint_url, bucket, key, dest):
            doc = store.get(f"https://files.cmux.com/{key}")
            if doc is None:
                return 22
            dest.write_text(json.dumps(doc), encoding="utf-8")
            return 0

        out = rc_tui_reuse.inspect_rc_reuse(
            tree_key=self.TREE_KEY, sha=self.RC_SHA, tree_ready=True, fetch_json=self._fetcher(store)
        )
        expected = "true" if complete else "false"
        self.assertEqual(out["commit_manifest_ready"], expected)
        self.assertEqual(out["rc_supplement_manifest"], expected)
        self.assertEqual(out["rc_build_mode"], "x86_64-only" if complete else "full")
        with mock.patch.object(rc_tui_reuse, "_r2_download", side_effect=download):
            detected = rc_tui_reuse.detect_supplement_r2(
                uploader=Path("unused"), endpoint_url="https://r2.invalid", bucket="cmux-binaries", sha=self.RC_SHA
            )
        self.assertEqual(detected["supplement"], expected)
        self.assertEqual(detected["manifest_name"], "manifest-universal.json" if store else "manifest.json")
        prefixes = [url.split("/")[3] for url in store]
        self.assertEqual(detected.get("repair_prefixes", "").split(), [] if complete else prefixes)

    def test_skip_requires_every_universal_prefix_and_intel_target(self) -> None:
        for name in ("manifest.json", "manifest-universal.json"):
            base = _make_prefix_manifests(self.RC_SHA, rc_tui_reuse.BASE_TARGETS) if name != "manifest.json" else {}
            universal = _make_prefix_manifests(self.RC_SHA, rc_tui_reuse.ALL_TARGETS, manifest_name=name)
            for url in universal:
                for missing in ("prefix", "intel", None):
                    with self.subTest(name=name, url=url, missing=missing):
                        store = {**base, **universal}
                        if missing == "prefix":
                            del store[url]
                        elif missing == "intel":
                            store[url] = _make_prefix_manifests(self.RC_SHA, rc_tui_reuse.BASE_TARGETS, manifest_name=name)[url]
                        out = rc_tui_reuse.inspect_rc_reuse(
                            tree_key=self.TREE_KEY, sha=self.RC_SHA, tree_ready=True, fetch_json=self._fetcher(store)
                        )
                        self.assertEqual(out["commit_manifest_has_x86_64"], "false" if missing else "true")
                        if not missing:
                            self.assertEqual(out["rc_build_mode"], "skip")
                        elif missing == "prefix" and not base:
                            self.assertEqual(out["rc_build_mode"], "full")
                        else:
                            self.assertEqual(out["rc_build_mode"], "x86_64-only")


class TestRcTuiReuseR2Helpers(unittest.TestCase):
    def _make_fake_uploader(self, tmp: Path, bucket_dir: Path) -> Path:
        uploader = tmp / "fake_upload.py"
        _write_exec(
            uploader,
            f"""#!/usr/bin/env python3
import argparse, hashlib, shutil, sys
from pathlib import Path
p = argparse.ArgumentParser()
p.add_argument("--endpoint-url")
p.add_argument("--bucket")
p.add_argument("--key", required=True)
p.add_argument("--download-to")
p.add_argument("--file")
p.add_argument("--write-once", action="store_true")
p.add_argument("--conflict-exit-code", type=int, default=1)
p.add_argument("--content-type")
p.add_argument("--cache-control")
args = p.parse_args()
target = Path({str(bucket_dir)!r}) / args.key
if args.download_to:
    if not target.is_file():
        sys.exit(22)
    Path(args.download_to).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(target, args.download_to)
    sys.exit(0)
if args.file:
    src = Path(args.file)
    if args.write_once and target.is_file():
        if target.read_bytes() != src.read_bytes():
            sys.exit(args.conflict_exit_code)
    target.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, target)
    sys.exit(0)
sys.exit(2)
""",
        )
        return uploader

    def _publish(self, root: Path, uploader: Path, commit: str, commands: dict) -> None:
        """The publish job's own steps, from the reused downloads to the upload, against the fake R2."""
        mode = rc_tui_reuse.detect_supplement_r2(uploader=uploader, endpoint_url="fake", bucket="fake", sha=commit)
        env = dict(os.environ, PATH=f"{root}:{os.environ['PATH']}", RUNNER_TEMP=str(root), R2_ENDPOINT="fake",
                   GITHUB_SHA=commit, GITHUB_RUN_ID="42", GITHUB_SERVER_URL="https://github.com",
                   GITHUB_REPOSITORY="manaflow-ai/cmux", SIGNER="fixture", CMUX_TUI_DARWIN_X86_64="1",
                   RC_BUILD_MODE="full", RC_REUSE_COMMIT="", RC_REUSE_MANIFEST="manifest.json",
                   RC_REUSE_X86_COMMIT="", RC_SUPPLEMENT=mode["supplement"], CMUX_R2_ADOPT_WAIT_SECONDS="0",
                   RC_REPAIR_PREFIXES=mode.get("repair_prefixes", ""), MANIFEST_FILENAME=mode["manifest_name"])
        for step in ("Fetch reused targets from R2 and verify source attestations", "Build manifest and checksums", "Upload to R2"):
            result = subprocess.run(["bash", "-c", commands[step]], cwd=root, env=env, capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, f"{step}: {result.stderr} {result.stdout[-500:]}")

    def _assert_universal_names_published_bytes(self, bucket: Path, commit: str) -> None:
        for prefix in rc_tui_reuse.PREFIXES:
            directory = bucket / prefix / commit
            published = json.loads((directory / "manifest-universal.json").read_text())
            named = dict(published.get("binaries", {}))
            for artifacts in published.get("artifacts", {}).values():
                named.update({item["name"]: item["sha256"] for item in artifacts.values()})
            self.assertTrue(named)
            for name, digest in named.items():
                self.assertEqual(_sha((directory / name).read_bytes()), digest, f"{prefix}/{name}")

    def test_universal_manifest_names_each_prefixs_own_build(self) -> None:
        # Commit 16f60ae88f8c, 2026-12-25: one run wrote cmux-tui/ from the published tree, a second run of the same
        # commit had rebuilt it and wrote chatmux-relay/ with its own cmux-tui. The RC Intel dry run then named the
        # first build's cmux-tui in chatmux-relay/manifest-universal.json, and the write-once path held the second's.
        commit = "e" * 40
        steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["publish"]["steps"]
        commands = {step.get("name"): step.get("run") for step in steps}
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bucket = root / "r2"
            uploader = self._make_fake_uploader(root, bucket)
            _write_exec(root / "git", '#!/bin/sh\ncase "$1" in rev-parse) echo "$GITHUB_SHA";; show) echo 2026-12-11T08:00:00Z;; *) exit 1;; esac\n')
            _write_exec(root / "curl", "#!/bin/sh\nexit 22\n")
            _write_exec(root / "scripts/ci/ensure-gh-attestation.sh", 'gh_waiting_out_rate_limit() { echo "$3" >> verified; }\n')
            (root / "scripts/ci/upload-r2-object.py").symlink_to(uploader)
            (root / "scripts/cmux-next").symlink_to(ROOT / "scripts/cmux-next")
            for url, manifest in _make_prefix_manifests(commit, rc_tui_reuse.BASE_TARGETS).items():
                prefix = url.split("/")[3]
                directory = bucket / prefix / commit
                directory.mkdir(parents=True)
                for name in manifest.get("binaries", {}):
                    (directory / name).write_bytes(f"{commit}:{name}".encode())
                for entry in manifest.get("artifacts", {}).values():
                    relay, tui = entry["chatmux-relay"], entry["cmux-tui"]
                    (directory / relay["name"]).write_bytes(f"{commit}:{relay['name']}".encode())
                    (directory / tui["name"]).write_bytes(b"the second run's build of " + tui["name"].encode())
                    tui["sha256"] = _sha((directory / tui["name"]).read_bytes())
                (directory / "manifest.json").write_text(json.dumps(manifest))
            before = {f: f.read_bytes() for f in bucket.rglob("*") if f.is_file()}
            for url, manifest in _make_prefix_manifests(commit, rc_tui_reuse.ALL_TARGETS).items():
                directory = root / "assets" / url.split("/")[3]
                directory.mkdir(parents=True)
                names = manifest.get("binaries") or [entry["chatmux-relay"]["name"] for entry in manifest["artifacts"].values()]
                for name in names:
                    (directory / name).write_bytes(b"fresh build")

            self._publish(root, uploader, commit, commands)
            self._assert_universal_names_published_bytes(bucket, commit)
            for file, content in before.items():
                self.assertEqual(file.read_bytes(), content, f"{file} was published before and must not change")

    def test_cancelled_after_tui_repairs_both_relays_without_replacing_tui(self) -> None:
        commit = "a" * 40
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["publish"]["steps"]
        commands = {step.get("name"): step.get("run") for step in steps}
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            bucket = root / "r2"
            uploader = self._make_fake_uploader(root, bucket)
            _write_exec(root / "git", '#!/bin/sh\ncase "$1" in rev-parse) echo "$GITHUB_SHA";; show) echo 2026-12-11T08:00:00Z;; *) exit 1;; esac\n')
            _write_exec(root / "curl", "#!/bin/sh\nexit 22\n")
            _write_exec(root / "scripts/ci/ensure-gh-attestation.sh", 'gh_waiting_out_rate_limit() { echo "$3" >> verified; }\n')
            (root / "scripts/ci/upload-r2-object.py").symlink_to(uploader)
            (root / "scripts/cmux-next").symlink_to(ROOT / "scripts/cmux-next")
            original = bucket / "cmux-tui" / commit
            original.mkdir(parents=True)
            base = next(iter(_make_prefix_manifests(commit, rc_tui_reuse.BASE_TARGETS).values()))
            (original / "manifest.json").write_text(json.dumps(base))
            for name in base["binaries"]:
                (original / name).write_bytes(f"{commit}:{name}".encode())
            for url, manifest in _make_prefix_manifests(commit, rc_tui_reuse.ALL_TARGETS).items():
                directory = root / "assets" / url.split("/")[3]
                directory.mkdir(parents=True)
                names = manifest.get("binaries") or [entry["chatmux-relay"]["name"] for entry in manifest["artifacts"].values()]
                for name in names:
                    (directory / name).write_bytes(b"fresh build")

            self._publish(root, uploader, commit, commands)
            self.assertIn("base-cmux-tui-manifest.json", (root / "verified").read_text())
            self.assertEqual(json.loads((original / "manifest.json").read_text()), base)
            for name, digest in base["binaries"].items():
                self.assertEqual(_sha((original / name).read_bytes()), digest)
            self._assert_universal_names_published_bytes(bucket, commit)

            def read_back(url):
                path = bucket / url.removeprefix("https://files.cmux.com/").split("?", 1)[0]
                return json.loads(path.read_text()) if path.is_file() else None

            rerun = rc_tui_reuse.inspect_rc_reuse(tree_key="", sha=commit, tree_ready=False, fetch_json=read_back)
            self.assertEqual(rerun["rc_build_mode"], "skip")

    def test_fetch_reused_and_detect_supplement_and_universal_marker(self) -> None:
        base_commit = "a" * 40
        tree_key = "1" * 40
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            bucket = tmp / "r2"
            uploader = self._make_fake_uploader(tmp, bucket)

            # Seed base arm64 + Linux objects and manifests in fake R2.
            manifests = _make_prefix_manifests(base_commit, rc_tui_reuse.BASE_TARGETS)
            for url, doc in manifests.items():
                rel = url.removeprefix("https://files.cmux.com/")
                dest = bucket / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                dest.write_text(json.dumps(doc), encoding="utf-8")
                prefix = rel.split("/", 1)[0]
                if prefix == "chatmux-relay":
                    for entry in doc["artifacts"].values():
                        for name in (entry["chatmux-relay"]["name"], entry["cmux-tui"]["name"]):
                            (bucket / prefix / base_commit / name).write_bytes(f"{base_commit}:{name}".encode())
                else:
                    for name in doc["binaries"]:
                        (bucket / prefix / base_commit / name).write_bytes(f"{base_commit}:{name}".encode())

            # detect-supplement sees arm64-only manifest.json.
            det = rc_tui_reuse.detect_supplement_r2(
                uploader=uploader, endpoint_url="https://r2.invalid", bucket="cmux-binaries", sha=base_commit
            )
            self.assertEqual(det, {"supplement": "true", "manifest_name": "manifest-universal.json"})

            # Pre-populate freshly built x86_64 binary in assets/cmux-tui and ensure fetch_reused keeps it.
            assets = tmp / "assets"
            (assets / "cmux-tui").mkdir(parents=True)
            fresh_x86 = assets / "cmux-tui/cmux-tui-x86_64-apple-darwin"
            fresh_x86.write_bytes(b"fresh-intel")

            manifests_out = tmp / "manifests"
            rc_tui_reuse.fetch_reused_from_r2(
                uploader=uploader,
                endpoint_url="https://r2.invalid",
                bucket="cmux-binaries",
                base_commit=base_commit,
                base_manifest="manifest.json",
                x86_commit="",
                x86_manifest="manifest.json",
                assets_dir=assets,
                manifests_out=manifests_out,
                overwrite_base=True,
            )
            self.assertEqual(fresh_x86.read_bytes(), b"fresh-intel")
            self.assertTrue((assets / "cmux-tui/cmux-tui-aarch64-apple-darwin").is_file())
            self.assertTrue((assets / "cmux-tui/cmux-tui-x86_64-unknown-linux-musl").is_file())
            self.assertTrue((assets / "cmux-relay/cmux-relay-aarch64-apple-darwin").is_file())
            self.assertTrue((assets / "chatmux-relay/chatmux-relay-aarch64-apple-darwin").is_file())
            self.assertTrue((manifests_out / "base-cmux-tui-manifest.json").is_file())

            # write-universal-marker writes tree/$key/universal.json and ignores conflict on second write.
            univ_manifest = tmp / "manifest-universal.json"
            univ_manifest.write_text(
                json.dumps(
                    {
                        "commit": base_commit,
                        "binaries": {
                            "cmux-tui-aarch64-apple-darwin": "1" * 64,
                            "cmux-tui-x86_64-apple-darwin": "2" * 64,
                        },
                    }
                ),
                encoding="utf-8",
            )
            rc_tui_reuse.write_universal_marker(
                uploader=uploader,
                endpoint_url="https://r2.invalid",
                bucket="cmux-binaries",
                tree_keys=[tree_key],
                commit=base_commit,
                manifest_name="manifest-universal.json",
                manifest_file=univ_manifest,
            )
            marker = json.loads((bucket / f"cmux-tui/tree/{tree_key}/universal.json").read_text(encoding="utf-8"))
            self.assertEqual(marker["commit"], base_commit)
            self.assertEqual(marker["manifest"], "manifest-universal.json")
            # Second write with a different commit conflicts (exit 75) and is gracefully ignored.
            rc_tui_reuse.write_universal_marker(
                uploader=uploader,
                endpoint_url="https://r2.invalid",
                bucket="cmux-binaries",
                tree_keys=[tree_key],
                commit="d" * 40,
                manifest_name="manifest.json",
                manifest_file=univ_manifest,
            )
            marker_after = json.loads((bucket / f"cmux-tui/tree/{tree_key}/universal.json").read_text(encoding="utf-8"))
            self.assertEqual(marker_after["commit"], base_commit)


class TestPinAndInstallerUniversalSupplement(unittest.TestCase):
    def test_pin_resolves_manifest_universal_and_tree_universal_marker(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            repo = tmp / "repo"
            repo.mkdir()
            git_env = {
                **os.environ,
                "GIT_AUTHOR_NAME": "test",
                "GIT_AUTHOR_EMAIL": "test@example.com",
                "GIT_COMMITTER_NAME": "test",
                "GIT_COMMITTER_EMAIL": "test@example.com",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_NOSYSTEM": "1",
            }
            subprocess.run(["git", "init", "-q", "-b", "rc/v2.0.0"], cwd=repo, env=git_env, check=True)
            rels = [
                "scripts/cmux-next/pin-cmux-tui.sh",
                "scripts/cmux-next/cmux-tui-build-profiles.json",
                "scripts/ci/cmux_tui_tree_key.py",
                "scripts/ci/cmux-tui-darwin-builder",
            ]
            # The key script may import sibling scripts/ci modules (the ci-stable
            # overlay's copy imports ci_process_tree): copy every one it reaches.
            pending = ["scripts/ci/cmux_tui_tree_key.py"]
            while pending:
                text = (ROOT / pending.pop()).read_text(encoding="utf-8")
                for mod in re.findall(r"^\s*(?:from\s+(\w+)\s+import|import\s+(\w+))", text, re.M):
                    rel = f"scripts/ci/{mod[0] or mod[1]}.py"
                    if rel not in rels and (ROOT / rel).is_file():
                        rels.append(rel)
                        pending.append(rel)
            for rel in rels:
                dst = repo / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(ROOT / rel, dst)
            (repo / "scripts/cmux-next/cmux-tui-tree-inputs.txt").write_text("tree cmux-tui\n", encoding="utf-8")
            (repo / "cmux-tui/src").mkdir(parents=True, exist_ok=True)
            (repo / "cmux-tui/src/main.rs").write_text("fn main() {}\n", encoding="utf-8")
            subprocess.run(["git", "add", "-A"], cwd=repo, env=git_env, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "c1"], cwd=repo, env=git_env, check=True)
            c1 = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
            subprocess.run(["git", "commit", "-q", "--allow-empty", "-m", "c2"], cwd=repo, env=git_env, check=True)
            c2 = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()

            key = subprocess.check_output(
                ["python3", "scripts/ci/cmux_tui_tree_key.py", "--version", "v2", "HEAD"], cwd=repo, text=True
            ).strip()

            store = tmp / "store"
            arm_sha, x64_sha = "1" * 64, "2" * 64
            (store / "tree" / key).mkdir(parents=True)
            (store / "tree" / key / "cmux-tui-aarch64-apple-darwin.sha256").write_text(f"{arm_sha}  x\n", encoding="utf-8")
            (store / "tree" / key / "source.json").write_text(json.dumps({"commit": c1}), encoding="utf-8")
            (store / c1).mkdir(parents=True)
            (store / c1 / "manifest.json").write_text(
                json.dumps({"commit": c1, "binaries": {"cmux-tui-aarch64-apple-darwin": arm_sha}}), encoding="utf-8"
            )
            # Supplement c1 with manifest-universal.json (the 48672197757 scenario) + tree universal.json.
            (store / c1 / "manifest-universal.json").write_text(
                json.dumps(
                    {
                        "commit": c1,
                        "binaries": {
                            "cmux-tui-aarch64-apple-darwin": arm_sha,
                            "cmux-tui-x86_64-apple-darwin": x64_sha,
                        },
                    }
                ),
                encoding="utf-8",
            )
            (store / "tree" / key / "universal.json").write_text(
                json.dumps(
                    {
                        "key": key,
                        "commit": c1,
                        "manifest": "manifest-universal.json",
                        "binaries": {
                            "cmux-tui-aarch64-apple-darwin": arm_sha,
                            "cmux-tui-x86_64-apple-darwin": x64_sha,
                        },
                    }
                ),
                encoding="utf-8",
            )

            stubs = tmp / "bin"
            _write_exec(
                stubs / "curl",
                """#!/usr/bin/env python3
import os, shutil, sys
args = sys.argv[1:]
url = next(a for a in args if a.startswith("https://"))
out = args[args.index("-o") + 1] if "-o" in args else None
write_out = "-w" in args
rel = url[len("https://files.cmux.com/cmux-tui/"):].split("?", 1)[0]
path = os.path.join(os.environ["FAKE_STORE"], rel)
if not os.path.isfile(path):
    if write_out:
        sys.stdout.write("404")
    sys.exit(22)
if out:
    shutil.copyfile(path, out)
else:
    sys.stdout.buffer.write(open(path, "rb").read())
if write_out:
    sys.stdout.write("200")
""",
            )
            env = {
                **git_env,
                "PATH": f"{stubs}:{os.environ['PATH']}",
                "FAKE_STORE": str(store),
                "CMUX_TUI_TREE_TIP_WAIT_SECONDS": "0",
                "CMUX_TUI_TREE_REQUIRE_X86_64": "1",
            }
            # c2 has NO commit manifest yet, but tree/$key/universal.json points to c1/manifest-universal.json!
            hit = subprocess.run(
                ["bash", "scripts/cmux-next/pin-cmux-tui.sh", "resolve-newest-published"],
                cwd=repo,
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            out = dict(line.split("=", 1) for line in hit.stdout.splitlines() if "=" in line)
            self.assertEqual(out["commit"], c1)
            self.assertEqual(out["source_commit"], c2)
            self.assertEqual(out["key"], key)


class TestWorkflowRcWiring(unittest.TestCase):
    def test_rc_reuse_wiring_in_cmux_tui_artifacts(self) -> None:
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        jobs = doc["jobs"]
        self.assertIn("rc_build_mode", jobs["tree-preflight"]["outputs"])
        self.assertIn("rc_target_set", jobs["tree-preflight"]["outputs"])
        self.assertIn("needs.tree-preflight.outputs.rc_build_mode != 'x86_64-only'", jobs["build-linux"]["if"])
        self.assertIn("needs.tree-preflight.outputs.rc_build_mode != 'reuse-universal'", jobs["build-linux"]["if"])
        self.assertTrue(
            jobs["build"]["with"]["target_set"].startswith("${{ needs.tree-preflight.outputs.rc_target_set || ")
        )
        self.assertIn("tree-preflight", jobs["publish"]["needs"])
        self.assertIn("tree-preflight", jobs["publish-windows"]["needs"])
        self.assertIn("needs.tree-preflight.outputs.rc_build_mode == 'reuse-universal'", jobs["publish"]["if"])
        self.assertIn("needs.tree-preflight.outputs.rc_build_mode != 'x86_64-only'", jobs["publish-tree"]["if"])
        self.assertIn("manifest_name", jobs["publish"]["outputs"])

    def test_rc_nightly_uses_pending_tree_and_early_sentry_upload(self) -> None:
        nightly = yaml.safe_load((ROOT / ".github/workflows/nightly.yml").read_text(encoding="utf-8"))
        resolve_steps = {s.get("name"): s for s in nightly["jobs"]["resolve-nightly-cmux-tui-client"]["steps"]}
        pending = resolve_steps["Build the tip while its tree publishes"]
        self.assertIn("needs.decide.outputs.track == 'rc'", pending["if"])
        self.assertIn("TRACK", pending["env"])
        self.assertIn("NIGHTLY_COMPILE_ARCHS", pending["env"])

        app_steps = nightly["jobs"]["build-nightly-app"]["steps"]
        by_name = {s.get("name"): s for s in app_steps}
        prefetch = by_name["Prefetch the cmux-tui client while the tree publishes"]
        self.assertIn("needs.decide.outputs.track == 'rc'", prefetch["if"])
        self.assertIn("TRACK", prefetch["env"])

        names = [s.get("name") for s in app_steps]
        self.assertLess(names.index("Upload dSYMs to Sentry"), names.index("Strip unsigned nightly app before transfer"))
        self.assertLess(names.index("Upload dSYMs to Sentry"), names.index("Bundle the cmux-tui client"))

    def test_await_tree_client_require_x86_64_rejects_arm64_only_manifest(self) -> None:
        key, commit = "9" * 40, "8" * 40
        arm_sha, x64_sha = "1" * 64, "2" * 64
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            scripts_dir = tmp / "scripts"
            scripts_dir.mkdir()
            shutil.copy2(ROOT / "scripts/cmux-next/await-tree-client.sh", scripts_dir / "await-tree-client.sh")
            _write_exec(scripts_dir / "pin-cmux-tui.sh", "#!/usr/bin/env bash\nexit 1\n")
            store = tmp / "store"
            (store / commit).mkdir(parents=True)
            (store / commit / "manifest.json").write_text(
                json.dumps({"commit": commit, "binaries": {"cmux-tui-aarch64-apple-darwin": arm_sha}}),
                encoding="utf-8",
            )
            stubs = tmp / "bin"
            _write_exec(
                stubs / "curl",
                """#!/usr/bin/env python3
import os, shutil, sys
args = sys.argv[1:]
url = next(a for a in args if a.startswith("https://"))
out = args[args.index("-o") + 1] if "-o" in args else None
rel = url[len("https://files.cmux.com/cmux-tui/"):].split("?", 1)[0]
path = os.path.join(os.environ["FAKE_STORE"], rel)
if not os.path.isfile(path):
    sys.stdout.write("404")
    sys.exit(0)
if out and out != "/dev/null":
    shutil.copyfile(path, out)
sys.stdout.write("200")
""",
            )
            env = {
                **os.environ,
                "PATH": f"{stubs}:{os.environ['PATH']}",
                "FAKE_STORE": str(store),
                "CMUX_TUI_TREE_CLIENT_WAIT_SECONDS": "0",
                "CMUX_TUI_TREE_REQUIRE_X86_64": "1",
            }
            arm_only = subprocess.run(
                ["bash", str(scripts_dir / "await-tree-client.sh"), key, commit],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(arm_only.returncode, 0, arm_only.stdout + arm_only.stderr)

            (store / commit / "manifest-universal.json").write_text(
                json.dumps(
                    {
                        "commit": commit,
                        "binaries": {
                            "cmux-tui-aarch64-apple-darwin": arm_sha,
                            "cmux-tui-x86_64-apple-darwin": x64_sha,
                        },
                    }
                ),
                encoding="utf-8",
            )
            univ = subprocess.run(
                ["bash", str(scripts_dir / "await-tree-client.sh"), key, commit],
                env=env,
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(univ.stdout.strip(), commit)


if __name__ == "__main__":
    unittest.main()
