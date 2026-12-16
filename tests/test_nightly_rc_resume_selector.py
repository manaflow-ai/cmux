import hashlib
import sys
import unittest
from dataclasses import replace
from pathlib import Path

# scripts/rc_resume_selector.py is a product-owned offline planner.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from rc_resume_selector import STAGES, Candidate, Pin, Receipt, artifact_name, select


def digest(value):
    return hashlib.sha256(value.encode()).hexdigest()


C = Candidate("a" * 40, "rc", "2.0.1", "123", 8765)
ARCHES = ("arm64", "x86_64", "universal")


def fixture(arch, count):
    pins, receipts = {}, {}
    previous = None
    for i, stage in enumerate(STAGES[:count]):
        attempt = (1 if arch != "x86_64" else 2) + (i >= 4)
        key = f"{arch}/{stage}"
        payload = digest(key) if stage not in ("smoke", "publish") else previous.payload
        pin = Pin(attempt, 100 * (ARCHES.index(arch) + 1) + i, digest("zip/" + key), payload)
        pins[stage] = pin
        receipts[stage] = Receipt(
            C,
            arch,
            stage,
            pin,
            previous,
            artifact_name(C, arch, stage, pins),
            valid=True,
            status="accepted" if stage == "notarize" else "success",
            submission="apple-1" if stage == "notarize" else "",
            slices=("arm64", "x86_64") if arch == "universal" or stage == "compile" else (arch,),
            launches=("arm64", "x86_64") if arch == "universal" else (arch,),
        )
        previous = pin
    return pins, receipts


class Replay(unittest.TestCase):
    def pick(self, stage, count, arch="x86_64"):
        return select(C, stage, {arch: fixture(arch, count)})[arch]

    def test_all_resume_points_and_no_rework(self):
        for arch in ARCHES:
            for index, stage in enumerate(STAGES):
                with self.subTest(arch=arch, stage=stage):
                    plan = self.pick(stage, index, arch)
                    self.assertEqual(plan["next"], "publisher-review" if stage == "publish" else stage)
                    self.assertEqual(plan["reuse"], list(STAGES[:index]))
                    self.assertEqual(self.pick(stage, len(STAGES), arch)["next"], "complete")
                    if index:
                        blocked = self.pick(stage, index - 1, arch)
                        self.assertEqual(blocked["next"], "blocked")
                        self.assertIn(f"{arch}/{STAGES[index - 1]}/pin", blocked["error"])

    def test_intel_only_with_good_siblings(self):
        lanes = {a: fixture(a, 3 if a == "x86_64" else 5) for a in ARCHES}
        before = repr(lanes)
        out = select(C, "notarize", lanes)
        self.assertEqual([r["next"] for r in out.values()], ["verified", "notarize", "verified"])
        self.assertEqual(out["x86_64"]["input"], lanes["x86_64"][0]["sign"])
        self.assertEqual(repr(lanes), before)
        self.assertEqual(select(C, "publish", lanes)["arm64"]["next"], "hold")
        self.assertEqual(select(C, "publish", lanes)["x86_64"]["next"], "blocked")

    def test_wrong_identity(self):
        for field, value in {
            "source": "a" * 7 + "b" * 33,
            "tag": "other",
            "version": "2.0.2",
            "build": "124",
            "run": 8766,
        }.items():
            pins, rs = fixture("arm64", 5)
            rs["sign"] = replace(rs["sign"], candidate=replace(C, **{field: value}))
            self.assertIn(
                "arm64/sign/" + field, select(C, "publish", {"arm64": (pins, rs)})["arm64"]["error"]
            )

    def test_exact_keys(self):
        for field, value in {
            "attempt": 9,
            "id": 999,
            "archive": digest("bad"),
            "payload": digest("bad"),
        }.items():
            pins, rs = fixture("x86_64", 5)
            rs["sign"] = replace(rs["sign"], pin=replace(pins["sign"], **{field: value}))
            self.assertIn(
                "x86_64/sign/" + field, select(C, "smoke", {"x86_64": (pins, rs)})["x86_64"]["error"]
            )

    def test_no_skip_on_conflicting_evidence(self):
        for stage, change in [
            ("sign", {"arch": "arm64"}),
            ("compile", {"valid": False}),
            ("sign", {"name": "latest"}),
            ("notarize", {"parent": None}),
            ("notarize", {"submission": ""}),
            ("notarize", {"status": "pending"}),
            ("smoke", {"launches": ("arm64",)}),
            ("smoke", {"status": "failed"}),
        ]:
            pins, rs = fixture("universal", 5)
            rs[stage] = replace(rs[stage], **change)
            self.assertIn(
                "universal/" + stage + "/",
                select(C, "publish", {"universal": (pins, rs)})["universal"]["error"],
            )

    def test_missing_or_unpinned_record(self):
        for which in (0, 1):
            lane = fixture("arm64", 5)
            del lane[which]["sign"]
            self.assertIn("arm64/sign/", select(C, "compile", {"arm64": lane})["arm64"]["error"])

    def test_tested_digest_must_match_dmg(self):
        pins, rs = fixture("x86_64", 5)
        pins["smoke"] = replace(pins["smoke"], payload=digest("other DMG"))
        rs["smoke"] = replace(rs["smoke"], pin=pins["smoke"])
        self.assertIn("smoke/payload", select(C, "publish", {"x86_64": (pins, rs)})["x86_64"]["error"])

    def test_workflow_keys(self):
        _pins, rs = fixture("x86_64", 5)
        self.assertEqual(rs["sign"].name, f"cmux-rc-signed-app-x86_64-{C.source}-rc-2.0.1-123-2")
        self.assertEqual(rs["smoke"].name, f"cmux-nightly-tested-x86_64-{C.source}-2-3")
        self.assertEqual(rs["notarize"].name, f"cmux-nightly-variant-x86_64-{C.source}-2")

    def test_cross_arch_artifact_id(self):
        lanes = {a: fixture(a, 2) for a in ARCHES}
        pins, rs = lanes["x86_64"]
        pins["compile"] = replace(pins["compile"], id=lanes["arm64"][0]["compile"].id)
        rs["compile"] = replace(rs["compile"], pin=pins["compile"])
        result = select(C, "sign", lanes)
        self.assertEqual(result["universal"]["next"], "sign")
        for a in ("arm64", "x86_64"):
            self.assertEqual(result[a]["error"], a + "/compile/duplicate-id")

    def test_signer_attempt_must_bind_notary(self):
        pins, rs = fixture("x86_64", 5)
        pins["notarize"] = replace(pins["notarize"], attempt=3)
        rs["notarize"] = replace(
            rs["notarize"], pin=pins["notarize"], name=artifact_name(C, "x86_64", "notarize", pins)
        )
        self.assertEqual(
            select(C, "smoke", {"x86_64": (pins, rs)})["x86_64"]["error"], "x86_64/notarize/signer-attempt"
        )

    def test_shared_unsigned_archive_requires_preparation(self):
        pin = fixture("arm64", 1)[0]["compile"]
        lanes = {a: fixture(a, 1) for a in ARCHES}
        for pins, records in lanes.values():
            pins["compile"] = pin
            records["compile"] = replace(records["compile"], pin=pin)
        for result in select(C, "compile", lanes).values():
            self.assertEqual(result, {"next": "prepare", "reuse": ["compile"], "input": pin})
        self.assertEqual(select(C, "sign", lanes)["arm64"]["error"], "arm64/prepare/pin")

    def test_unsigned_archive_requires_exact_slices_and_build(self):
        pins, records = fixture("x86_64", 1)
        for update, field in [
            ({"slices": ("arm64",)}, "slices"),
            ({"candidate": replace(C, build="124")}, "build"),
        ]:
            changed = replace(records["compile"], **update)
            result = select(C, "prepare", {"x86_64": (pins, {"compile": changed})})
            self.assertEqual(result["x86_64"]["error"], "x86_64/compile/" + field)

    def test_bad_request(self):
        for stage, lanes in [
            ("auto", {"arm64": fixture("arm64", 1)}),
            ("publish", {}),
            ("sign", {"all": fixture("arm64", 1)}),
        ]:
            with self.assertRaises(ValueError):
                select(C, stage, lanes)


if __name__ == "__main__":
    unittest.main()
