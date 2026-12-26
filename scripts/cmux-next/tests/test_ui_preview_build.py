#!/usr/bin/env python3
"""ui-preview-worker.py's warm .build stays one build's size: the native build system's tree goes once swiftbuild owns
the package, and the build flags keep debug info out of it."""
from __future__ import annotations

import importlib.util
import json
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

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


ONE, TWO = "a" * 40, "b" * 40


class TreeWorker(upw.Worker):
    """One worker process on a shared state: its checkout is a file, and its picture is what the build read there."""

    def __init__(self, state: Path) -> None:
        super().__init__(state, None, None, None, host="t")
        self.head = self.state / "HEAD"
        self.building, self.finish = threading.Event(), threading.Event()
        self.finish.set()

    def ensure_tree(self, tree, sparse, sha):
        self.head.write_text(sha)

    def tree_sha(self):
        return self.head.read_text()

    def build_shell(self, cold=False, product=upw.SHELL_PRODUCT):
        self.building.set()
        self.finish.wait(1)
        self.linked = self.head.read_text()

    def shoot_product(self, product, scenes, out):
        out.mkdir(parents=True)
        for s in scenes:
            (out / f"{s}.png").write_text(self.linked)
        return {s: f"{s}.png" for s in scenes}


class BuildTiedToSha(unittest.TestCase):
    """A picture is of the commit it names, or there is none."""

    def test_two_shoots_on_one_state_each_picture_their_own_commit(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            first, second = TreeWorker(Path(tmp)), TreeWorker(Path(tmp))
            first.finish.clear()
            shots: dict = {}
            a = threading.Thread(target=lambda: shots.update(one=first.swift_side(ONE, ["tabs"])))
            a.start()
            self.assertTrue(first.building.wait(5))
            b = threading.Thread(target=lambda: (shots.update(two=second.swift_side(TWO, ["tabs"])), first.finish.set()))
            b.start()  # before the lock, its checkout moved the tree under the first's build
            a.join(10)
            b.join(10)
            self.assertEqual(shots["one"]["tabs"]["system"].read_text(), ONE)
            self.assertEqual(shots["two"]["tabs"]["system"].read_text(), TWO)

    def test_a_tree_held_too_long_is_no_picture(self) -> None:
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(upw, "TREE_WAIT_S", 0):
            with TreeWorker(Path(tmp)).swift_tree_held():
                with self.assertRaisesRegex(upw.LookError, "another shoot held the Swift tree"):
                    TreeWorker(Path(tmp)).swift_side(ONE, ["tabs"])

    def test_a_tree_that_moved_is_no_picture(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            worker = TreeWorker(Path(tmp))
            with mock.patch.object(worker, "tree_sha", return_value=TWO):
                with self.assertRaisesRegex(upw.LookError, "was on bbbbbbbbbbbb after the shoot of aaaaaaaaaaaa"):
                    worker.swift_side(ONE, ["tabs"])
            self.assertFalse(worker.is_cached("swift", ONE, ["tabs"]))

    def test_a_shot_cached_before_builds_were_checked_is_shot_again(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            worker = TreeWorker(Path(tmp))
            old = worker.shot_dir("swift", ONE)
            old.mkdir(parents=True)
            (old / "tabs.png").write_text(TWO)
            (old / "index.json").write_text(json.dumps({"tabs": "tabs.png"}))
            self.assertFalse(worker.is_cached("swift", ONE, ["tabs"]))
            self.assertEqual(worker.swift_side(ONE, ["tabs"])["tabs"]["system"].read_text(), ONE)
            self.assertTrue(worker.is_cached("swift", ONE, ["tabs"]))

    def test_a_build_that_links_nothing_leaves_no_older_binary(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            worker = upw.Worker(Path(tmp), None, None, None, host="t")
            pkg = worker.swift_tree / upw.SHELL_PACKAGE
            products = package(str(pkg), "out/Products/Debug") / "out/Products/Debug"
            (pkg / "Package.swift").write_text(f'"{upw.SHELL_PRODUCT}"')
            (products / upw.SHELL_PRODUCT).write_text("the last commit's")
            with mock.patch.object(upw, "run", return_value=f"{products}\n"):
                worker.build_shell()
                with self.assertRaisesRegex(upw.LookError, "left no binary"):
                    worker.shoot_product(upw.SHELL_PRODUCT, ["tabs"], Path(tmp) / "out")


if __name__ == "__main__":
    unittest.main()
