#!/usr/bin/env python3
"""scripts/measure/ui_proof_look_plan.py: the cmux/ui-proof look builds only for a Swift change or a record=.

Leo, 2026-12-15: the gate look uses the published NIGHTLY plus hot-verify, with no build. A webviews-only change
(cmux#83006: the Settings visual choice editors) has no build step; a Swift change still builds and swaps."""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


def load(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


look_plan = load("ui_proof_look_plan", ROOT / "scripts/measure/ui_proof_look_plan.py")
sys.path.insert(0, str(ROOT / "scripts/cmux-next"))
live_apply = load("live_apply", ROOT / "scripts/cmux-next/live_apply.py")
HEAD = "d" * 40
SWIFT_REASONS = {"swift-live": "Swift", "rebuild": "Swift, resources or manifests"}  # hot-verify.py REASONS

# cmux#83006's own files (2026-12-14): Settings editors, CSS and tests under webviews/.
PR_83006 = [
    "webviews/src/pages/settings/editors.test.tsx",
    "webviews/src/pages/settings/editors/Editor.tsx",
    "webviews/src/pages/settings/editors/VisualChoiceEditor.tsx",
    "webviews/src/pages/settings/editors/editorFaceKind.ts",
    "webviews/src/pages/settings/editors/visualChoiceKeys.ts",
    "webviews/src/pages/settings/look.css",
    "webviews/src/pages/settings/settingsControls.gallery.tsx",
    "webviews/src/pages/settings/visualChoice.test.tsx",
]
SWIFT_DIFF = ["Packages/macOS/CmuxNext/Sources/CmuxNextApp/Settings/SettingsWindow.swift"]


def plan_of(paths: list[str], layers: list[str]) -> dict:
    """A hot-verify plan's build part for paths, as hot-verify.py plan makes it from hot-apply's classification."""
    files = live_apply.classify_paths([("M", path) for path in paths])["files"]
    build = {SWIFT_REASONS[kind]: files[kind] for kind in SWIFT_REASONS if files.get(kind)}
    return {"layers": layers, "needs_build": bool(build), "build": build}


class LookPlanTest(unittest.TestCase):
    def test_a_webviews_only_change_has_no_build_step(self):
        planned = plan_of(PR_83006, ["web"])
        self.assertFalse(planned["needs_build"], planned)
        self.assertEqual(look_plan.decide(planned, HEAD), {"mode": "nightly", "onto": HEAD, "rust": False})

    def test_web_and_rust_layers_take_no_build_either(self):
        planned = {"layers": ["web", "rust"], "needs_build": False, "build": {}, "daemon_from": "a" * 40}
        got = look_plan.decide(planned, HEAD)
        self.assertEqual((got["mode"], got["rust"]), ("nightly", True))

    def test_a_swift_change_builds(self):
        planned = plan_of(SWIFT_DIFF, [])
        self.assertTrue(planned["needs_build"], planned)
        self.assertEqual(look_plan.decide(planned, HEAD)["mode"], "swap")

    def test_record_builds_even_without_swift(self):
        self.assertEqual(look_plan.decide(plan_of(PR_83006, ["web"]), HEAD, record=True)["mode"], "swap")

    def test_a_build_no_swap_carries_is_refused(self):
        planned = {"layers": [], "needs_build": True, "build": {"Swift": ["a.swift"], "FFI": ["x.rs"]}}
        self.assertEqual(look_plan.decide(planned, HEAD)["mode"], "refuse")

    def test_cli_prints_mode_onto_rust(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "plan.json"
            path.write_text(json.dumps({"layers": ["web"], "needs_build": False, "build": {}}))
            out = subprocess.run([sys.executable, "-I", str(ROOT / "scripts/measure/ui_proof_look_plan.py"),
                                  str(path), HEAD], capture_output=True, text=True, check=True).stdout
            self.assertEqual(out.split(), ["nightly", HEAD, "0"])

    def test_the_script_builds_only_in_swap_mode(self):
        """ui-proof-look.sh: swap-binary.sh build and cargo run only under mode swap; a nightly look passes no
        --head-app, so hot-verify look puts the web and rust layers into NIGHTLY's own copy."""
        text = (ROOT / "scripts/measure/ui-proof-look.sh").read_text()
        self.assertIn("ui_proof_look_plan.py", text)
        gate = text.index('\nif [[ "$mode" == swap ]]; then\n')
        end = text.index('\nelse\n  echo "UPL-BUILD none', gate)
        for build in ('"$tool" build "$onto"', '"$tool" build "$commit"', "cargo build --release"):
            self.assertLess(gate, text.index(build))
            self.assertLess(text.index(build), end)
        self.assertIn('head_args=(--head-app "$head_app")', text)


if __name__ == "__main__":
    unittest.main()
