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


if __name__ == "__main__":
    unittest.main()
