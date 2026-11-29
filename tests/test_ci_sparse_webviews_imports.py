#!/usr/bin/env python3
"""A sparse checkout that builds webviews/ carries every file outside webviews/ that webviews imports.

webviews imports files across package roots (web/data/model-catalog/*.json, schemas/**, Packages/**
fixtures). A workflow job that checks out `/webviews/` with a non-cone `sparse-checkout` and then
builds it (gallery:build, the first-user journey) must list those files too, or the bundler dies on
"Could not resolve". cmux#62023 made webviews/src/agent-session/acpmux/failureCopy.ts import
web/services/upstreamError.ts; gallery-advisory.yml's capture job listed only web/data/model-catalog/,
so every webviews PR's gallery capture rendered zero frames (job 141181403148).

The imports come from scripts/cmux-next/web-bundle-key.py's own reader (the one the bundle key and the
publish job's dynamic sparse step already use), widened to gallery entries, since these jobs build
the gallery too. Tests and benches are still left out: these jobs do not run them. Git decides what a
list checks out (tests/test_ci_sparse_checkout_imports.py's oracle). There is no allowlist.

Run: python3 -I tests/test_ci_sparse_webviews_imports.py
"""

from __future__ import annotations

import importlib.util
import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]


def _load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


sparse = _load("sparse_oracle", ROOT / "tests/test_ci_sparse_checkout_imports.py")
key = _load("web_bundle_key", ROOT / "scripts/cmux-next/web-bundle-key.py")

# A job builds webviews when a run step does one of these.
BUILDS = re.compile(r"gallery:build|journey:first-user")
# A job that fills in the key's inputs at run time (cmux-next-web-bundle-publish.yml) needs no static list.
DYNAMIC = "web-bundle-key.py . --inputs"


def webviews_imports(root: Path) -> set[str]:
    """Files outside webviews/ that webviews' shipped code and gallery entries import."""
    saved = key.UNSCANNED
    key.UNSCANNED = re.compile(r"(^webviews/(test|bench)/)|(\.(test|spec)\.[a-z]+$)")
    try:
        found = key.imported_inputs(str(root))
    finally:
        key.UNSCANNED = saved
    files: set[str] = set()
    for spec in found:
        if spec.startswith(":(glob)"):
            files.update(key.git_files(str(root), [spec]))
        elif (root / spec).is_file():
            files.add(spec)
    return files


def building_lists(root: Path):
    """(workflow, job, entries) for each non-cone `/webviews/` list of a job that builds webviews."""
    for wf in sorted((root / ".github/workflows").glob("*.yml")):
        doc = yaml.safe_load(wf.read_text()) or {}
        for name, job in (doc.get("jobs") or {}).items():
            steps = job.get("steps") or []
            runs = "\n".join(str(s.get("run", "")) for s in steps)
            if not BUILDS.search(runs) or DYNAMIC in runs:
                continue
            for step in steps:
                with_ = step.get("with") or {}
                raw = with_.get("sparse-checkout")
                if not raw or str(with_.get("sparse-checkout-cone-mode", True)).lower() != "false":
                    continue
                entries = sparse.sparse_entries(raw)
                if "/webviews/" in entries:
                    yield wf.name, name, entries


class SparseWebviewsImports(unittest.TestCase):
    def test_lists_carry_webviews_imports(self):
        imports = webviews_imports(ROOT)
        self.assertIn("web/data/model-catalog/snapshot.json", imports, "the import reader found nothing")
        checked = 0
        problems = []
        for wf, job, entries in building_lists(ROOT):
            checked += 1
            missing = sorted(imports - sparse.checked_out(entries, imports, ROOT))
            if missing:
                problems.append(f"{wf} job {job} lacks: " + ", ".join(missing))
        self.assertGreater(checked, 0, "no webviews-building sparse list found")
        self.assertEqual(problems, [], "add each file (or its folder) to the job's sparse-checkout list:\n" + "\n".join(problems))

    def test_reader_sees_a_new_cross_root_import(self):
        import tempfile, subprocess
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "webviews/src").mkdir(parents=True)
            (root / "web/services").mkdir(parents=True)
            (root / "web/data/model-catalog").mkdir(parents=True)
            (root / "web/services/x.ts").write_text("export const x = 1;\n")
            (root / "web/data/model-catalog/snapshot.json").write_text("{}\n")
            (root / "webviews/src/a.ts").write_text('import { x } from "../../web/services/x";\n')
            (root / "webviews/src/b.gallery.ts").write_text('import s from "../../web/data/model-catalog/snapshot.json";\n')
            (root / "webviews/src/c.test.ts").write_text('import "../../web/never.ts";\n')
            for args in (["init", "-q"], ["add", "-A"]):
                subprocess.run(["git", *args], cwd=root, check=True)
            self.assertEqual(webviews_imports(root), {"web/services/x.ts", "web/data/model-catalog/snapshot.json"})
            entries = ["/webviews/", "/web/data/model-catalog/"]
            self.assertEqual(sparse.checked_out(entries, {"web/services/x.ts"}, root), frozenset())


if __name__ == "__main__":
    unittest.main()
