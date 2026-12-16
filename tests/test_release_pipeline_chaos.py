#!/usr/bin/env python3
"""Virtual-clock end-to-end chaos simulator for the cmux Nightly / RC / Prepare -> Publish pipeline.

Exercises the REAL production scripts with zero real sleeps, zero network I/O, and a
deterministic VirtualClock:
  - scripts/cmux-next/release_tui_slice_preflight.py
  - scripts/release_toolchain_preflight.py
  - scripts/release_stage_resume.py
  - scripts/release_publish_preflight.py
  - .github/scripts/public_release_prepare.py
  - scripts/ci/compose_stable_appcast.py
  - scripts/ci/finalize-release.py
  - scripts/check_release_producer_seam.py

Injects every real release failure class observed in production plus preemptive chaos faults
(universal.json pointer indirection, 0600 embedded.provisionprofile, symlinked workspace root,
mid-job runner death at step 115 / post-notarize, partial-arch failure, concurrent double-publish
race, out-of-order feed rollback, cross-channel contamination, producer workflow-SHA mismatch,
virtual clock skew / credential expiry / budget overrun, DMG SHA-256 tamper, and real Xcode
stapler exit-64 contract) alongside a complete prepare -> draft -> check -> publish happy path.
"""
from __future__ import annotations

import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
from typing import Any
import unittest
import xml.etree.ElementTree as ET

ROOT = Path(__file__).resolve().parents[1]
_GIT_FIXTURE_SPEC = importlib.util.spec_from_file_location(
    "git_fixture_env", Path(__file__).resolve().parent / "git_fixture_env.py"
)
assert _GIT_FIXTURE_SPEC and _GIT_FIXTURE_SPEC.loader
git_fixture_env = importlib.util.module_from_spec(_GIT_FIXTURE_SPEC)
_GIT_FIXTURE_SPEC.loader.exec_module(git_fixture_env)
for rel in ("scripts", "scripts/ci", "scripts/cmux-next", ".github/scripts"):
    p = str(ROOT / rel)
    if p not in sys.path:
        sys.path.insert(0, p)

import check_release_producer_seam as producer_seam  # noqa: E402
import compose_stable_appcast as appcast_composer  # noqa: E402
import public_release_prepare as release_prepare  # noqa: E402
import release_publish_preflight as publish_preflight  # noqa: E402
import release_stage_resume as stage_resume  # noqa: E402
import release_toolchain_preflight as toolchain_preflight  # noqa: E402
import release_tui_slice_preflight as tui_preflight  # noqa: E402

_FINALIZER_SPEC = importlib.util.spec_from_file_location(
    "cmux_chaos_finalize_release", ROOT / "scripts/ci/finalize-release.py"
)
assert _FINALIZER_SPEC and _FINALIZER_SPEC.loader
finalize_release = importlib.util.module_from_spec(_FINALIZER_SPEC)
sys.modules[_FINALIZER_SPEC.name] = finalize_release
_FINALIZER_SPEC.loader.exec_module(finalize_release)


SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
SPARKLE_TAG = f"{{{SPARKLE_NS}}}"
SOURCE_SHA = "a" * 40
RC_TUI_COMMIT = "b" * 40
TRUNK_TUI_COMMIT = "c" * 40
TUI_KEY = "d" * 64
MANIFEST_SHA = "e" * 64
ED_SIGNATURE = "ZmFrZS1lZDI1NTE5LXNpZ25hdHVyZS1iYXNlNjQ="


class VirtualClock:
    """Deterministic virtual clock driving both monotonic() and UTC wall time."""

    def __init__(self, start_epoch: float = 1_797_300_000.0) -> None:
        self._mono = 1000.0
        self._epoch = float(start_epoch)

    def monotonic(self) -> float:
        return self._mono

    def epoch(self) -> float:
        return self._epoch

    def utc_now(self) -> datetime:
        return datetime.fromtimestamp(self._epoch, tz=timezone.utc)

    def advance(self, seconds: float) -> None:
        self._mono += float(seconds)
        self._epoch += float(seconds)


class VirtualGitHubClient:
    """In-memory fake GitHub Releases API matching scripts/ci/finalize-release.py."""

    def __init__(self, repo: str = "manaflow-ai/cmux") -> None:
        self.repo = repo
        self.api_url = "http://127.0.0.1"
        self.releases_by_id: dict[int, dict[str, Any]] = {}
        self.assets_by_release: dict[int, dict[str, dict[str, Any]]] = {}
        self.tags: dict[str, str] = {}
        self.mutations: list[tuple[str, str]] = []

    def seed_release(
        self,
        *,
        release_id: int,
        tag_name: str,
        target_commitish: str,
        draft: bool,
        prerelease: bool = False,
        make_latest: bool = False,
    ) -> None:
        self.releases_by_id[release_id] = {
            "id": release_id,
            "tag_name": tag_name,
            "target_commitish": target_commitish,
            "draft": draft,
            "prerelease": prerelease,
            "make_latest": "true" if make_latest else "false",
        }
        self.assets_by_release.setdefault(release_id, {})

    def upload_bytes(self, release_id: int, name: str, data: bytes) -> dict[str, Any]:
        digest = "sha256:" + hashlib.sha256(data).hexdigest()
        entry = {
            "id": len(self.assets_by_release[release_id]) + 1,
            "name": name,
            "size": len(data),
            "digest": digest,
            "state": "uploaded",
            "data": data,
        }
        self.assets_by_release[release_id][name] = entry
        self.mutations.append(("UPLOAD", f"{release_id}/{name}"))
        return entry

    def upload_file(self, release_id: int, path: Path) -> dict[str, Any]:
        return self.upload_bytes(release_id, path.name, path.read_bytes())

    def assets(self, release_id: int) -> dict[str, dict[str, Any]]:
        return dict(self.assets_by_release.get(release_id, {}))

    def releases(self) -> list[dict[str, Any]]:
        return list(self.releases_by_id.values())

    def request(self, method: str, url: str, body: bytes | None = None) -> dict[str, Any]:
        prefix = f"{self.api_url}/repos/{self.repo}/"
        if not url.startswith(prefix):
            raise RuntimeError(f"unexpected URL: {url}")
        path = url[len(prefix) :]
        if path.startswith("releases/tags/"):
            tag = path[len("releases/tags/") :]
            for rel in self.releases_by_id.values():
                if rel["tag_name"] == tag and not rel["draft"]:
                    return dict(rel)
            raise finalize_release.RequestError(404, f"tag {tag} not found")
        if path.startswith("releases/"):
            rid = int(path.split("/", 1)[1])
            if rid not in self.releases_by_id:
                raise finalize_release.RequestError(404, f"release {rid} not found")
            if method == "GET":
                return dict(self.releases_by_id[rid])
            if method == "PATCH":
                payload = json.loads((body or b"{}").decode("utf-8"))
                self.releases_by_id[rid].update(payload)
                self.mutations.append(("PATCH", f"releases/{rid}"))
                return dict(self.releases_by_id[rid])
        raise RuntimeError(f"unhandled {method} {path}")

    def read_api(self, path: str) -> dict[str, Any]:
        if path == "releases/latest":
            published = [
                r for r in self.releases_by_id.values() if not r["draft"] and not r["prerelease"]
            ]
            if not published:
                raise ValueError("no latest release")
            return dict(published[-1])
        if path.startswith("releases/tags/"):
            tag = path[len("releases/tags/") :]
            for rel in self.releases_by_id.values():
                if rel["tag_name"] == tag and not rel["draft"]:
                    return dict(rel)
            raise ValueError("404")
        if path.startswith("releases/"):
            rid = int(path[len("releases/") :])
            return dict(self.releases_by_id[rid])
        if path.startswith("git/matching-refs/tags/"):
            tag = path[len("git/matching-refs/tags/") :]
            if tag not in self.tags:
                return []
            return [{"ref": f"refs/tags/{tag}", "object": {"type": "commit", "sha": self.tags[tag]}}]
        if path.startswith("git/ref/tags/"):
            tag = path[len("git/ref/tags/") :]
            if tag not in self.tags:
                raise ValueError("404")
            return {"object": {"type": "commit", "sha": self.tags[tag]}}
        raise ValueError(f"unhandled read path: {path}")


class VirtualR2FeedStore:
    """In-memory R2 feed store enforcing strict ETag compare-and-swap + Sparkle monotonicity."""

    def __init__(self) -> None:
        self._objects: dict[str, tuple[bytes, str]] = {}
        self._version = 0
        self.writes: list[tuple[str, str]] = []

    def seed(self, name: str, data: bytes) -> str:
        self._version += 1
        etag = f'"etag-{self._version}"'
        self._objects[name] = (data, etag)
        return etag

    def get(self, name: str) -> tuple[bytes, str]:
        return self._objects[name]

    def sha256(self, name: str) -> str:
        return hashlib.sha256(self._objects[name][0]).hexdigest()

    def cas_put(self, name: str, data: bytes, expected_etag: str, expected_sha256: str) -> str:
        live_bytes, live_etag = self._objects[name]
        if live_etag != expected_etag:
            raise ValueError(f"R2 CAS conflict for {name}: expected {expected_etag}, live {live_etag}")
        live_sha = hashlib.sha256(live_bytes).hexdigest()
        if live_sha != expected_sha256:
            raise ValueError(f"R2 pin drift for {name}: expected {expected_sha256[:12]}, live {live_sha[:12]}")
        live_max = max(
            int(item["build"]) for item in publish_preflight.parse_appcast_items(live_bytes.decode("utf-8"))
        )
        new_max = max(
            int(item["build"]) for item in publish_preflight.parse_appcast_items(data.decode("utf-8"))
        )
        if new_max <= live_max:
            raise ValueError(f"non-monotonic feed rollback for {name}: {new_max} <= {live_max}")
        self._version += 1
        new_etag = f'"etag-{self._version}"'
        self._objects[name] = (data, new_etag)
        self.writes.append((name, new_etag))
        return new_etag


def _make_single_appcast(tag: str, short_version: str, build: str, dmg_name: str, length: int) -> str:
    url = f"https://github.com/manaflow-ai/cmux/releases/download/{tag}/{dmg_name}"
    return (
        '<?xml version="1.0" encoding="utf-8"?>\n'
        f'<rss version="2.0" xmlns:sparkle="{SPARKLE_NS}">\n'
        "  <channel>\n"
        "    <title>cmux</title>\n"
        "    <item>\n"
        f"      <title>{short_version}</title>\n"
        f"      <sparkle:version>{build}</sparkle:version>\n"
        f"      <sparkle:shortVersionString>{short_version}</sparkle:shortVersionString>\n"
        f'      <enclosure url="{url}" length="{length}" type="application/octet-stream" '
        f'sparkle:edSignature="{ED_SIGNATURE}" />\n'
        "    </item>\n"
        "  </channel>\n"
        "</rss>\n"
    )


def _sha256_for(label: str) -> str:
    return hashlib.sha256(label.encode("utf-8")).hexdigest()


def _make_tui_binaries(targets: tuple[str, ...]) -> dict[str, dict[str, str]]:
    bins: dict[str, dict[str, str]] = {}
    for target in targets:
        for name in tui_preflight.REQUIRED_BINARIES:
            key = f"{name}-{target}"
            bins[key] = {"sha256": _sha256_for(key)}
    return bins


def _build_sealed_lane(
    candidate: stage_resume.Candidate,
    arch: str,
    *,
    through_stage: str,
    id_base: int,
    notarize_status: str = "accepted",
    submission: str = "sub-apple-2001",
    tamper_parent: bool = False,
) -> tuple[dict[str, stage_resume.Pin], dict[str, stage_resume.Receipt]]:
    """Build a valid sealed checkpoint chain for one architecture up through `through_stage`."""
    stages = ("compile", "assemble", "sign", "notarize", "verify")
    stop = stages.index(through_stage)
    slices = stage_resume.expected_slices(arch)
    pins: dict[str, stage_resume.Pin] = {}
    receipts: dict[str, stage_resume.Receipt] = {}
    prev: stage_resume.Pin | None = None
    notarize_payload = _sha256_for(f"payload-{arch}-notarized")

    for idx, st in enumerate(stages[: stop + 1]):
        payload = notarize_payload if st in ("notarize", "verify") else _sha256_for(f"payload-{arch}-{st}")
        pin = stage_resume.Pin(
            id=id_base + idx + 1,
            archive=_sha256_for(f"zip-{arch}-{st}"),
            payload=payload,
            attempt=1,
        )
        pins[st] = pin
        name = stage_resume.checkpoint_artifact_name(candidate, arch, st, pins)
        parent_pin = prev
        if tamper_parent and st == "notarize" and prev is not None:
            parent_pin = stage_resume.Pin(id=prev.id + 999, archive=prev.archive, payload=prev.payload, attempt=1)
        receipts[st] = stage_resume.Receipt(
            candidate=candidate,
            arch=arch,
            stage=st,
            pin=pin,
            parent=parent_pin,
            name=name,
            valid=True,
            status=notarize_status if st == "notarize" else "success",
            submission=submission if st == "notarize" else "",
            slices=slices,
            launches=slices if st == "verify" else (),
        )
        prev = pin
    return pins, receipts


def _write_fake_toolchain_repo(repo: Path) -> Path:
    (repo / ".github/workflows").mkdir(parents=True, exist_ok=True)
    (repo / ".github/workflows/release.yml").write_text("env:\n  CREATE_DMG_VERSION: 8.0.0\n", encoding="utf-8")
    (repo / "cmux-tui").mkdir(parents=True, exist_ok=True)
    (repo / "cmux-tui/rust-toolchain.toml").write_text('[toolchain]\nchannel = "1.95.0"\n', encoding="utf-8")
    (repo / "daemon/remote").mkdir(parents=True, exist_ok=True)
    (repo / "daemon/remote/go.mod").write_text("module example/remote\n\ngo 1.26.10\n", encoding="utf-8")
    (repo / ".node-version-22").write_text("22.23.4\n", encoding="utf-8")
    (repo / "ghostty").mkdir(parents=True, exist_ok=True)
    (repo / "ghostty/build.zig.zon").write_text('.{ .minimum_zig_version = "0.16.0" }\n', encoding="utf-8")
    (repo / "scripts/cmux-next").mkdir(parents=True, exist_ok=True)
    (repo / "scripts/cmux-next/bundle-acpmux.sh").write_text("mode=alias-to-cmux\n", encoding="utf-8")
    return repo


def _fake_readiness(clock: VirtualClock, *, cert_days: float = 90.0, notary_days: float = 90.0, online: int = 3) -> dict[str, Any]:
    now = clock.utc_now()
    return {
        "signer_pool": {"online": online, "idle": max(0, online - 1), "busy": min(1, online)},
        "credentials": {
            "signing_certificate": {
                "present": True,
                "expires_at": (now + timedelta(days=cert_days)).strftime("%Y-%m-%dT%H:%M:%SZ"),
            },
            "notary_api_key": {
                "key_id_present": True,
                "issuer_id_present": True,
                "private_key_present": True,
                "revoked": False,
                "expires_at": (now + timedelta(days=notary_days)).strftime("%Y-%m-%dT%H:%M:%SZ"),
            },
            "sparkle_key_present": True,
            "r2_credentials_present": True,
        },
    }


def _make_release_manifest(
    dmg_paths: dict[str, Path],
    *,
    bundle_id: str = "com.cmuxterm.app",
    source_branch: str = "main",
    notary_status: str = "accepted",
    stapled: bool = True,
) -> dict[str, Any]:
    assets: dict[str, Any] = {}
    for variant, path in dmg_paths.items():
        data = path.read_bytes()
        assets[variant] = {
            "filename": publish_preflight.VARIANT_DMG_NAME[variant],
            "bundle_id": bundle_id,
            "size_bytes": len(data),
            "sha256": hashlib.sha256(data).hexdigest(),
            "path": str(path),
            "macho_slices": list(publish_preflight.REQUIRED_ARCH_SLICES[variant]),
            "notarization": {
                "status": notary_status,
                "submission_id": f"sub-{variant}-2001",
                "stapled": stapled,
                "syspolicy_ok": True,
            },
        }
    return {
        "source_branch": source_branch,
        "release_notes": "## v2.0.0\n- Universal release verified by virtual-clock chaos suite.\n",
        "assets": assets,
    }


def _create_handoff_files(folder: Path, tag: str, short_version: str, build: str) -> tuple[dict[str, Path], dict[str, Any], list[Path]]:
    folder.mkdir(parents=True, exist_ok=True)
    dmg_paths: dict[str, Path] = {}
    for arch, filename in (
        ("arm64", "cmux-macos-arm64.dmg"),
        ("x86_64", "cmux-macos-x86_64.dmg"),
        ("universal", "cmux-macos.dmg"),
    ):
        dmg = folder / filename
        # 2048-byte deterministic payload; tests pass min_asset_bytes=1024 to stay fast.
        dmg.write_bytes((f"CMUX-DMG-{arch}-{tag}-{build}-".encode("utf-8") * 90)[:2048])
        dmg_paths[arch] = dmg
        (folder / f"appcast-{arch}.xml").write_text(
            _make_single_appcast(tag, short_version, build, filename, dmg.stat().st_size),
            encoding="utf-8",
        )

    daemon_dir = folder / "remote-daemon-assets"
    daemon_dir.mkdir(parents=True, exist_ok=True)
    daemon_manifest = {
        "releaseTag": tag,
        "releaseURL": f"https://github.com/manaflow-ai/cmux/releases/download/{tag}",
        "assets": ["cmuxd-remote-darwin-arm64", "cmuxd-remote-darwin-amd64"],
    }
    common_files: list[Path] = []
    manifest_file = daemon_dir / "cmuxd-remote-manifest.json"
    manifest_file.write_text(json.dumps(daemon_manifest, sort_keys=True), encoding="utf-8")
    common_files.append(manifest_file)
    for name in (
        "cmuxd-remote-darwin-arm64",
        "cmuxd-remote-darwin-amd64",
        "cmuxd-remote-linux-arm64",
        "cmuxd-remote-linux-amd64",
        "cmuxd-remote-checksums.txt",
        "cmuxd-remote-THIRD_PARTY_LICENSES.txt",
    ):
        p = daemon_dir / name
        p.write_bytes(f"daemon-{name}-{tag}\n".encode("utf-8"))
        common_files.append(p)
    for name in (
        "com.manaflow.cmux.intune.plist",
        "com.manaflow.cmux.json",
        "com.manaflow.cmux.plist",
        "cmux-example.mobileconfig",
        "ddm-legacy-profile-declaration.json",
        "managed-preferences.md",
    ):
        p = folder / name
        p.write_text(f"managed-{name}-{tag}\n", encoding="utf-8")
        common_files.append(p)

    info_plist = {
        "CFBundleIdentifier": "com.cmuxterm.app",
        "SUFeedURL": "https://github.com/manaflow-ai/cmux/releases/latest/download/appcast.xml",
        "CFBundleShortVersionString": short_version,
        "CFBundleVersion": build,
        "CMUXRemoteDaemonManifestJSON": json.dumps(daemon_manifest, sort_keys=True),
    }
    return dmg_paths, info_plist, common_files


class ReleasePipelineChaosTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="cmux-release-chaos-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.clock = VirtualClock()

    def test_rc_helper_checkout_populated_index(self) -> None:
        """RC6 failed before the probe when a file was passed as a cone directory."""
        import yaml

        job = yaml.safe_load((ROOT / ".github/workflows/release.yml").read_text())["jobs"][
            "resolve-release-ghostty-cli-helper"
        ]
        checkout = next(step["with"] for step in job["steps"] if step.get("name") == "Checkout helper key inputs")
        work = self.tmp / "checkout"
        git_fixture_env.init_repo(work)
        helper = "scripts/build-ghostty-cli-helper.sh"
        paths = [helper, "scripts/ghostty-zig-version.sh", "scripts/cmux-next/probe.sh"]
        for path in paths:
            (work / path).parent.mkdir(parents=True, exist_ok=True)
            (work / path).touch()

        def git(*args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                ["git", *args], cwd=work, env=git_fixture_env.fixture_env(dict(os.environ, LC_ALL="C")),
                text=True, capture_output=True, check=check,
            )

        git("add", "scripts")
        git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.com", "commit", "-qm", "populate index")
        git("sparse-checkout", "set", "--cone", "scripts")
        broken = git("sparse-checkout", "set", "--cone", helper, check=False)
        mode = "--cone" if checkout.get("sparse-checkout-cone-mode", True) else "--no-cone"
        git("sparse-checkout", "set", mode, *checkout["sparse-checkout"].splitlines())
        for path in paths:
            self.assertTrue((work / path).is_file(), path)
        if broken.returncode == 0:
            self.skipTest("older Git accepts tracked files in cone mode")
        self.assertEqual(broken.returncode, 128)
        self.assertIn(f"'{helper}' is not a directory", broken.stderr)

    def test_rc_before_checkpoint_cannot_resume_at_sign(self) -> None:
        """A fresh attempt stopped during packaging or helper staging has no reusable compile."""
        candidate = stage_resume.Candidate(
            track="release", source=SOURCE_SHA, tag="v2.0.0", version="2.0.0", build="2001", run=99001,
        )
        lanes = {arch: ({}, {}) for arch in ("arm64", "x86_64", "universal")}
        blocked = stage_resume.plan_resume(candidate, "sign", lanes)
        fresh = stage_resume.plan_resume(candidate, "compile", lanes)
        for arch in lanes:
            self.assertEqual(blocked[arch]["next"], "blocked")
            self.assertEqual(blocked[arch]["error"], f"{arch}/compile/pin")
            self.assertEqual(fresh[arch]["reuse"], [])
            self.assertEqual(fresh[arch]["next"], "compile")

    def test_chaos_01_universal_json_commit_indirection(self) -> None:
        """universal.json holds only 2 binaries and points via commit -> full 20-binary RC manifest."""
        rc_binaries = _make_tui_binaries(("aarch64-apple-darwin", "x86_64-apple-darwin"))
        for idx in range(6):
            rc_binaries[f"extra-helper-{idx}-x86_64-apple-darwin"] = {"sha256": _sha256_for(f"extra-{idx}")}
        self.assertEqual(len(rc_binaries), 20)

        urls: dict[str, dict[str, Any]] = {
            f"http://127.0.0.1/cmux-tui/{TRUNK_TUI_COMMIT}/manifest.json": {
                "binaries": _make_tui_binaries(("aarch64-apple-darwin",)),
            },
            f"http://127.0.0.1/cmux-tui/tree/{TUI_KEY}/universal.json": {
                "commit": RC_TUI_COMMIT,
                "manifest": "manifest.json",
                "binaries": {
                    "cmux-tui-aarch64-apple-darwin": {"sha256": _sha256_for("cmux-tui-aarch64-apple-darwin")},
                    "cmux-tui-x86_64-apple-darwin": {"sha256": _sha256_for("cmux-tui-x86_64-apple-darwin")},
                },
            },
            f"http://127.0.0.1/cmux-tui/{RC_TUI_COMMIT}/manifest.json": {
                "binaries": rc_binaries,
            },
        }

        def fetch_json(url: str, _timeout: float) -> dict[str, Any]:
            self.clock.advance(0.05)
            if url not in urls:
                raise OSError(f"404 Not Found: {url}")
            return urls[url]

        res = tui_preflight.run_preflight(
            commit=TRUNK_TUI_COMMIT,
            key=TUI_KEY,
            variants_raw="all",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch_json,
            clock=self.clock.monotonic,
        )
        self.assertEqual(res.exit_code, 0, res.summary)
        self.assertEqual(res.status, "PASS")
        self.assertEqual(res.commit, RC_TUI_COMMIT)
        self.assertEqual(res.resolved_commit, TRUNK_TUI_COMMIT)
        self.assertTrue(res.within_budget)
        self.assertEqual([a.status for a in res.arch_results], ["PASS", "PASS"])

        # Inject missing x86_64 companion in pointed RC manifest -> MUST fail closed.
        broken_rc = dict(rc_binaries)
        del broken_rc["cmux-tui-holder-x86_64-apple-darwin"]
        urls[f"http://127.0.0.1/cmux-tui/{RC_TUI_COMMIT}/manifest.json"] = {"binaries": broken_rc}
        failed = tui_preflight.run_preflight(
            commit=TRUNK_TUI_COMMIT,
            key=TUI_KEY,
            variants_raw="all",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=fetch_json,
            clock=self.clock.monotonic,
        )
        self.assertEqual(failed.exit_code, 2)
        self.assertEqual(failed.status, "FAIL")
        x86 = [a for a in failed.arch_results if a.target == "x86_64-apple-darwin"][0]
        self.assertIn("cmux-tui-holder-x86_64-apple-darwin", x86.missing)

    def test_chaos_02_0600_embedded_provisionprofile_fails_pre_dmg_and_passes_after_chmod(self) -> None:
        """0600 embedded.provisionprofile inside .app must fail pre-DMG verify until chmod 0644."""
        app = self.tmp / "cmux.app"
        contents = app / "Contents"
        helpers = contents / "Helpers"
        helpers.mkdir(parents=True)
        profile = contents / "embedded.provisionprofile"
        profile.write_bytes(b"provision-profile-bytes")
        os.chmod(app, 0o755)
        os.chmod(contents, 0o755)
        os.chmod(profile, 0o600)
        os.chmod(helpers, 0o700)

        def run_release_perm_check(target: Path) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                [
                    "find",
                    str(target),
                    "!",
                    "-type",
                    "l",
                    "(",
                    "!",
                    "-perm",
                    "-o=r",
                    "-o",
                    "(",
                    "-type",
                    "d",
                    "!",
                    "-perm",
                    "-o=x",
                    ")",
                    ")",
                    "-print",
                ],
                capture_output=True,
                text=True,
                check=False,
            )

        bad = run_release_perm_check(app)
        self.assertEqual(bad.returncode, 0)
        self.assertIn("embedded.provisionprofile", bad.stdout)
        self.assertIn("Helpers", bad.stdout)

        # Remediate with chmod a+rX equivalent -> passes cleanly.
        os.chmod(profile, 0o644)
        os.chmod(helpers, 0o755)
        good = run_release_perm_check(app)
        self.assertEqual(good.returncode, 0)
        self.assertEqual(good.stdout.strip(), "")

        # Guard invariant: release.yml MUST run the readability check BEFORE notarytool submit.
        release_yml = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
        perm_idx = release_yml.index('find "$APP_PATH" ! -type l')
        notary_idx = release_yml.index("xcrun notarytool submit")
        self.assertLess(perm_idx, notary_idx, "pre-DMG permission check must precede Apple notarization")

    def test_chaos_03_symlinked_workspace_root_volume_alias(self) -> None:
        """Symlinked $GITHUB_WORKSPACE -> /Volumes/... breaks string '=' and passes identity '-ef'."""
        mounted_root = self.tmp / "Volumes" / "RunnerData" / "_work" / "cmux"
        mounted_root.mkdir(parents=True)
        ws_symlink = self.tmp / "runner-home" / "_work" / "cmux"
        ws_symlink.parent.mkdir(parents=True)
        ws_symlink.symlink_to(mounted_root)
        foreign_dir = self.tmp / "foreign-dir"
        foreign_dir.mkdir()

        # 1. Old naive string equality check FAILS silently (exit 1) when PWD is physical path.
        old_check = subprocess.run(
            ["bash", "-c", 'cd "$1" && ws="$2" && [ "$ws" = "$PWD" ]', "old", str(mounted_root.resolve()), str(ws_symlink)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertNotEqual(old_check.returncode, 0)

        # 2. Identity check admits symlink alias while refusing /, $HOME, and foreign dirs.
        identity_script = (
            'set -euo pipefail\n'
            'cd "$1"\n'
            'ws="$2"\n'
            '[ -n "$ws" ] && [ -d "$ws" ] && [ "$ws" -ef "$PWD" ] '
            '&& [ ! "$ws" -ef / ] && [ ! "$ws" -ef "$HOME" ]\n'
        )
        admitted = subprocess.run(
            ["bash", "-c", identity_script, "new", str(mounted_root.resolve()), str(ws_symlink)],
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(admitted.returncode, 0, admitted.stderr)

        for forbidden_ws in ("/", str(foreign_dir), os.environ.get("HOME", "/")):
            refused = subprocess.run(
                ["bash", "-c", identity_script, "new", str(mounted_root.resolve()), forbidden_ws],
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(refused.returncode, 0, f"should refuse {forbidden_ws}")

    def test_chaos_04_mid_job_runner_death_step_115_post_notarize_sealed_checkpoint_resume(self) -> None:
        """Runner loss after notarize (step 115) resumes directly at verify with zero re-compile/re-sign/re-notarize."""
        candidate = stage_resume.Candidate(
            track="release",
            source=SOURCE_SHA,
            tag="v2.0.0",
            version="2.0.0",
            build="2001",
            run=99001,
        )
        lanes = {
            "arm64": _build_sealed_lane(candidate, "arm64", through_stage="notarize", id_base=100),
            "x86_64": _build_sealed_lane(candidate, "x86_64", through_stage="notarize", id_base=200),
            "universal": _build_sealed_lane(candidate, "universal", through_stage="notarize", id_base=300),
        }

        resumed = stage_resume.plan_resume(candidate, "verify", lanes)
        for arch in ("arm64", "x86_64", "universal"):
            plan = resumed[arch]
            self.assertEqual(plan["next"], "verify")
            self.assertEqual(plan["reuse"], ["compile", "assemble", "sign", "notarize"])
            self.assertEqual(plan["input"], lanes[arch][0]["notarize"])

        # Also verify credential-free pre-warming ahead of verify requires zero signing creds.
        warmed = stage_resume.plan_warm(candidate, "verify", lanes)
        for arch in ("arm64", "x86_64", "universal"):
            self.assertFalse(warmed[arch]["credentials_required"])
            self.assertNotEqual(warmed[arch]["warm"], "blocked")

        # Tampered parent pin after runner death MUST fail closed (never blindly reuse).
        tampered_lanes = dict(lanes)
        tampered_lanes["x86_64"] = _build_sealed_lane(
            candidate, "x86_64", through_stage="notarize", id_base=200, tamper_parent=True
        )
        blocked = stage_resume.plan_resume(candidate, "verify", tampered_lanes)
        self.assertEqual(blocked["x86_64"]["next"], "blocked")
        self.assertEqual(blocked["x86_64"]["error"], "x86_64/notarize/parent")

    def test_chaos_05_partial_arch_failure_arm64_green_x86_64_fails_holds_publish(self) -> None:
        """If arm64/universal pass but x86_64 fails, every publish gate MUST hold fail-closed."""
        candidate = stage_resume.Candidate(
            track="release",
            source=SOURCE_SHA,
            tag="v2.0.0",
            version="2.0.0",
            build="2001",
            run=99001,
        )
        lanes = {
            "arm64": _build_sealed_lane(candidate, "arm64", through_stage="verify", id_base=100),
            "x86_64": _build_sealed_lane(
                candidate, "x86_64", through_stage="notarize", id_base=200, notarize_status="invalid"
            ),
            "universal": _build_sealed_lane(candidate, "universal", through_stage="verify", id_base=300),
        }
        plan = stage_resume.plan_resume(candidate, "publish", lanes)
        self.assertEqual(plan["x86_64"]["next"], "blocked")
        self.assertEqual(plan["arm64"]["next"], "hold")
        self.assertEqual(plan["universal"]["next"], "hold")

        # Publish preflight with missing x86_64 variant MUST fail closed.
        dmg_paths, _, _ = _create_handoff_files(self.tmp / "handoff-partial", "v2.0.0", "2.0.0", "2001")
        partial_manifest = _make_release_manifest({"arm64": dmg_paths["arm64"], "universal": dmg_paths["universal"]})
        live_appcast = _make_single_appcast("v1.9.9", "1.9.9", "2000", "cmux-macos.dmg", 2048)
        report = publish_preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v2.0.0",
            target_version="2.0.0",
            target_build="2001",
            appcast_xml=live_appcast,
            existing_tags=["v1.9.9"],
            existing_releases=[{"tag_name": "v1.9.9", "draft": False}],
            manifest=partial_manifest,
            readiness=_fake_readiness(self.clock),
            min_asset_bytes=1024,
            clock=self.clock.monotonic,
            now_provider=self.clock.utc_now,
        )
        self.assertEqual(report.status, "FAIL")
        self.assertEqual(report.exit_code, 2)
        asset_check = [c for c in report.checks if c.name == "asset_completeness_and_channel_safety"][0]
        self.assertIn("missing required variant asset 'x86_64'", asset_check.summary)

        # Finalizer MUST refuse to publish a draft missing cmux-macos-x86_64.dmg.
        gh = VirtualGitHubClient()
        gh.seed_release(release_id=7001, tag_name="v2.0.0", target_commitish=SOURCE_SHA, draft=True)
        gh.upload_file(7001, dmg_paths["arm64"])
        gh.upload_file(7001, dmg_paths["universal"])
        args = argparse.Namespace(
            release_id=7001,
            tag="v2.0.0",
            expect_count=3,
            expect_asset=["cmux-macos-arm64.dmg", "cmux-macos-x86_64.dmg", "cmux-macos.dmg"],
            name=None,
            target_commitish=None,
            body_file=None,
            generate_notes=False,
            prerelease="false",
            make_latest="true",
        )
        with self.assertRaisesRegex(RuntimeError, "missing cmux-macos-x86_64.dmg"):
            finalize_release.publish(gh, args)
        self.assertTrue(gh.releases_by_id[7001]["draft"])

    def test_chaos_06_concurrent_double_publish_race_and_out_of_order_feed_rollback(self) -> None:
        """Concurrent double-publish races and feed rollbacks MUST fail closed via CAS + monotonicity."""
        r2 = VirtualR2FeedStore()
        v199_xml = _make_single_appcast("v1.9.9", "1.9.9", "2000", "cmux-macos.dmg", 2048).encode("utf-8")
        v200_xml = _make_single_appcast("v2.0.0", "2.0.0", "2001", "cmux-macos.dmg", 2048).encode("utf-8")
        v198_xml = _make_single_appcast("v1.9.8", "1.9.8", "1999", "cmux-macos.dmg", 2048).encode("utf-8")

        etag_initial = r2.seed("appcast.xml", v199_xml)
        sha_initial = r2.sha256("appcast.xml")

        # Publisher A wins the CAS transition 2000 -> 2001.
        etag_after_a = r2.cas_put("appcast.xml", v200_xml, etag_initial, sha_initial)
        self.assertNotEqual(etag_after_a, etag_initial)

        # Concurrent Publisher B holding stale ETag/pin MUST fail closed.
        with self.assertRaisesRegex(ValueError, "R2 CAS conflict"):
            r2.cas_put("appcast.xml", v200_xml, etag_initial, sha_initial)

        # Out-of-order feed rollback attempt (even with current ETag!) MUST fail closed.
        with self.assertRaisesRegex(ValueError, "non-monotonic feed rollback"):
            r2.cas_put("appcast.xml", v198_xml, etag_after_a, r2.sha256("appcast.xml"))

        # Duplicate GitHub release race for same tag MUST be refused by finalize-release.
        gh = VirtualGitHubClient()
        gh.seed_release(release_id=7001, tag_name="v2.0.0", target_commitish=SOURCE_SHA, draft=True)
        gh.seed_release(release_id=7002, tag_name="v2.0.0", target_commitish=SOURCE_SHA, draft=False)
        with self.assertRaisesRegex(RuntimeError, "other releases exist for the same tag"):
            finalize_release.refuse_other_releases(gh, "v2.0.0", 7001)

        # Monotonicity + channel cross-contamination checks in release_publish_preflight.
        dmg_paths, _, _ = _create_handoff_files(self.tmp / "handoff-race", "v2.0.0", "2.0.0", "2001")
        manifest = _make_release_manifest(dmg_paths)
        for bad_tag, bad_ver, bad_build in (
            ("v1.9.8", "1.9.8", "1999"),
            ("v2.0.0", "2.0.0", "2001"),
            ("v2.0.1-rc.1", "2.0.1-rc.1", "2002"),
        ):
            rep = publish_preflight.run_preflight(
                channel="stable",
                variants_mode="all",
                target_tag=bad_tag,
                target_version=bad_ver,
                target_build=bad_build,
                appcast_xml=v200_xml.decode("utf-8"),
                existing_tags=["v2.0.0"],
                existing_releases=[{"tag_name": "v2.0.0", "draft": False}],
                manifest=manifest,
                readiness=_fake_readiness(self.clock),
                min_asset_bytes=1024,
                clock=self.clock.monotonic,
                now_provider=self.clock.utc_now,
            )
            self.assertEqual(rep.status, "FAIL", f"expected rollback/collision FAIL for {bad_tag}/{bad_build}")
            self.assertEqual(rep.exit_code, 2)

        # Cross-channel contamination (Nightly bundle ID + rc/ branch on stable) MUST fail closed.
        contaminated = _make_release_manifest(
            dmg_paths, bundle_id="com.cmuxterm.app.nightly", source_branch="rc/v2.0.1"
        )
        rep_contam = publish_preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v2.0.1",
            target_version="2.0.1",
            target_build="2002",
            appcast_xml=v200_xml.decode("utf-8"),
            existing_tags=["v2.0.0"],
            existing_releases=[{"tag_name": "v2.0.0", "draft": False}],
            manifest=contaminated,
            readiness=_fake_readiness(self.clock),
            min_asset_bytes=1024,
            clock=self.clock.monotonic,
            now_provider=self.clock.utc_now,
        )
        self.assertEqual(rep_contam.status, "FAIL")
        self.assertEqual(rep_contam.exit_code, 2)

    def test_chaos_07_producer_workflow_sha_mismatch_and_drift_detector(self) -> None:
        """Unreviewed .github/workflows/release.yml or paired helper blob MUST raise ValueError('unreviewed producer')."""
        wf_sha_v1 = producer_seam.git_blob_sha_bytes(b"name: Release v1\n")
        wf_sha_v2 = producer_seam.git_blob_sha_bytes(b"name: Release v2\n")
        wf_sha_unreviewed = producer_seam.git_blob_sha_bytes(b"name: Release unreviewed\n")
        prep_sha = producer_seam.git_blob_sha_bytes(b"# prepare\n")
        tag_sha = producer_seam.git_blob_sha_bytes(b"# tag\n")
        tag_sha_tampered = producer_seam.git_blob_sha_bytes(b"# tag tampered\n")
        arm_sha = producer_seam.git_blob_sha_bytes(b"# arm64\n")

        publisher_src = f'''
PRODUCER = ".github/workflows/release.yml"
BLOBS = {{
    PRODUCER: "{wf_sha_v1}",
    "scripts/cmux-next/appcast-require-arm64.py": "{arm_sha}",
    ".github/scripts/public_release_prepare.py": "{prep_sha}",
}}
TAG_ROUTE = {{
    **BLOBS,
    PRODUCER: "{wf_sha_v2}",
    ".github/scripts/public_release_tag.py": "{tag_sha}",
}}
TAG_BRIDGE_PRODUCERS = ("{wf_sha_v2}",)
REVIEWED_PRODUCERS = {{
    BLOBS[PRODUCER]: BLOBS,
    TAG_ROUTE[PRODUCER]: TAG_ROUTE,
    **{{
        wf_sha: {{
            **BLOBS,
            PRODUCER: wf_sha,
            ".github/scripts/public_release_tag.py": "{tag_sha}",
        }}
        for wf_sha in TAG_BRIDGE_PRODUCERS
    }},
}}
'''
        routes = producer_seam.parse_reviewed_producers(publisher_src)
        self.assertGreaterEqual(len(routes), 2)

        reviewed_actual = {
            ".github/workflows/release.yml": wf_sha_v2,
            "scripts/cmux-next/appcast-require-arm64.py": arm_sha,
            ".github/scripts/public_release_prepare.py": prep_sha,
            ".github/scripts/public_release_tag.py": tag_sha,
        }
        matched = producer_seam.verify_producer_blobs(reviewed_actual, routes)
        self.assertEqual(matched.blobs[".github/workflows/release.yml"], wf_sha_v2)

        ok_report = producer_seam.evaluate_producer_seam(
            actual_blobs=reviewed_actual,
            reviewed_routes=routes,
            changed_files=[".github/workflows/release.yml"],
            strict=True,
        )
        self.assertEqual(ok_report.status, "PASS")
        self.assertEqual(ok_report.exit_code, 0)

        # Unreviewed release.yml blob -> MUST raise ValueError('unreviewed producer') and fail PR touching release.yml.
        drifted_wf = dict(reviewed_actual)
        drifted_wf[".github/workflows/release.yml"] = wf_sha_unreviewed
        with self.assertRaisesRegex(ValueError, "unreviewed producer"):
            producer_seam.verify_producer_blobs(drifted_wf, routes)

        pr_touching_wf = producer_seam.evaluate_producer_seam(
            actual_blobs=drifted_wf,
            reviewed_routes=routes,
            changed_files=[".github/workflows/release.yml"],
        )
        self.assertEqual(pr_touching_wf.status, "FAIL")
        self.assertEqual(pr_touching_wf.exit_code, 2)
        self.assertEqual([d["path"] for d in pr_touching_wf.drifted_files], [".github/workflows/release.yml"])

        # Unrelated PR on a drifted branch warns (exit 0) unless --strict is passed.
        unrelated_pr = producer_seam.evaluate_producer_seam(
            actual_blobs=drifted_wf,
            reviewed_routes=routes,
            changed_files=["README.md"],
            strict=False,
        )
        self.assertEqual(unrelated_pr.status, "WARN")
        self.assertEqual(unrelated_pr.exit_code, 0)

        strict_check = producer_seam.evaluate_producer_seam(
            actual_blobs=drifted_wf,
            reviewed_routes=routes,
            changed_files=["README.md"],
            strict=True,
        )
        self.assertEqual(strict_check.status, "FAIL")
        self.assertEqual(strict_check.exit_code, 2)

        # Tampered paired helper (.github/scripts/public_release_tag.py) MUST also raise unreviewed producer.
        tampered_tag = dict(reviewed_actual)
        tampered_tag[".github/scripts/public_release_tag.py"] = tag_sha_tampered
        with self.assertRaisesRegex(ValueError, "unreviewed producer"):
            producer_seam.verify_producer_blobs(tampered_tag, routes)

    def test_chaos_08_virtual_clock_skew_expired_credentials_notary_and_dmg_sha256_tamper(self) -> None:
        """Virtual clock expiry, budget overrun, unstapled notary ticket, and 1-byte DMG tamper all fail closed."""
        dmg_paths, _, _ = _create_handoff_files(self.tmp / "handoff-clock", "v2.0.0", "2.0.0", "2001")
        live_appcast = _make_single_appcast("v1.9.9", "1.9.9", "2000", "cmux-macos.dmg", 2048)
        manifest = _make_release_manifest(dmg_paths)
        readiness = _fake_readiness(self.clock, cert_days=30.0, notary_days=60.0)

        # 1. Advance virtual clock by 20 days -> <14d signing cert headroom WARN (exit 3 in strict_warnings).
        self.clock.advance(20 * 86400)
        warn_rep = publish_preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v2.0.0",
            target_version="2.0.0",
            target_build="2001",
            appcast_xml=live_appcast,
            manifest=manifest,
            readiness=readiness,
            min_asset_bytes=1024,
            strict_warnings=True,
            clock=self.clock.monotonic,
            now_provider=self.clock.utc_now,
        )
        self.assertEqual(warn_rep.status, "WARN")
        self.assertEqual(warn_rep.exit_code, 3)

        # 2. Advance another 15 days (total 35 days > 30d cert expiry) -> FAIL (exit 2).
        self.clock.advance(15 * 86400)
        expired_rep = publish_preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v2.0.0",
            target_version="2.0.0",
            target_build="2001",
            appcast_xml=live_appcast,
            manifest=manifest,
            readiness=readiness,
            min_asset_bytes=1024,
            clock=self.clock.monotonic,
            now_provider=self.clock.utc_now,
        )
        self.assertEqual(expired_rep.status, "FAIL")
        self.assertEqual(expired_rep.exit_code, 2)

        # 3. Unstapled notarization ticket MUST fail closed.
        unstapled_manifest = _make_release_manifest(dmg_paths, stapled=False)
        unstapled_rep = publish_preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v2.0.0",
            target_version="2.0.0",
            target_build="2001",
            appcast_xml=live_appcast,
            manifest=unstapled_manifest,
            readiness=_fake_readiness(self.clock),
            min_asset_bytes=1024,
            clock=self.clock.monotonic,
            now_provider=self.clock.utc_now,
        )
        self.assertEqual(unstapled_rep.status, "FAIL")
        self.assertIn("notarization ticket is not stapled", unstapled_rep.checks[1].summary)

        # 4. Flip 1 byte in staged universal DMG after manifest creation -> SHA-256 tamper caught!
        original = bytearray(dmg_paths["universal"].read_bytes())
        original[0] ^= 0xFF
        dmg_paths["universal"].write_bytes(bytes(original))
        tampered_rep = publish_preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v2.0.0",
            target_version="2.0.0",
            target_build="2001",
            appcast_xml=live_appcast,
            manifest=manifest,
            readiness=_fake_readiness(self.clock),
            min_asset_bytes=1024,
            clock=self.clock.monotonic,
            now_provider=self.clock.utc_now,
        )
        self.assertEqual(tampered_rep.status, "FAIL")
        self.assertEqual(tampered_rep.exit_code, 2)
        self.assertIn("local file sha256", tampered_rep.checks[1].summary)

        # 5. Virtual-clock budget overrun (clock jumps +10s during preflight with 4.5s budget) -> FAIL!
        ticks = [100.0, 110.0]
        def jumping_clock() -> float:
            return ticks.pop(0) if ticks else 110.0

        fresh_dmg_paths, _, _ = _create_handoff_files(self.tmp / "handoff-budget", "v2.0.0", "2.0.0", "2001")
        overrun = publish_preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v2.0.0",
            target_version="2.0.0",
            target_build="2001",
            appcast_xml=live_appcast,
            manifest=_make_release_manifest(fresh_dmg_paths),
            readiness=_fake_readiness(self.clock),
            budget_seconds=4.5,
            min_asset_bytes=1024,
            clock=jumping_clock,
            now_provider=self.clock.utc_now,
        )
        self.assertFalse(overrun.within_budget)
        self.assertEqual(overrun.status, "FAIL")
        self.assertEqual(overrun.exit_code, 2)

    def test_chaos_09_real_xcode_stapler_no_version_flag_contract(self) -> None:
        """Xcode 27.2 stapler has no --version (always exits 64); toolchain preflight must probe without --version."""
        repo = _write_fake_toolchain_repo(self.tmp / "fake-repo")
        seen_argvs: list[list[str]] = []

        def fake_which(name: str) -> str | None:
            return {
                "create-dmg": "/opt/homebrew/bin/create-dmg",
                "rustc": "/Users/runner/.cargo/bin/rustc",
                "cargo": "/Users/runner/.cargo/bin/cargo",
                "rustup": "/Users/runner/.cargo/bin/rustup",
                "go": "/usr/local/go/bin/go",
                "node": "/usr/local/bin/node",
                "zig": "/usr/local/bin/zig",
                "xcode-select": "/usr/bin/xcode-select",
                "xcrun": "/usr/bin/xcrun",
                "hdiutil": "/usr/bin/hdiutil",
                "spctl": "/usr/sbin/spctl",
                "codesign": "/usr/bin/codesign",
            }.get(name)

        def fake_run(argv: list[str], _timeout: float) -> toolchain_preflight.CmdOutput:
            seen_argvs.append(list(argv))
            self.clock.advance(0.02)
            joined = " ".join(argv)
            if argv[0].endswith("create-dmg"):
                return toolchain_preflight.CmdOutput(0, "8.0.0\n")
            if argv[0].endswith("rustc"):
                return toolchain_preflight.CmdOutput(0, "rustc 1.95.0 (deadbeef 2026-10-01)\n")
            if argv[0].endswith("rustup"):
                return toolchain_preflight.CmdOutput(0, "aarch64-apple-darwin\nx86_64-apple-darwin\n")
            if argv[0].endswith("/go"):
                return toolchain_preflight.CmdOutput(0, "go version go1.26.10 darwin/arm64\n")
            if argv[0].endswith("/node"):
                return toolchain_preflight.CmdOutput(0, "v22.23.4\n")
            if argv[0].endswith("/zig"):
                return toolchain_preflight.CmdOutput(0, "0.16.0\n")
            if argv[0].endswith("xcode-select"):
                return toolchain_preflight.CmdOutput(0, "/Applications/Xcode_27.2.app/Contents/Developer\n")
            if "--find" in argv:
                return toolchain_preflight.CmdOutput(0, f"/Applications/Xcode_27.2.app/Contents/Developer/usr/bin/{argv[-1]}\n")
            if "notarytool" in joined:
                return toolchain_preflight.CmdOutput(0, "1.1.4 (43)\n")
            if argv[-1] == "stapler":
                return toolchain_preflight.CmdOutput(64, "Usage: stapler staple [-q] [-v] path\n")
            if "stapler" in joined and "--version" in joined:
                return toolchain_preflight.CmdOutput(64, "", "Error: unrecognized option --version\n")
            return toolchain_preflight.CmdOutput(1, "", f"unexpected: {argv}")

        report = toolchain_preflight.run_preflight(
            repo_root=repo,
            env={},
            run_cmd=fake_run,
            which=fake_which,
            clock=self.clock.monotonic,
        )
        self.assertEqual(report.status, "PASS", report.to_dict())
        self.assertEqual(report.exit_code, 0)
        self.assertTrue(report.within_budget)
        self.assertFalse(
            any("stapler" in cmd and "--version" in cmd for cmd in seen_argvs),
            f"stapler must never be probed with --version: {seen_argvs}",
        )

        # Genuine stapler failure (exit 64 without Usage text) MUST fail closed.
        def broken_stapler(argv: list[str], timeout: float) -> toolchain_preflight.CmdOutput:
            if argv[-1] == "stapler":
                return toolchain_preflight.CmdOutput(64, "", "xcrun: error: unable to find utility stapler\n")
            return fake_run(argv, timeout)

        broken = toolchain_preflight.run_preflight(
            repo_root=repo,
            env={},
            run_cmd=broken_stapler,
            which=fake_which,
            clock=self.clock.monotonic,
        )
        self.assertEqual(broken.status, "FAIL")
        self.assertEqual(broken.exit_code, 2)

    def test_chaos_10_full_end_to_end_happy_path_prepare_draft_check_publish_monotonic_appcast(self) -> None:
        """Full dry run: prepare (arm64+x86_64+universal) -> private draft -> check -> publish -> monotonic appcast."""
        tag = "v2.0.0"
        short_version = "2.0.0"
        build = "2001"
        draft_id = 7001

        # Stage 1: Fast Linux cmux-tui slice preflight (following universal.json pointer).
        tui_urls = {
            f"http://127.0.0.1/cmux-tui/{TRUNK_TUI_COMMIT}/manifest.json": {
                "binaries": _make_tui_binaries(("aarch64-apple-darwin",)),
            },
            f"http://127.0.0.1/cmux-tui/tree/{TUI_KEY}/universal.json": {
                "commit": RC_TUI_COMMIT,
                "manifest": "manifest.json",
                "binaries": {
                    "cmux-tui-aarch64-apple-darwin": {"sha256": _sha256_for("cmux-tui-aarch64-apple-darwin")},
                    "cmux-tui-x86_64-apple-darwin": {"sha256": _sha256_for("cmux-tui-x86_64-apple-darwin")},
                },
            },
            f"http://127.0.0.1/cmux-tui/{RC_TUI_COMMIT}/manifest.json": {
                "binaries": _make_tui_binaries(("aarch64-apple-darwin", "x86_64-apple-darwin")),
            },
        }
        def e2e_fetch(url: str, _t: float) -> dict[str, Any]:
            if url not in tui_urls:
                raise OSError(f"404 Not Found: {url}")
            return tui_urls[url]

        tui_res = tui_preflight.run_preflight(
            commit=TRUNK_TUI_COMMIT,
            key=TUI_KEY,
            variants_raw="all",
            base_url="http://127.0.0.1/cmux-tui",
            fetcher=e2e_fetch,
            clock=self.clock.monotonic,
        )
        self.assertEqual(tui_res.exit_code, 0)
        self.assertEqual(tui_res.commit, RC_TUI_COMMIT)
        self.clock.advance(2.0)

        # Stage 2: Per-arch sealed checkpoints all reach verified -> publisher-review.
        candidate = stage_resume.Candidate(
            track="release",
            source=SOURCE_SHA,
            tag=tag,
            version=short_version,
            build=build,
            run=99001,
        )
        lanes = {
            "arm64": _build_sealed_lane(candidate, "arm64", through_stage="verify", id_base=100),
            "x86_64": _build_sealed_lane(candidate, "x86_64", through_stage="verify", id_base=200),
            "universal": _build_sealed_lane(candidate, "universal", through_stage="verify", id_base=300),
        }
        resume_plan = stage_resume.plan_resume(candidate, "publish", lanes)
        for arch in ("arm64", "x86_64", "universal"):
            self.assertEqual(resume_plan[arch]["next"], "publisher-review")
            self.assertEqual(resume_plan[arch]["reuse"], ["compile", "assemble", "sign", "notarize", "verify"])

        # Stage 3: Prepare handoff + receipts + stage all assets to private draft.
        handoff = self.tmp / "handoff-e2e"
        dmg_paths, info_plist, common_files = _create_handoff_files(handoff, tag, short_version, build)
        gh = VirtualGitHubClient()
        gh.seed_release(release_id=6999, tag_name="v1.9.9", target_commitish="9" * 40, draft=False, make_latest=True)
        gh.seed_release(release_id=draft_id, tag_name=tag, target_commitish=SOURCE_SHA, draft=True)
        gh.tags[tag] = SOURCE_SHA

        records: dict[str, dict[str, Any]] = {}
        staged_files: dict[str, Path] = {}
        for idx, arch in enumerate(("arm64", "x86_64", "universal"), start=1):
            env = {
                "GITHUB_REPOSITORY": "manaflow-ai/cmux",
                "GITHUB_EVENT_NAME": "workflow_dispatch",
                "GITHUB_REF": "refs/heads/rc/v2.0.0",
                "GITHUB_REF_PROTECTED": "true",
                "GITHUB_WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/release.yml@refs/heads/rc/v2.0.0",
                "GITHUB_SHA": SOURCE_SHA,
                "GITHUB_WORKFLOW_SHA": SOURCE_SHA,
                "GITHUB_RUN_ID": "99001",
                "GITHUB_RUN_ATTEMPT": "1",
                "PREPARE_TAG": tag,
                "PREPARE_SHA": SOURCE_SHA,
                "PREPARE_DRAFT": str(draft_id),
                "RELEASE_VARIANT": arch,
                "PACKAGE_ID": str(5000 + idx),
                "PACKAGE_DIGEST": "sha256:" + _sha256_for(f"pkg-{arch}"),
            }
            self.assertEqual(release_prepare.validate(env, read=gh.read_api), tag)
            rec, files = release_prepare.receipt(env, info_plist, handoff, primary=(arch == "arm64"), tag=tag)
            rec["verified_at"] = int(self.clock.epoch())
            records[arch] = rec
            for f in files:
                staged_files[f.name] = f
                gh.upload_file(draft_id, f)

        # Compose 3 Sparkle feeds via real scripts/ci/compose_stable_appcast.py.
        legacy_xml, arm64_xml = appcast_composer.compose(
            records["universal"]["feed"],
            records["arm64"]["feed"],
            records["x86_64"]["feed"],
        )
        x86_64_xml = records["x86_64"]["feed"]
        feed_bytes = {
            "appcast-arm64.xml": arm64_xml.encode("utf-8"),
            "appcast-x86_64.xml": x86_64_xml.encode("utf-8"),
            "appcast.xml": legacy_xml.encode("utf-8"),
        }
        for name, data in feed_bytes.items():
            gh.upload_bytes(draft_id, name, data)

        # Seed R2 with previous live v1.9.9/2000 feeds.
        r2 = VirtualR2FeedStore()
        prev_etags: dict[str, str] = {}
        prev_pins: dict[str, str] = {}
        for name, dmg in (
            ("appcast-arm64.xml", "cmux-macos-arm64.dmg"),
            ("appcast-x86_64.xml", "cmux-macos-x86_64.dmg"),
            ("appcast.xml", "cmux-macos.dmg"),
        ):
            old_xml = _make_single_appcast("v1.9.9", "1.9.9", "2000", dmg, 2048).encode("utf-8")
            prev_etags[name] = r2.seed(name, old_xml)
            prev_pins[name] = r2.sha256(name)

        # Stage 4: mode=check (read-only preflight; ZERO mutations to GitHub or R2).
        mutations_before_check = len(gh.mutations)
        manifest = _make_release_manifest(dmg_paths)
        check_report = publish_preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag=tag,
            target_version=short_version,
            target_build=build,
            appcast_xml=r2.get("appcast.xml")[0].decode("utf-8"),
            existing_tags=["v1.9.9"],
            existing_releases=[{"tag_name": "v1.9.9", "draft": False}, {"tag_name": tag, "draft": True}],
            manifest=manifest,
            readiness=_fake_readiness(self.clock),
            min_asset_bytes=1024,
            clock=self.clock.monotonic,
            now_provider=self.clock.utc_now,
        )
        self.assertEqual(check_report.status, "PASS", check_report.to_dict())
        self.assertEqual(check_report.exit_code, 0)
        self.assertEqual(len(gh.mutations), mutations_before_check)
        self.assertTrue(gh.releases_by_id[draft_id]["draft"])
        self.assertEqual(len(r2.writes), 0)

        # Stage 5: mode=publish -> finalize GitHub draft + CAS-promote all 3 R2 Sparkle feeds.
        expected_asset_names = sorted(gh.assets(draft_id).keys())
        self.assertEqual(len(expected_asset_names), 19)  # 3 DMGs + 3 appcasts + 7 daemon + 6 MDM
        pub_args = argparse.Namespace(
            release_id=draft_id,
            tag=tag,
            expect_count=len(expected_asset_names),
            expect_asset=expected_asset_names,
            name=f"cmux {tag}",
            target_commitish=None,
            body_file=None,
            generate_notes=False,
            prerelease="false",
            make_latest="true",
        )
        finalize_release.publish(gh, pub_args)
        for name in ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"):
            r2.cas_put(name, feed_bytes[name], prev_etags[name], prev_pins[name])

        # Stage 6: Verify exact final published state.
        published = gh.releases_by_id[draft_id]
        self.assertFalse(published["draft"])
        self.assertFalse(published["prerelease"])
        self.assertEqual(published["make_latest"], "true")
        self.assertEqual(len(r2.writes), 3)

        # Verify legacy appcast.xml item order: 1. universal (minUpdate=999999999), 2. arm64, 3. x86_64.
        root = ET.fromstring(r2.get("appcast.xml")[0])
        items = root.findall("./channel/item")
        self.assertEqual(len(items), 3)
        enclosures = [it.find("enclosure").attrib["url"] for it in items]
        self.assertTrue(enclosures[0].endswith("/cmux-macos.dmg"))
        self.assertTrue(enclosures[1].endswith("/cmux-macos-arm64.dmg"))
        self.assertTrue(enclosures[2].endswith("/cmux-macos-x86_64.dmg"))
        self.assertEqual(
            items[0].findtext(f"{SPARKLE_TAG}minimumUpdateVersion"),
            appcast_composer.UNIVERSAL_MINIMUM_UPDATE_VERSION,
        )
        self.assertEqual(items[1].findtext(f"{SPARKLE_TAG}hardwareRequirements"), "arm64")
        self.assertEqual([it.findtext(f"{SPARKLE_TAG}version") for it in items], [build, build, build])


    def test_chaos_11_github_token_rest_quota_exhausted_0_of_5000(self) -> None:
        """When GITHUB_TOKEN REST quota hits 0/5000, git ls-remote tag checks and all preflights use 0 REST calls."""
        rest_calls: list[str] = []

        def exhausted_rest_api(path: str) -> Any:
            rest_calls.append(path)
            raise RuntimeError(f"HTTP 403: GITHUB_TOKEN REST quota left=0/5000 (floor=200) on GET {path}")

        # Build a real local bare remote with lightweight + annotated tags using git_fixture_env.
        work = self.tmp / "git-work"
        bare = self.tmp / "git-remote.git"
        git_fixture_env.init_repo(bare, "--bare")
        git_fixture_env.init_repo(work, "-b", "main")
        env = git_fixture_env.fixture_env(
            {
                **os.environ,
                "GIT_AUTHOR_NAME": "Release Chaos",
                "GIT_AUTHOR_EMAIL": "chaos@example.com",
                "GIT_COMMITTER_NAME": "Release Chaos",
                "GIT_COMMITTER_EMAIL": "chaos@example.com",
            }
        )
        (work / "README.md").write_text("v1.9.9\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(work), "add", "README.md"], env=env, check=True, capture_output=True)
        subprocess.run(["git", "-C", str(work), "commit", "-q", "-m", "v1.9.9"], env=env, check=True, capture_output=True)
        sha_199 = subprocess.check_output(["git", "-C", str(work), "rev-parse", "HEAD"], env=env, text=True).strip()
        subprocess.run(["git", "-C", str(work), "tag", "v1.9.9"], env=env, check=True, capture_output=True)

        (work / "README.md").write_text("v2.0.0\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(work), "add", "README.md"], env=env, check=True, capture_output=True)
        subprocess.run(["git", "-C", str(work), "commit", "-q", "-m", "v2.0.0"], env=env, check=True, capture_output=True)
        sha_200 = subprocess.check_output(["git", "-C", str(work), "rev-parse", "HEAD"], env=env, text=True).strip()
        subprocess.run(
            ["git", "-C", str(work), "tag", "-a", "v2.0.0", "-m", "Release v2.0.0"],
            env=env,
            check=True,
            capture_output=True,
        )
        subprocess.run(["git", "-C", str(work), "push", "-q", str(bare), "main", "--tags"], env=env, check=True, capture_output=True)

        def resolve_tags_via_ls_remote(remote: Path) -> dict[str, str]:
            """Zero-REST tag resolver: resolves both lightweight and annotated tags via git ls-remote --tags."""
            raw = subprocess.check_output(
                ["git", "ls-remote", "--tags", str(remote)],
                env=env,
                text=True,
            )
            tags: dict[str, str] = {}
            for line in raw.splitlines():
                if not line.strip():
                    continue
                obj_sha, ref = line.split("\t", 1)
                if not ref.startswith("refs/tags/"):
                    continue
                name = ref[len("refs/tags/") :]
                if name.endswith("^{}"):
                    tags[name[:-3]] = obj_sha  # peeled commit SHA overrides annotated tag object SHA
                else:
                    tags.setdefault(name, obj_sha)
            return tags

        resolved_tags = resolve_tags_via_ls_remote(bare)
        self.assertEqual(resolved_tags["v1.9.9"], sha_199)
        self.assertEqual(resolved_tags["v2.0.0"], sha_200)
        self.assertEqual(rest_calls, [], "git ls-remote tag lookup must use 0 GitHub REST calls")

        # 1. Exact reproduction of run 49727711296: REST-backed validate dies when GITHUB_TOKEN quota is 0/5000.
        prepare_env = {
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_REF": "refs/heads/rc/v2.0.0",
            "GITHUB_REF_PROTECTED": "true",
            "GITHUB_WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/release.yml@refs/heads/rc/v2.0.0",
            "GITHUB_SHA": sha_200,
            "GITHUB_WORKFLOW_SHA": sha_200,
            "PREPARE_TAG": "v2.0.0",
            "PREPARE_SHA": sha_200,
            "PREPARE_DRAFT": "",
        }
        with self.assertRaisesRegex(RuntimeError, "REST quota left=0/5000"):
            release_prepare.validate(prepare_env, read=exhausted_rest_api)
        self.assertEqual(rest_calls, ["git/matching-refs/tags/v2.0.0"])

        # 2. Feeding zero-REST git ls-remote results into validate() succeeds with 0 REST calls
        #    and still rejects a tag pointing to the wrong commit!
        rest_calls.clear()

        def zero_rest_tag_reader(path: str) -> Any:
            if path.startswith("git/matching-refs/tags/"):
                tag = path[len("git/matching-refs/tags/") :]
                target = resolved_tags.get(tag)
                if not target:
                    return []
                return [{"ref": f"refs/tags/{tag}", "object": {"type": "commit", "sha": target}}]
            return exhausted_rest_api(path)

        self.assertEqual(release_prepare.validate(prepare_env, read=zero_rest_tag_reader), "v2.0.0")
        self.assertEqual(rest_calls, [])

        wrong_sha_env = dict(prepare_env, PREPARE_TAG="v1.9.9")
        with self.assertRaisesRegex(ValueError, "tag already points elsewhere"):
            release_prepare.validate(wrong_sha_env, read=zero_rest_tag_reader)
        self.assertEqual(rest_calls, [])

        # 3. All release preflights pass with 0 REST calls under exhausted GITHUB_TOKEN quota.
        dmg_paths, _, _ = _create_handoff_files(self.tmp / "handoff-quota", "v2.0.1", "2.0.1", "2002")
        live_appcast = _make_single_appcast("v2.0.0", "2.0.0", "2001", "cmux-macos.dmg", 2048)
        preflight_rep = publish_preflight.run_preflight(
            channel="stable",
            variants_mode="all",
            target_tag="v2.0.1",
            target_version="2.0.1",
            target_build="2002",
            appcast_xml=live_appcast,
            existing_tags=sorted(resolved_tags.keys()),
            existing_releases=[{"tag_name": "v2.0.0", "draft": False}],
            manifest=_make_release_manifest(dmg_paths),
            readiness=_fake_readiness(self.clock),
            min_asset_bytes=1024,
            clock=self.clock.monotonic,
            now_provider=self.clock.utc_now,
        )
        self.assertEqual(preflight_rep.status, "PASS", preflight_rep.to_dict())
        self.assertEqual(preflight_rep.exit_code, 0)
        self.assertEqual(rest_calls, [])

if __name__ == "__main__":
    unittest.main()
