#!/usr/bin/env python3
"""Root compile metadata and final-client replacement, without native builds."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
BUNDLE = ROOT / "scripts/cmux-next/bundle-acpmux.sh"
WRITE = ROOT / "scripts/cmux-next/write-cmux-tui-version.sh"


class AliasMetadataTests(unittest.TestCase):
    def test_alias_helper_is_a_declared_bundle_phase_input(self):
        project = (ROOT / "cmux.xcodeproj/project.pbxproj").read_text()
        phase = project.split("CE7A00000000000000000020 /* Bundle acpmux */ = {", 1)[1].split("\n\t\t};", 1)[0]
        inputs = phase.split("inputPaths = (", 1)[1].split(");", 1)[0]
        self.assertIn('"$(SRCROOT)/scripts/cmux-next/lib/acpmux-alias.sh"', inputs)

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="alias-metadata-")
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.repo = self.work / "source repo"
        self.repo.mkdir()
        self.app = self.work / "Release/cmux.app"
        self.bin = self.app / "Contents/Resources/bin"
        self.bin.mkdir(parents=True)
        self.bridge = self.work / "bridge-input"
        self.bridge.write_bytes(b"unchanged bridge\n")
        self.bridge.chmod(0o755)
        self.env = dict(os.environ)
        for key in tuple(self.env):
            if key.startswith("CMUX_NEXT_") or key == "CMUX_TUI_TREE_FROM":
                self.env.pop(key)
        self.env.update(SRCROOT=str(self.repo), TARGET_BUILD_DIR=str(self.app),
                        UNLOCALIZED_RESOURCES_FOLDER_PATH="Contents/Resources",
                        CMUX_NEXT_CLOUD_V2_BRIDGE_BIN=str(self.bridge),
                        TMPDIR=str(self.work))
        self.tools = self.work / "tools"
        self.tools.mkdir()
        self.executable(self.tools / "lipo", "#!/bin/sh\necho arm64\n")
        self.env["PATH"] = str(self.tools) + os.pathsep + self.env["PATH"]

    def executable(self, path, text):
        path.write_text(text)
        path.chmod(0o755)

    def run_script(self, script, *args, ok=True):
        result = subprocess.run(["bash", str(script), *map(str, args)], env=self.env,
                                text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def git(self, *args):
        return subprocess.check_output(["git", "-C", str(self.repo), *args], text=True).strip()

    def init_repo(self):
        self.git("init", "-q")
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "--allow-empty", "-qm", "first source identity")

    def metadata(self):
        return dict(line.split("=", 1) for line in
                    (self.bin / "acpmux.version").read_text().splitlines())

    def assert_alias(self):
        self.assertEqual(os.readlink(self.bin / "acpmux"), "cmux")

    def install_client(self, commit, capabilities=True):
        capability_response = (
            "printf '%s\\n' '{\"capabilities\":[\"fixture-capability\"]}'; exit 0"
            if capabilities else "exit 1"
        )
        self.executable(self.bin / "cmux", f'''#!/bin/sh
if [ "$1" = --version ]; then
  if [ "${{2:-}}" = --json ]; then
    printf '%s\\n' '{{"build_commit":"{commit}","build_identity":"fixture"}}'
  else
    printf '%s\\n' 'cmux-tui {commit}'
  fi
  exit 0
fi
{capability_response}
''')
        (self.bin / "cmux-tui").symlink_to("cmux")

    def test_same_tree_two_commits_keep_compile_metadata_distinct(self):
        self.init_repo()
        first_commit, tree = self.git("rev-parse", "HEAD"), self.git("rev-parse", "HEAD^{tree}")
        self.run_script(BUNDLE)
        self.assertEqual(self.metadata(), {"commit": first_commit, "source": "alias", "mode": "alias-to-cmux"})
        self.git("-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "--allow-empty", "-qm", "same tree second identity")
        second_commit = self.git("rev-parse", "HEAD")
        self.assertNotEqual(first_commit, second_commit)
        self.assertEqual(self.git("rev-parse", "HEAD^{tree}"), tree)
        self.run_script(BUNDLE)
        self.assertEqual(self.metadata()["commit"], second_commit)
        self.assert_alias()

    def test_compile_preserves_client_then_companion_ref_precedence(self):
        self.init_repo()
        (self.bin / "cmux-tui.version").write_text("commit=client\nsource=release-manifest\n")
        self.run_script(BUNDLE)
        self.assertEqual(self.metadata()["commit"], "client")
        self.assertEqual(self.metadata()["source"], "release-manifest")
        companion = self.work / "companion with spaces"
        ref = Path(str(companion) + ".ref")
        self.env["CMUX_NEXT_ACPMUX_BIN"] = str(companion)
        ref.write_text("commit=companion\nsource=tree-manifest\n")
        self.run_script(BUNDLE)
        self.assertEqual(self.metadata()["commit"], "companion")
        self.assertEqual(self.metadata()["source"], "tree-manifest")
        ref.write_text("commit=\nsource=\n")
        self.run_script(BUNDLE)
        self.assertEqual(self.metadata(), {"commit": "", "source": "alias", "mode": "alias-to-cmux"})

    def test_final_client_refreshes_alias_metadata_not_bridge(self):
        self.init_repo()
        self.run_script(BUNDLE)
        bridge = self.bin / "cmux-cloud-v2-bridge"
        bridge_before = bridge.read_bytes(), bridge.stat().st_mode, bridge.stat().st_ino
        old_companion = self.work / "old-companion"
        Path(str(old_companion) + ".ref").write_text("commit=obsolete\nsource=obsolete-ref\n")
        self.env["CMUX_NEXT_ACPMUX_BIN"] = str(old_companion)
        self.env["CMUX_NEXT_CLOUD_V2_BRIDGE_BIN"] = str(self.work / "missing-bridge")
        self.install_client("final-commit")
        (self.bin / "acpmux").unlink()
        self.run_script(WRITE, self.app, "final-commit", "tree-key")
        self.assert_alias()
        self.assertEqual(self.metadata(), {"commit": "final-commit", "source": "release-manifest", "mode": "alias-to-cmux"})
        self.assertEqual(bridge_before, (bridge.read_bytes(), bridge.stat().st_mode, bridge.stat().st_ino))
        self.assertEqual(json.loads((self.bin / "daemon-capabilities.json").read_text()),
                         {"cmuxTui": ["fixture-capability"], "acpmux": ["fixture-capability"]})
        self.assertEqual(json.loads((self.bin / "cmux-tui.version.json").read_text())["build_commit"], "final-commit")
        self.assertIn("mode=tree\nkey=tree-key\n", (self.bin / "cmux-tui.version").read_text())

    def test_wrong_final_commit_does_not_refresh_metadata(self):
        self.init_repo()
        self.run_script(BUNDLE)
        before = (self.bin / "acpmux.version").read_bytes()
        self.install_client("actual-commit")
        self.run_script(WRITE, self.app, "wrong-commit", ok=False)
        self.assertEqual((self.bin / "acpmux.version").read_bytes(), before)

    def test_old_client_still_clears_unsupported_capabilities(self):
        self.init_repo()
        self.run_script(BUNDLE)
        self.install_client("older-commit", capabilities=False)
        (self.bin / "daemon-capabilities.json").write_text('{"stale":true}\n')
        self.run_script(WRITE, self.app, "older-commit")
        self.assertFalse((self.bin / "daemon-capabilities.json").exists())
        self.assertEqual(self.metadata()["commit"], "older-commit")


if __name__ == "__main__":
    unittest.main()
