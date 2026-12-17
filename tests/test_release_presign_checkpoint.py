#!/usr/bin/env python3
"""Deterministic unit tests for pre-sign unsigned .app checkpoints in release.yml."""
from __future__ import annotations

import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/nightly/release-presign-checkpoint.cjs"
WORKFLOW = ROOT / ".github/workflows/release.yml"
RUN_ID = "49745019304"
SHA = "2b7e151628aed2a6abf7158809cf4f3c11223344"
TUI_COMMIT = "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b"
TUI_KEY = "deadbeefcafebabe1234567890abcdef"
SPARKLE_KEY = "SparklePublicKeyFixtureBase64=="
PROFILE_B64 = "UHJvdmlzaW9uaW5nUHJvZmlsZUZpeHR1cmU="


def parse_kv(path: Path) -> dict[str, str]:
    if not path.exists():
        return {}
    out: dict[str, str] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
    return out


class _MockR2Server:
    """In-memory local HTTP server emulating R2 PUT/GET for SigV4 round-trip tests."""

    def __init__(self):
        self.objects: dict[str, bytes] = {}
        self.put_order: list[str] = []
        self.auth_headers: list[str] = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt, *args):
                return

            def do_PUT(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length)
                outer.objects[self.path] = body
                outer.put_order.append(self.path)
                outer.auth_headers.append(self.headers.get("Authorization", ""))
                self.send_response(200)
                self.end_headers()

            def do_GET(self):
                outer.auth_headers.append(self.headers.get("Authorization", ""))
                data = outer.objects.get(self.path)
                if data is None:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    @property
    def url(self) -> str:
        host, port = self.server.server_address
        return f"http://{host}:{port}"

    def close(self) -> None:
        self.server.shutdown()
        self.server.server_close()


class ReleasePresignCheckpointTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        cls.doc = doc
        cls.job = doc["jobs"]["build-sign-notarize"]
        cls.steps = {s.get("name"): s for s in cls.job["steps"]}

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.mock = self.root / "native.cjs"
        self.mock.write_text(
            'const fs = require("node:fs");\n'
            'const path = require("node:path");\n'
            'const cp = require("node:child_process");\n'
            'if (process.env.EXDEV_TEMP_ROOT) {\n'
            '  const tempRoot = path.resolve(process.env.EXDEV_TEMP_ROOT) + path.sep;\n'
            '  const origRename = fs.renameSync.bind(fs);\n'
            '  fs.renameSync = (src, dst) => {\n'
            '    const s = path.resolve(String(src));\n'
            '    const d = path.resolve(String(dst));\n'
            '    if (s.startsWith(tempRoot) !== d.startsWith(tempRoot)) {\n'
            '      const err = new Error("EXDEV: cross-device link not permitted");\n'
            '      err.code = "EXDEV";\n'
            '      throw err;\n'
            '    }\n'
            '    return origRename(src, dst);\n'
            '  };\n'
            '}\n'
            'const origExec = cp.execFileSync.bind(cp);\n'
            'cp.execFileSync = (exe, args, options = {}) => {\n'
            '  const env = (options && options.env) || process.env;\n'
            '  for (const secret of ["CHECKPOINT_KEY", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "APPLE_RELEASE_PROVISIONING_PROFILE_BASE64"]) {\n'
            '    if (env[secret]) throw new Error(secret + " leaked into child env");\n'
            '  }\n'
            '  if (exe === "git" && args[0] === "hash-object") return process.env.WORKFLOW_BLOB || "workflow-blob";\n'
            '  if (exe === "git" && args[0] === "rev-parse") return args[1] === "HEAD" ? process.env.FIXTURE_SHA : "workflow-blob";\n'
            '  if (exe === "xcrun" && args[0] === "xcodebuild") return process.env.XCODE_BUILD || "Xcode 27.2 Build 18C1";\n'
            '  if (["go", "rustc", "cargo", "bun"].includes(exe)) return exe + "-fixture";\n'
            '  if (exe === "xcrun") return (process.env.SDK_VERSION_OVERRIDE || "26.2") + "\\n";\n'
            '  if (exe === "plutil") {\n'
            '    const key = args[1];\n'
            '    if (key === "CFBundleIdentifier") return (process.env.BUNDLE_ID_OVERRIDE || "com.cmuxterm.app") + "\\n";\n'
            '    if (key === "CFBundleExecutable") return "cmux\\n";\n'
            '  }\n'
            '  if (exe.endsWith("lipo")) return (process.env.LIPO_ARCHS_OVERRIDE || "arm64") + "\\n";\n'
            '  return origExec(exe, args, options);\n'
            '};\n',
            encoding="utf-8",
        )

    def _make_unsigned_workspace(self, workspace: Path, variant: str, *, include_codesig: bool = False) -> None:
        app = workspace / "build-universal/Build/Products/Release/cmux.app"
        (app / "Contents/MacOS").mkdir(parents=True)
        (app / "Contents/Resources/bin").mkdir(parents=True)
        (app / "Contents/Frameworks/cmux Helper.app/Contents").mkdir(parents=True)
        (app / "Contents/Info.plist").write_text("<plist>cmux-" + variant + "</plist>", encoding="utf-8")
        (app / "Contents/MacOS/cmux").write_bytes(b"mach-o-fixture-" + variant.encode())
        (app / "Contents/MacOS/cmux").chmod(0o755)
        (app / "Contents/Resources/bin/cmux").write_bytes(b"cli-fixture")
        (app / "Contents/Resources/bin/cmux").chmod(0o755)
        (app / "Contents/Resources/bin/cmux-tui").symlink_to("cmux")
        (app / "Contents/Frameworks/cmux Helper.app/Contents/Info.plist").write_text("<plist>helper</plist>", encoding="utf-8")
        (app / "Contents/embedded.provisionprofile").write_bytes(b"profile-bytes")
        if include_codesig:
            (app / "Contents/_CodeSignature").mkdir()
            (app / "Contents/_CodeSignature/CodeResources").write_text("<plist/>", encoding="utf-8")
        daemons = workspace / "remote-daemon-assets"
        daemons.mkdir(parents=True)
        (daemons / "cmuxd-remote-manifest.json").write_text(f'{{"variant":"{variant}"}}', encoding="utf-8")
        (daemons / "cmuxd-remote-linux-amd64").write_bytes(b"remote-daemon-fixture")

    def _base_env(self, variant: str, lipo_archs: str, runner_temp: Path, store_dir: Path | None = None) -> dict[str, str]:
        env = dict(
            os.environ,
            GITHUB_REPOSITORY="manaflow-ai/cmux",
            GITHUB_EVENT_NAME="workflow_dispatch",
            GITHUB_REF="refs/heads/rc/v2.0.1",
            GITHUB_WORKFLOW_REF="manaflow-ai/cmux/.github/workflows/release.yml@refs/heads/rc/v2.0.1",
            GITHUB_JOB="build-sign-notarize",
            GITHUB_RUN_ID=RUN_ID,
            GITHUB_RUN_ATTEMPT="1",
            GITHUB_SHA=SHA,
            GITHUB_WORKFLOW_SHA=SHA,
            RELEASE_VARIANT=variant,
            RELEASE_TAG="v2.0.1",
            CMUX_TUI_CLIENT_COMMIT=TUI_COMMIT,
            CMUX_TUI_CLIENT_KEY=TUI_KEY,
            SPARKLE_PUBLIC_KEY=SPARKLE_KEY,
            APPLE_RELEASE_PROVISIONING_PROFILE_BASE64=PROFILE_B64,
            CHECKPOINT_KEY=hashlib.sha256(f"presign-key-{variant}".encode()).hexdigest(),
            LIPO_ARCHS_OVERRIDE=lipo_archs,
            RUNNER_TEMP=str(runner_temp),
            NODE_OPTIONS="--require=" + str(self.mock),
        )
        if store_dir is not None:
            env["PRESIGN_STORE_DIR"] = str(store_dir)
        for k in ("R2_ENDPOINT", "PRESIGN_R2_ENDPOINT", "AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "RESUME_FROM", "CMUX_TUI_ARM64_ONLY"):
            env.pop(k, None)
        return env

    def _run(self, mode: str, cwd: Path, env: dict[str, str]) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["node", str(SCRIPT), mode],
            cwd=cwd,
            env=env,
            capture_output=True,
            text=True,
            timeout=20,
        )

    def test_round_trip_all_variants_including_exdev_and_symlink_derived_data(self):
        for variant, archs, exdev, arm64_only in [
            ("arm64", "arm64", False, False),
            ("x86_64", "x86_64", True, False),
            ("universal", "x86_64 arm64", True, True),
        ]:
            with self.subTest(variant=variant):
                case = Path(tempfile.mkdtemp(prefix=f"presign-{variant}-", dir=self.root))
                src_ws = case / "save-ws"
                dst_ws = case / "restore-ws"
                store = case / "store"
                src_tmp = case / "save-tmp"
                dst_tmp = case / "restore-tmp"
                for d in (src_ws, dst_ws, store, src_tmp, dst_tmp):
                    d.mkdir()
                self._make_unsigned_workspace(src_ws, variant)

                # Pre-populate a stale DerivedData symlink at build-universal in restore workspace
                # to ensure restore replaces it with a real directory for prepare-release-app-modes.py.
                stale_slot = case / "stale-slot"
                stale_slot.mkdir()
                (dst_ws / "build-universal").symlink_to(stale_slot)

                save_out = case / "save.out"
                save_env = self._base_env(variant, archs, src_tmp, store)
                save_env["GITHUB_OUTPUT"] = str(save_out)
                if arm64_only:
                    save_env["CMUX_TUI_ARM64_ONLY"] = "1"
                save = self._run("save", src_ws, save_env)
                self.assertEqual(save.returncode, 0, save.stderr)
                saved_kv = parse_kv(save_out)
                self.assertEqual(saved_kv["saved"], "true")
                self.assertEqual(saved_kv["backend"], "local")
                self.assertRegex(saved_kv["input_digest"], r"^[0-9a-f]{64}$")
                self.assertRegex(saved_kv["archive_sha256"], r"^[0-9a-f]{64}$")

                # Verify ciphertext contains no plaintext bundle bytes.
                for cipher_file in store.rglob("*.bin"):
                    raw = cipher_file.read_bytes()
                    self.assertNotIn(b"mach-o-fixture-", raw)
                    self.assertNotIn(b"profile-bytes", raw)

                restore_out = case / "restore.out"
                restore_env_file = case / "restore.env"
                restore_env = self._base_env(variant, archs, dst_tmp, store)
                restore_env["GITHUB_OUTPUT"] = str(restore_out)
                restore_env["GITHUB_ENV"] = str(restore_env_file)
                restore_env["GITHUB_RUN_ID"] = "49745099999"  # cross-run resume on same SHA!
                restore_env["RESUME_FROM"] = "sign"
                if exdev:
                    restore_env["EXDEV_TEMP_ROOT"] = str(dst_tmp)
                res = self._run("restore", dst_ws, restore_env)
                self.assertEqual(res.returncode, 0, res.stderr)
                restored_kv = parse_kv(restore_out)
                self.assertEqual(restored_kv["restored"], "true")
                self.assertEqual(restored_kv["input_digest"], saved_kv["input_digest"])
                self.assertEqual(restored_kv["archive_sha256"], saved_kv["archive_sha256"])

                restored_app = dst_ws / "build-universal/Build/Products/Release/cmux.app"
                self.assertFalse((dst_ws / "build-universal").is_symlink())
                self.assertEqual(restored_app.resolve(strict=True), restored_app.absolute())
                self.assertFalse((restored_app / "Contents/_CodeSignature").exists())
                self.assertEqual(
                    (restored_app / "Contents/MacOS/cmux").read_bytes(),
                    b"mach-o-fixture-" + variant.encode(),
                )
                self.assertEqual(os.readlink(restored_app / "Contents/Resources/bin/cmux-tui"), "cmux")
                self.assertEqual(
                    (dst_ws / "remote-daemon-assets/cmuxd-remote-linux-amd64").read_bytes(),
                    b"remote-daemon-fixture",
                )
                if arm64_only:
                    self.assertEqual(restore_env_file.read_text(encoding="utf-8"), "CMUX_TUI_ARM64_ONLY=1\n")
                else:
                    self.assertFalse(restore_env_file.exists())

    def test_r2_sigv4_round_trip_and_cache_miss_behavior(self):
        r2 = _MockR2Server()
        self.addCleanup(r2.close)
        case = Path(tempfile.mkdtemp(prefix="presign-r2-", dir=self.root))
        src_ws = case / "save-ws"
        dst_ws = case / "restore-ws"
        tmp_dir = case / "tmp"
        for d in (src_ws, dst_ws, tmp_dir):
            d.mkdir()
        self._make_unsigned_workspace(src_ws, "arm64")

        def r2_env(out_file: Path, resume_from: str = "auto") -> dict[str, str]:
            env = self._base_env("arm64", "arm64", tmp_dir)
            env.update({
                "PRESIGN_R2_ENDPOINT": r2.url,
                "R2_BUCKET": "cmux-binaries",
                "AWS_ACCESS_KEY_ID": "test-access-key",
                "AWS_SECRET_ACCESS_KEY": "test-secret-key",
                "GITHUB_OUTPUT": str(out_file),
                "RESUME_FROM": resume_from,
            })
            return env

        # 1. Cache miss in auto mode -> exit 0, restored=false, reason=miss (compile normally).
        miss_auto_out = case / "miss-auto.out"
        miss_auto = self._run("restore", dst_ws, r2_env(miss_auto_out, "auto"))
        self.assertEqual(miss_auto.returncode, 0, miss_auto.stderr)
        self.assertEqual(parse_kv(miss_auto_out)["restored"], "false")
        self.assertEqual(parse_kv(miss_auto_out)["reason"], "miss")

        # 2. Cache miss in resume_from=sign mode -> fails closed (exit != 0).
        miss_sign_out = case / "miss-sign.out"
        miss_sign = self._run("restore", dst_ws, r2_env(miss_sign_out, "sign"))
        self.assertNotEqual(miss_sign.returncode, 0)
        self.assertIn("refusing to compile", miss_sign.stderr)

        # 3. Save to R2: uploads bundle.bin BEFORE index.bin with AWS4-HMAC-SHA256.
        save_out = case / "save.out"
        save = self._run("save", src_ws, r2_env(save_out))
        self.assertEqual(save.returncode, 0, save.stderr)
        self.assertEqual(parse_kv(save_out)["backend"], "r2")
        self.assertEqual(len(r2.put_order), 2)
        self.assertTrue(r2.put_order[0].endswith("/bundle.bin"))
        self.assertTrue(r2.put_order[1].endswith("/index.bin"))
        self.assertTrue(all(h.startswith("AWS4-HMAC-SHA256 ") for h in r2.auth_headers))

        # 4. resume_from=compile forces fresh compile even on a warm R2 hit.
        force_out = case / "force.out"
        forced = self._run("restore", dst_ws, r2_env(force_out, "compile"))
        self.assertEqual(forced.returncode, 0, forced.stderr)
        self.assertEqual(parse_kv(force_out)["restored"], "false")
        self.assertEqual(parse_kv(force_out)["reason"], "forced_compile")
        self.assertFalse((dst_ws / "build-universal").exists())

        # 5. Automatic hit in auto mode restores from R2 and skips compile!
        hit_out = case / "hit.out"
        hit = self._run("restore", dst_ws, r2_env(hit_out, "auto"))
        self.assertEqual(hit.returncode, 0, hit.stderr)
        hit_kv = parse_kv(hit_out)
        self.assertEqual(hit_kv["restored"], "true")
        self.assertEqual(hit_kv["source"], "r2")
        self.assertTrue((dst_ws / "build-universal/Build/Products/Release/cmux.app").is_dir())

    def test_corrupt_archive_and_tampering_rejected(self):
        for tamper_kind in ("bundle_bitflip", "index_bitflip", "truncated_bundle", "wrong_key", "lipo_mismatch"):
            with self.subTest(tamper_kind=tamper_kind):
                case = Path(tempfile.mkdtemp(prefix=f"presign-bad-{tamper_kind}-", dir=self.root))
                src_ws = case / "save-ws"
                dst_ws_sign = case / "restore-sign-ws"
                dst_ws_auto = case / "restore-auto-ws"
                store = case / "store"
                tmp_dir = case / "tmp"
                for d in (src_ws, dst_ws_sign, dst_ws_auto, store, tmp_dir):
                    d.mkdir()
                self._make_unsigned_workspace(src_ws, "x86_64")

                save_env = self._base_env("x86_64", "x86_64", tmp_dir, store)
                save_out = case / "save.out"
                save_env["GITHUB_OUTPUT"] = str(save_out)
                self.assertEqual(self._run("save", src_ws, save_env).returncode, 0)
                digest = parse_kv(save_out)["input_digest"]
                entry_dir = store / SHA / "x86_64" / digest

                if tamper_kind == "bundle_bitflip":
                    p = entry_dir / "bundle.bin"
                    raw = p.read_bytes()
                    p.write_bytes(raw[:-1] + bytes([raw[-1] ^ 0xFF]))
                elif tamper_kind == "index_bitflip":
                    p = entry_dir / "index.bin"
                    raw = p.read_bytes()
                    p.write_bytes(raw[:-1] + bytes([raw[-1] ^ 0xFF]))
                elif tamper_kind == "truncated_bundle":
                    (entry_dir / "bundle.bin").write_bytes(b"short")

                restore_env = self._base_env("x86_64", "x86_64", tmp_dir, store)
                if tamper_kind == "wrong_key":
                    restore_env["CHECKPOINT_KEY"] = "f" * 64
                elif tamper_kind == "lipo_mismatch":
                    restore_env["LIPO_ARCHS_OVERRIDE"] = "arm64"

                # resume_from=sign must fail closed and leave workspace untouched.
                env_sign = dict(restore_env, RESUME_FROM="sign", GITHUB_OUTPUT=str(case / "sign.out"))
                res_sign = self._run("restore", dst_ws_sign, env_sign)
                self.assertNotEqual(res_sign.returncode, 0)
                self.assertFalse((dst_ws_sign / "build-universal").exists())
                self.assertFalse((dst_ws_sign / "remote-daemon-assets").exists())

                # resume_from=auto must reject corrupt archive, emit restored=false/reason=invalid,
                # leave workspace untouched, and exit 0 so compile runs normally.
                auto_out = case / "auto.out"
                env_auto = dict(restore_env, RESUME_FROM="auto", GITHUB_OUTPUT=str(auto_out))
                res_auto = self._run("restore", dst_ws_auto, env_auto)
                self.assertEqual(res_auto.returncode, 0, res_auto.stderr)
                self.assertEqual(parse_kv(auto_out)["restored"], "false")
                self.assertEqual(parse_kv(auto_out)["reason"], "invalid")
                self.assertFalse((dst_ws_auto / "build-universal").exists())
                self.assertFalse((dst_ws_auto / "remote-daemon-assets").exists())

    def test_identity_changes_cause_clean_cache_miss(self):
        case = Path(tempfile.mkdtemp(prefix="presign-ident-", dir=self.root))
        src_ws = case / "save-ws"
        store = case / "store"
        tmp_dir = case / "tmp"
        for d in (src_ws, store, tmp_dir):
            d.mkdir()
        self._make_unsigned_workspace(src_ws, "arm64")

        save_env = self._base_env("arm64", "arm64", tmp_dir, store)
        self.assertEqual(self._run("save", src_ws, save_env).returncode, 0)

        for label, overrides in [
            ("other_sha", {"GITHUB_SHA": "a" * 40, "GITHUB_WORKFLOW_SHA": "a" * 40}),
            ("other_variant", {"RELEASE_VARIANT": "x86_64", "LIPO_ARCHS_OVERRIDE": "x86_64"}),
            ("other_tag", {"RELEASE_TAG": "v2.0.2"}),
            ("other_tui_commit", {"CMUX_TUI_CLIENT_COMMIT": "1" * 40}),
            ("other_sparkle_key", {"SPARKLE_PUBLIC_KEY": "OtherSparkleKey=="}),
            ("other_profile", {"APPLE_RELEASE_PROVISIONING_PROFILE_BASE64": "T3RoZXJQcm9maWxl"}),
            ("other_sdk", {"SDK_VERSION_OVERRIDE": "27.0"}),
        ]:
            with self.subTest(label=label):
                ws = case / f"ws-{label}"
                ws.mkdir()
                out = case / f"{label}.out"
                env = self._base_env("arm64", "arm64", tmp_dir, store)
                env.update(overrides)
                env["GITHUB_OUTPUT"] = str(out)
                res = self._run("restore", ws, env)
                self.assertEqual(res.returncode, 0, res.stderr)
                self.assertEqual(parse_kv(out)["restored"], "false")
                self.assertEqual(parse_kv(out)["reason"], "miss")
                self.assertFalse((ws / "build-universal").exists())

    def test_refuses_saving_already_signed_app_and_missing_key_behavior(self):
        case = Path(tempfile.mkdtemp(prefix="presign-signed-", dir=self.root))
        ws = case / "ws"
        store = case / "store"
        tmp_dir = case / "tmp"
        for d in (ws, store, tmp_dir):
            d.mkdir()
        self._make_unsigned_workspace(ws, "arm64", include_codesig=True)
        env = self._base_env("arm64", "arm64", tmp_dir, store)
        res = self._run("save", ws, env)
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("_CodeSignature", res.stderr)

        # Missing key: no-op in save & auto, fail closed in resume_from=sign.
        nokey_out = case / "nokey.out"
        nokey_env = dict(env, CHECKPOINT_KEY="", GITHUB_OUTPUT=str(nokey_out))
        self.assertEqual(self._run("save", ws, nokey_env).returncode, 0)
        self.assertEqual(self._run("restore", ws, dict(nokey_env, RESUME_FROM="auto")).returncode, 0)
        self.assertEqual(parse_kv(nokey_out)["restored"], "false")
        self.assertNotEqual(self._run("restore", ws, dict(nokey_env, RESUME_FROM="sign")).returncode, 0)

    def test_compiled_checkpoint_retries_install_from_pristine_app(self):
        for variant, archs in (("arm64", "arm64"), ("x86_64", "x86_64"), ("universal", "arm64 x86_64")):
            with self.subTest(variant=variant):
                case = self.root / variant
                first, retry = case / "first", case / "retry"
                for d in (first, retry, case / "runner1", case / "runner2"):
                    d.mkdir(parents=True)
                (case / "temp-link").symlink_to(case / "runner2")
                env = dict(self._base_env(variant, archs, case / "runner1"),
                           NIGHTLY_COMPILE_ARCHS=archs, FIXTURE_SHA=SHA, PREPARE_SHA=SHA,
                           CI_INFRA_REF="3" * 40, GITHUB_OUTPUT=str(case / "save"))
                self._make_unsigned_workspace(first, variant)
                contents = Path("build-universal/Build/Products/Release/cmux.app/Contents")
                for entry in ("Resources/bin/cmux", "Resources/bin/cmux-tui", "embedded.provisionprofile"):
                    (first / contents / entry).unlink()
                (first / contents / "Frameworks/current").symlink_to("cmux Helper.app")
                save = self._run("save-compiled", first, env)
                self.assertEqual(save.returncode, 0, save.stderr)
                self.assertEqual(parse_kv(case / "save")["backend"], "artifact")

                # An installer writes one helper, then fails before it installs the TUI.
                install = 'set -eu; test ! -e ghostty; echo helper >ghostty; test "$1" = retry; echo client >cmux'

                def install_helpers(workspace, attempt):
                    return subprocess.run(["bash", "-c", install, "install", attempt],
                                          cwd=workspace / contents / "Resources/bin").returncode

                self.assertEqual(install_helpers(first, "first"), 1)
                self.assertTrue((first / contents / "Resources/bin/ghostty").exists())
                artifact = case / "runner1" / f"release-compiled-{RUN_ID}-{variant}-1"
                dest = case / "runner2" / f"release-compiled-{RUN_ID}-{variant}-2"
                shutil.copytree(artifact, dest)
                retry_env = dict(env, RUNNER_TEMP=str(case / "temp-link"), GITHUB_RUN_ATTEMPT="2",
                                 GITHUB_OUTPUT=str(case / "restore"))
                result = self._run("restore-compiled", retry, retry_env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(parse_kv(case / "restore").get("restored"), "true", result.stderr)
                self.assertEqual((retry / contents / "MacOS/cmux").read_bytes(),
                                 (first / contents / "MacOS/cmux").read_bytes())
                self.assertTrue((retry / "remote-daemon-assets/cmuxd-remote-manifest.json").is_file())
                self.assertTrue((retry / contents / "Frameworks/current").is_symlink())
                self.assertEqual(install_helpers(retry, "retry"), 0)
                self.assertEqual((retry / contents / "Resources/bin/cmux").read_text(), "client\n")

                if variant != "arm64":
                    continue
                # Even an artifact copied into the expected directory must authenticate.
                bad = case / "bad"
                bad.mkdir()
                shutil.copytree(artifact, case / "runner2/release-presign-ckpt-arm64-2")
                wrong_stage = self._run("restore", bad, dict(retry_env, RESUME_FROM="sign"))
                self.assertNotEqual(wrong_stage.returncode, 0)
                self.assertEqual(list(bad.iterdir()), [])
                for change in ({"XCODE_BUILD": "Xcode 27.2 Build 18C2"}, {"SDK_VERSION_OVERRIDE": "26.3"},
                               {"CI_INFRA_REF": "4" * 40}, {"FIXTURE_SHA": "b" * 40},
                               {"WORKFLOW_BLOB": "modified"}, {"GITHUB_JOB": "build-sign-notarize-blacksmith"},
                               {"GITHUB_WORKFLOW_SHA": "c" * 40}, {"GITHUB_RUN_ID": "98"},
                               {"GITHUB_RUN_ATTEMPT": "1"},
                               {"RELEASE_VARIANT": "x86_64", "NIGHTLY_COMPILE_ARCHS": "x86_64",
                                "LIPO_ARCHS_OVERRIDE": "x86_64"},
                               {"CMUX_TUI_CLIENT_KEY": "other"}, {"PREPARE_SHA": "f" * 40},
                               {"RESUME_FROM": "sign"}, {"RESUME_FROM": "compile"}, {}):
                    with self.subTest(change=change):
                        altered = dict(retry_env, **change)
                        target = case / "runner2" / ("release-compiled-" + altered["GITHUB_RUN_ID"] +
                                  "-" + altered["RELEASE_VARIANT"] + "-" + altered["GITHUB_RUN_ATTEMPT"])
                        if target != dest:
                            shutil.copytree(dest, target)
                        if not change:
                            (target / "bundle.bin").write_bytes(b"corrupted")
                        out = case / "bad-output"
                        out.unlink(missing_ok=True)
                        self._run("restore-compiled", bad, dict(altered, GITHUB_OUTPUT=str(out)))
                        self.assertNotEqual(parse_kv(out).get("restored"), "true")
                        self.assertEqual(list(bad.iterdir()), [])

    def test_compiled_checkpoint_does_not_bypass_install_or_release_gates(self):
        names = list(self.steps)
        sequence = ["Restore pre-sign unsigned release checkpoint",
                    "Verify pinned release toolchains and Xcode notary tools before compile",
                    "Restore compiled unsigned release checkpoint", "Install universal Ghostty CLI helper",
                    "Build app (Release)",
                    "Build and embed verified SSH daemon assets", "Save compiled unsigned release checkpoint",
                    "Bundle verified release helpers", "Verify binary architectures",
                    "Strip release binaries", "Retain compiled release checkpoint on failure",
                    "Save pre-sign unsigned release checkpoint", "Codesign app", "Notarize app"]
        self.assertEqual([n for n in names if n in sequence], sequence)
        retain = self.steps["Retain compiled release checkpoint on failure"]
        download = self.steps["Download compiled unsigned release checkpoint"]
        self.assertEqual(retain["with"]["name"], download["with"]["name"])
        self.assertEqual(retain["with"]["path"], download["with"]["path"])
        self.assertIn("failure()", retain["if"])
        self.assertIn("github.run_attempt > 1", download["if"])
        self.assertIn("steps.presign-checkpoint.outputs.restored != 'true'", download["if"])
        self.assertIn("steps.checkpoint.outputs.restored != 'true'", download["if"])
        for name in ("Build app (Release)", "Build and embed verified SSH daemon assets",
                     "Bundle the OptChat Chief, the iPhone host and the Screen Sharing helper",
                     "Start the OptChat Chief, iPhone host and Screen Sharing helper builds"):
            self.assertIn("steps.compiled-checkpoint.outputs.restored != 'true'", self.steps[name]["if"])
        for name in ("Attest SSH daemon release assets", "Install universal Ghostty CLI helper",
                     "Bundle verified release helpers", "Thin release app",
                     "Verify binary architectures", "Embed release provisioning profile",
                     "Strip release binaries", "Codesign app", "Notarize app", "Gate distribution with syspolicy_check"):
            self.assertNotIn("compiled-checkpoint", self.steps[name].get("if", ""))

    def test_release_workflow_presign_checkpoint_ordering_and_skip_contract(self):
        on_block = self.doc.get("on") or self.doc[True]
        inputs = on_block["workflow_dispatch"]["inputs"]
        self.assertIn("resume_from", inputs)
        self.assertEqual(inputs["resume_from"]["default"], "auto")
        self.assertEqual(inputs["resume_from"]["options"], ["auto", "sign", "compile"])

        names = [s.get("name") for s in self.job["steps"]]
        ordered = [
            "Set up Node",
            "Download the encrypted release checkpoint",
            "Authenticate the notarized release checkpoint",
            "Derive Sparkle public key from private key",
            "Download pre-sign unsigned release checkpoint artifact",
            "Restore pre-sign unsigned release checkpoint",
            "Install build deps (release packaging)",
            "Build app (Release)",
            "Embed release provisioning profile",
            "Strip release binaries",
            "Save pre-sign unsigned release checkpoint",
            "Retain pre-sign unsigned release checkpoint artifact",
            "Prepare public app permissions",
            "Import signing cert",
            "Codesign app",
            "Notarize app",
            "Seal the notarized release checkpoint",
            "Gate distribution with syspolicy_check",
            "Generate Sparkle appcast",
            "Verify shipped libintl has its source",
            "Upload signed variant bundle",
        ]
        self.assertEqual([names.index(n) for n in ordered], sorted(names.index(n) for n in ordered))

        # Compile/bundling steps must skip on pre-sign restore.
        for compile_step in (
            "Setup Bun",
            "Install build deps",
            "Set up Go for bundled daemons",
            "Install Zig for the in-tree acpmux",
            "Build in-tree acpmux for the app bundle",
            "Download pre-built GhosttyKit.xcframework",
            "Fetch the Chromium engine",
            "Provide the cmux-next web bundles",
            "Build app (Release)",
            "Bundle the OptChat Chief, the iPhone host and the Screen Sharing helper",
            "Build and embed verified SSH daemon assets",
            "Install universal Ghostty CLI helper",
            "Verify binary architectures",
            "Inject Sparkle keys into Info.plist",
            "Embed release provisioning profile",
            "Strip release binaries",
        ):
            self.assertIn(
                "steps.presign-checkpoint.outputs.restored != 'true'",
                self.steps[compile_step]["if"],
                compile_step,
            )

        # Packaging, signing, notarization, and release verification steps must STILL run on pre-sign restore.
        for post_restore_step in (
            "Derive Sparkle public key from private key",
            "Install build deps (release packaging)",
            "Prepare public app permissions",
            "Import signing cert",
            "Codesign app",
            "Verify bundled Mach-O load commands",
            "Verify version surfaces",
            "Verify signed app SSH daemon contract",
            "Verify signed diff sidecar runtime contract",
            "Import signing cert for notarization",
            "Notarize app",
            "Gate distribution with syspolicy_check",
            "Generate Sparkle appcast",
            "Verify shipped libintl has its source",
            "Upload signed variant bundle",
        ):
            self.assertNotIn(
                "presign-checkpoint",
                self.steps[post_restore_step].get("if", ""),
                post_restore_step,
            )

        # Save step runs right before Prepare public app permissions and is non-fatal.
        save_step = self.steps["Save pre-sign unsigned release checkpoint"]
        self.assertTrue(save_step.get("continue-on-error"))
        self.assertIn("steps.presign-checkpoint.outputs.restored != 'true'", save_step["if"])
        self.assertIn("steps.checkpoint.outputs.restored != 'true'", save_step["if"])

        # Blacksmith twin stays identical via YAML anchor.
        self.assertEqual(
            self.job["steps"],
            self.doc["jobs"]["build-sign-notarize-blacksmith"]["steps"],
        )


if __name__ == "__main__":
    unittest.main()
