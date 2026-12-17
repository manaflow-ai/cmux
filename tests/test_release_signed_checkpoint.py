#!/usr/bin/env python3
"""Deterministic replay tests for encrypted post-notarization DMG checkpoints in release.yml."""
from __future__ import annotations

import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/nightly/release-signed-checkpoint.cjs"
WORKFLOW = ROOT / ".github/workflows/release.yml"
RUN_ID = "49720001234"
SHA = "1f9ce5f05e78821a42f6036ee0159c8f9e996cde"
SUBMISSION = "18aae875-4c11-4d9d-ae2e-3915d692ba52"
BYTES = b"fixture of signed, notarized and stapled release disk image"


class ReleaseSignedCheckpointTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        doc = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))
        cls.job = doc["jobs"]["build-sign-notarize"]
        cls.steps = {s.get("name"): s for s in cls.job["steps"]}

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.mock = self.root / "native.cjs"
        self.mock.write_text(
            "const fs = require(\"node:fs\");\n"
            "const path = require(\"node:path\");\n"
            "if (process.env.EXDEV_TEMP_ROOT) {\n"
            "  const tempRoot = path.resolve(process.env.EXDEV_TEMP_ROOT) + path.sep;\n"
            "  const origRename = fs.renameSync.bind(fs);\n"
            "  fs.renameSync = (src, dst) => {\n"
            "    const s = path.resolve(String(src));\n"
            "    const d = path.resolve(String(dst));\n"
            "    if (s.startsWith(tempRoot) !== d.startsWith(tempRoot)) {\n"
            "      const err = new Error(\"EXDEV: cross-device link not permitted\");\n"
            "      err.code = \"EXDEV\";\n"
            "      throw err;\n"
            "    }\n"
            "    return origRename(src, dst);\n"
            "  };\n"
            "}\n"
            "require(\"node:child_process\").execFileSync = (exe, args, options) => {\n"
            "  if (options.env.CHECKPOINT_KEY) throw Error(\"key in child environment\");\n"
            "  fs.appendFileSync(\"calls\", [exe, ...args].join(\" \") + \"\\n\");\n"
            "  if (exe.endsWith(\"hdiutil\") && args[0] === \"attach\")\n"
            "    fs.mkdirSync(args[args.length - 2] + \"/cmux.app\");\n"
            "  if (exe.endsWith(\"ditto\")) fs.mkdirSync(args[0] === '-x' ? args[3] + '/cmux.app' : args[1]);\n"
            "  if (exe.endsWith(\"plutil\")) return ({\n"
            "    CFBundleIdentifier: process.env.BUNDLE_ID_OVERRIDE || \"com.cmuxterm.app\",\n"
            "    CFBundleExecutable: \"cmux\",\n"
            "  })[args[1]];\n"
            "  if (exe.endsWith(\"lipo\")) return process.env.LIPO_ARCHS_OVERRIDE;\n"
            "  if (exe.endsWith(process.env.BAD_TOOL || \"no-such-tool\")) throw Error(\"native verify failed\");\n"
            "  return \"\";\n"
            "};\n",
            encoding="utf-8",
        )

    def run_lifecycle(
        self,
        variant: str,
        lipo_archs: str,
        *,
        pending: str = "",
        tamper_dmg: bool = False,
        override_restore_env: dict[str, str] | None = None,
        expect_ok: bool = True,
        simulate_exdev: bool = False,
    ) -> Path:
        case_dir = Path(tempfile.mkdtemp(prefix=f"rel-{variant}-", dir=self.root))
        first = case_dir / "first"
        retry = case_dir / "retry"
        first.mkdir()
        retry.mkdir()
        dmg_name = "cmux-macos.dmg" if variant == "universal" else f"cmux-macos-{variant}.dmg"
        if pending == "app":
            dmg_name = "cmux-notary.zip"
        payload = BYTES + variant.encode()
        (first / dmg_name).write_bytes(payload)
        daemon = first / "remote-daemon-assets/cmuxd-remote-manifest-v2.0.0.json"
        daemon.parent.mkdir(parents=True)
        daemon.write_bytes(("{\"variant\":\"" + variant + "\"}").encode())
        (first / f"accepted-release-dmg-{variant}").write_text(SUBMISSION + "\n", encoding="utf-8")

        key_hex = hashlib.sha256(f"release-key-{variant}".encode()).hexdigest()
        base_env = dict(
            os.environ,
            GITHUB_REPOSITORY="manaflow-ai/cmux",
            GITHUB_EVENT_NAME="push",
            GITHUB_REF="refs/tags/v2.0.0",
            GITHUB_WORKFLOW_REF="manaflow-ai/cmux/.github/workflows/release.yml@refs/tags/v2.0.0",
            GITHUB_JOB="build-sign-notarize",
            GITHUB_RUN_ID=RUN_ID,
            GITHUB_SHA=SHA,
            GITHUB_WORKFLOW_SHA=SHA,
            RELEASE_VARIANT=variant,
            PRIMARY_VARIANT="arm64",
            PREPARE_TAG="",
            CHECKPOINT_KEY=key_hex,
            LIPO_ARCHS_OVERRIDE=lipo_archs,
            NODE_OPTIONS="--require=" + str(self.mock),
        )
        if pending:
            base_env.update(PENDING_KIND=pending, PENDING_ID=SUBMISSION, PENDING_DIGEST=hashlib.sha256(payload).hexdigest())
        save = subprocess.run(
            ["node", str(SCRIPT), "save-pending" if pending else "save"],
            cwd=first,
            env=dict(base_env, RUNNER_TEMP=str(first), GITHUB_RUN_ATTEMPT="1",
                     GITHUB_OUTPUT=str(first / "outputs")),
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(save.returncode, 0, save.stderr)
        self.assertEqual((first / "outputs").read_text(encoding="utf-8"), "sealed=true\n")
        sealed = first / f"release-checkpoint-{variant}-1"
        if pending:
            sealed = first / f"release-pending-{variant}-1" / f"release-pending-{variant}-{RUN_ID}-{pending}"
        for f in sealed.rglob("*"):
            if f.is_file():
                self.assertNotIn(payload, f.read_bytes())

        restore_temp = case_dir / "retry-temp" if simulate_exdev else retry
        restore_temp.mkdir(exist_ok=True)
        restore_variant = (override_restore_env or {}).get("RELEASE_VARIANT", variant)
        download = restore_temp / f"release-checkpoint-{restore_variant}-2"
        if pending:
            download = restore_temp / f"release-pending-{restore_variant}-2" / sealed.name
        shutil.copytree(sealed, download)
        shutil.rmtree(first)

        if tamper_dmg:
            target = download / (hashlib.sha256(dmg_name.encode()).hexdigest() + ".bin")
            data = target.read_bytes()
            target.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))

        restore_env = dict(
            base_env,
            RUNNER_TEMP=str(restore_temp),
            GITHUB_RUN_ATTEMPT="2",
            GITHUB_OUTPUT=str(retry / "outputs"),
        )
        if simulate_exdev:
            restore_env["EXDEV_TEMP_ROOT"] = str(restore_temp)
        if override_restore_env:
            restore_env.update(override_restore_env)

        res = subprocess.run(
            ["node", str(SCRIPT), "restore-pending" if pending else "restore"],
            cwd=retry,
            env=restore_env,
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(res.returncode == 0, expect_ok, res.stderr)
        if expect_ok:
            expected = f"pending={pending}\nsubmission={SUBMISSION}\ndigest={hashlib.sha256(payload).hexdigest()}\n" if pending else ""
            self.assertEqual((retry / "outputs").read_text(encoding="utf-8"), expected + "restored=true\n")
            self.assertEqual((retry / dmg_name).read_bytes(), payload)
            self.assertTrue((retry / "build-universal/Build/Products/Release/cmux.app").is_dir())
            self.assertTrue((retry / "remote-daemon-assets/cmuxd-remote-manifest-v2.0.0.json").is_file())
            calls = (retry / "calls").read_text(encoding="utf-8")
            self.assertEqual(calls.count("stapler validate"), {"app": 0, "DMG": 1, "": 2}[pending])
            self.assertEqual(calls.count("7WLXT3NR37"), 1 if pending == "app" else 2)
            self.assertNotIn("notarytool", calls)
        else:
            self.assertFalse((retry / "outputs").exists())
            self.assertFalse((retry / dmg_name).exists())
        return retry

    def test_all_three_architectures_round_trip_including_exdev(self):
        for variant, archs, exdev in [
            ("arm64", "arm64", False),
            ("x86_64", "x86_64", True),
            ("universal", "x86_64 arm64", True),
        ]:
            with self.subTest(variant=variant):
                self.run_lifecycle(variant, archs, expect_ok=True, simulate_exdev=exdev)

    def test_rejects_tampered_ciphertext_before_mount(self):
        retry = self.run_lifecycle("x86_64", "x86_64", tamper_dmg=True, expect_ok=False)
        self.assertFalse((retry / "calls").exists())

    def test_rejects_cross_variant_and_cross_run_identity_mismatch(self):
        for label, overrides in [
            ("arm64_to_x86_64", {"RELEASE_VARIANT": "x86_64", "LIPO_ARCHS_OVERRIDE": "x86_64"}),
            ("arm64_to_universal", {"RELEASE_VARIANT": "universal", "LIPO_ARCHS_OVERRIDE": "arm64 x86_64"}),
            ("other_run_id", {"GITHUB_RUN_ID": "999999"}),
            ("other_tag", {"GITHUB_REF": "refs/tags/v9.9.9", "GITHUB_WORKFLOW_REF": "manaflow-ai/cmux/.github/workflows/release.yml@refs/tags/v9.9.9"}),
            ("wrong_key", {"CHECKPOINT_KEY": "e" * 64}),
        ]:
            with self.subTest(label=label):
                retry = self.run_lifecycle("arm64", "arm64", override_restore_env=overrides, expect_ok=False)
                self.assertFalse((retry / "calls").exists())

    def test_rejects_lipo_arch_and_signature_mismatches(self):
        with self.subTest(case="arm64_in_x86_64"):
            self.run_lifecycle("x86_64", "x86_64", override_restore_env={"LIPO_ARCHS_OVERRIDE": "arm64"}, expect_ok=False)
        with self.subTest(case="arm64_only_in_universal"):
            self.run_lifecycle("universal", "arm64 x86_64", override_restore_env={"LIPO_ARCHS_OVERRIDE": "arm64"}, expect_ok=False)
        with self.subTest(case="bad_codesign"):
            self.run_lifecycle("universal", "arm64 x86_64", override_restore_env={"BAD_TOOL": "codesign"}, expect_ok=False)
        with self.subTest(case="bad_stapler"):
            self.run_lifecycle("x86_64", "x86_64", override_restore_env={"BAD_TOOL": "xcrun"}, expect_ok=False)

    def test_pending_restores_exact_submission_and_refuses_wrong_bytes_or_candidate(self):
        for kind in ("app", "DMG"):
            with self.subTest(kind=kind):
                self.run_lifecycle("arm64", "arm64", pending=kind)
                for changes in ({"PREPARE_SHA": "a" * 40}, {"PREPARE_DRAFT": "17"}, {"CHECKPOINT_KEY": ""}):
                    self.run_lifecycle("arm64", "arm64", pending=kind, override_restore_env=changes, expect_ok=False)
                self.run_lifecycle("arm64", "arm64", pending=kind, tamper_dmg=True, expect_ok=False)

    def test_missing_key_is_clean_noop(self):
        case_dir = Path(tempfile.mkdtemp(prefix="rel-nokey-", dir=self.root))
        res = subprocess.run(
            ["node", str(SCRIPT), "save"],
            cwd=case_dir,
            env=dict(os.environ, CHECKPOINT_KEY="", RUNNER_TEMP=str(case_dir), GITHUB_OUTPUT=str(case_dir / "outputs")),
            capture_output=True, text=True, timeout=15,
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse((case_dir / "outputs").exists())

    def test_release_workflow_gate_ordering_and_non_skippable_verification(self):
        names = [s.get("name") for s in self.job["steps"]]
        ordered = [
            "Set up Node",
            "Download the encrypted release checkpoint",
            "Authenticate the notarized release checkpoint",
            "Derive Sparkle public key from private key",
            "Build app (Release)",
            "Codesign app",
            "Notarize app",
            "Seal the notarized release checkpoint",
            "Retain the encrypted release checkpoint",
            "Gate distribution with syspolicy_check",
            "Generate Sparkle appcast",
            "Verify shipped libintl has its source",
            "Upload signed variant bundle",
        ]
        self.assertEqual([names.index(n) for n in ordered], sorted(names.index(n) for n in ordered))
        for must_skip_on_restore in ("Build app (Release)", "Codesign app", "Notarize app"):
            self.assertIn("steps.checkpoint.outputs.restored != \x27true\x27", self.steps[must_skip_on_restore]["if"])
        for must_never_skip in (
            "Derive Sparkle public key from private key",
            "Gate distribution with syspolicy_check",
            "Generate Sparkle appcast",
            "Verify shipped libintl has its source",
            "Upload signed variant bundle",
        ):
            self.assertNotIn("checkpoint", self.steps[must_never_skip].get("if", ""))
        self.assertEqual(
            self.steps["Download the encrypted release checkpoint"]["with"]["name"],
            "release-sealed-${{ matrix.variant }}-${{ github.run_id }}-1",
        )
        self.assertEqual(
            self.steps["Retain the encrypted release checkpoint"]["with"]["name"],
            "release-sealed-${{ matrix.variant }}-${{ github.run_id }}-1",
        )


if __name__ == "__main__":
    unittest.main()
