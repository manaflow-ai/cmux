#!/usr/bin/env python3
"""ui-preview-worker.py's warm .build stays one build's size: the native build system's tree goes once swiftbuild owns
the package, and the build flags keep debug info out of it."""
from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("ui_preview_worker", ROOT / "ui-preview-worker.py")
upw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upw)


def package(tmp: str, debug_link: str | None) -> Path:
    build = Path(tmp, ".build")
    (build / "out/Products/Debug").mkdir(parents=True)
    (build / "arm64-apple-macosx/debug").mkdir(parents=True)
    (build / "arm64-apple-macosx/debug/Shell.o").write_bytes(b"o")
    if debug_link:
        (build / "debug").symlink_to(debug_link)
    return build


class StaleBuildTrees(unittest.TestCase):
    def test_the_native_tree_goes_once_debug_points_into_out(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            build = package(tmp, "out/Products/Debug")
            self.assertEqual(upw.drop_stale_build_trees(Path(tmp)), [build / "arm64-apple-macosx"])
            self.assertFalse((build / "arm64-apple-macosx").exists())
            self.assertTrue((build / "out/Products/Debug").is_dir())

    def test_a_native_build_keeps_its_tree(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            build = package(tmp, "arm64-apple-macosx/debug")
            self.assertEqual(upw.drop_stale_build_trees(Path(tmp)), [])
            self.assertTrue((build / "arm64-apple-macosx/debug/Shell.o").is_file())

    def test_a_package_never_built_keeps_everything(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            build = package(tmp, None)
            self.assertEqual(upw.drop_stale_build_trees(Path(tmp)), [])
            self.assertTrue((build / "arm64-apple-macosx").is_dir())

    def test_out_over_its_cap_goes_and_under_it_stays(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            build = package(tmp, "out/Products/Debug")
            self.assertEqual(upw.cap_build_out(Path(tmp), cap=100, size=lambda p: 50), 0)
            self.assertTrue((build / "out").is_dir())
            self.assertEqual(upw.cap_build_out(Path(tmp), cap=100, size=lambda p: 150), 150)
            self.assertFalse((build / "out").exists())
            self.assertTrue((build / "arm64-apple-macosx").is_dir())

    def test_the_cap_sits_under_the_host_sweeps_five_gib(self) -> None:
        self.assertLessEqual(upw.BUILD_OUT_CAP_BYTES, 5 * 1024**3)

    def test_no_debug_info(self) -> None:
        flags = upw.SWIFT_BUILD_FLAGS
        self.assertEqual(flags[flags.index("-debug-info-format") + 1], "none")



class WorkspaceArtifactHealing(unittest.TestCase):
    def test_prunes_missing_and_corrupt_xcframeworks_while_keeping_intact_and_out(self) -> None:
        import json
        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            build = package(tmp, "out/Products/Debug")
            ok_xcf = build / "artifacts/sparkle/Sparkle/Sparkle.xcframework"
            ok_xcf.mkdir(parents=True)
            (ok_xcf / "Info.plist").write_text("<plist/>", encoding="utf-8")
            missing_xcf = build / "artifacts/cmuxnext/CCmuxAppFFI/CCmuxAppFFI.xcframework"
            corrupt_xcf = build / "artifacts/cmuxghosttykit/GhosttyNextKit/GhosttyNextKit.xcframework"
            corrupt_xcf.mkdir(parents=True)  # empty dir: no Info.plist
            ws = build / "workspace-state.json"
            ws.write_text(json.dumps({
                "object": {
                    "artifacts": [
                        {"targetName": "Sparkle", "kind": {"xcframework": {}}, "path": str(ok_xcf)},
                        {"targetName": "CCmuxAppFFI", "kind": {"xcframework": {}}, "path": str(missing_xcf)},
                        {"targetName": "GhosttyNextKit", "kind": {"xcframework": {}}, "path": str(corrupt_xcf)},
                    ]
                },
                "version": 6,
            }), encoding="utf-8")

            pruned = upw.prune_missing_workspace_artifacts(pkg)
            self.assertEqual(pruned, ["CCmuxAppFFI", "GhosttyNextKit"])
            self.assertFalse(corrupt_xcf.exists())
            self.assertTrue((build / "out/Products/Debug").is_dir())
            updated = json.loads(ws.read_text(encoding="utf-8"))
            self.assertEqual([a["targetName"] for a in updated["object"]["artifacts"]], ["Sparkle"])
            # Idempotent once pruned
            self.assertEqual(upw.prune_missing_workspace_artifacts(pkg), [])

    def test_handles_missing_or_invalid_workspace_state_safely(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            pkg = Path(tmp)
            self.assertEqual(upw.prune_missing_workspace_artifacts(pkg), [])
            ws = pkg / ".build" / "workspace-state.json"
            ws.parent.mkdir(parents=True)
            ws.write_text("not json", encoding="utf-8")
            self.assertEqual(upw.prune_missing_workspace_artifacts(pkg), [])

if __name__ == "__main__":
    unittest.main()
