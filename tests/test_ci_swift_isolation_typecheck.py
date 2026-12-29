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
                        PATH=temp.name + os.pathsep + os.environ["PATH"], TYPECHECK_TARGETS="",
                        CMUX_SWIFT_TYPECHECK_LOCAL_CACHE_DIR="")
        for key in ("CMUX_CI_CPU_BUDGET", "CMUX_SWIFT_TEST_DEBUG_INFO", "CMUX_SWIFT_TEST_INDEX_STORE",
                    "CMUX_SWIFT_SANITIZE"):
            self.env.pop(key, None)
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
            "build --package-path . --target Zed -debug-info-format none --disable-index-store",
            "build --package-path . --target Alpha -debug-info-format none --disable-index-store",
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
            "build --package-path Packages/Shared/First --target Broken -debug-info-format none --disable-index-store",
            "build --package-path Packages/Shared/First --target Core -debug-info-format none --disable-index-store",
            "build --package-path Packages/Shared/Second --target Core -debug-info-format none --disable-index-store",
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
            "build --package-path Packages/macOS/CmuxNext --target Top -debug-info-format none --disable-index-store",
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
            "build --package-path Packages/macOS/CmuxNext --target SmallUmbrella -debug-info-format none --disable-index-store",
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
            "build --package-path Packages/macOS/CmuxNext -debug-info-format none --disable-index-store",
        ])

    def test_cpu_budget_and_debug_info_env_controls_are_forwarded(self):
        (self.root / "Package.swift").touch()
        self.env["TYPECHECK_TARGETS"] = ".:Alpha"
        self.env["CMUX_CI_CPU_BUDGET"] = "6"
        result = self.check_targets("missing-base")
        self.assertEqual(result.returncode, 0, result.stderr)
        calls = (self.root / "calls").read_text().splitlines()
        self.assertEqual(len(calls), 1)
        tokens = calls[0].split()
        self.assertEqual(tokens[:5], ["build", "--package-path", ".", "--target", "Alpha"])
        rest = tokens[5:]
        self.assertIn("-debug-info-format", rest)
        self.assertEqual(rest[rest.index("-debug-info-format") + 1], "none")
        self.assertEqual(rest.count("--disable-index-store"), 1)
        self.assertIn("--jobs", rest)
        self.assertEqual(rest[rest.index("--jobs") + 1], "6")

        (self.root / "calls").unlink()
        self.env["CMUX_SWIFT_TEST_DEBUG_INFO"] = "dwarf"
        self.env["CMUX_SWIFT_TEST_INDEX_STORE"] = "auto"
        result = self.check_targets("missing-base")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path . --target Alpha --jobs 6",
        ])

    def test_ci_stable_overlay_index_store_flag_is_not_duplicated(self):
        (self.root / "Package.swift").touch()
        helper = self.root / "scripts/ci/swift-test-debug-info.sh"
        helper.parent.mkdir(parents=True, exist_ok=True)
        helper.write_text("swift_test_debug_info_args=(-debug-info-format none --disable-index-store --jobs 8)\n")
        self.env["TYPECHECK_TARGETS"] = ".:Alpha"
        result = self.check_targets("missing-base")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path . --target Alpha -debug-info-format none --disable-index-store --jobs 8",
        ])


    def test_declares_swiftpm_warm_contract(self):
        self.assertIn("# cmux-ci-warm-contract: swiftpm-v1", SCRIPT.read_text())

    def test_warm_contract_guard_and_built_ref(self):
        pkg = self.root / "Packages/macOS/CmuxNext"
        pkg.mkdir(parents=True, exist_ok=True)
        (pkg / "Package.swift").touch()
        (pkg / ".build").mkdir(exist_ok=True)
        guard = self.root / "scripts/ci/swiftpm-binary-module-guard.sh"
        guard.parent.mkdir(parents=True, exist_ok=True)
        guard.write_text(
            "swiftpm_binary_module_guard() { printf 'guard %s %s\\n' \"$1\" \"$2\" >> guard.log; }\n"
            "swiftpm_purge_build_outputs() { printf 'purge %s\\n' \"$1\" >> guard.log; }\n"
            "swiftpm_stale_module_failure() { return 1; }\n"
        )
        self.env["TYPECHECK_TARGETS"] = "Packages/macOS/CmuxNext:Alpha Packages/macOS/CmuxNext:Beta"
        result = self.check_targets("missing-base")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        # Guard runs once per package, not once per target.
        self.assertEqual((self.root / "guard.log").read_text().splitlines(), [
            "guard Packages/macOS/CmuxNext Packages/macOS/CmuxNext/.build",
        ])
        built_ref = (pkg / ".build/.cmux-ci-built-ref").read_text().strip()
        head = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.root, text=True).strip()
        self.assertEqual(built_ref, head)

    def test_github_synthetic_merge_commit_ignores_stale_origin_ref(self):
        # Commit A (stale origin/feat-cmux-next)
        base_a = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.root, text=True).strip()
        subprocess.run(["git", "update-ref", "refs/remotes/origin/feat-cmux-next", base_a], cwd=self.root, check=True)

        # Commit B on feat-cmux-next touches CmuxNextApp (unrelated to PR)
        app_file = self.root / "Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift"
        app_file.parent.mkdir(parents=True, exist_ok=True)
        app_file.write_text("// merged earlier\n")
        (self.root / "Packages/macOS/CmuxNext/Package.swift").touch()
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()
        base_b = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.root, text=True).strip()

        # PR head commit C on top of B touches only CmuxMobileFFI
        ffi_file = self.root / "Packages/Shared/CmuxMobileFFI/Sources/CmuxMobileFFI/Api.swift"
        ffi_file.parent.mkdir(parents=True, exist_ok=True)
        ffi_file.write_text("// pr change\n")
        (self.root / "Packages/Shared/CmuxMobileFFI/Package.swift").touch()
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()
        pr_c = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.root, text=True).strip()
        tree = subprocess.check_output(["git", "rev-parse", "HEAD^{tree}"], cwd=self.root, text=True).strip()

        # Synthetic GitHub PR merge commit: parents=(base_b, pr_c), subject="Merge <pr_c> into <base_b>"
        merge_sha = subprocess.check_output(
            ["git", "-c", "user.email=test@example.invalid", "-c", "user.name=Tester",
             "commit-tree", tree, "-p", base_b, "-p", pr_c, "-m", f"Merge {pr_c} into {base_b}"],
            cwd=self.root, text=True,
        ).strip()
        subprocess.run(["git", "checkout", "-q", merge_sha], cwd=self.root, check=True)

        result = subprocess.run(["bash", str(SCRIPT)], cwd=self.root, env=self.env,
                                text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("github-pr-merge-parent1", result.stdout)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/Shared/CmuxMobileFFI --target CmuxMobileFFI -debug-info-format none --disable-index-store",
        ])

    def test_non_synthetic_commit_prefers_freshest_merge_base_over_stale_origin(self):
        base_a = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.root, text=True).strip()
        subprocess.run(["git", "update-ref", "refs/remotes/origin/feat-cmux-next", base_a], cwd=self.root, check=True)

        app_file = self.root / "Packages/macOS/CmuxNext/Sources/CmuxNextApp/App.swift"
        app_file.parent.mkdir(parents=True, exist_ok=True)
        app_file.write_text("// newer base\n")
        (self.root / "Packages/macOS/CmuxNext/Package.swift").touch()
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()
        base_b = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=self.root, text=True).strip()
        subprocess.run(["git", "update-ref", "refs/heads/feat-cmux-next", base_b], cwd=self.root, check=True)

        ffi_file = self.root / "Packages/Shared/CmuxMobileFFI/Sources/CmuxMobileFFI/Api.swift"
        ffi_file.parent.mkdir(parents=True, exist_ok=True)
        ffi_file.write_text("// linear pr commit\n")
        (self.root / "Packages/Shared/CmuxMobileFFI/Package.swift").touch()
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()

        result = subprocess.run(["bash", str(SCRIPT)], cwd=self.root, env=self.env,
                                text=True, capture_output=True, timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/Shared/CmuxMobileFFI --target CmuxMobileFFI -debug-info-format none --disable-index-store",
        ])

    def test_regular_kind_umbrella_collapses_and_giant_umbrella_is_avoided(self):
        pkg = self.root / "Packages/macOS/CmuxNext"
        for tgt in ("A", "B", "C", "D"):
            p_file = pkg / "Sources" / tgt / "File.swift"
            p_file.parent.mkdir(parents=True, exist_ok=True)
            p_file.touch()
        (pkg / "Package.swift").touch()
        # Case 1: small "regular" umbrella (matching real ci-target-graph.json kind) collapses.
        (pkg / "ci-target-graph.json").write_text(json.dumps({
            "targets": {
                "A": {"kind": "regular", "targets": []},
                "B": {"kind": "regular", "targets": []},
                "C": {"kind": "regular", "targets": []},
                "D": {"kind": "regular", "targets": []},
                "SmallUmbrella": {"kind": "regular", "targets": ["A", "B", "C", "D"]},
            }
        }))
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()
        result = self.check_targets("HEAD^")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext --target SmallUmbrella -debug-info-format none --disable-index-store",
        ])

        # Case 2: only covering target is a giant app umbrella -> keep the 4 small targets instead of bloating.
        (self.root / "calls").unlink()
        extra_targets = {f"Unrelated{i}": {"kind": "regular", "targets": []} for i in range(40)}
        targets = {
            "A": {"kind": "regular", "targets": []},
            "B": {"kind": "regular", "targets": []},
            "C": {"kind": "regular", "targets": []},
            "D": {"kind": "regular", "targets": []},
            **extra_targets,
            "GiantApp": {"kind": "regular", "targets": ["A", "B", "C", "D", *extra_targets.keys()]},
        }
        (pkg / "ci-target-graph.json").write_text(json.dumps({"targets": targets}))
        result = self.check_targets("HEAD^")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext --target A -debug-info-format none --disable-index-store",
            "build --package-path Packages/macOS/CmuxNext --target B -debug-info-format none --disable-index-store",
            "build --package-path Packages/macOS/CmuxNext --target C -debug-info-format none --disable-index-store",
            "build --package-path Packages/macOS/CmuxNext --target D -debug-info-format none --disable-index-store",
        ])

    def test_cold_compile_error_does_not_trigger_unfinished_warm_rebuild(self):
        pkg = self.root / "Packages/macOS/CmuxNext"
        pkg.mkdir(parents=True, exist_ok=True)
        (pkg / "Package.swift").touch()
        guard = self.root / "scripts/ci/swiftpm-binary-module-guard.sh"
        guard.parent.mkdir(parents=True, exist_ok=True)
        guard.write_text(
            'swiftpm_binary_module_guard() { mkdir -p "$2"; printf "guard %s\\n" "$1" >> guard.log; }\n'
            'swiftpm_unverified_build() { [ -f "$1/.cmux-ci-unverified" ]; }\n'
            'swiftpm_purge_build_outputs() { printf "purge %s\\n" "$1" >> guard.log; }\n'
            'swiftpm_stale_module_failure() { return 1; }\n'
        )
        swift = self.root / "swift"
        swift.write_text(
            '#!/bin/sh\n'
            'cat >/dev/null\n'
            'mkdir -p Packages/macOS/CmuxNext/.build/out\n'
            'printf "%s\\n" "$*" >> calls\n'
            'echo "Sources/App.swift:10:5: error: main actor-isolated property cannot be referenced" >&2\n'
            'exit 1\n'
        )
        swift.chmod(0o755)
        self.env["TYPECHECK_TARGETS"] = "Packages/macOS/CmuxNext:Broken"
        result = self.check_targets("missing-base")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertNotIn("Unfinished warm build", result.stdout)
        self.assertEqual(len((self.root / "calls").read_text().splitlines()), 1)
        self.assertEqual((self.root / "guard.log").read_text().splitlines(), [
            "guard Packages/macOS/CmuxNext",
        ])

    def test_preexisting_unverified_build_retries_clean_clears_marker_and_uses_skip_update(self):
        pkg = self.root / "Packages/macOS/CmuxNext"
        (pkg / ".build").mkdir(parents=True, exist_ok=True)
        (pkg / "Package.swift").touch()
        (pkg / ".build/.cmux-ci-unverified").write_text("unfinished\n")
        (pkg / ".build/workspace-state.json").write_text("{}\n")
        guard = self.root / "scripts/ci/swiftpm-binary-module-guard.sh"
        guard.parent.mkdir(parents=True, exist_ok=True)
        guard.write_text(
            'swiftpm_binary_module_guard() { printf "guard %s\\n" "$1" >> guard.log; }\n'
            'swiftpm_unverified_build() { [ -f "$1/.cmux-ci-unverified" ]; }\n'
            'swiftpm_purge_build_outputs() { rm -f "$1/.cmux-ci-unverified"; printf "purge %s\\n" "$1" >> guard.log; }\n'
            'swiftpm_stale_module_failure() { return 1; }\n'
        )
        swift = self.root / "swift"
        swift.write_text(
            '#!/bin/sh\n'
            'cat >/dev/null\n'
            'printf "%s\\n" "$*" >> calls\n'
            'if [ -f Packages/macOS/CmuxNext/.build/.cmux-ci-unverified ]; then exit 1; fi\n'
            'exit 0\n'
        )
        swift.chmod(0o755)
        self.env["TYPECHECK_TARGETS"] = "Packages/macOS/CmuxNext:Alpha"
        result = self.check_targets("missing-base")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Unfinished warm build", result.stdout)
        calls = (self.root / "calls").read_text().splitlines()
        self.assertEqual(len(calls), 2)
        self.assertIn("--skip-update", calls[0].split())
        self.assertEqual((self.root / "guard.log").read_text().splitlines(), [
            "guard Packages/macOS/CmuxNext",
            "purge Packages/macOS/CmuxNext/.build",
            "guard Packages/macOS/CmuxNext",
        ])
        self.assertFalse((pkg / ".build/.cmux-ci-unverified").exists())
        self.assertTrue((pkg / ".build/.cmux-ci-built-ref").is_file())

    def test_warm_slot_collapses_giant_umbrella_and_falls_back_on_failure(self):
        pkg = self.root / "Packages/macOS/CmuxNext"
        for tgt in ("A", "B", "C"):
            p_file = pkg / "Sources" / tgt / "File.swift"
            p_file.parent.mkdir(parents=True, exist_ok=True)
            p_file.touch()
        (pkg / "Package.swift").touch()
        extra_targets = {f"Unrelated{i}": {"kind": "regular", "targets": []} for i in range(40)}
        targets = {
            "A": {"kind": "regular", "targets": []},
            "B": {"kind": "regular", "targets": []},
            "C": {"kind": "regular", "targets": []},
            **extra_targets,
            "GiantApp": {"kind": "regular", "targets": ["A", "B", "C", *extra_targets.keys()]},
        }
        (pkg / "ci-target-graph.json").write_text(json.dumps({"targets": targets}))
        subprocess.run(["git", "add", "Packages"], cwd=self.root, check=True)
        self.commit()

        # Case 1: Warm .build with GiantApp.swiftmodule + .cmux-ci-built-ref collapses to 1 GiantApp build.
        (pkg / ".build/out/Products/Debug/GiantApp.swiftmodule").mkdir(parents=True, exist_ok=True)
        (pkg / ".build/.cmux-ci-built-ref").write_text("deadbeef\n")
        result = self.check_targets("HEAD^")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext --target GiantApp -debug-info-format none --disable-index-store",
        ])

        # Case 2: Unverified warm .build does NOT collapse to GiantApp.
        (self.root / "calls").unlink()
        (pkg / ".build/.cmux-ci-unverified").write_text("in-flight\n")
        guard = self.root / "scripts/ci/swiftpm-binary-module-guard.sh"
        guard.parent.mkdir(parents=True, exist_ok=True)
        guard.write_text(
            'swiftpm_binary_module_guard() { mkdir -p "$2"; }\n'
            'swiftpm_unverified_build() { [ -f "$1/.cmux-ci-unverified" ]; }\n'
            'swiftpm_purge_build_outputs() { :; }\n'
            'swiftpm_stale_module_failure() { return 1; }\n'
        )
        result = self.check_targets("HEAD^")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext --target A -debug-info-format none --disable-index-store",
            "build --package-path Packages/macOS/CmuxNext --target B -debug-info-format none --disable-index-store",
            "build --package-path Packages/macOS/CmuxNext --target C -debug-info-format none --disable-index-store",
        ])

        # Case 3: Warm umbrella failure (e.g. unrelated downstream error) falls back to individual targets and passes.
        (self.root / "calls").unlink()
        (pkg / ".build/.cmux-ci-unverified").unlink(missing_ok=True)
        swift = self.root / "swift"
        swift.write_text(
            "#!/bin/sh\n"
            "cat >/dev/null\n"
            'printf "%s\n" "$*" >> calls\n'
            r'case "$*" in *"--target GiantApp"*) echo "Sources/Unrelated.swift:1:1: error: downstream" >&2; exit 1 ;; esac' + "\n"
            "exit 0\n"
        )
        swift.chmod(0o755)
        result = self.check_targets("HEAD^")
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Warm umbrella fallback", result.stdout)
        self.assertEqual((self.root / "calls").read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext --target GiantApp -debug-info-format none --disable-index-store",
            "build --package-path Packages/macOS/CmuxNext --target A -debug-info-format none --disable-index-store",
            "build --package-path Packages/macOS/CmuxNext --target B -debug-info-format none --disable-index-store",
            "build --package-path Packages/macOS/CmuxNext --target C -debug-info-format none --disable-index-store",
        ])

    def test_prismd_l1_ac_hits_skips_swift_build_and_invalidates_on_source_change(self):
        import http.server
        import shutil
        import socketserver
        import threading

        store = {}
        requests_seen = []

        class MockPrismHandler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                requests_seen.append(("POST", self.path, body))
                present = [k for k in body.get("keys", []) if k in store]
                resp = json.dumps({"present": present}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp)))
                self.end_headers()
                self.wfile.write(resp)

            def do_GET(self):
                requests_seen.append(("GET", self.path))
                key = self.path.removeprefix("/v1/ac/")
                if key not in store:
                    self.send_response(404)
                    self.end_headers()
                    return
                resp = store[key]
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(resp)))
                self.end_headers()
                self.wfile.write(resp)

            def do_PUT(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length)
                key = self.path.removeprefix("/v1/ac/")
                store[key] = body
                requests_seen.append(("PUT", self.path, self.headers.get("X-Prism-TTL-Seconds")))
                self.send_response(200)
                self.end_headers()

            def log_message(self, format, *args):
                pass

        class UnixHTTPServer(socketserver.UnixStreamServer):
            allow_reuse_address = True

        # Keep socket path short (< 104 chars on macOS/Linux)
        sock_dir = Path(tempfile.mkdtemp(prefix="prism-tc-"))
        self.addCleanup(shutil.rmtree, sock_dir, True)
        sock_path = sock_dir / "prismd.sock"

        # Copy helper into temp repo
        helper_src = Path(__file__).resolve().parents[1] / "scripts/cmux-next/swift_typecheck_prism_cache.py"
        helper_dst = self.root / "scripts/cmux-next/swift_typecheck_prism_cache.py"
        helper_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(helper_src, helper_dst)

        # Fake swift must support `swift --version` cleanly without logging to calls
        swift = self.root / "swift"
        swift.write_text(
            "#!/bin/sh\n"
            "if [ \"$1\" = \"--version\" ]; then echo \"Apple Swift version 6.4.2\"; exit 0; fi\n"
            "cat >/dev/null\n"
            "printf '%s\n' \"$*\" >> calls\n"
        )
        swift.chmod(0o755)

        pkg = self.root / "Packages/macOS/CmuxNext"
        for tgt in ("Alpha", "Beta"):
            f = pkg / "Sources" / tgt / "File.swift"
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(f"public let {tgt}Val = 1\n")
        (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
        (pkg / "ci-target-graph.json").write_text(json.dumps({
            "targets": {
                "Alpha": {"kind": "regular", "targets": []},
                "Beta": {"kind": "regular", "targets": []},
            }
        }))
        subprocess.run(["git", "add", "Packages", "scripts"], cwd=self.root, check=True)
        self.commit()
        # Clean untracked helper files from repo so overlay check sees a clean tree
        (self.root / "swift").rename(sock_dir / "swift")
        self.env["PATH"] = f"{sock_dir}:{os.environ['PATH']}"
        for k in ("GITHUB_ACTIONS", "CMUX_PRISMD_DISABLE", "CMUX_PRISM_DAEMON",
                  "CMUX_SWIFT_TYPECHECK_NO_PRISM_CACHE", "CMUX_SWIFT_TYPECHECK_PRISM_WRITE"):
            self.env.pop(k, None)
        self.env["RUNNER_TEMP"] = str(sock_dir)
        self.env["PRISM_DAEMON_SOCKET"] = str(sock_path)
        calls_file = sock_dir / "calls"
        (sock_dir / "swift").write_text(
            "#!/bin/sh\n"
            "if [ \"$1\" = \"--version\" ]; then echo \"Apple Swift version 6.4.2\"; exit 0; fi\n"
            "cat >/dev/null\n"
            f"printf '%s\n' \"$*\" >> {calls_file}\n"
        )
        (sock_dir / "swift").chmod(0o755)

        server = UnixHTTPServer(str(sock_path), MockPrismHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(server.shutdown)
        self.addCleanup(server.server_close)

        # 1. Cold miss: builds both Alpha and Beta and records both in prismd.
        r1 = self.check_targets("HEAD^")
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertEqual(len(calls_file.read_text().splitlines()), 2)
        self.assertEqual(len(store), 2)

        # 2. Repeat on identical tree: 100% prismd hit, ZERO swift build invocations!
        calls_file.unlink()
        r2 = self.check_targets("HEAD^")
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        self.assertFalse(calls_file.exists(), "expected zero swift builds on 100% prismd hit")
        self.assertIn("2 cached via prismd", r2.stdout)

        # 3. Edit ONLY Beta in a new commit: Alpha hits prismd, ONLY Beta builds!
        (pkg / "Sources/Beta/File.swift").write_text("public let BetaVal = 2\n")
        subprocess.run(["git", "add", "Packages/macOS/CmuxNext/Sources/Beta/File.swift"], cwd=self.root, check=True)
        self.commit()
        r3 = self.check_targets("HEAD~2")
        self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
        self.assertEqual(calls_file.read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext --target Beta -debug-info-format none --disable-index-store",
        ])
        self.assertIn("typecheck ok: Alpha (cached via prismd)", r3.stdout)
        self.assertIn("1 cached via prismd", r3.stdout)

        # 4. Explicit disable via PRISM_DAEMON_SOCKET="" bypasses cache cleanly.
        calls_file.unlink()
        self.env["PRISM_DAEMON_SOCKET"] = ""
        r4 = self.check_targets("HEAD~2")
        self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
        self.assertEqual(len(calls_file.read_text().splitlines()), 2)


    def test_local_disk_l1_fallback_without_prismd(self):
        import shutil
        work_dir = Path(tempfile.mkdtemp(prefix="swift-tc-local-"))
        self.addCleanup(shutil.rmtree, work_dir, True)
        cache_dir = work_dir / "ac"

        helper_src = Path(__file__).resolve().parents[1] / "scripts/cmux-next/swift_typecheck_prism_cache.py"
        helper_dst = self.root / "scripts/cmux-next/swift_typecheck_prism_cache.py"
        helper_dst.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(helper_src, helper_dst)

        pkg = self.root / "Packages/macOS/CmuxNext"
        for tgt in ("Alpha", "Beta"):
            f = pkg / "Sources" / tgt / "File.swift"
            f.parent.mkdir(parents=True, exist_ok=True)
            f.write_text(f"public let {tgt}Val = 1\n")
        (pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n")
        (pkg / "ci-target-graph.json").write_text(json.dumps({
            "targets": {
                "Alpha": {"kind": "regular", "targets": []},
                "Beta": {"kind": "regular", "targets": []},
            }
        }))
        subprocess.run(["git", "add", "Packages", "scripts"], cwd=self.root, check=True)
        self.commit()
        (self.root / "swift").unlink()

        calls_file = work_dir / "calls"
        fake_swift = work_dir / "swift"
        fake_swift.write_text(
            "#!/bin/sh\n"
            'if [ "$1" = "--version" ]; then echo "Apple Swift version 6.4.2"; exit 0; fi\n'
            "cat >/dev/null\n"
            f'printf "%s\\n" "$*" >> {calls_file}\n'
        )
        fake_swift.chmod(0o755)

        self.env["PATH"] = f"{work_dir}:{os.environ['PATH']}"
        for k in ("GITHUB_ACTIONS", "PRISM_DAEMON_SOCKET", "CMUX_PRISMD_SOCKET",
                  "CMUX_PRISMD_DISABLE", "CMUX_PRISM_DAEMON",
                  "CMUX_SWIFT_TYPECHECK_NO_PRISM_CACHE", "CMUX_SWIFT_TYPECHECK_NO_LOCAL_CACHE",
                  "CMUX_SWIFT_TYPECHECK_PRISM_WRITE"):
            self.env.pop(k, None)
        self.env["HOME"] = str(work_dir)
        self.env["RUNNER_TEMP"] = str(work_dir)
        # Point PRISM_DAEMON_SOCKET at a nonexistent socket so hosts running prismd
        # (like the Linux test pool) still deterministically exercise the local L1 fallback.
        self.env["PRISM_DAEMON_SOCKET"] = str(work_dir / "absent-prismd.sock")
        self.env["CMUX_SWIFT_TYPECHECK_LOCAL_CACHE_DIR"] = str(cache_dir)

        # 1. Cold miss (no prismd running): builds Alpha & Beta and populates local disk L1.
        r1 = self.check_targets("HEAD^")
        self.assertEqual(r1.returncode, 0, r1.stdout + r1.stderr)
        self.assertEqual(len(calls_file.read_text().splitlines()), 2)
        cached_files = list(cache_dir.glob("*/*.json"))
        self.assertEqual(len(cached_files), 2)

        # 2. Repeat on identical tree: 100% local L1 hit, ZERO swift builds!
        calls_file.unlink()
        r2 = self.check_targets("HEAD^")
        self.assertEqual(r2.returncode, 0, r2.stdout + r2.stderr)
        self.assertFalse(calls_file.exists(), "expected zero swift builds on 100% local L1 hit")
        self.assertIn("2 cached via prismd", r2.stdout)

        # 3. Edit ONLY Beta: Alpha hits local L1, ONLY Beta builds!
        (pkg / "Sources/Beta/File.swift").write_text("public let BetaVal = 2\n")
        subprocess.run(["git", "add", "Packages/macOS/CmuxNext/Sources/Beta/File.swift"], cwd=self.root, check=True)
        self.commit()
        r3 = self.check_targets("HEAD~2")
        self.assertEqual(r3.returncode, 0, r3.stdout + r3.stderr)
        self.assertEqual(calls_file.read_text().splitlines(), [
            "build --package-path Packages/macOS/CmuxNext --target Beta -debug-info-format none --disable-index-store",
        ])

        # 4. Explicit disable via CMUX_SWIFT_TYPECHECK_LOCAL_CACHE_DIR="" bypasses local L1.
        calls_file.unlink()
        self.env["CMUX_SWIFT_TYPECHECK_LOCAL_CACHE_DIR"] = ""
        r4 = self.check_targets("HEAD~2")
        self.assertEqual(r4.returncode, 0, r4.stdout + r4.stderr)
        self.assertEqual(len(calls_file.read_text().splitlines()), 2)

if __name__ == "__main__":
    unittest.main()
