"""Offline replay of the release helper handoff, including the real workflow fallback."""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("stage", ROOT / "scripts/cmux-next/release_ghostty_stage.py")
stage = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(stage)


def steps(workflow, job):
    doc = _safe_load_yaml((ROOT / f".github/workflows/{workflow}.yml").read_text())
    return {step.get("name"): step for step in doc["jobs"][job]["steps"]}


class ReleaseGhosttyStage(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        old = Path.cwd()
        self.addCleanup(os.chdir, old)
        os.chdir(directory.name)
        env = patch.dict(os.environ, GITHUB_REF="refs/heads/rc/v2.0.0-latest",
                         GITHUB_SHA="a" * 40, GITHUB_REPOSITORY="manaflow-ai/cmux", GITHUB_WORKFLOW_REF="manaflow-ai/cmux/.github/workflows/nightly.yml@refs/heads/rc/v2.0.0-latest")
        env.start()
        self.addCleanup(env.stop)
        self.inputs = dict(ghostty="cb1ef709", zig="0.16.0", zig_sha256="compiler", sdk="27.2",
                           xcode="27B52", recipe="ReleaseFast", archs="arm64 x86_64", format="unstripped")
        stage.SOURCE.parent.mkdir()
        stage.SOURCE.write_bytes(b"unstripped universal")
        with patch.object(stage, "check_slices"):
            stage.prepare(self.inputs)
        stage.BUNDLE.write_bytes(b'{"signed":"bundle"}\n')
        os.environ["GITHUB_SHA"] = "b" * 40  # unrelated app commit

    def test_same_inputs_require_verified_producer_and_exact_bytes(self):
        with patch.object(stage, "check_slices"), patch.object(stage, "command") as verify:
            stage.restore(self.inputs)
            args = verify.call_args.args
            for value in ("--bundle", "manaflow-ai/cmux/.github/workflows/nightly.yml",
                          "refs/heads/rc/v2.0.0-latest", "a" * 40):
                self.assertIn(value, args)
        self.assertEqual(stage.DEST.read_bytes(), stage.SOURCE.read_bytes())

    def test_key_tracks_the_checked_out_recipe_and_actual_compiler(self):
        versions = {
            ("git", "rev-parse", "HEAD"): os.environ["GITHUB_SHA"],
            ("git", "rev-parse", "HEAD:ghostty"): "c" * 40,
            ("git", "-C", "ghostty", "rev-parse", "HEAD"): "c" * 40,
            ("git", "-C", "ghostty", "status", "--porcelain"): "",
            (str(Path("zig").resolve()), "version"): "0.16.0",
            ("bash", "scripts/ghostty-zig-version.sh"): "0.16.0",
            ("xcrun", "--sdk", "macosx", "--show-sdk-version"): "27.2",
            ("xcrun", "--sdk", "macosx", "--show-sdk-build-version"): "27C",
            ("xcodebuild", "-version"): "Xcode 27.2\nBuild version 27B52",
            ("uname", "-m"): "arm64",
            ("sw_vers", "-buildVersion"): "26D",
        }
        Path("zig").write_bytes(bytes.fromhex("cffaedfe") + b"zig compiler")
        with patch.dict(os.environ, CMUX_ZIG=str(Path("zig").resolve()), ZIG_REQUIRED="0.16.0"), \
                patch.object(stage, "command", side_effect=lambda *args: versions[args]):
            old = Path.cwd()
            os.chdir(ROOT)
            try:
                original = stage.inputs()
                (old / "zig").write_bytes(bytes.fromhex("cffaedfe") + b"another compiler")
                self.assertNotEqual(original["zig_sha256"], stage.inputs()["zig_sha256"])
                self.assertIn("scripts/build-ghostty-cli-helper.sh", original["recipe"])
                (old / "zig").write_bytes(b"#!/bin/bash\nexec /other/zig")
                with self.assertRaises(ValueError):
                    stage.inputs()
                (old / "zig").write_bytes(bytes.fromhex("cffaedfe") + b"zig compiler")
                versions["git", "-C", "ghostty", "status", "--porcelain"] = " M build.zig"
                with self.assertRaises(ValueError):
                    stage.inputs()
            finally:
                os.chdir(old)

    def test_mismatches_never_install(self):
        with patch.object(stage, "check_slices"), patch.object(stage, "command"):
            for field in self.inputs:
                with self.subTest(field=field), self.assertRaises(ValueError):
                    stage.restore({**self.inputs, field: "changed"})
            stage.BINARY.write_bytes(b"stripped")
            with self.assertRaises(ValueError):
                stage.restore(self.inputs)
        self.assertFalse(stage.DEST.exists())

    def test_missing_provenance_or_slice_is_a_miss(self):
        for failure in ("command", "check_slices"):
            with self.subTest(failure=failure), patch.object(stage, "command") as gh, \
                    patch.object(stage, "check_slices") as slices:
                (gh if failure == "command" else slices).side_effect = ValueError("invalid")
                with self.assertRaises(ValueError):
                    stage.restore(self.inputs)
                self.assertFalse(stage.DEST.exists())

    def test_private_offer_and_restore_preserve_exact_signed_bytes(self):
        root = Path("toolchain")
        root.mkdir()
        with patch.object(stage, "STORE", root), patch.object(stage, "check_slices"), patch.object(stage, "command"):
            stage.offer(self.inputs)
            ident, wire = (root / "offer").read_bytes().split(b"\n", 1)
            self.assertEqual(ident.decode(), stage.key(self.inputs))
            path = root / ident.decode()
            path.write_bytes(wire)
            stage.pull(self.inputs)
            self.assertEqual(stage.DEST.read_bytes(), stage.SOURCE.read_bytes())
            self.assertFalse((root / "pull").exists())
            self.assertEqual(wire.split(b"\n", 1)[0], stage.MANIFEST.read_bytes())

    def test_missing_or_invalid_local_copy_requests_exact_private_pull(self):
        root = Path("toolchain")
        root.mkdir()
        with patch.object(stage, "STORE", root), patch.object(stage, "check_slices"), patch.object(stage, "command"):
            stage.offer(self.inputs)
            ident, wire = (root / "offer").read_bytes().split(b"\n", 1)
            path = root / ident.decode()
            path.write_bytes(wire + b"tampered")
            def worker(_):
                self.assertEqual((root / "pull").read_bytes(), ident + b"\n")
                path.write_bytes(wire)
            with patch.object(stage.time, "sleep", side_effect=worker):
                stage.pull(self.inputs)
            self.assertEqual(stage.DEST.read_bytes(), stage.SOURCE.read_bytes())

    def test_host_without_store_is_a_clean_miss(self):
        out = Path("github-output")
        out.write_text("")
        with patch.object(stage, "STORE", Path("no-such-store")), \
                patch.object(stage, "inputs", return_value=self.inputs), \
                patch.dict(os.environ, GITHUB_OUTPUT=str(out.resolve())):
            self.assertEqual(stage.main("restore"), 0)
        self.assertNotIn("hit=true", out.read_text())
        self.assertFalse(stage.DEST.exists())
        self.assertFalse(Path("no-such-store").exists())

    def test_wrong_signer_never_installs(self):
        doc = json.loads(stage.MANIFEST.read_bytes())
        doc["producer"] = "release"
        stage.MANIFEST.write_text(json.dumps(doc))
        with self.assertRaises(ValueError):
            stage.restore(self.inputs)
        self.assertFalse(stage.DEST.exists())

    def test_stage_before_strip_and_build_once_on_miss(self):
        nightly = steps("nightly", "build-nightly-ghostty-cli-helper")
        names = list(nightly)
        self.assertLess(names.index("Stage the unstripped RC helper"), names.index("Strip the Ghostty CLI helper"))
        release = steps("release", "build-ghostty-cli-helper")
        self.assertNotIn("Restore the exact RC helper", release)
        self.assertNotIn("Stage the freshly built Release helper", release)
        self.assertNotIn("stage-rc-ghostty", str(release))
        build = release["Build universal Ghostty CLI helper"]
        Path("scripts").mkdir()
        fake_build = ('test "$CMUX_SKIP_ZIG_BUILD" = 0 || exit 1\n'
                      'test "$CMUX_DISABLE_GHOSTTY_HELPER_CACHE" = 1 || exit 1\n'
                      'echo build; touch "$3"')
        for name, body in [("scripts/build-ghostty-cli-helper.sh", fake_build), ("lipo", 'echo "$3"')]:
            Path(name).write_text("#!/bin/sh\n" + body + "\n")
            Path(name).chmod(0o755)
        self.assertEqual(release["Checkout"]["with"]["submodules"], False)
        self.assertIn("Reuse resident universal Ghostty CLI helper", release)
        for gated in (
            "Initialize Ghostty submodule (on resident helper miss)",
            "Install zig",
            "Cache Zig packages",
            "Cache Zig packages (restore only off base branches)",
            "Verify the RC helper inputs, attestation and slices",
        ):
            self.assertIn("steps.resident-helper.outputs.hit != 'true'", str(release[gated].get("if", "")))
        for res_hit in ("true", "false", ""):
            for rc_hit in ("true", "false", ""):
                run = (
                    build["run"]
                    .replace("${{ steps.resident-helper.outputs.hit }}", res_hit)
                    .replace("${{ steps.rc-verify.outputs.hit }}", rc_hit)
                )
                env = dict(os.environ, CMUX_SKIP_ZIG_BUILD="1", CMUX_DISABLE_GHOSTTY_HELPER_CACHE="0",
                           PATH=f"{Path.cwd()}:{os.environ['PATH']}")
                result = subprocess.check_output(["bash", "-c", run], text=True, env=env)
                skipped = res_hit == "true" or rc_hit == "true"
                self.assertEqual(result.splitlines(), ([] if skipped else ["build"]) + ["arm64", "x86_64"])


if __name__ == "__main__":
    unittest.main()
