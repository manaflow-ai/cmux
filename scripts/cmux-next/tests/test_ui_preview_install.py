#!/usr/bin/env python3
"""The gallery worker rebuilds ignored web artifacts when a resident sparse tree lost one."""
from __future__ import annotations

import importlib.util
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("ui_preview_worker", ROOT / "ui-preview-worker.py")
upw = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upw)


class FakeWorker:
    @staticmethod
    def bun() -> str:
        return "bun"


class GeneratedArtifacts(unittest.TestCase):
    @staticmethod
    def write_artifacts(tree: Path, missing: set[str]) -> None:
        for path in (*upw.GALLERY_GENERATED_ARTIFACTS, upw.GITHUB_REFS_ARTIFACT):
            if path in missing:
                continue
            output = tree / path
            output.parent.mkdir(parents=True, exist_ok=True)
            output.write_text("generated\n")

    def test_missing_gallery_artifact_forces_regeneration(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp)
            (tree / "bun.lock").write_text("lock\n")
            (tree / "webviews/node_modules").mkdir(parents=True)
            self.write_artifacts(tree, {"webviews/src/gallery/generated/strings.json"})
            gallery = upw.Gallery.__new__(upw.Gallery)
            gallery.tree = tree
            gallery.worker = FakeWorker()
            gallery.lock_hash = "lock-hash"

            def fake_git(_tree, command, *args, **kwargs):
                if command == "hash-object":
                    return "lock-hash"
                if command == "ls-tree":
                    return "100644 blob source webviews/src/gallery/Localizable.xcstrings\n"
                raise AssertionError(command)

            with patch.object(upw, "git", side_effect=fake_git):
                gallery.strings_hash = gallery.strings_digest()
                with patch.object(upw, "run") as run:
                    gallery.install()

            self.assertEqual(
                [call.args[0] for call in run.call_args_list],
                [
                    ["bun", upw.STRINGS_GENERATOR, "--best-effort"],
                    ["bun", upw.GITHUB_REFS_GENERATOR, "--best-effort"],
                ],
            )

    def test_missing_github_refs_artifact_forces_regeneration(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp)
            (tree / "bun.lock").write_text("lock\n")
            (tree / "webviews/node_modules").mkdir(parents=True)
            self.write_artifacts(tree, {upw.GITHUB_REFS_ARTIFACT})
            gallery = upw.Gallery.__new__(upw.Gallery)
            gallery.tree = tree
            gallery.worker = FakeWorker()
            gallery.lock_hash = "lock-hash"

            def fake_git(_tree, command, *args, **kwargs):
                if command == "hash-object":
                    return "lock-hash"
                if command == "ls-tree":
                    return "100644 blob source webviews/src/gallery/Localizable.xcstrings\n"
                raise AssertionError(command)

            with patch.object(upw, "git", side_effect=fake_git):
                gallery.strings_hash = gallery.strings_digest()
                with patch.object(upw, "run") as run:
                    gallery.install()

            run.assert_called_once()
            self.assertEqual(run.call_args.args[0], ["bun", upw.GITHUB_REFS_GENERATOR, "--best-effort"])

    def test_existing_github_refs_artifact_is_revalidated(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tree = Path(tmp)
            (tree / "bun.lock").write_text("lock\n")
            (tree / "webviews/node_modules").mkdir(parents=True)
            self.write_artifacts(tree, set())
            gallery = upw.Gallery.__new__(upw.Gallery)
            gallery.tree = tree
            gallery.worker = FakeWorker()
            gallery.lock_hash = "lock-hash"

            def fake_git(_tree, command, *args, **kwargs):
                if command == "hash-object":
                    return "lock-hash"
                if command == "ls-tree":
                    return "100644 blob source webviews/src/gallery/Localizable.xcstrings\n"
                raise AssertionError(command)

            with patch.object(upw, "git", side_effect=fake_git):
                gallery.strings_hash = gallery.strings_digest()
                with patch.object(upw, "run") as run:
                    gallery.install()

            run.assert_called_once()
            self.assertEqual(run.call_args.args[0], ["bun", upw.GITHUB_REFS_GENERATOR, "--best-effort"])


if __name__ == "__main__":
    unittest.main()
