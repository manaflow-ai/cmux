"""A look whose own engine could not run is no verdict on the change: its record says the look did not run
(result error, reason infra: ...) and cmux/ui-proof stays pending, never failure.

cmux#85321 (2026-12-16, pr router run 49777877394, look step 90d200f4c467): the base's web-overlay.sh had lost its
exec bit, the engine stopped with PermissionError before one frame, its screen recording read "This site can't be
reached", and the record's "fail" posted cmux/ui-proof=failure ("UI proof at this head failed: look").
"""
import json
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ui_proof_verdict  # noqa: E402

HEAD = "3839a281b3d6ad6fd97dd39fc8917f0a59d69237"
ENGINE_REFUSED = ("PermissionError: [Errno 13] Permission denied: '/Users/Shared/cmux-overmac/leases/om251158cd44a7/"
                  "home/tmp/hot-verify-step.cJkLDl/work/engine/scripts/cmux-next/web-overlay.sh'")
UNREACHABLE = ["cmux NIGHTLY", "This site can't be reached", "ERR_CONNECTION_REFUSED"]


def look_out(root: Path, errors: list[str], shot: bool = False) -> Path:
    out = root / "out"
    (out / "before").mkdir(parents=True)
    for theme in ("light", "dark"):
        (out / "before" / f"{theme}.png").write_bytes(f"NIGHTLY {theme}: hashed only".encode())
    texts = {".recording-hot_verify_look/recording.mp4": {"text": UNREACHABLE}}
    if shot:
        (out / "after").mkdir()
        (out / "after" / "light.png").write_bytes(b"after")
        texts["after/light.png"] = {"text": UNREACHABLE}
    (out / "text.json").write_text(json.dumps(texts))
    (out / "receipt.json").write_text(json.dumps({
        "plan": {"source": "pr", "head": HEAD, "base": "4c81d308706b607981d6fed79a9d0885bf9217d9",
                 "layers": ["web"], "pr": 85321},
        "steps": [], "errors": errors, "phases": {"total": 41.6}}))
    return out


class EngineFaultTests(unittest.TestCase):
    def record(self, errors: list[str], shot: bool = False) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            out = look_out(Path(tmp), errors, shot)
            return ui_proof_verdict.build_record(out, repo="manaflow-ai/cmux", pr=85321, head=HEAD,
                                                 suite="web-flows", now=0)

    def test_the_engine_refused_its_own_file_is_not_the_change(self) -> None:
        record = self.record([ENGINE_REFUSED])
        look = record["runs"][0]
        self.assertEqual(look["result"], "error", look)
        self.assertTrue(look.get("reason", "").startswith(ui_proof_verdict.INFRA_REASON), look)
        state, desc = ui_proof_verdict.verdict("web", "", {"web-flows": record}, [], 85321)
        self.assertEqual(state, "pending", desc)
        self.assertTrue(desc.startswith(ui_proof_verdict.LOOK_INFRA), desc)

    def test_a_permission_error_outside_the_engine_stays_the_changes(self) -> None:
        record = self.record(["PermissionError: [Errno 13] Permission denied: '/tmp/x/webviews/src/app.ts'"])
        self.assertEqual(record["runs"][0]["result"], "fail")
        state, _ = ui_proof_verdict.verdict("web", "", {"web-flows": record}, [], 85321)
        self.assertEqual(state, "failure")

    def test_a_shot_of_the_change_that_did_not_load_stays_a_failure(self) -> None:
        record = self.record([ENGINE_REFUSED], shot=True)
        self.assertEqual(record["runs"][0]["result"], "fail")


    def test_startup_control_socket_and_theme_timeouts_are_infra_when_not_crashed(self) -> None:
        for why in (
            "LookError: settings.set appearance.theme: timed out (after 1 tries, 30.0 s)",
            "LookError: settings.set appearance.theme: timed out (after 3 tries, 77.0 s); app launch: running True\nno output",
            "before (NIGHTLY's copy, not the change): LookError: settings.set appearance.theme: timed out (after 2 tries, 51.0 s)",
            "LookError: the copy's control socket: nothing within 120 s; app launch: running True\nno output from the copy",
            "step 9f2 failed (exit 1) after 40 s in the queue: LookError: settings.set appearance.theme: timed out (after 1 tries, 30.0 s)",
        ):
            with self.subTest(why=why):
                self.assertEqual(ui_proof_verdict.infra_reason(why), "control socket timeout")
        for why in (
            "LookError: the copy's control socket: nothing within 120 s; app launch: running False\ncrash: Fatal error: boom",
            "LookError: settings.set appearance.theme: timed out (after 2 tries, 51.0 s); app launch: running False",
            'flow: flow share step 1 (open): {"error": "settings.set appearance.theme: timed out"}',
            "step theme: text 'settings.set appearance.theme: timed out' not found",
        ):
            with self.subTest(why=why):
                self.assertEqual(ui_proof_verdict.infra_reason(why), "")
        record = self.record([
            "LookError: settings.set appearance.theme: timed out (after 3 tries, 77.0 s)",
            "flow: flow transcript-streaming: its steps never ran on the copy with the change in",
        ])
        self.assertEqual(record["runs"][0]["result"], "error")
        self.assertEqual(record["runs"][0]["reason"], "infra: control socket timeout")
        state, desc = ui_proof_verdict.verdict("web", "", {"web-flows": record}, [], 85321)
        self.assertEqual(state, "pending", desc)

    def test_crashed_control_socket_launch_stays_a_failure(self) -> None:
        record = self.record([
            "LookError: the copy's control socket: nothing within 120 s; app launch: running False\ncrash: Fatal error: boom",
        ])
        self.assertEqual(record["runs"][0]["result"], "fail")
        state, _ = ui_proof_verdict.verdict("web", "", {"web-flows": record}, [], 85321)
        self.assertEqual(state, "failure")

    def test_load_check_scans_flow_after_shots(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / "flow").mkdir()
            (out / "flow" / "after-transcript-streaming.png").write_bytes(b"png")
            (out / "text.json").write_text(json.dumps({
                "flow/after-transcript-streaming.png": {"text": UNREACHABLE},
            }))
            failures, _ = ui_proof_verdict.load_check(out)
            self.assertTrue(any("flow/after-transcript-streaming.png" in f for f in failures), failures)


if __name__ == "__main__":
    unittest.main()
