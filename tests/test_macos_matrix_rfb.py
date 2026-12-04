#!/usr/bin/env python3
"""scripts/fuzz/macos-matrix/rfb.py: a chord spec becomes the keys the VNC client presses; and a fuzz run whose
palette never ran a command (scripts/fuzz/macos-matrix/vm.sh's verdict, fuzz.py's palette canary) is no PASS."""
from __future__ import annotations

import importlib.util
import json
import pathlib
import re
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[1]
RFB = ROOT / "scripts/fuzz/macos-matrix/rfb.py"
VM = ROOT / "scripts/fuzz/macos-matrix/vm.sh"
FUZZ = ROOT / "scripts/fuzz/macos-matrix/fuzz.py"
spec = importlib.util.spec_from_file_location("macos_matrix_rfb", RFB)
rfb = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rfb)


class ParseChord(unittest.TestCase):
    def test_a_named_key_is_one_key_not_its_letters(self) -> None:
        # Read letter by letter, "return" typed "retun" into the focused field and no palette step ran.
        for name in ("return", "esc", "tab", "down", "space", "backspace", "f5", "Return"):
            self.assertEqual(rfb.parse_chord(name), [name.lower()], name)

    def test_chords_and_glyphs(self) -> None:
        self.assertEqual(rfb.parse_chord("cmd+shift+p"), ["cmd", "shift", "p"])
        self.assertEqual(rfb.parse_chord("⇧⌘D"), ["shift", "cmd", "d"])
        self.assertEqual(rfb.parse_chord("⌘↩"), ["cmd", "return"])
        self.assertEqual(rfb.parse_chord("d"), ["d"])
        self.assertEqual(rfb.parse_chord("+"), ["+"])

    def test_every_tour_key_maps_to_keysyms(self) -> None:
        # Each name the tours press resolves to exactly one keysym per key.
        for spec_ in ("return", "esc", "down", "cmd+f", "cmd+shift+p", "opt+cmd+="):
            names = rfb.parse_chord(spec_)
            syms = [rfb.KEYSYM.get(n, ord(n) if len(n) == 1 else None) for n in names]
            self.assertNotIn(None, syms, spec_)


    def test_a_spec_that_is_not_one_key_is_refused(self) -> None:
        # The bug class: a spec read as several keys types letters into the focused field and the step "passes".
        for spec_ in ("retrun", "cmd+foo", "⌘K ⌘S", "escape key"):
            with self.assertRaises(ValueError, msg=spec_):
                rfb.chord_keysyms(spec_)
        self.assertEqual(rfb.parse_chord("⌃⇧Tab"), ["ctrl", "shift", "tab"])
        self.assertEqual(len(rfb.chord_keysyms("⌃⇧Tab")), 3)

    def test_every_key_the_fuzz_presses_is_one_key(self) -> None:
        # fuzz.py refuses its own tour and named keys at start when one is not one key (check_script_keys).
        src = FUZZ.read_text()
        chords = re.findall(r'_k\("([^"]+)"', src) + re.findall(r'vnc\.chord\("([^"]+)"\)', src)
        self.assertIn("return", chords)
        for c in chords:
            rfb.chord_keysyms(c)


def verdict_script() -> str:
    text = VM.read_text()
    start = text.index('python3 -I - "$RUN" "$MAJORS" "$SUITE" "$RESULTS" <<\'PY\'\n')
    body = text[text.index("\n", start) + 1:]
    return body[:body.index("\nPY\n")]


class FuzzVerdict(unittest.TestCase):
    def verdict(self, summary: dict) -> tuple[str, str]:
        with tempfile.TemporaryDirectory() as run:
            pathlib.Path(run, "15").mkdir()
            pathlib.Path(run, "15", "summary.json").write_text(json.dumps(summary))
            r = subprocess.run([sys.executable, "-I", "-", run, "15", "fuzz", ""], input=verdict_script(),
                               text=True, capture_output=True, timeout=60)
            return re.search(r"MATRIX VERDICT (\S+)", r.stdout).group(1), r.stdout

    BASE = {"os": "15.5", "steps": 200, "crashes": 0, "hangs": 0, "relaunches": 0, "faults": 0}

    def test_a_clean_run_whose_palette_ran_passes(self) -> None:
        ok = {**self.BASE, "harness_failed": [], "palette_canary": [{"ok": True, "at": "start"}]}
        self.assertEqual(self.verdict(ok)[0], "PASS")

    def test_a_dead_palette_fails_loudly(self) -> None:
        dead = {**self.BASE, "harness_failed": ["palette canary (start): 'New Workspace' ran no command (workspaces 1 -> 1)"],
                "palette_canary": [{"ok": False, "at": "start"}]}
        verdict, out = self.verdict(dead)
        self.assertEqual(verdict, "FAIL")
        self.assertIn("harness=palette canary", out)

    def test_a_summary_without_the_canary_is_no_pass(self) -> None:
        # An older fuzz.py checked nothing: its clean-looking summary must not pass.
        verdict, out = self.verdict(dict(self.BASE))
        self.assertEqual(verdict, "FAIL")
        self.assertIn("no palette canary", out)


def load_fuzz():
    """fuzz.py as a module (it imports rfb from its own folder)."""
    sys.path.insert(0, str(FUZZ.parent))
    try:
        spec_ = importlib.util.spec_from_file_location("macos_matrix_fuzz", FUZZ)
        mod = importlib.util.module_from_spec(spec_)
        spec_.loader.exec_module(mod)
        return mod
    finally:
        sys.path.remove(str(FUZZ.parent))


class InputCheck(unittest.TestCase):
    """26.3: Cmd+N with the right keysym added its workspace after the 2 s the check waited, so the run
    failed its input check though Command worked. A late workspace still proves the keysym."""

    def run_check(self, delay: float) -> dict:
        fuzz = load_fuzz()
        clock = {"t": 0.0}
        state = {"count": 1, "due": []}

        def sleep(s: float) -> None:
            clock["t"] += s

        def count(_g) -> int:
            state["count"] += sum(1 for t in state["due"] if t <= clock["t"])
            state["due"] = [t for t in state["due"] if t > clock["t"]]
            return state["count"]

        class Vnc:
            def chord(self, spec_: str) -> None:
                if spec_ == "cmd+n" and sys.modules["rfb"].KEYSYM["cmd"] == 0xFFEA:
                    state["due"].append(clock["t"] + delay)

        class Guest:
            def refocus(self) -> None:
                pass

        real_sleep, real_count = fuzz.time.sleep, fuzz.workspace_count
        fuzz.time.sleep, fuzz.workspace_count = sleep, count
        try:
            return fuzz.check_input(Guest(), Vnc())
        finally:
            fuzz.time.sleep, fuzz.workspace_count = real_sleep, real_count

    def test_a_workspace_that_lands_after_two_seconds_passes(self) -> None:
        r = self.run_check(3.0)
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["cmd_keysym"], "Alt_R")

    def test_a_workspace_seen_only_at_the_next_try_is_credited_to_the_keysym_before(self) -> None:
        r = self.run_check(10.2)
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["cmd_keysym"], "Alt_R")
        self.assertTrue(r.get("late"), r)

    def test_no_workspace_fails(self) -> None:
        r = self.run_check(10_000.0)
        self.assertFalse(r["ok"], r)


class BuildUnderTestStays(unittest.TestCase):
    """14.5, 15.2, 15.3.2, 15.6 upgrade: an older NIGHTLY launched with its updater on fetched the newest build
    and relaunched as it (no automation socket, or a half-replaced bundle). The build under test must stay put."""

    def test_the_harness_launches_with_the_updater_off(self) -> None:
        fuzz = load_fuzz()
        g = fuzz.Guest("admin@127.0.0.1", "/Applications/cmux.app", [])
        self.assertIn("CMUX_DISABLE_AUTO_UPDATE=1", g.env.split())
        self.assertIn("CMUX_NEXT_SOCKET_MODE=automation", g.env.split())

    def test_upgrade_checks_the_bundle_version_only_after_its_swap(self) -> None:
        sys.path.insert(0, str(FUZZ.parent))
        try:
            import upgrade  # noqa: E402
        finally:
            sys.path.remove(str(FUZZ.parent))
        u = upgrade.Upgrade.__new__(upgrade.Upgrade)
        u.result = {"app_version": "4727772471501", "steps": {}}
        self.assertIsNone(u.expected_build())
        u.result["steps"]["swap"] = {"ok": False}
        self.assertIsNone(u.expected_build())
        u.result["steps"]["swap"] = {"ok": True}
        self.assertEqual(u.expected_build(), "4727772471501")
        b = sys.modules["basics"].Basics.__new__(sys.modules["basics"].Basics)
        b.result = {"app_version": "4727772471501", "steps": {}}
        self.assertEqual(b.expected_build(), "4727772471501")


if __name__ == "__main__":
    unittest.main()
