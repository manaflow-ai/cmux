"""Validate RC unsigned-app checkpoint identity with synthetic payloads."""
import io
import runpy
from pathlib import Path
import unittest


ns = runpy.run_path(str(Path(__file__).resolve().parents[1] /
                         "scripts/ci/rc_unsigned_app_receipt.py"))
identity, make_receipt, verify_receipt = (
    ns[name] for name in ("identity", "make_receipt", "verify_receipt")
)
SOURCE = "a" * 40
KEY = "b" * 40


def plan(arches="arm64", attempt="2", ref="refs/heads/rc/2.0.0"):
    return identity(ref, SOURCE, "123", attempt, arches, KEY)


class TestRcUnsignedAppReceipt(unittest.TestCase):
    def test_validates_thin_and_universal_payloads(self):
        for arches in ("arm64", "x86_64", "arm64 x86_64"):
            with self.subTest(arches=arches):
                expected = plan(arches)
                receipt = make_receipt(expected, SOURCE, arches, KEY, io.BytesIO(b"app"))
                verify_receipt(receipt, expected, io.BytesIO(b"app"))
        self.assertEqual(plan("x86_64 arm64")["archs"], plan("arm64 x86_64")["archs"])

    def test_rejects_invalid_ref_or_arches(self):
        for ref in ("refs/heads/nightly-next", "refs/heads/rc-dry/intel", "refs/heads/rc/"):
            with self.subTest(ref=ref), self.assertRaises(ValueError):
                plan(ref=ref)
        for arches in ("", "arm64 arm64", "arm64e"):
            with self.subTest(arches=arches), self.assertRaises(ValueError):
                plan(arches)

    def test_producer_disagrees_with_compiled_identity(self):
        for checkout, arch, key in (("c" * 40, "arm64", KEY),
                                    (SOURCE, "x86_64", KEY),
                                    (SOURCE, "arm64", "d" * 40)):
            with self.subTest(checkout=checkout, arch=arch, key=key), self.assertRaises(ValueError):
                make_receipt(plan(), checkout, arch, key, io.BytesIO(b"app"))

    def test_refuses_different_attempt_or_payload(self):
        receipt = make_receipt(plan(), SOURCE, "arm64", KEY, io.BytesIO(b"app"))
        with self.assertRaises(ValueError):
            verify_receipt(receipt, plan(attempt="3"), io.BytesIO(b"app"))
        with self.assertRaises(ValueError):
            verify_receipt(receipt, plan(), io.BytesIO(b"different app"))

    def test_refuses_arm_checkpoint_for_intel_or_universal(self):
        receipt = make_receipt(plan(), SOURCE, "arm64", KEY, io.BytesIO(b"app"))
        for arches in ("x86_64", "arm64 x86_64"):
            with self.subTest(arches=arches), self.assertRaises(ValueError):
                verify_receipt(receipt, plan(arches), io.BytesIO(b"app"))

    def test_intel_failure_does_not_invalidate_arm_checkpoint(self):
        arm = make_receipt(plan(), SOURCE, "arm64", KEY, io.BytesIO(b"app"))
        with self.assertRaises(ValueError):
            make_receipt(plan("x86_64"), SOURCE, "arm64", KEY, io.BytesIO(b"bad-app"))
        verify_receipt(arm, plan(), io.BytesIO(b"app"))



class TestRcUnsignedReceiptCommand(unittest.TestCase):
    def test_offline_verifier_checks_attempt_payload_and_schema(self):
        import json
        import subprocess
        import sys
        import tempfile

        script = Path(__file__).resolve().parents[1] / "scripts/ci/rc_unsigned_app_receipt.py"
        with tempfile.TemporaryDirectory() as folder:
            payload, receipt = Path(folder) / "unsigned.tar.gz", Path(folder) / "receipt.json"
            payload.write_bytes(b"fixture")
            valid = make_receipt(plan(), SOURCE, "arm64", KEY, io.BytesIO(b"fixture"))
            cmd = [sys.executable, str(script), "--ref", "refs/heads/rc/2.0.0", "--source-sha", SOURCE,
                   "--run-id", "123", "--attempt", "2", "--arches", "arm64", "--tui-key", KEY,
                   "--unsigned-tarball", str(payload), "--verify-receipt", str(receipt)]

            def run(document, arguments=None):
                receipt.write_text(document, encoding="utf-8")
                return subprocess.run(arguments or cmd, cwd=folder, text=True, capture_output=True, timeout=5)

            green = run(json.dumps(valid))
            self.assertEqual(green.returncode, 0, green.stderr)
            for name, document, diagnostic in (
                ("wrong attempt", json.dumps(dict(valid, attempt="1")), "metadata or payload"),
                ("wrong architecture", json.dumps(dict(valid, archs=["x86_64"])), "metadata or payload"),
                ("wrong TUI tree", json.dumps(dict(valid, cmux_tui_key="f" * 40)), "metadata or payload"),
                ("wrong schema type", json.dumps(dict(valid, schema=True)), "receipt schema"),
                ("duplicate JSON field", json.dumps(valid)[:-1] + ', "schema": 1}', "duplicate checkpoint receipt field"),
            ):
                with self.subTest(name=name):
                    result = run(document)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(diagnostic, result.stderr)
            payload.write_bytes(b"tampered")
            altered = run(json.dumps(valid))
            self.assertNotEqual(altered.returncode, 0)
            self.assertIn("metadata or payload", altered.stderr)
            mixed = run(json.dumps(valid), cmd + ["--out", str(Path(folder) / "new.json")])
            self.assertEqual(mixed.returncode, 2)
            self.assertIn("cannot be combined", mixed.stderr)


if __name__ == "__main__":
    unittest.main()
