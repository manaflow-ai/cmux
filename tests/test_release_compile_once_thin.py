#!/usr/bin/env python3
"""Tests for compile-once -> thin-3x -> parallel sign+notarize in release.yml."""
from __future__ import annotations

import hashlib
import http.server
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/release.yml"
PRESIGN_SCRIPT = ROOT / "scripts/nightly/release-presign-checkpoint.cjs"
THIN_RELEASE_SCRIPT = ROOT / "scripts/thin-universal-release-app.sh"

sys.path.insert(0, str(ROOT / ".github/scripts"))
sys.path.insert(0, str(ROOT / "tests"))
import public_release_state_machine as state_machine  # noqa: E402
import workflow_jobs  # noqa: E402

SIGNING_SECRET_PREFIXES = (
    "APPLE_",
    "ASC_API_",
    "IOS_",
    "SPARKLE_",
    "NIGHTLY_SPARKLE_",
    "CMUX_RELEASE_APP_",
    "CONTENT_SIGNING_",
)

INFO_PLIST = """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key>
  <string>com.cmuxterm.app</string>
  <key>CFBundleExecutable</key>
  <string>cmux</string>
  <key>CFBundleShortVersionString</key>
  <string>2.0.1</string>
</dict>
</plist>
"""


def parse_kv(path: Path) -> dict[str, str]:
    out: dict[str, str] = {}
    if not path.exists():
        return out
    for line in path.read_text(encoding="utf-8").splitlines():
        if "=" in line:
            k, v = line.split("=", 1)
            out[k] = v
    return out


def make_executable(path: Path, content: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(content, encoding="utf-8")
    path.chmod(0o755)


def make_fake_macho(path: Path, archs: list[str], extra: str = "") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"FAKE_MACHO:{' '.join(archs)}\n{extra}\n", encoding="utf-8")
    path.chmod(0o755)


def install_fake_macho_tools(bin_dir: Path) -> None:
    bin_dir.mkdir(parents=True, exist_ok=True)
    make_executable(
        bin_dir / "file",
        """#!/usr/bin/env python3
import sys
args = [a for a in sys.argv[1:] if not a.startswith("-")]
p = args[-1]
try:
    line = open(p, "rb").readline().decode("utf-8", "ignore").strip()
except OSError:
    print("data")
    sys.exit(0)
if line.startswith("FAKE_MACHO:"):
    archs = line.split(":", 1)[1].split()
    if len(archs) > 1:
        print(f"Mach-O universal binary with {len(archs)} architectures: " + " ".join(archs))
    else:
        print(f"Mach-O 64-bit executable {archs[0]}")
else:
    print("ASCII text")
""",
    )
    make_executable(
        bin_dir / "lipo",
        """#!/usr/bin/env python3
import os, sys

args = sys.argv[1:]
def read_archs(path):
    line = open(path, "rb").readline().decode("utf-8", "ignore").strip()
    if not line.startswith("FAKE_MACHO:"):
        sys.stderr.write(f"lipo: can't figure out architecture of {path}\\n")
        sys.exit(1)
    return line.split(":", 1)[1].split()

if args[0] == "-archs":
    print(" ".join(read_archs(args[1])))
    sys.exit(0)

path = args[0]
archs = read_archs(path)
if len(args) >= 3 and args[1] == "-verify_arch":
    want = args[2:]
    sys.exit(0 if all(w in archs for w in want) else 1)
if len(args) >= 5 and args[1] == "-thin" and args[3] == "-output":
    target = args[2]
    out = args[4]
    if len(archs) < 2 or target not in archs:
        sys.stderr.write(f"lipo: cannot thin {path} to {target}\\n")
        sys.exit(1)
    with open(path, "rb") as src:
        lines = src.read().decode("utf-8", "ignore").splitlines()
    rest = "\\n".join(lines[1:])
    with open(out, "w", encoding="utf-8") as dst:
        dst.write(f"FAKE_MACHO:{target}\\n{rest}\\n")
    os.chmod(out, 0o755)
    sys.exit(0)
sys.stderr.write(f"unsupported fake lipo args: {args}\\n")
sys.exit(2)
""",
    )
    make_executable(
        bin_dir / "plutil",
        """#!/usr/bin/env python3
import plistlib, sys
args = sys.argv[1:]
if len(args) >= 5 and args[0] == "-extract" and args[2] == "raw" and args[3] == "-o" and args[4] == "-":
    key = args[1]
    path = args[5]
    with open(path, "rb") as f:
        data = plistlib.load(f)
    if key not in data:
        sys.exit(1)
    print(data[key])
    sys.exit(0)
sys.exit(2)
""",
    )


def build_fake_universal_app(app: Path, *, include_x86_cef: bool = True, signed: bool = False) -> None:
    contents = app / "Contents"
    (contents / "MacOS").mkdir(parents=True, exist_ok=True)
    (contents / "Info.plist").write_text(INFO_PLIST, encoding="utf-8")
    make_fake_macho(contents / "MacOS/cmux", ["arm64", "x86_64"], "app-main")

    # Core frameworks
    make_fake_macho(
        contents / "Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp",
        ["arm64", "x86_64"],
        "cmux-next-app",
    )
    make_fake_macho(
        contents / "Frameworks/Sparkle.framework/Versions/B/Sparkle",
        ["arm64", "x86_64"],
        "sparkle",
    )
    cef_archs = ["arm64", "x86_64"] if include_x86_cef else ["arm64"]
    make_fake_macho(
        contents / "Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework",
        cef_archs,
        "cef",
    )
    credits = contents / "Frameworks/Chromium Embedded Framework.framework/Resources/credits.html"
    credits.parent.mkdir(parents=True, exist_ok=True)
    credits.write_text("<html><body>Chromium open source notices</body></html>", encoding="utf-8")
    make_fake_macho(contents / "Frameworks/libcmux_cef_shim.dylib", cef_archs, "cef-shim")

    # Arm64-only remote browser host (must be dropped on x86_64, kept on arm64)
    make_fake_macho(
        contents / "Helpers/cmux-remote-browser-host.app/Contents/MacOS/cmux-remote-browser-host",
        ["arm64"],
        "remote-browser-host",
    )

    # Helpers in Resources/bin
    res_bin = contents / "Resources/bin"
    make_fake_macho(res_bin / "cmux", ["arm64", "x86_64"], "wireguard-hub acpmux")
    os.symlink("cmux", res_bin / "cmux-tui")
    os.symlink("cmux", res_bin / "acpmux")
    make_fake_macho(res_bin / "ghostty", ["arm64", "x86_64"], "ghostty-helper")
    make_fake_macho(res_bin / "optchat-chief", ["arm64", "x86_64"], "chief")
    make_fake_macho(res_bin / "cmux-mobile-host", ["arm64", "x86_64"], "mobile-host")
    make_fake_macho(res_bin / "cmux-diff-sidecar", ["arm64", "x86_64"], "diff-sidecar")

    # Cross-platform SSH payloads (must be left untouched by thinning)
    ssh_dir = res_bin / "cmux-tui-ssh"
    ssh_dir.mkdir(parents=True, exist_ok=True)
    (ssh_dir / "cmux-tui-x86_64-unknown-linux-musl").write_bytes(b"ELF-linux-payload")
    make_fake_macho(ssh_dir / "cmux-tui-x86_64-apple-darwin", ["x86_64"], "ssh-x86")
    make_fake_macho(ssh_dir / "cmux-tui-arm64-apple-darwin", ["arm64"], "ssh-arm64")

    # Screen Sharing helper
    make_fake_macho(
        contents / "Library/cmux Helper.app/Contents/MacOS/cmux-screen-sharing",
        ["arm64", "x86_64"],
        "screen-sharing",
    )

    if signed:
        sig = contents / "_CodeSignature"
        sig.mkdir(parents=True, exist_ok=True)
        (sig / "CodeResources").write_text("<plist/>", encoding="utf-8")


class FakeR2Server:
    def __init__(self):
        self.objects: dict[str, bytes] = {}
        store = self.objects

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_PUT(self):
                length = int(self.headers.get("Content-Length", "0"))
                store[self.path] = self.rfile.read(length)
                self.send_response(200)
                self.end_headers()

            def do_GET(self):
                if self.path not in store:
                    self.send_response(404)
                    self.end_headers()
                    return
                body = store[self.path]
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_HEAD(self):
                if self.path not in store:
                    self.send_response(404)
                    self.end_headers()
                    return
                self.send_response(200)
                self.send_header("Content-Length", str(len(store[self.path])))
                self.end_headers()

            def log_message(self, fmt, *args):
                pass

        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()

    @property
    def endpoint(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()


class CompileOnceStateMachineTests(unittest.TestCase):
    def test_resolve_variants_sets_compile_once_for_multi_variant_modes_only(self):
        cases = [
            ("push", "", "", "", True),
            ("workflow_dispatch", "all", "", "", True),
            ("workflow_dispatch", "split", "", "", True),
            ("workflow_dispatch", "arm64", "", "", False),
            ("workflow_dispatch", "x86_64", "", "", False),
            ("workflow_dispatch", "universal", "", "", False),
            ("push", "", "partial", "arm64 x86_64", True),
            ("push", "", "partial", "x86_64", False),
        ]
        for event_name, variants, reuse_mode, missing, expected in cases:
            with self.subTest(event_name=event_name, variants=variants, reuse_mode=reuse_mode, missing=missing):
                resolved = state_machine.resolve_variant_matrix(
                    event_name=event_name,
                    input_variants=variants,
                    reuse_mode=reuse_mode,
                    missing_variants=missing,
                )
                self.assertEqual(resolved.compile_once, expected)

    def test_cli_resolve_variants_emits_compile_once_output(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out.txt"
            env = {
                **os.environ,
                "EVENT_NAME": "workflow_dispatch",
                "INPUT_VARIANTS": "all",
                "GITHUB_OUTPUT": str(out),
            }
            res = subprocess.run(
                [sys.executable, "-IB", str(ROOT / ".github/scripts/public_release_state_machine.py"), "resolve-variants"],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(parse_kv(out).get("compile_once"), "true")


class ThinUniversalReleaseAppTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="thin-release-test-"))
        self.fake_bin = self.tmp / "fake-bin"
        install_fake_macho_tools(self.fake_bin)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _run_thin(self, app: Path, arch: str) -> subprocess.CompletedProcess:
        env = {
            **os.environ,
            "PATH": f"{self.fake_bin}:{os.environ.get('PATH', '')}",
            "CMUX_LIPO_TOOL": str(self.fake_bin / "lipo"),
            "CMUX_FILE_TOOL": str(self.fake_bin / "file"),
            "CMUX_THIN_SKIP_EXTERNAL_VERIFIERS": "1",
        }
        return subprocess.run(
            ["bash", str(THIN_RELEASE_SCRIPT), str(app), arch],
            cwd=ROOT,
            env=env,
            capture_output=True,
            text=True,
        )

    def test_thins_universal_app_to_arm64_and_x86_64_cleanly(self):
        self.assertTrue(THIN_RELEASE_SCRIPT.is_file(), f"Missing {THIN_RELEASE_SCRIPT}")
        for arch in ("arm64", "x86_64"):
            with self.subTest(arch=arch):
                app = self.tmp / f"cmux-{arch}.app"
                build_fake_universal_app(app)
                res = self._run_thin(app, arch)
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

                for rel in (
                    "Contents/MacOS/cmux",
                    "Contents/Frameworks/CmuxNextApp.framework/Versions/A/CmuxNextApp",
                    "Contents/Frameworks/Sparkle.framework/Versions/B/Sparkle",
                    "Contents/Frameworks/Chromium Embedded Framework.framework/Versions/A/Chromium Embedded Framework",
                    "Contents/Frameworks/libcmux_cef_shim.dylib",
                    "Contents/Resources/bin/cmux",
                    "Contents/Resources/bin/ghostty",
                    "Contents/Resources/bin/optchat-chief",
                    "Contents/Resources/bin/cmux-mobile-host",
                    "Contents/Resources/bin/cmux-diff-sidecar",
                    "Contents/Library/cmux Helper.app/Contents/MacOS/cmux-screen-sharing",
                ):
                    got = subprocess.check_output([str(self.fake_bin / "lipo"), "-archs", str(app / rel)], text=True).strip()
                    self.assertEqual(got, arch, rel)

                # Remote browser host is arm64-only: kept for arm64, dropped for x86_64.
                rb_host = app / "Contents/Helpers/cmux-remote-browser-host.app"
                if arch == "arm64":
                    self.assertTrue(rb_host.is_dir())
                else:
                    self.assertFalse(rb_host.exists())

                # Cross-platform SSH payloads remain untouched.
                self.assertTrue((app / "Contents/Resources/bin/cmux-tui-ssh/cmux-tui-x86_64-unknown-linux-musl").is_file())
                self.assertEqual(os.readlink(app / "Contents/Resources/bin/cmux-tui"), "cmux")
                self.assertEqual(os.readlink(app / "Contents/Resources/bin/acpmux"), "cmux")

    def test_refuses_signed_app_and_missing_cef_slice(self):
        signed_app = self.tmp / "signed.app"
        build_fake_universal_app(signed_app, signed=True)
        res = self._run_thin(signed_app, "arm64")
        self.assertNotEqual(res.returncode, 0)

        no_x86_cef = self.tmp / "no-x86-cef.app"
        build_fake_universal_app(no_x86_cef, include_x86_cef=False)
        res2 = self._run_thin(no_x86_cef, "x86_64")
        self.assertNotEqual(res2.returncode, 0)


class UniversalCompiledPresignHandoffTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="presign-univ-"))
        self.fake_bin = self.tmp / "fake-bin"
        install_fake_macho_tools(self.fake_bin)
        self.r2 = FakeR2Server()
        self.key = hashlib.sha256(b"compile-once-universal-key").hexdigest()

    def tearDown(self):
        self.r2.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _base_env(
        self,
        *,
        job: str,
        variant: str,
        out: Path,
        env_file: Path,
        runner_temp: Path,
        extra: dict[str, str] | None = None,
    ) -> dict[str, str]:
        e = {
            **os.environ,
            "PATH": f"{self.fake_bin}:{os.environ.get('PATH', '')}",
            "CMUX_LIPO_TOOL": str(self.fake_bin / "lipo"),
            "CMUX_FILE_TOOL": str(self.fake_bin / "file"),
            "CMUX_PLUTIL_TOOL": str(self.fake_bin / "plutil"),
            "CMUX_THIN_SKIP_EXTERNAL_VERIFIERS": "1",
            "GITHUB_REPOSITORY": "manaflow-ai/cmux",
            "GITHUB_EVENT_NAME": "workflow_dispatch",
            "GITHUB_JOB": job,
            "GITHUB_SHA": "a" * 40,
            "GITHUB_WORKFLOW_SHA": "a" * 40,
            "GITHUB_RUN_ID": "99887766",
            "GITHUB_RUN_ATTEMPT": "1",
            "GITHUB_REF": "refs/heads/rc/v2.0.1",
            "GITHUB_WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/release.yml@refs/heads/rc/v2.0.1",
            "RUNNER_TEMP": str(runner_temp),
            "RELEASE_VARIANT": variant,
            "RELEASE_TAG": "v2.0.1",
            "CMUX_TUI_CLIENT_COMMIT": "b" * 40,
            "CMUX_TUI_CLIENT_KEY": "c" * 64,
            "PRESIGN_SDK_MAJOR": "27",
            "CHECKPOINT_KEY": self.key,
            "PRESIGN_R2_ENDPOINT": self.r2.endpoint,
            "R2_BUCKET": "cmux-binaries",
            "AWS_ACCESS_KEY_ID": "test-ak",
            "AWS_SECRET_ACCESS_KEY": "test-sk",
            "GITHUB_OUTPUT": str(out),
            "GITHUB_ENV": str(env_file),
        }
        if extra:
            e.update(extra)
        return e

    def _run_presign(self, mode: str, ws: Path, env: dict[str, str]) -> subprocess.CompletedProcess:
        return subprocess.run(
            ["node", str(PRESIGN_SCRIPT), mode],
            cwd=ws,
            env=env,
            capture_output=True,
            text=True,
        )

    def _seed_workspace(self, ws: Path) -> None:
        app = ws / "build-universal/Build/Products/Release/cmux.app"
        build_fake_universal_app(app)
        daemons = ws / "remote-daemon-assets"
        daemons.mkdir(parents=True, exist_ok=True)
        (daemons / "cmuxd-remote-manifest.json").write_text(json.dumps({"version": "2.0.1"}), encoding="utf-8")
        (daemons / "cmuxd-remote-darwin-arm64").write_bytes(b"daemon-arm64")
        os.symlink(ROOT / "scripts", ws / "scripts")

    def test_compile_once_save_probe_and_restore_all_three_variants_with_thinning(self):
        # 1. Probe miss before save
        probe_ws = self.tmp / "probe-ws"
        probe_ws.mkdir()
        probe_tmp = self.tmp / "probe-tmp"
        probe_tmp.mkdir()
        probe_out = self.tmp / "probe-miss.out"
        probe_env_file = self.tmp / "probe.env"
        res = self._run_presign(
            "probe",
            probe_ws,
            self._base_env(
                job="build-universal",
                variant="universal",
                out=probe_out,
                env_file=probe_env_file,
                runner_temp=probe_tmp,
                extra={"PRESIGN_SCOPE": "universal-compiled"},
            ),
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(parse_kv(probe_out).get("hit"), "false")

        # 2. Save from build-universal WITHOUT Sparkle or provisioning profile secrets
        save_ws = self.tmp / "save-ws"
        save_ws.mkdir()
        self._seed_workspace(save_ws)
        save_tmp = self.tmp / "save-tmp"
        save_tmp.mkdir()
        save_out = self.tmp / "save.out"
        save_env_file = self.tmp / "save.env"
        res = self._run_presign(
            "save",
            save_ws,
            self._base_env(
                job="build-universal",
                variant="universal",
                out=save_out,
                env_file=save_env_file,
                runner_temp=save_tmp,
                extra={"PRESIGN_SCOPE": "universal-compiled"},
            ),
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        save_kv = parse_kv(save_out)
        self.assertEqual(save_kv.get("saved"), "true")
        self.assertEqual(save_kv.get("backend"), "r2")
        archive_sha = save_kv.get("archive_sha256", "")
        self.assertRegex(archive_sha, r"^[a-f0-9]{64}$")

        # 3. Probe hit after save
        probe_hit_out = self.tmp / "probe-hit.out"
        res = self._run_presign(
            "probe",
            probe_ws,
            self._base_env(
                job="build-universal",
                variant="universal",
                out=probe_hit_out,
                env_file=probe_env_file,
                runner_temp=probe_tmp,
                extra={"PRESIGN_SCOPE": "universal-compiled"},
            ),
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        probe_hit_kv = parse_kv(probe_hit_out)
        self.assertEqual(probe_hit_kv.get("hit"), "true")
        self.assertEqual(probe_hit_kv.get("archive_sha256"), archive_sha)

        # 4. Restore in build-sign-notarize for all 3 variants (including arm64 & x86_64 thinning)
        for variant, expected_arch, expected_thinned in (
            ("universal", "arm64 x86_64", "none"),
            ("arm64", "arm64", "universal"),
            ("x86_64", "x86_64", "universal"),
        ):
            with self.subTest(variant=variant):
                ws = self.tmp / f"restore-{variant}"
                ws.mkdir()
                os.symlink(ROOT / "scripts", ws / "scripts")
                rtmp = self.tmp / f"restore-tmp-{variant}"
                rtmp.mkdir()
                out = self.tmp / f"restore-{variant}.out"
                ef = self.tmp / f"restore-{variant}.env"
                res = self._run_presign(
                    "restore",
                    ws,
                    self._base_env(
                        job="build-sign-notarize",
                        variant=variant,
                        out=out,
                        env_file=ef,
                        runner_temp=rtmp,
                        extra={
                            "RESUME_FROM": "auto",
                            "SPARKLE_PUBLIC_KEY": "test-sparkle-pub",
                            "APPLE_RELEASE_PROVISIONING_PROFILE_BASE64": "dGVzdC1wcm9maWxl",
                            "COMPILED_IN_THIS_RUN": "1",
                            "EXPECTED_UNIVERSAL_ARCHIVE_SHA256": archive_sha,
                        },
                    ),
                )
                self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
                kv = parse_kv(out)
                self.assertEqual(kv.get("restored"), "true")
                self.assertEqual(kv.get("needs_release_metadata"), "true")
                self.assertEqual(kv.get("thinned_from"), expected_thinned)
                app_bin = ws / "build-universal/Build/Products/Release/cmux.app/Contents/MacOS/cmux"
                got_arch = subprocess.check_output([str(self.fake_bin / "lipo"), "-archs", str(app_bin)], text=True).strip()
                self.assertEqual(got_arch, expected_arch)
                self.assertTrue((ws / "remote-daemon-assets/cmuxd-remote-manifest.json").is_file())

        # 5. RESUME_FROM=compile + COMPILED_IN_THIS_RUN=1 still restores the fresh universal build
        ws_fresh = self.tmp / "restore-fresh-compile"
        ws_fresh.mkdir()
        os.symlink(ROOT / "scripts", ws_fresh / "scripts")
        rtmp_fresh = self.tmp / "restore-tmp-fresh"
        rtmp_fresh.mkdir()
        out_fresh = self.tmp / "restore-fresh.out"
        ef_fresh = self.tmp / "restore-fresh.env"
        res = self._run_presign(
            "restore",
            ws_fresh,
            self._base_env(
                job="build-sign-notarize",
                variant="arm64",
                out=out_fresh,
                env_file=ef_fresh,
                runner_temp=rtmp_fresh,
                extra={
                    "RESUME_FROM": "compile",
                    "COMPILED_IN_THIS_RUN": "1",
                    "EXPECTED_UNIVERSAL_ARCHIVE_SHA256": archive_sha,
                },
            ),
        )
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
        self.assertEqual(parse_kv(out_fresh).get("restored"), "true")

        # 6. Wrong EXPECTED_UNIVERSAL_ARCHIVE_SHA256 fails closed!
        for resume in ("auto", "compile", "sign"):
            with self.subTest(resume=resume):
                ws_bad = self.tmp / f"restore-bad-sha-{resume}"
                ws_bad.mkdir()
                os.symlink(ROOT / "scripts", ws_bad / "scripts")
                rtmp_bad = self.tmp / f"restore-tmp-bad-{resume}"
                rtmp_bad.mkdir()
                out_bad = self.tmp / f"restore-bad-{resume}.out"
                ef_bad = self.tmp / f"restore-bad-{resume}.env"
                res = self._run_presign(
                    "restore",
                    ws_bad,
                    self._base_env(
                        job="build-sign-notarize",
                        variant="x86_64",
                        out=out_bad,
                        env_file=ef_bad,
                        runner_temp=rtmp_bad,
                        extra={
                            "RESUME_FROM": resume,
                            "COMPILED_IN_THIS_RUN": "1",
                            "EXPECTED_UNIVERSAL_ARCHIVE_SHA256": "0" * 64,
                        },
                    ),
                )
                self.assertNotEqual(res.returncode, 0)


class ReleaseWorkflowCompileOnceStructureTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        cls.jobs = cls.doc["jobs"]

    def test_compile_universal_job_exists_and_holds_zero_signing_secrets(self):
        self.assertIn("build-universal", self.jobs)
        job = self.jobs["build-universal"]
        self.assertEqual((workflow_jobs.environment_spec(job) or {}).get("name"), "release")

        # Must hold ZERO signing secrets (APPLE_*, ASC_API_*, SPARKLE_*, CMUX_RELEASE_APP_*, etc.).
        secrets = workflow_jobs.secret_names(job)
        leaked = sorted(s for s in secrets if any(s.startswith(p) for p in SIGNING_SECRET_PREFIXES))
        self.assertEqual(leaked, [], f"build-universal must hold zero signing secrets, found: {leaked}")

        # Must gate on compile_once == true, resume_from != sign, and tag_route == build on push.
        job_if = str(job.get("if", ""))
        self.assertIn("needs.resolve-variants.outputs.compile_once == 'true'", job_if)
        self.assertIn("inputs.resume_from != 'sign'", job_if)
        self.assertIn("needs.pick-sign-runner.outputs.tag_route == 'build'", job_if)

        # Must prefer warm owned Mac pool on attempt 1 and use APFS-cloned DerivedData slot.
        runs_on = str(job.get("runs-on", ""))
        self.assertIn("vars.CI_NIGHTLY_ONLY_RUNNER", runs_on)
        self.assertNotIn("pick-sign-runner.outputs.owned", runs_on)

        steps_by_name = {s.get("name"): s for s in job["steps"] if isinstance(s, dict)}
        self.assertIn("Select Xcode", steps_by_name)
        self.assertIn("Build app (Release)", steps_by_name)
        self.assertIn("CMUX_DERIVED_DATA_SLOT", steps_by_name["Build app (Release)"]["run"])
        self.assertIn("Save pre-sign unsigned universal release checkpoint", steps_by_name)
        self.assertIn("Upload dSYMs to Sentry", steps_by_name)
        # build-universal runs in the release environment and must execute zero bundle binaries.
        all_runs = "\n".join(str(s.get("run", "")) for s in job["steps"] if isinstance(s, dict))
        self.assertNotIn("install-cmux-tui-client.sh", all_runs)
        self.assertIn("--static-only", steps_by_name["Verify binary architectures"]["run"])

    def test_build_sign_notarize_and_blacksmith_twin_consume_compile_universal(self):
        for job_name in ("build-sign-notarize", "build-sign-notarize-blacksmith"):
            job = self.jobs[job_name]
            self.assertIn("build-universal", job["needs"], job_name)

        sign_job = self.jobs["build-sign-notarize"]
        sign_if = str(sign_job.get("if", ""))
        self.assertIn("needs.build-universal.result == 'success'", sign_if)
        self.assertIn("needs.build-universal.result == 'skipped'", sign_if)

        steps = {s.get("name"): s for s in sign_job["steps"] if isinstance(s, dict)}
        restore = steps["Restore pre-sign unsigned release checkpoint"]
        self.assertIn("COMPILED_IN_THIS_RUN", restore["env"])
        self.assertIn("EXPECTED_UNIVERSAL_ARCHIVE_SHA256", restore["env"])
        self.assertIn("needs.build-universal.outputs.ready == 'true'", restore["if"])

        # Arch-matched cmux-tui installation, Sparkle key injection & provisioning profile embedding must run when needs_release_metadata == true
        for meta_step in (
            "Install universal Ghostty CLI helper",
            "Inject Sparkle keys into Info.plist",
            "Embed release provisioning profile",
        ):
            self.assertIn(
                "steps.presign-checkpoint.outputs.needs_release_metadata == 'true'",
                steps[meta_step]["if"],
                meta_step,
            )

        # The publisher checks these receipts on the signing job, not the producer.
        for receipt_step in ("Verify binary architectures", "Attest SSH daemon release assets"):
            condition = steps[receipt_step]["if"]
            self.assertNotIn("steps.presign-checkpoint.outputs.restored", condition)
            self.assertIn("steps.checkpoint.outputs.restored != 'true'", condition)
            self.assertIn("steps.guard_release_assets.outputs.skip_all != 'true'", condition)

        # Fast non-submodule checkout when build-universal produced the bundle
        checkout = steps["Checkout"]
        self.assertIn("needs.build-universal.outputs.ready == 'true'", str(checkout["with"]["submodules"]))


if __name__ == "__main__":
    unittest.main()
