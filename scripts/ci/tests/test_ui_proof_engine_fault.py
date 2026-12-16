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


if __name__ == "__main__":
    unittest.main()
