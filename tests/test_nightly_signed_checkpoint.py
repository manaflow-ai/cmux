"""Replay the interrupted nightly-next-one signing job without Apple or a publication."""
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
RUN = "49699117993"
BUILD = RUN + "01"
SOURCE = "1f9ce5f05e78821a42f6036ee0159c8f9e996cde"
DMG = "cmux-nightly-next-macos-arm64"
BYTES = b"fixture of the signed and stapled app and final disk image"


class SigningInputs(unittest.TestCase):
    """Replay the no-checkout signer step in disposable runner directories."""

    @classmethod
    def setUpClass(cls):
        jobs = _safe_load_yaml((ROOT / ".github/workflows/nightly.yml").read_text())["jobs"]
        steps = jobs["build-sign-notarize-nightly"]["steps"]
        cls.initial = jobs["build-sign-notarize-nightly"]["env"]["CMUX_SIGNER_INPUTS_ADMITTED"]
        cls.admit = next(step["run"] for step in steps if step.get("id") == "signer-scripts")
        cls.cleanup = [step["if"] for step in steps if "signing-keychain.sh delete" in step.get("run", "")]

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()
        self.ws = root / "volume" / "cmux" / "cmux"
        self.ws.mkdir(parents=True)
        (root / "_work").symlink_to(root / "volume", target_is_directory=True)
        self.alias = root / "_work" / "cmux" / "cmux"
        self.stale = self.ws / ".stale"
        self.stale.touch()
        self.tar = root / "signing-inputs" / "inputs.tar"
        self.tar.parent.mkdir()
        (root / "script").write_text("verified")
        subprocess.run(["tar", "-cf", self.tar, "script"], cwd=root, check=True)
        self.marker = root / "env"
        self.env = dict(GITHUB_ENV=str(self.marker), PATH=os.environ["PATH"], HOME=str(root), GITHUB_WORKSPACE=str(self.alias),
                        RUNNER_TEMP=str(root), DOWNLOADED="success",
                        WANT_SHA256=hashlib.sha256(self.tar.read_bytes()).hexdigest())

    def run_step(self, **env):
        return subprocess.run(["bash", "-c", self.admit], cwd=self.ws, env=dict(self.env, **env),
                              capture_output=True, text=True, timeout=10)

    def test_volume_alias_cleans_only_workspace_and_extracts_verified_pack(self):
        outside = self.ws.parent / "keep"
        outside.touch()
        (self.ws / "link").symlink_to(outside)
        result = self.run_step()
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertEqual(self.marker.read_text(), "CMUX_SIGNER_INPUTS_ADMITTED=true\n")
        self.assertTrue(outside.exists())
        self.assertFalse(self.stale.exists())
        self.assertEqual((self.ws / "script").read_text(), "verified")

    def test_foreign_workspace_and_home_alias_leave_files_untouched(self):
        for env in (dict(GITHUB_WORKSPACE=str(self.ws.parent)),
                    dict(HOME=str(self.alias), GITHUB_WORKSPACE=str(self.ws))):
            self.assertNotEqual(self.run_step(**env).returncode, 0)
            self.assertTrue(self.stale.exists())
            self.assertFalse(self.marker.exists())

    def test_cleanup_only_runs_admitted_scripts_on_the_no_checkout_signer(self):
        self.assertEqual(self.initial, "false")
        self.assertEqual(self.cleanup, [
            "always() && (github.job == 'nightly-next-one' || env.CMUX_SIGNER_INPUTS_ADMITTED == 'true')"
        ] * 3)

    def test_no_old_scripts_or_extraction_after_failed_input_checks(self):
        for env in (dict(DOWNLOADED="failure"), dict(WANT_SHA256=""), dict(WANT_SHA256="0" * 64)):
            self.stale.touch()
            result = self.run_step(**env)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(self.stale.exists())
            self.assertFalse((self.ws / "script").exists())
            self.assertFalse(self.marker.exists())
        self.tar.unlink()
        self.assertNotEqual(self.run_step().returncode, 0)


class SignedCheckpoint(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        workflow = _safe_load_yaml((ROOT / ".github/workflows/nightly.yml").read_text())
        cls.job = workflow["jobs"]["nightly-next-one"]
        cls.steps = {s.get("name"): s for s in cls.job["steps"]}

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.first = self.root / "sign"
        self.retry = self.root / "retry"
        self.first.mkdir()
        self.retry.mkdir()
        self.release = DMG + ".dmg"
        self.immutable = DMG + "-" + BUILD + ".dmg"
        self.env = dict(os.environ, GITHUB_RUN_ID=RUN, GITHUB_EVENT_NAME="push", GITHUB_JOB="nightly-next-one",
                        GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_REF="refs/heads/nightly-next",
                        GITHUB_WORKFLOW_REF="manaflow-ai/cmux/.github/workflows/nightly.yml@refs/heads/nightly-next",
                        GITHUB_SHA=SOURCE, GITHUB_WORKFLOW_SHA=SOURCE, BUILD_SHA=SOURCE, PREBUILD_SHA256="a" * 64, NIGHTLY_BUILD=BUILD,
                        NIGHTLY_VARIANT="arm64", TRACK="nightly-next", CHANNEL_BUNDLE_ID="com.cmuxterm.app.nightly",
                        CHANNEL_APP_NAME="cmux NIGHTLY", NIGHTLY_DMG_RELEASE=self.release,
                        NIGHTLY_DMG_IMMUTABLE=self.immutable, NIGHTLY_MARKETING_VERSION="2.0.0-nightly." + BUILD,
                        SIGN_CHANNEL="nightly", CHECKPOINT_KEY=os.urandom(32).hex(), CHECKPOINT_CEF="true",
                        CHECKPOINT_LANGUAGES="true", CHECKPOINT_TOOLS="default", PUBLISH_TOOLING=str(ROOT / "scripts"))
        for name in [self.release, self.immutable]:
            (self.first / name).write_bytes(BYTES)
        for name in ["remote-daemon-assets/cmuxd-remote-manifest-" + BUILD + ".json",
                     "remote-daemon-assets/cmuxd-remote-linux-arm64-" + BUILD, "cef-runtime/cef-runtime.json",
                     "language-packs/language-packs.json", "language-packs/test.tar.zst",
                     "language-packs/tools/tool-packs.json", "language-packs/tools/arm64.tar.zst"]:
            file = self.first / name
            file.parent.mkdir(exist_ok=True, parents=True)
            file.write_bytes(BYTES + name.encode())
        self.cef = self.first / "cef-runtime"
        self.cef_key = "0123456789abcdef"
        (self.cef / "reused").write_text(self.cef_key + "\n")
        (self.cef / "cef-runtime.json").write_text(json.dumps({
            "key": self.cef_key, "size": len(BYTES), "sha256": hashlib.sha256(BYTES).hexdigest(),
            "url": "https://example.invalid/runtime",
        }))
        # Run the actual shell pipeline with only the notary tool replaced.
        stub = self.first / "scripts/ci/notarize-nightly-dmg.sh"
        stub.parent.mkdir(parents=True)
        stub.write_text("""#!/bin/bash
echo 'Apple accepted the DMG around the stapled app (submission 18aae875-4c11-4d9d-ae2e-3915d692ba52)'
exit "${FAKE_STATUS:-0}"
""")
        stub.chmod(0o755)
        self.invoke("Notarize app ticket through final DMG")
        # Mock native tools at the process boundary, never the seal or digest.
        mock = self.root / "native.cjs"
        mock.write_text("""
const fs = require('node:fs');
const path = require('node:path');
if (process.env.EXDEV_TEMP_ROOT) {
  const tempRoot = path.resolve(process.env.EXDEV_TEMP_ROOT) + path.sep;
  const origRename = fs.renameSync.bind(fs);
  fs.renameSync = (src, dst) => {
    const s = path.resolve(String(src));
    const d = path.resolve(String(dst));
    const inTemp = p => p.startsWith(tempRoot);
    if (inTemp(s) !== inTemp(d)) {
      fs.appendFileSync('exdev-events', s + ' -> ' + d + '\\n');
      const err = new Error('EXDEV: cross-device link not permitted');
      err.code = 'EXDEV';
      throw err;
    }
    return origRename(src, dst);
  };
  if (process.env.FAIL_CP === '1') {
    const origCp = fs.cpSync.bind(fs);
    fs.cpSync = (src, dst, opts) => {
      fs.mkdirSync(dst, { recursive: true });
      fs.writeFileSync(path.join(dst, 'partial.tmp'), 'partial');
      const err = new Error('ENOSPC: simulated copy failure');
      err.code = 'ENOSPC';
      throw err;
    };
  }
}
require('node:child_process').execFileSync = (exe, args, options) => {
  if (options.env.CHECKPOINT_KEY) throw Error('key in child environment');
  fs.appendFileSync('calls', [exe, ...args].join(' ') + '\\n');
  if (exe.endsWith('hdiutil') && args[0] === 'attach')
    fs.mkdirSync(args[args.length-2] + '/' + (process.env.CHANNEL_APP_NAME || 'cmux NIGHTLY') + '.app');
  if (exe.endsWith('ditto')) fs.mkdirSync(args[1]);
  if (exe.endsWith('plutil')) return ({
    CFBundleIdentifier: process.env.CHANNEL_BUNDLE_ID || 'com.cmuxterm.app.nightly',
    CFBundleVersion: process.env.NIGHTLY_BUILD || '4969911799301',
    CFBundleShortVersionString: process.env.NIGHTLY_MARKETING_VERSION || '2.0.0-nightly.4969911799301',
    CMUXCommit: process.env.COMMIT_OVERRIDE || '1f9ce5f', CFBundleExecutable: 'cmux'
  })[args[1]];
  if (exe.endsWith('lipo')) return process.env.LIPO_ARCHS_OVERRIDE || 'arm64';
  if (exe.endsWith(process.env.BAD_TOOL || 'no-such-tool')) throw Error('native verification failed');
  return '';
};
""")
        self.env["NODE_OPTIONS"] = "--require=" + str(mock)

    def invoke(self, name, retry=False, ok=True, **extra):
        here = self.retry if retry else self.first
        env = dict(self.env, RUNNER_TEMP=str(here), GITHUB_RUN_ATTEMPT="2" if retry else "1",
                   GITHUB_OUTPUT=str(here / "outputs"), GITHUB_ENV=str(here / "environment"))
        result = subprocess.run(["bash", "-c", self.steps[name]["run"]], cwd=here, env={**env, **extra},
                                capture_output=True, text=True, timeout=15)
        self.assertEqual(result.returncode == 0, ok, result.stderr)
        self.assertNotIn(self.env["CHECKPOINT_KEY"], result.stdout + result.stderr)

    def interrupt(self):
        self.invoke("Seal the notarized Nightly checkpoint")
        self.assertEqual((self.first / "outputs").read_text(), "sealed=true\n")
        sealed = self.first / "nightly-checkpoint-1"
        for file in sealed.rglob("*"):
            if file.is_file():
                self.assertNotIn(BYTES, file.read_bytes())
        # Lose the entire first worker at the original step 115. Only the
        # immutable artifact survives. There is no signed-app tar on the retry.
        self.download = self.retry / "nightly-checkpoint-2"
        shutil.copytree(sealed, self.download)
        shutil.rmtree(self.first)

    def recover(self, ok=False, **extra):
        self.invoke("Authenticate the notarized Nightly checkpoint", retry=True, ok=ok, **extra)
        if not ok:
            for name in ["outputs", "environment", self.release, self.immutable]:
                self.assertFalse((self.retry / name).exists())

    def test_death_at_step_115(self):
        self.interrupt()
        self.recover(ok=True)
        for name in [self.release, self.immutable]:
            self.assertEqual((self.retry / name).read_bytes(), BYTES)
        self.assertEqual((self.retry / "outputs").read_text(), "restored=true\n")
        self.assertIn("cmux NIGHTLY.app", (self.retry / "environment").read_text())
        self.assertTrue((self.retry / "language-packs/tools/arm64.tar.zst").exists())
        calls = (self.retry / "calls").read_text()
        self.assertEqual(calls.count("stapler validate"), 2)
        self.assertEqual(calls.count("7WLXT3NR37"), 2)
        self.assertNotIn("notarytool", calls)

    def test_reused_chromium_readback_needs_no_upload(self):
        self.interrupt()
        self.recover(ok=True)
        # The actual publisher must select its readback branch without bucket
        # credentials. Supply the matching readback locally without a request.
        curl = self.retry / "curl"
        curl.write_text('#!/bin/bash\nwhile [[ "$1" != -o && $# -gt 0 ]]; do shift; done\ncp "$FIXTURE" "$2"\n')
        curl.chmod(0o755)
        subprocess.run(["bash", str(ROOT / "scripts/cmux-next/publish-cef-runtime.sh"), "cef-runtime"],
                       cwd=self.retry, check=True, timeout=12, capture_output=True,
                       env={"PATH": f"{self.retry}:{os.environ['PATH']}", "FIXTURE": self.immutable})

    def test_fresh_chromium_pack_and_missing_pack(self):
        (self.cef / "reused").unlink()
        self.invoke("Seal the notarized Nightly checkpoint", ok=False)
        self.assertFalse((self.first / "outputs").exists())
        shutil.rmtree(self.first / "nightly-checkpoint-1", ignore_errors=True)
        name = f"cef-runtime-{self.cef_key}.tar.xz"
        (self.cef / name).write_bytes(BYTES)
        self.interrupt()
        self.recover(ok=True)
        self.assertEqual((self.retry / "cef-runtime" / name).read_bytes(), BYTES)

    def test_exdev_restore_replaces_existing_remote_daemon_assets(self):
        self.interrupt()
        retry_temp = self.root / "retry-temp"
        retry_temp.mkdir()
        shutil.move(str(self.download), str(retry_temp / "nightly-checkpoint-2"))
        stale = self.retry / "remote-daemon-assets"
        stale.mkdir()
        (stale / "stale-unrestored.bin").write_bytes(b"stale")
        self.recover(ok=True, RUNNER_TEMP=str(retry_temp), EXDEV_TEMP_ROOT=str(retry_temp))
        self.assertTrue((self.retry / "exdev-events").exists())
        self.assertFalse((self.retry / "remote-daemon-assets/stale-unrestored.bin").exists())
        manifest = "remote-daemon-assets/cmuxd-remote-manifest-" + BUILD + ".json"
        self.assertEqual((self.retry / manifest).read_bytes(), BYTES + manifest.encode())
        self.assertEqual(list(self.retry.glob("remote-daemon-assets.restore-*")), [])
        self.assertEqual((self.retry / "outputs").read_text(), "restored=true\n")
        for name in [self.release, self.immutable]:
            self.assertEqual((self.retry / name).read_bytes(), BYTES)

    def test_exdev_copy_failure_preserves_existing_remote_daemon_assets(self):
        self.interrupt()
        retry_temp = self.root / "retry-temp-fail"
        retry_temp.mkdir()
        shutil.move(str(self.download), str(retry_temp / "nightly-checkpoint-2"))
        stale = self.retry / "remote-daemon-assets"
        stale.mkdir()
        (stale / "stale-unrestored.bin").write_bytes(b"keep-me")
        self.recover(ok=False, RUNNER_TEMP=str(retry_temp), EXDEV_TEMP_ROOT=str(retry_temp), FAIL_CP="1")
        self.assertEqual((self.retry / "remote-daemon-assets/stale-unrestored.bin").read_bytes(), b"keep-me")
        self.assertEqual(list(self.retry.glob("remote-daemon-assets.restore-*")), [])

    def test_corrupt_and_missing_bytes_are_never_installed(self):
        self.interrupt()
        file = self.download / (hashlib.sha256(self.immutable.encode()).hexdigest() + ".bin")
        data = file.read_bytes()
        file.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
        self.recover()
        file.unlink()
        self.recover()
        self.assertFalse((self.retry / "calls").exists())

    def test_reject_other_identity_before_mount(self):
        self.interrupt()
        for key, value in [("GITHUB_RUN_ID", "999"), ("NIGHTLY_BUILD", "99901"), ("BUILD_SHA", "b"*40),
                           ("GITHUB_WORKFLOW_REF", "wrong"), ("GITHUB_SHA", "c"*40), ("PREBUILD_SHA256", "d"*64), ("NIGHTLY_VARIANT", "x86_64"),
                           ("GITHUB_REF", "refs/heads/main"), ("GITHUB_RUN_ATTEMPT", "1"),
                           ("CHECKPOINT_KEY", "e"*64), ("CHECKPOINT_TOOLS", "0"), ("CHANNEL_BUNDLE_ID", "wrong")]:
            with self.subTest(key=key):
                self.recover(**{key: value})
        self.assertFalse((self.retry / "calls").exists())

    def test_bad_signature_ticket_or_bundle(self):
        self.interrupt()
        self.recover(BAD_TOOL="codesign")
        self.recover(BAD_TOOL="xcrun")
        self.recover(COMMIT_OVERRIDE="deadbee")

    def test_no_key_no_public_archive_and_missing_download_keeps_normal_signing(self):
        self.invoke("Seal the notarized Nightly checkpoint", CHECKPOINT_KEY="")
        self.assertFalse((self.first / "nightly-checkpoint-1").exists())
        self.assertFalse((self.first / "outputs").exists())
        download = self.steps["Download the encrypted Nightly checkpoint"]
        self.assertTrue(download["continue-on-error"])
        self.assertNotIn("run-id", download["with"])
        self.assertIn("steps.checkpoint-download.outcome == 'success'",
                      self.steps["Authenticate the notarized Nightly checkpoint"]["if"])
        self.assertIn("outputs.sealed == 'true'", self.steps["Retain the encrypted Nightly checkpoint"]["if"])

    def test_notary_error_remains_fatal(self):
        self.invoke("Notarize app ticket through final DMG", ok=False, FAKE_STATUS="3")

    def test_checkpoint_cannot_satisfy_verification(self):
        names = [s.get("name") for s in self.job["steps"]]
        self.assertIn("trusted", self.job["runs-on"])
        self.assertNotIn("checkpoint", str(self.job["outputs"]))
        for name in ["Import signing cert", "Embed channel provisioning profile", "Codesign apps",
                     "Import signing cert for the DMG signature", "Notarize app ticket through final DMG"]:
            self.assertIn("steps.checkpoint.outputs.restored != 'true'", self.steps[name]["if"])
        ordered = ["Notarize app ticket through final DMG", "Finish the signed-app checks",
                   "Delete signing keychain after the DMG signature", "Seal the notarized Nightly checkpoint",
                   "Retain the encrypted Nightly checkpoint", "Gate distribution with syspolicy_check",
                   "Restore signed app", "Verify version surfaces", "Verify bundled CLI commands run from the bundle alone",
                   "Verify signed diff sidecar protocol contract", "Verify signed app entitlements",
                   "Run bundled Ghostty theme picker helper regression", "Verify signed app SSH daemon contract",
                   "Verify final DMG artifact", "Finish verifying the final DMG", "Launch smoke from a fresh home",
                   "Wait for the macOS matrix job's verdict", "Refuse stray processes before the Sparkle key",
                   "Generate Sparkle appcasts (nightly)", "Select the build to publish",
                   "Require every DMG to match a tested digest", "Take the nightly-next publish lease",
                   "Recheck the recovered build against both feeds", "Guard nightly-next publication",
                   "Final publication gate", "Upload nightly-next appcasts to R2", "Read the live nightly-next feed back"]
        self.assertEqual([names.index(n) for n in ordered], sorted(names.index(n) for n in ordered))
        for name in ordered[5:]:
            self.assertNotIn("checkpoint", self.steps[name].get("if", ""))



class MatrixSignedCheckpoint(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        workflow = _safe_load_yaml((ROOT / ".github/workflows/nightly.yml").read_text())
        cls.job = workflow["jobs"]["build-sign-notarize-nightly"]
        cls.steps = {s.get("name"): s for s in cls.job["steps"]}

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.mock = self.root / "native.cjs"
        self.mock.write_text("""
const fs = require('node:fs');
require('node:child_process').execFileSync = (exe, args, options) => {
  if (options.env.CHECKPOINT_KEY) throw Error('key in child environment');
  fs.appendFileSync('calls', [exe, ...args].join(' ') + '\\n');
  if (exe.endsWith('hdiutil') && args[0] === 'attach')
    fs.mkdirSync(args[args.length - 2] + '/' + process.env.CHANNEL_APP_NAME + '.app');
  if (exe.endsWith('ditto')) fs.mkdirSync(args[1]);
  if (exe.endsWith('plutil')) return ({
    CFBundleIdentifier: process.env.CHANNEL_BUNDLE_ID,
    CFBundleVersion: process.env.NIGHTLY_BUILD,
    CFBundleShortVersionString: process.env.NIGHTLY_MARKETING_VERSION,
    CMUXCommit: process.env.COMMIT_OVERRIDE || '1f9ce5f',
    CFBundleExecutable: 'cmux',
  })[args[1]];
  if (exe.endsWith('lipo')) return process.env.LIPO_ARCHS_OVERRIDE;
  return '';
};
""", encoding="utf-8")

    def run_variant_lifecycle(self, variant: str, lipo_archs: str, *, override_restore_lipo: str | None = None,
                              override_restore_variant: str | None = None, expect_ok: bool = True):
        case_dir = Path(tempfile.mkdtemp(prefix=f"case-{variant}-", dir=self.root))
        first = case_dir / "first"
        retry = case_dir / "retry"
        first.mkdir()
        retry.mkdir()
        dmg_prefix = "cmux-rc-macos"
        release = f"{dmg_prefix}-{variant}.dmg"
        immutable = f"{dmg_prefix}-{variant}-{BUILD}.dmg"
        payload = BYTES + variant.encode()
        for name in (release, immutable):
            (first / name).write_bytes(payload)
        manifest = f"remote-daemon-assets/cmuxd-remote-manifest-{BUILD}.json"
        (first / manifest).parent.mkdir(parents=True, exist_ok=True)
        (first / manifest).write_bytes(b"{}")
        (first / f"accepted-dmg-{variant}-{BUILD}").write_text("18aae875-4c11-4d9d-ae2e-3915d692ba52\n")
        key_hex = hashlib.sha256(f"deterministic-key-{variant}".encode()).hexdigest()
        base_env = dict(
            os.environ,
            GITHUB_REPOSITORY="manaflow-ai/cmux",
            GITHUB_EVENT_NAME="push",
            GITHUB_REF="refs/heads/rc/v2.0.0",
            GITHUB_WORKFLOW_REF="manaflow-ai/cmux/.github/workflows/nightly.yml@refs/heads/rc/v2.0.0",
            GITHUB_JOB="build-sign-notarize-nightly",
            GITHUB_RUN_ID=RUN,
            GITHUB_SHA=SOURCE,
            GITHUB_WORKFLOW_SHA=SOURCE,
            BUILD_SHA=SOURCE,
            NIGHTLY_BUILD=BUILD,
            NIGHTLY_VARIANT=variant,
            TRACK="rc",
            SIGN_CHANNEL="rc",
            CHANNEL_BUNDLE_ID="com.cmuxterm.app.rc",
            CHANNEL_APP_NAME="cmux RC",
            CHANNEL_DMG_PREFIX=dmg_prefix,
            NIGHTLY_DMG_RELEASE=release,
            NIGHTLY_DMG_IMMUTABLE=immutable,
            NIGHTLY_MARKETING_VERSION=f"2.0.0-rc.{BUILD}",
            CHECKPOINT_KEY=key_hex,
            CHECKPOINT_CEF="false",
            CHECKPOINT_LANGUAGES="false",
            CHECKPOINT_TOOLS="none",
            LIPO_ARCHS_OVERRIDE=lipo_archs,
            NODE_OPTIONS="--require=" + str(self.mock),
        )
        save_res = subprocess.run(
            ["node", str(ROOT / "scripts/nightly/signed-checkpoint.cjs"), "save"],
            cwd=first,
            env=dict(base_env, RUNNER_TEMP=str(first), GITHUB_RUN_ATTEMPT="1",
                     GITHUB_OUTPUT=str(first / "outputs"), GITHUB_ENV=str(first / "environment")),
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(save_res.returncode, 0, save_res.stderr)
        self.assertEqual((first / "outputs").read_text(), "sealed=true\n")
        sealed = first / f"nightly-checkpoint-{variant}-1"
        restore_variant = override_restore_variant or variant
        download = retry / f"nightly-checkpoint-{restore_variant}-2"
        shutil.copytree(sealed, download)
        shutil.rmtree(first)

        restore_env = dict(
            base_env,
            RUNNER_TEMP=str(retry),
            GITHUB_RUN_ATTEMPT="2",
            GITHUB_OUTPUT=str(retry / "outputs"),
            GITHUB_ENV=str(retry / "environment"),
            LIPO_ARCHS_OVERRIDE=override_restore_lipo or lipo_archs,
        )
        if override_restore_variant:
            restore_env["NIGHTLY_VARIANT"] = override_restore_variant
            restore_env["NIGHTLY_DMG_RELEASE"] = f"{dmg_prefix}-{override_restore_variant}.dmg"
            restore_env["NIGHTLY_DMG_IMMUTABLE"] = f"{dmg_prefix}-{override_restore_variant}-{BUILD}.dmg"
        res = subprocess.run(
            ["node", str(ROOT / "scripts/nightly/signed-checkpoint.cjs"), "restore"],
            cwd=retry,
            env=restore_env,
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(res.returncode == 0, expect_ok, res.stderr)
        if expect_ok:
            self.assertEqual((retry / "outputs").read_text(), "restored=true\n")
            for name in (release, immutable):
                self.assertEqual((retry / name).read_bytes(), payload)
            self.assertIn("cmux RC.app", (retry / "environment").read_text())
        else:
            self.assertFalse((retry / "outputs").exists())

    def test_intel_x86_64_and_universal_rc_checkpoints_round_trip(self):
        for variant, archs in [("x86_64", "x86_64"), ("universal", "x86_64 arm64"), ("arm64", "arm64")]:
            with self.subTest(variant=variant):
                self.run_variant_lifecycle(variant, archs, expect_ok=True)

    def test_rejects_lipo_arch_mismatch_for_intel_and_universal(self):
        with self.subTest(case="arm64_binary_in_x86_64_dmg"):
            self.run_variant_lifecycle("x86_64", "x86_64", override_restore_lipo="arm64", expect_ok=False)
        with self.subTest(case="arm64_only_in_universal_dmg"):
            self.run_variant_lifecycle("universal", "arm64 x86_64", override_restore_lipo="arm64", expect_ok=False)
        with self.subTest(case="x86_64_only_in_universal_dmg"):
            self.run_variant_lifecycle("universal", "arm64 x86_64", override_restore_lipo="x86_64", expect_ok=False)

    def test_rejects_cross_variant_checkpoint_swap(self):
        self.run_variant_lifecycle("arm64", "arm64", override_restore_variant="x86_64",
                                   override_restore_lipo="x86_64", expect_ok=False)

    def test_matrix_job_gate_ordering_and_per_variant_artifact_names(self):
        names = [s.get("name") for s in self.job["steps"]]
        ordered = [
            "Download the encrypted Nightly checkpoint",
            "Authenticate the notarized Nightly checkpoint",
            "Import signing cert",
            "Codesign apps",
            "Notarize app ticket through final DMG",
            "Finish the signed-app checks",
            "Delete signing keychain after the DMG signature",
            "Seal the notarized Nightly checkpoint",
            "Retain the encrypted Nightly checkpoint",
            "Gate distribution with syspolicy_check",
            "Generate Sparkle appcasts (nightly)",
            "Upload nightly variant artifacts",
        ]
        self.assertEqual([names.index(n) for n in ordered], sorted(names.index(n) for n in ordered))
        self.assertEqual(
            self.steps["Download the encrypted Nightly checkpoint"]["with"]["name"],
            "nightly-sealed-${{ matrix.variant }}-${{ github.run_id }}-1",
        )
        self.assertEqual(
            self.steps["Retain the encrypted Nightly checkpoint"]["with"]["name"],
            "nightly-sealed-${{ matrix.variant }}-${{ github.run_id }}-1",
        )

if __name__ == "__main__":
    unittest.main()
