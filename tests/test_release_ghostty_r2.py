#!/usr/bin/env python3
"""Tests for the release Ghostty CLI helper R2 fast-path and macOS fallback routing."""
from __future__ import annotations

import hashlib
import http.server
import importlib.util
import json
import os
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "release_ghostty_r2.py"
RELEASE_WORKFLOW = ROOT / ".github" / "workflows" / "release.yml"

sys.path.insert(0, str(ROOT / "tests"))
from test_ci_nightly_labels_reserved import evaluate  # noqa: E402


def _load_module():
    if not SCRIPT.is_file():
        raise FileNotFoundError(f"missing {SCRIPT}")
    spec = importlib.util.spec_from_file_location("release_ghostty_r2", SCRIPT)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


def _make_universal_macho(payload: bytes = b"ghostty-universal-fixture") -> bytes:
    """Build a minimal Mach-O universal fat binary header with arm64 + x86_64 slices."""
    header = struct.pack(">II", 0xCAFEBABE, 2)
    arm64_entry = struct.pack(">IIIII", 0x0100000C, 0, 0x1000, len(payload), 14)
    x86_64_entry = struct.pack(">IIIII", 0x01000007, 3, 0x2000, len(payload), 14)
    return header + arm64_entry + x86_64_entry + payload


def _make_thin_macho(cputype: int, payload: bytes = b"ghostty-thin-fixture") -> bytes:
    return struct.pack("<II", 0xFEEDFACF, cputype) + payload


def _init_git_repo(root: Path, ghostty_sha: str, build_script: str, zig_script: str) -> str:
    """Create a real git repo with a ghostty gitlink and helper build scripts."""
    def git(*args: str, cwd: Path = root) -> str:
        env = {
            **os.environ,
            "GIT_AUTHOR_NAME": "Test",
            "GIT_AUTHOR_EMAIL": "test@example.com",
            "GIT_COMMITTER_NAME": "Test",
            "GIT_COMMITTER_EMAIL": "test@example.com",
        }
        return subprocess.check_output(["git", *args], cwd=cwd, env=env, text=True).strip()

    git("init", "-q")
    (root / "scripts").mkdir(parents=True, exist_ok=True)
    (root / "scripts" / "build-ghostty-cli-helper.sh").write_text(build_script, encoding="utf-8")
    (root / "scripts" / "ghostty-zig-version.sh").write_text(zig_script, encoding="utf-8")
    git("add", "scripts/build-ghostty-cli-helper.sh", "scripts/ghostty-zig-version.sh")
    git("update-index", "--add", "--cacheinfo", f"160000,{ghostty_sha},ghostty")
    git("commit", "-q", "-m", "fixture")
    return git("rev-parse", "HEAD")


class _FixtureR2Server:
    def __init__(self, files: dict[str, bytes]):
        self.files = dict(files)
        files_ref = self.files

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):  # noqa: N802
                body = files_ref.get(self.path)
                if body is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, fmt, *args):  # noqa: ARG002
                return

        self.server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    @property
    def base_url(self) -> str:
        host, port = self.server.server_address
        return f"http://{host}:{port}/ghostty-cli-helper"

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, *_exc):
        self.server.shutdown()
        self.server.server_close()


class ReleaseGhosttyR2ScriptTests(unittest.TestCase):
    def test_input_key_is_deterministic_and_invalidates_on_any_input_change(self):
        mod = _load_module()
        with tempfile.TemporaryDirectory() as tmp:
            r1 = Path(tmp) / "r1"
            r2 = Path(tmp) / "r2"
            r3 = Path(tmp) / "r3"
            r4 = Path(tmp) / "r4"
            for d in (r1, r2, r3, r4):
                d.mkdir()
            g1 = "1" * 40
            g2 = "2" * 40
            s1 = _init_git_repo(r1, g1, "#!/bin/sh\necho v1\n", "echo 0.16.0\n")
            s2 = _init_git_repo(r2, g1, "#!/bin/sh\necho v1\n", "echo 0.16.0\n")
            s3 = _init_git_repo(r3, g2, "#!/bin/sh\necho v1\n", "echo 0.16.0\n")
            s4 = _init_git_repo(r4, g1, "#!/bin/sh\necho v2\n", "echo 0.16.0\n")

            k1, gh1 = mod.input_key(s1, cwd=str(r1))
            k2, gh2 = mod.input_key(s2, cwd=str(r2))
            k3, gh3 = mod.input_key(s3, cwd=str(r3))
            k4, _ = mod.input_key(s4, cwd=str(r4))

            self.assertEqual(k1, k2)
            self.assertEqual(gh1, g1)
            self.assertEqual(gh2, g1)
            self.assertEqual(gh3, g2)
            self.assertNotEqual(k1, k3)
            self.assertNotEqual(k1, k4)
            self.assertEqual(len(k1), 64)

    def test_macho_archs_validates_universal_and_rejects_thin_or_corrupt(self):
        mod = _load_module()
        self.assertEqual(mod.macho_archs(_make_universal_macho()), {"arm64", "x86_64"})
        self.assertEqual(mod.macho_archs(_make_thin_macho(0x0100000C)), {"arm64"})
        self.assertEqual(mod.macho_archs(_make_thin_macho(0x01000007)), {"x86_64"})
        self.assertEqual(mod.macho_archs(b"not-a-macho"), set())
        self.assertEqual(mod.macho_archs(b"\xca\xfe\xba\xbe\x00\x00"), set())

    def test_probe_hit_miss_and_corrupt_fallback(self):
        mod = _load_module()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            g_sha = "a" * 40
            head = _init_git_repo(repo, g_sha, "#!/bin/sh\necho ok\n", "echo 0.16.0\n")
            key, _ = mod.input_key(head, cwd=str(repo))

            binary = _make_universal_macho()
            sha256 = hashlib.sha256(binary).hexdigest()
            manifest = {
                "schema": 1,
                "key": key,
                "ghostty_commit": g_sha,
                "archs": ["arm64", "x86_64"],
                "format": "unstripped",
                "binary": f"ghostty-{sha256}",
                "sha256": sha256,
                "size": len(binary),
                "source_commit": head,
                "run_id": "12345",
            }
            files = {
                f"/ghostty-cli-helper/v1/{key}/manifest.json": json.dumps(manifest).encode(),
                f"/ghostty-cli-helper/v1/{key}/ghostty-{sha256}": binary,
            }

            def run_probe(server_files: dict[str, bytes], *args: str) -> dict[str, str]:
                out_file = Path(tmp) / "gh-out.txt"
                out_file.write_text("", encoding="utf-8")
                with _FixtureR2Server(server_files) as srv:
                    res = subprocess.run(
                        [sys.executable, "-IB", str(SCRIPT), "probe", "--sha", head, "--base-url", srv.base_url, *args],
                        cwd=tmp if args else repo,
                        env={**os.environ, "GITHUB_OUTPUT": str(out_file)},
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                return dict(line.split("=", 1) for line in out_file.read_text().splitlines() if "=" in line)

            hit = run_probe(files)
            self.assertEqual(hit["hit"], "true")
            self.assertEqual(hit["key"], key)
            self.assertEqual(hit["sha256"], sha256)
            self.assertTrue(hit["binary_url"].endswith(f"/v1/{key}/ghostty-{sha256}"))

            # The resolver runs outside the repository when the picker supplies inputs.
            receipt = subprocess.check_output(
                [sys.executable, "-IB", str(SCRIPT), "inputs", "--sha", head], cwd=repo, text=True
            ).strip()
            fast = run_probe(files, "--input-manifest", receipt)
            for field in ("hit", "key", "sha256"):
                self.assertEqual(fast[field], hit[field])
            parsed = json.loads(receipt)
            for invalid in ("", "{}", "broken", json.dumps({**parsed, "candidate": "f" * 40}),
                            json.dumps({**parsed, "key": "0" * 64}),
                            json.dumps({**parsed, "schema": "future"}),
                            json.dumps({**parsed, "inputs": {}})):
                with self.subTest(invalid=invalid):
                    rejected = run_probe(files, "--input-manifest", invalid)
                    self.assertEqual(rejected["hit"], "false")
                    self.assertEqual(rejected["key"], "")

            miss = run_probe({})
            self.assertEqual(miss["hit"], "false")
            self.assertEqual(miss["key"], key)

            # Corrupt binary bytes must never report hit=true.
            bad_bytes = dict(files)
            bad_bytes[f"/ghostty-cli-helper/v1/{key}/ghostty-{sha256}"] = binary + b"tampered"
            self.assertEqual(run_probe(bad_bytes)["hit"], "false")

            self.assertEqual(run_probe(bad_bytes, "--input-manifest", receipt)["hit"], "false")

            # Single-arch binary must be rejected even if manifest sha256 matches it.
            thin = _make_thin_macho(0x0100000C)
            thin_sha = hashlib.sha256(thin).hexdigest()
            thin_manifest = {**manifest, "binary": f"ghostty-{thin_sha}", "sha256": thin_sha, "size": len(thin)}
            thin_files = {
                f"/ghostty-cli-helper/v1/{key}/manifest.json": json.dumps(thin_manifest).encode(),
                f"/ghostty-cli-helper/v1/{key}/ghostty-{thin_sha}": thin,
            }
            self.assertEqual(run_probe(thin_files)["hit"], "false")

    def test_download_verifies_digest_url_and_slices_fail_closed(self):
        _load_module()
        with tempfile.TemporaryDirectory() as tmp:
            binary = _make_universal_macho()
            sha256 = hashlib.sha256(binary).hexdigest()
            key = "b" * 64
            rel_path = f"/ghostty-cli-helper/v1/{key}/ghostty-{sha256}"
            out_path = Path(tmp) / "out" / "ghostty"

            with _FixtureR2Server({rel_path: binary}) as srv:
                url = f"{srv.base_url}/v1/{key}/ghostty-{sha256}"
                env = {**os.environ, "CMUX_GHOSTTY_HELPER_R2_BASE": srv.base_url}
                ok = subprocess.run(
                    [sys.executable, "-IB", str(SCRIPT), "download",
                     "--key", key, "--sha256", sha256, "--url", url, "--out", str(out_path)],
                    env=env, capture_output=True, text=True, check=False,
                )
                self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)
                self.assertEqual(out_path.read_bytes(), binary)
                self.assertTrue(os.access(out_path, os.X_OK))

                bad_out = Path(tmp) / "bad" / "ghostty"
                wrong_sha = subprocess.run(
                    [sys.executable, "-IB", str(SCRIPT), "download",
                     "--key", key, "--sha256", "0" * 64, "--url", url, "--out", str(bad_out)],
                    env=env, capture_output=True, text=True, check=False,
                )
                self.assertNotEqual(wrong_sha.returncode, 0)
                self.assertFalse(bad_out.exists())

    def test_publish_uploads_binary_before_manifest_and_handles_missing_creds(self):
        _load_module()
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            repo.mkdir()
            g_sha = "c" * 40
            head = _init_git_repo(repo, g_sha, "#!/bin/sh\necho ok\n", "echo 0.16.0\n")
            binary_path = repo / "ghostty-cli-helper" / "ghostty"
            binary_path.parent.mkdir(parents=True)
            binary_path.write_bytes(_make_universal_macho())

            log_path = Path(tmp) / "uploads.jsonl"
            fake_uploader = repo / "scripts" / "ci" / "upload-r2-object.py"
            fake_uploader.parent.mkdir(parents=True)
            fake_uploader.write_text(
                "#!/usr/bin/env python3\n"
                "import json, os, sys\n"
                "with open(os.environ['UPLOAD_LOG'], 'a', encoding='utf-8') as f:\n"
                "    f.write(json.dumps(sys.argv[1:]) + '\\n')\n",
                encoding="utf-8",
            )
            fake_uploader.chmod(0o755)

            # Without credentials, publish skips cleanly with exit 0.
            clean_env = {k: v for k, v in os.environ.items() if not k.startswith("AWS_")}
            skip = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "publish",
                 "--binary", str(binary_path), "--sha", head,
                 "--endpoint-url", "", "--bucket", "cmux-binaries"],
                cwd=repo, env=clean_env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(skip.returncode, 0, skip.stdout + skip.stderr)
            self.assertFalse(log_path.exists())

            # With credentials, binary is uploaded before manifest.json, both --write-once.
            pub_env = {
                **clean_env,
                "AWS_ACCESS_KEY_ID": "test-key",
                "AWS_SECRET_ACCESS_KEY": "test-secret",
                "UPLOAD_LOG": str(log_path),
                "GITHUB_RUN_ID": "99999",
            }
            pub = subprocess.run(
                [sys.executable, "-IB", str(SCRIPT), "publish",
                 "--binary", str(binary_path), "--sha", head,
                 "--endpoint-url", "https://r2.example.invalid", "--bucket", "cmux-binaries"],
                cwd=repo, env=pub_env, capture_output=True, text=True, check=False,
            )
            self.assertEqual(pub.returncode, 0, pub.stdout + pub.stderr)
            calls = [json.loads(line) for line in log_path.read_text().splitlines()]
            self.assertEqual(len(calls), 2)
            self.assertIn("--write-once", calls[0])
            self.assertIn("--write-once", calls[1])
            key0 = calls[0][calls[0].index("--key") + 1]
            key1 = calls[1][calls[1].index("--key") + 1]
            self.assertIn("/ghostty-", key0)
            self.assertTrue(key1.endswith("/manifest.json"))


class ReleaseWorkflowGhosttyFastPathTests(unittest.TestCase):
    def setUp(self):
        self.jobs = yaml.safe_load(RELEASE_WORKFLOW.read_text(encoding="utf-8"))["jobs"]

    def test_probe_checkout_accepts_individual_helper_files(self):
        probe = self.jobs["resolve-release-ghostty-cli-helper"]
        checkout = next(step for step in probe["steps"] if step.get("uses", "").startswith("actions/checkout@"))
        options = checkout["with"]
        # Git rejects file paths in a cone-mode sparse checkout on a populated runner.
        self.assertIs(options.get("sparse-checkout-cone-mode"), False)
        paths = {path.strip("/") for path in options["sparse-checkout"].splitlines()}
        self.assertTrue({"scripts/cmux-next", *_load_module().INPUT_FILES}.issubset(paths))

    def test_probe_job_runs_on_fast_linux_and_is_secretless(self):
        probe = self.jobs["resolve-release-ghostty-cli-helper"]
        self.assertEqual(probe["permissions"], {"contents": "read"})
        self.assertNotIn("environment", probe)
        self.assertEqual(probe["needs"], "pick-sign-runner")
        self.assertIn("needs.pick-sign-runner.outputs.tag_route == 'build'", probe["if"])

        ctx = {
            "github.repository_owner": "manaflow-ai",
            "github.repository": "manaflow-ai/cmux",
            "github.repository_id": "1144115288",
            "github.event_name": "workflow_dispatch",
            "github.run_attempt": 1,
            "vars.CI_OVERFLOW_LINUX": "",
        }
        self.assertEqual(evaluate(probe["runs-on"], ctx), "cmux-need-secret-deploy")
        self.assertEqual(
            evaluate(probe["runs-on"], {**ctx, "vars.CI_OVERFLOW_LINUX": "blacksmith-4vcpu-ubuntu-2404"}),
            "cmux-need-secret-deploy",
        )
        self.assertEqual(
            evaluate(
                probe["runs-on"],
                {**ctx, "github.run_attempt": 2, "vars.CI_OVERFLOW_LINUX": "blacksmith-4vcpu-ubuntu-2404"},
            ),
            "blacksmith-4vcpu-ubuntu-2404",
        )
        self.assertEqual(evaluate(probe["runs-on"], {**ctx, "github.run_attempt": 2}), "cmux-linux")
        self.assertEqual(evaluate(probe["runs-on"], {**ctx, "github.repository_id": "12345"}), "cmux-linux")
        self.assertEqual(
            evaluate(probe["runs-on"], {**ctx, "github.repository_owner": "fork", "github.repository": "fork/cmux"}),
            "ubuntu-24.04",
        )
        runs = "\n".join(str(s.get("run", "")) for s in probe["steps"])
        self.assertIn("scripts/cmux-next/release_ghostty_r2.py probe", runs)

    def test_build_helper_skips_on_r2_hit_and_never_routes_to_mac_std_on_miss(self):
        helper = self.jobs["build-ghostty-cli-helper"]
        self.assertEqual(helper["permissions"], {"contents": "read"})
        self.assertNotIn("environment", helper)
        self.assertEqual(set(helper["needs"]), {"pick-sign-runner", "resolve-release-ghostty-cli-helper"})

        base_ctx = {
            "github.ref": "refs/heads/rc/v2.0.0",
            "github.event_name": "workflow_dispatch",
            "needs.pick-sign-runner.outputs.tag_route": "build",
            "needs.resolve-release-ghostty-cli-helper.outputs.hit": "true",
        }
        self.assertFalse(evaluate(helper["if"], base_ctx))
        self.assertTrue(evaluate(helper["if"], {**base_ctx, "needs.resolve-release-ghostty-cli-helper.outputs.hit": "false"}))
        self.assertFalse(
            evaluate(
                helper["if"],
                {
                    **base_ctx,
                    "github.event_name": "push",
                    "github.ref": "refs/tags/v2.0.0",
                    "needs.pick-sign-runner.outputs.tag_route": "prepared",
                    "needs.resolve-release-ghostty-cli-helper.outputs.hit": "false",
                },
            )
        )

        # On R2 miss, never starve on MACOS_RUNNER_15 (mac-std) even when CI_PAID_MACOS_OVERFLOW=1.
        run_ctx = {
            "github.repository_owner": "manaflow-ai",
            "github.repository": "manaflow-ai/cmux",
            "github.repository_id": "1144115288",
            "github.run_attempt": 1,
            "vars.CI_PAID_MACOS_OVERFLOW": "1",
            "vars.MACOS_RUNNER_15": "mac-std",
            "vars.MACOS_RUNNER_26": "blacksmith-6vcpu-macos-26",
            "vars.RUNNER_POOLS.macos_26": "blacksmith-6vcpu-macos-26",
            "needs.pick-sign-runner.outputs.runner": "blacksmith-6vcpu-macos-26",
            "needs.pick-sign-runner.outputs.alternate": "blacksmith-12vcpu-macos-26",
        }
        self.assertEqual(evaluate(helper["runs-on"], run_ctx), "blacksmith-6vcpu-macos-26")
        self.assertEqual(evaluate(helper["runs-on"], {**run_ctx, "github.run_attempt": 2}), "blacksmith-12vcpu-macos-26")
        self.assertEqual(
            evaluate(helper["runs-on"], {**run_ctx, "needs.pick-sign-runner.outputs.runner": ""}),
            "blacksmith-6vcpu-macos-26",
        )
        self.assertEqual(
            evaluate(helper["runs-on"], {**run_ctx, "needs.pick-sign-runner.outputs.runner": "", "vars.MACOS_RUNNER_26": ""}),
            "blacksmith-6vcpu-macos-26",
        )
        self.assertEqual(
            evaluate(helper["runs-on"], {**run_ctx, "github.repository_owner": "fork", "github.repository": "fork/cmux"}),
            "macos-15",
        )
        self.assertNotIn("MACOS_RUNNER_15", str(helper["runs-on"]))

    def test_build_sign_notarize_handles_r2_hit_skip_and_miss_fail_closed(self):
        for job_name in ("build-sign-notarize", "build-sign-notarize-blacksmith"):
            needs = set(self.jobs[job_name]["needs"])
            self.assertIn("resolve-release-ghostty-cli-helper", needs)
            self.assertIn("build-ghostty-cli-helper", needs)

        sign = self.jobs["build-sign-notarize"]
        self.assertTrue(sign["if"].startswith("${{ !cancelled() && "), sign["if"])
        sign_expr = "${{ " + sign["if"].removeprefix("${{ !cancelled() && ")
        ok_ctx = {
            "needs.resolve-release-ghostty-cli-helper.result": "success",
            "needs.resolve-release-ghostty-cli-helper.outputs.hit": "true",
            "needs.build-ghostty-cli-helper.result": "skipped",
            "needs.resolve-release-cmux-tui-client.result": "success",
            "needs.pick-sign-runner.result": "success",
            "needs.resolve-variants.result": "success",
            "needs.build-universal.result": "success",
        }
        # R2 HIT + macOS helper skipped -> signing runs.
        self.assertTrue(evaluate(sign_expr, ok_ctx))
        # R2 MISS + macOS helper succeeded -> signing runs.
        self.assertTrue(
            evaluate(
                sign_expr,
                {
                    **ok_ctx,
                    "needs.resolve-release-ghostty-cli-helper.outputs.hit": "false",
                    "needs.build-ghostty-cli-helper.result": "success",
                },
            )
        )
        # R2 MISS + macOS helper failed -> fail closed (skipped).
        self.assertFalse(
            evaluate(
                sign_expr,
                {
                    **ok_ctx,
                    "needs.resolve-release-ghostty-cli-helper.outputs.hit": "false",
                    "needs.build-ghostty-cli-helper.result": "failure",
                },
            )
        )
        # R2 MISS + macOS helper skipped unexpectedly -> fail closed.
        self.assertFalse(
            evaluate(
                sign_expr,
                {
                    **ok_ctx,
                    "needs.resolve-release-ghostty-cli-helper.outputs.hit": "false",
                    "needs.build-ghostty-cli-helper.result": "skipped",
                },
            )
        )

        steps_by_name = {s["name"]: s for s in sign["steps"] if "name" in s}
        r2_dl = steps_by_name["Download universal Ghostty CLI helper from R2"]
        art_dl = steps_by_name["Download universal Ghostty CLI helper"]
        r2_pub = steps_by_name["Publish universal Ghostty CLI helper to R2"]
        self.assertIn("needs.resolve-release-ghostty-cli-helper.outputs.hit == 'true'", r2_dl["if"])
        self.assertIn("scripts/cmux-next/release_ghostty_r2.py download", r2_dl["run"])
        self.assertIn("needs.resolve-release-ghostty-cli-helper.outputs.hit != 'true'", art_dl["if"])
        self.assertIn("needs.resolve-release-ghostty-cli-helper.outputs.hit != 'true'", r2_pub["if"])
        self.assertIn("scripts/cmux-next/release_ghostty_r2.py publish", r2_pub["run"])
        self.assertTrue(r2_pub.get("continue-on-error"))


if __name__ == "__main__":
    unittest.main()
