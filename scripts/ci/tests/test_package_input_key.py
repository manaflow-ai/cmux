"""Compare indexed Swift package keys with the original path-union formula and guard UNRELATED_PREFIXES."""
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import package_input_key as keys
import select_package_tests as selector


def reference(root, names, entries, extras):
    dirs = keys.package_dirs(root)
    prefixes = {n: keys.input_prefixes(root, n, dirs) for n in dirs}
    globs = {n: keys.input_globs(root, n, dirs) for n in dirs}
    known = set().union(*prefixes.values()) if prefixes else set()
    known_globs = set().union(*globs.values()) if globs else set()
    shared = sorted(
        (p, v) for p, v in entries.items()
        if any(selector.under(p, g.rstrip("/") + "/") for g in keys.GLOBAL_INPUTS)
        or not (p.startswith("Packages/")
                or any(selector.under(p, k) for k in known)
                or any(selector.matches_glob(p, g) for g in known_globs)
                or p.startswith(keys.UNRELATED_PREFIXES) or p.endswith(keys.UNRELATED_SUFFIXES))
    )
    common = keys.digest(keys.VERSION, sorted(extras), shared)
    return {n: keys.digest(common, n, sorted(
        (p, v) for p, v in entries.items()
        if any(selector.under(p, k) for k in prefixes[n])
        or any(selector.matches_glob(p, g) for g in globs[n])
    )) for n in names}


class PackageIndex(unittest.TestCase):
    def test_equivalent_across_selections_and_edits(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            for name, paths in {"A": ["../B", "../../../vendor", "../../../vendor/sub"],
                                "B": ["../A", "../../../ghostty"],
                                "C": ["../../../other"]}.items():
                folder = root / "Packages/macOS" / name
                folder.mkdir(parents=True)
                (folder / "Package.swift").write_text(" ".join(f'.package(path: "{p}")' for p in paths))
            paths = ["vendor/sub/source", "vendor/sub/a.md", "vendor2/main", "ghostty", "other/a",
                     "Packages/macOS/A/A.swift", "Packages/macOS/C/C.swift", "Packages/X",
                     "scripts/ci/package_input_key.py", "docs/note.md", "images/cmux-vm/auto-roll.json",
                     "webviews/src/app.tsx", "π/unknown"]
            extras = ["swift=6.4", "arch=arm64"]
            for edit in [None, *paths]:
                entries = {p: ("new" if p == edit else "base") for p in paths}
                for names in (["A", "B", "C"], ["B"], ["C"], []):
                    with patch.object(keys, "tree_entries", return_value=entries):
                        self.assertEqual(keys.package_keys(root, names, extras),
                                         reference(root, names, entries, extras), (edit, names))


class UnrelatedPrefixesSafetyTests(unittest.TestCase):
    def _make_repo(self, root: Path) -> None:
        layout = {
            "Packages/Shared/CmuxDeviceHub": "",
            "Packages/macOS/CmuxNext": '.package(path: "../../Shared/CmuxDeviceHub")\n',
            "Packages/macOS/Loner": "",
            "Packages/Shared/Dependent": '.package(path: "../CmuxDeviceHub")\n',
        }
        for rel, manifest in layout.items():
            folder = root / rel
            folder.mkdir(parents=True)
            (folder / "Package.swift").write_text(manifest, encoding="utf-8")

    def _keys_for(self, root: Path, entries: dict[str, str], names: list[str]) -> dict[str, str]:
        with patch.object(keys, "tree_entries", return_value=entries):
            actual = keys.package_keys(root, names, ["swift=6.4"])
            self.assertEqual(actual, reference(root, names, entries, ["swift=6.4"]))
            return actual

    def test_unrelated_high_churn_prefixes_do_not_bust_any_swift_package(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            self._make_repo(root)
            names = ["CmuxDeviceHub", "CmuxNext", "Loner", "Dependent"]
            unrelated_paths = [
                "images/cmux-vm/auto-roll.json",
                "images/cmux-vm/apt-debs.ts",
                "webviews/src/pages/home/App.tsx",
                "webviews/src/pages/home/sub/main.tsx",
                "webviews/src/components/Button.tsx",
                "cloud-ts/apps/cmux-bridge/src/index.ts",
                "cmux-next-android/app/src/Main.kt",
                "release-notes/next/2026-12-27.md",
                "backend/apps/api/src/index.ts",
                "server/prototype/linux/build.sh",
                "services/conversation-sim/index.ts",
                "clients/ts/cloud/src/index.ts",
                "deploy/helm/Chart.yaml",
                "evals/best-of-n/run.py",
                "vault/index.ts",
                "mux/src/main.rs",
                "cmux-browser/src/main.ts",
                "cmux-screen/src/lib.rs",
                "agent-chat/src/index.ts",
                "experiments/cmux-vnc-ios/project.yml",
                "capture-scratch/replay/manifest.json",
                "cmux-next-exact/README.txt",
                "markdown-obsidian-parity/screenshots/a.png",
                ".agents/skills",
                ".asc/workflow.json",
                ".greptile/config.json",
                ".lane-notes/baseline.txt",
            ]
            base_entries = {p: "v1" for p in unrelated_paths}
            base_entries["Packages/macOS/Loner/Loner.swift"] = "v1"
            base_keys = self._keys_for(root, base_entries, names)

            for path in unrelated_paths:
                mutated = dict(base_entries)
                mutated[path] = "v2"
                self.assertEqual(self._keys_for(root, mutated, names), base_keys, f"{path} should not bust keys")
                self.assertEqual(selector.select(root, names, [path]), [], f"{path} should not select packages")

    def test_referenced_prefixes_stay_out_of_unrelated_and_invalidate_all_packages(self):
        must_stay_out = (
            "persisted-formats/",
            "schemas/",
            "art/",
            "samples/",
            "first-party-apps/",
            "plans/",
            "design/",
            "config/",
            "Native/",
            "cmux-next-ios/",
            "vendor/",
            "ci/",
            "App/",
            "Assets.xcassets/",
            "Prototypes/",
        )
        for prefix in must_stay_out:
            self.assertNotIn(prefix, selector.UNRELATED_PREFIXES, f"{prefix} is referenced by Swift packages/tests")

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            self._make_repo(root)
            names = ["CmuxDeviceHub", "CmuxNext", "Loner", "Dependent"]
            referenced_paths = [
                "persisted-formats/conversation-history-database/v1.json",
                "schemas/settings/settings-schema.json",
                "art/manifest.json",
                "samples/apps/demo/manifest.json",
                "first-party-apps/cloud/manifest.json",
                "plans/cmux-next/daemon-capabilities.json",
                "design/cmux-icon-chevron.png",
                "config/ghostty/themes/default",
                "Native/Thing/lib.rs",
                "cmux-next-ios/contract/telemetry/latency_window.json",
                "ci/steps.toml",
            ]
            base_entries = {p: "v1" for p in referenced_paths}
            base_keys = self._keys_for(root, base_entries, names)

            for path in referenced_paths:
                mutated = dict(base_entries)
                mutated[path] = "v2"
                changed = {n for n in names if self._keys_for(root, mutated, names)[n] != base_keys[n]}
                self.assertEqual(changed, set(names), f"{path} must invalidate all packages")
                self.assertEqual(selector.select(root, names, [path]), names, f"{path} must select all packages")

    def test_webviews_extra_inputs_invalidate_only_owning_packages_and_dependents(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            self._make_repo(root)
            names = ["CmuxDeviceHub", "CmuxNext", "Loner", "Dependent"]
            entries = {
                "webviews/src/ui/deviceGlyphKinds.json": "v1",
                "webviews/src/gallery/golden/looks.json": "v1",
                "webviews/src/pages/home/main.tsx": "v1",
                "webviews/src/pages/home/helper.ts": "v1",
                "Packages/macOS/Loner/Sources/Loner.swift": "v1",
            }
            base_keys = self._keys_for(root, entries, names)

            # DeviceGlyphGeneratorPlugin input affects CmuxDeviceHub, its dependents, and CmuxNext — never Loner.
            e_glyph = dict(entries, **{"webviews/src/ui/deviceGlyphKinds.json": "v2"})
            changed_glyph = {n for n in names if self._keys_for(root, e_glyph, names)[n] != base_keys[n]}
            self.assertEqual(changed_glyph, {"CmuxDeviceHub", "CmuxNext", "Dependent"})
            self.assertEqual(selector.select(root, names, ["webviews/src/ui/deviceGlyphKinds.json"]),
                             ["CmuxDeviceHub", "CmuxNext", "Dependent"])

            # CmuxNext-only webviews fixture affects ONLY CmuxNext.
            e_looks = dict(entries, **{"webviews/src/gallery/golden/looks.json": "v2"})
            changed_looks = {n for n in names if self._keys_for(root, e_looks, names)[n] != base_keys[n]}
            self.assertEqual(changed_looks, {"CmuxNext"})
            self.assertEqual(selector.select(root, names, ["webviews/src/gallery/golden/looks.json"]), ["CmuxNext"])

            # PageDevServerTests glob webviews/src/pages/*/main.tsx affects ONLY CmuxNext (edit, add, delete).
            e_page_edit = dict(entries, **{"webviews/src/pages/home/main.tsx": "v2"})
            changed_page = {n for n in names if self._keys_for(root, e_page_edit, names)[n] != base_keys[n]}
            self.assertEqual(changed_page, {"CmuxNext"})
            self.assertEqual(selector.select(root, names, ["webviews/src/pages/home/main.tsx"]), ["CmuxNext"])

            e_page_add = dict(entries, **{"webviews/src/pages/new-page/main.tsx": "v1"})
            changed_add = {n for n in names if self._keys_for(root, e_page_add, names)[n] != base_keys[n]}
            self.assertEqual(changed_add, {"CmuxNext"})

            # Non-main.tsx files under webviews/src/pages/ do NOT invalidate any package.
            e_helper = dict(entries, **{"webviews/src/pages/home/helper.ts": "v2"})
            self.assertEqual(self._keys_for(root, e_helper, names), base_keys)
            self.assertEqual(selector.select(root, names, ["webviews/src/pages/home/helper.ts"]), [])

            # Packages/... edits still invalidate only the touched package and its transitive dependents.
            e_pkg = dict(entries, **{"Packages/macOS/Loner/Sources/Loner.swift": "v2"})
            changed_pkg = {n for n in names if self._keys_for(root, e_pkg, names)[n] != base_keys[n]}
            self.assertEqual(changed_pkg, {"Loner"})
            self.assertEqual(selector.select(root, names, ["Packages/macOS/Loner/Sources/Loner.swift"]), ["Loner"])

    def test_global_inputs_include_swift_test_product_and_are_unique(self):
        self.assertIn("scripts/ci/swift_test_product.py", selector.GLOBAL_INPUTS)
        self.assertEqual(len(selector.GLOBAL_INPUTS), len(set(selector.GLOBAL_INPUTS)))

    def test_fast_skip_and_dir_cache_match_reference_on_mixed_tree(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            self._make_repo(root)
            names = ["CmuxDeviceHub", "CmuxNext", "Loner", "Dependent"]
            entries = {
                "docs/a.md": "1",
                "docs/deep/b.md": "2",
                "cmux-tui/crates/foo/src/lib.rs": "3",
                "tests/test_x.py": "4",
                "cloud-ts/apps/api/index.ts": "5",
                "images/cmux-vm/auto-roll.json": "6",
                "webviews/src/ui/deviceGlyphKinds.json": "7",
                "webviews/src/pages/home/main.tsx": "8",
                "webviews/src/pages/home/other.ts": "9",
                "Packages/macOS/CmuxNext/Sources/A.swift": "10",
                "Packages/macOS/CmuxNext/Sources/B.swift": "11",
                "Packages/Shared/CmuxDeviceHub/Sources/H.swift": "12",
                "scripts/ci/swift_test_product.py": "13",
                "unclassified/custom.dat": "14",
            }
            actual = self._keys_for(root, entries, names)
            self.assertEqual(actual, reference(root, names, entries, ["swift=6.4"]))


if __name__ == "__main__":
    unittest.main()
