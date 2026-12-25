import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/swift-isolation-typecheck.sh"
spec = importlib.util.spec_from_file_location("git_fixture_env", Path(__file__).with_name("git_fixture_env.py"))
git_fixture_env = importlib.util.module_from_spec(spec)
spec.loader.exec_module(git_fixture_env)


class SwiftIsolationTypecheck(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = git_fixture_env.init_repo(temp.name)
        self.env = dict(os.environ, CMUX_MAC_ROOT=temp.name, RUNNER_TEMP=temp.name,
                        PATH=temp.name + os.pathsep + os.environ["PATH"], TYPECHECK_TARGETS="")
        swift = self.root / "swift"
        swift.write_text('#!/bin/sh\ncat >/dev/null\nprintf "%s\\n" "$*" >> calls\n[ "$5" != Broken ]\n')
        swift.chmod(0o755)
        self.commit()

    def commit(self):
        subprocess.run(["git", "-c", "user.email=test@example.invalid", "-c", "user.name=Tester",
                        "commit", "--allow-empty", "-qm", "fixture"], cwd=self.root, check=True)

    def check_targets(self, base):
        return subprocess.run(["bash", str(SCRIPT), base], cwd=self.root, env=self.env,
                              text=True, capture_output=True, timeout=15)

    def test_failed_diff_is_not_an_empty_change(self):
        self.assertEqual(self.check_targets("HEAD").returncode, 0)
        failed = self.check_targets("missing-base")
        self.assertEqual(failed.returncode, 2, failed.stdout)
        self.assertNotIn("nothing to typecheck", failed.stdout)

    def test_explicit_targets_keep_first_occurrence_order_without_a_diff(self):
        (self.root / "Package.swift").touch()
        self.env["TYPECHECK_TARGETS"] = ".:Zed  .:Alpha\t.:Zed"
        result = self.check_targets("missing-base")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path . --target Zed",
            "build --package-path . --target Alpha",
        ])

    def test_newline_in_target_cannot_inject_another_package(self):
        source = self.root / "Packages/Shared/First/Sources/Core\nOther/One.swift"
        source.parent.mkdir(parents=True)
        source.touch()
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()
        self.assertEqual(self.check_targets("HEAD^").returncode, 2)
        self.assertFalse((self.root / "calls").exists())

    def test_changed_modules_build_once_even_after_a_compiler_error(self):
        for name in ("First", "Second"):
            package = self.root / "Packages" / "Shared" / name
            for source in ("Sources/Core/One.swift", "Sources/Core/Sub/Two.swift", "Tests/Skip/Test.swift"):
                path = package / source
                path.parent.mkdir(parents=True, exist_ok=True)
                path.touch()
            (package / "Package.swift").touch()
        broken = self.root / "Packages/Shared/First/Sources/Broken/Only\nFile.swift"
        broken.parent.mkdir()
        broken.touch()
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()
        result = self.check_targets("HEAD^")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/Shared/First --target Broken",
            "build --package-path Packages/Shared/First --target Core",
            "build --package-path Packages/Shared/Second --target Core",
        ])

    def test_transitive_dependencies_pruned_using_target_graph(self):
        pkg = self.root / "Packages/macOS/CmuxNext"
        for tgt in ("Base", "Mid", "Top"):
            p = pkg / "Sources" / tgt / "File.swift"
            p.parent.mkdir(parents=True, exist_ok=True)
            p.touch()
        (pkg / "Package.swift").touch()
        (pkg / "ci-target-graph.json").write_text(json.dumps({
            "targets": {
                "Base": {"kind": "library", "targets": []},
                "Mid": {"kind": "library", "targets": ["Base"]},
                "Top": {"kind": "library", "targets": ["Mid"]},
            }
        }))
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()
        result = self.check_targets("HEAD^")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext --target Top",
        ])

    def test_wide_diff_collapses_to_smallest_covering_umbrella_target(self):
        pkg = self.root / "Packages/macOS/CmuxNext"
        for tgt in ("A", "B", "C", "D"):
            p = pkg / "Sources" / tgt / "File.swift"
            p.parent.mkdir(parents=True, exist_ok=True)
            p.touch()
        (pkg / "Package.swift").touch()
        (pkg / "ci-target-graph.json").write_text(json.dumps({
            "targets": {
                "A": {"kind": "library", "targets": []},
                "B": {"kind": "library", "targets": []},
                "C": {"kind": "library", "targets": []},
                "D": {"kind": "library", "targets": []},
                "Extra": {"kind": "library", "targets": []},
                "SmallUmbrella": {"kind": "library", "targets": ["A", "B", "C", "D"]},
                "BigUmbrella": {"kind": "library", "targets": ["SmallUmbrella", "Extra"]},
            }
        }))
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()
        result = self.check_targets("HEAD^")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext --target SmallUmbrella",
        ])

    def test_wide_diff_without_single_umbrella_collapses_to_package_build(self):
        pkg = self.root / "Packages/macOS/CmuxNext"
        for tgt in ("A", "B", "C", "D"):
            p = pkg / "Sources" / tgt / "File.swift"
            p.parent.mkdir(parents=True, exist_ok=True)
            p.touch()
        (pkg / "Package.swift").touch()
        (pkg / "ci-target-graph.json").write_text(json.dumps({
            "targets": {
                "A": {"kind": "library", "targets": []},
                "B": {"kind": "library", "targets": []},
                "C": {"kind": "library", "targets": []},
                "D": {"kind": "library", "targets": []},
            }
        }))
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()
        result = self.check_targets("HEAD^")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext",
        ])


if __name__ == "__main__":
    unittest.main()
