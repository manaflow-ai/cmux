#!/usr/bin/env python3
"""Deterministic replay and pre-warm tests for scripts/release_stage_resume.py."""
from __future__ import annotations

from dataclasses import asdict, replace
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import release_stage_resume as rsr  # noqa: E402


def hex64(ch: str) -> str:
    return ch * 64


def make_candidate(track: str = "release", tag: str | None = None) -> rsr.Candidate:
    default_tag = {
        "nightly-next": "nightly-next",
        "rc": "rc",
        "stable-next": "stable-next",
        "release": "v2.1.0",
    }[track]
    return rsr.Candidate(
        source="a" * 40,
        track=track,
        tag=tag if tag is not None else default_tag,
        version="2.1.0" if track == "release" else "2.1.0-rc.1",
        build="4970095120201",
        run=49700951202,
    )


def make_chain(
    candidate: rsr.Candidate,
    arch: str,
    through: str,
    *,
    base_id: int = 100,
    shared_compile_pin: rsr.Pin | None = None,
    shared_compile_slices: tuple[str, ...] | None = None,
) -> tuple[dict[str, rsr.Pin], dict[str, rsr.Receipt]]:
    stop = rsr.STAGES.index(rsr.normalize_stage(through))
    pins: dict[str, rsr.Pin] = {}
    records: dict[str, rsr.Receipt] = {}
    slices = rsr.expected_slices(arch)
    previous: rsr.Pin | None = None
    notarized_payload = hex64("d")

    for i, stage in enumerate(rsr.STAGES[: stop + 1]):
        if stage == "compile" and shared_compile_pin is not None:
            pin = shared_compile_pin
            stage_slices = shared_compile_slices or ("arm64", "x86_64")
        else:
            payload = notarized_payload if stage in ("notarize", "verify", "publish") else hex64(f"{i + 1:x}")
            attempt = 2 if stage in ("sign", "notarize") else (3 if stage in ("verify", "publish") else 1)
            pin = rsr.Pin(attempt=attempt, id=base_id + i, archive=hex64(f"{9 - i:x}"), payload=payload)
            stage_slices = slices
        pins[stage] = pin
        name = rsr.checkpoint_artifact_name(candidate, arch, stage, pins)
        records[stage] = rsr.Receipt(
            candidate=candidate,
            arch=arch,
            stage=stage,
            pin=pin,
            parent=previous,
            name=name,
            valid=True,
            status="accepted" if stage == "notarize" else "success",
            submission="apple-sub-123" if stage == "notarize" else "",
            slices=stage_slices,
            launches=slices if stage == "verify" else (),
        )
        previous = pin
    return pins, records


def serialize_manifest(
    candidate: rsr.Candidate,
    lanes: dict[str, tuple[dict[str, rsr.Pin], dict[str, rsr.Receipt]]],
) -> dict:
    out_lanes = {}
    for arch, (pins, records) in lanes.items():
        out_lanes[arch] = {
            "pins": {stage: asdict(pin) for stage, pin in pins.items()},
            "receipts": {
                stage: {
                    **asdict(rec),
                    "slices": list(rec.slices),
                    "launches": list(rec.launches),
                }
                for stage, rec in records.items()
            },
        }
    return {
        "schema": rsr.SCHEMA,
        "candidate": asdict(candidate),
        "lanes": out_lanes,
    }


class ReleaseStageResumeTests(unittest.TestCase):
    def test_resume_from_every_arbitrary_stage_across_all_arches(self):
        candidate = make_candidate("release")
        for idx, stage in enumerate(rsr.STAGES):
            lanes = {}
            for offset, arch in enumerate(rsr.ARCHES):
                if idx == 0:
                    lanes[arch] = ({}, {})
                else:
                    lanes[arch] = make_chain(candidate, arch, rsr.STAGES[idx - 1], base_id=100 * (offset + 1))
            plan = rsr.plan_resume(candidate, stage, lanes)
            for arch in rsr.ARCHES:
                expected_next = "publisher-review" if stage == "publish" else stage
                self.assertEqual(plan[arch]["next"], expected_next, (stage, arch, plan[arch]))
                self.assertEqual(plan[arch]["reuse"], list(rsr.STAGES[:idx]))
                if idx == 0:
                    self.assertIsNone(plan[arch]["input"])
                else:
                    self.assertEqual(plan[arch]["input"], lanes[arch][0][rsr.STAGES[idx - 1]])

    def test_supports_all_tracks_and_rc_stage_aliases(self):
        for track in rsr.TRACKS:
            candidate = make_candidate(track)
            pins, records = make_chain(candidate, "arm64", "notarize")
            # Rewrite canonical keys to RC legacy aliases prepare/smoke and verify normalization.
            aliased_pins = {("prepare" if k == "assemble" else k): v for k, v in pins.items()}
            aliased_records = {
                ("prepare" if k == "assemble" else k): replace(v, stage=("prepare" if k == "assemble" else k))
                for k, v in records.items()
            }
            plan = rsr.plan_resume(candidate, "smoke", {"arm64": (aliased_pins, aliased_records)})
            self.assertEqual(plan["arm64"]["next"], "verify")
            self.assertEqual(plan["arm64"]["reuse"], ["compile", "assemble", "sign", "notarize"])

    def test_shared_universal_compile_checkpoint_reused_across_all_arches(self):
        candidate = make_candidate("rc")
        shared_pin = rsr.Pin(attempt=1, id=9001, archive=hex64("1"), payload=hex64("2"))
        lanes = {
            arch: make_chain(
                candidate,
                arch,
                "assemble",
                base_id=200 * (i + 1),
                shared_compile_pin=shared_pin,
                shared_compile_slices=("arm64", "x86_64"),
            )
            for i, arch in enumerate(rsr.ARCHES)
        }
        plan = rsr.plan_resume(candidate, "sign", lanes)
        for arch in rsr.ARCHES:
            self.assertEqual(plan[arch]["next"], "sign", plan)
            self.assertEqual(plan[arch]["reuse"], ["compile", "assemble"])

    def test_duplicate_non_compile_artifact_id_blocks_both_lanes(self):
        candidate = make_candidate("release")
        arm_pins, arm_recs = make_chain(candidate, "arm64", "assemble", base_id=100)
        x64_pins, x64_recs = make_chain(candidate, "x86_64", "assemble", base_id=200)
        # Force duplicate artifact ID at assemble stage
        dup_pin = replace(x64_pins["assemble"], id=arm_pins["assemble"].id)
        x64_pins["assemble"] = dup_pin
        x64_recs["assemble"] = replace(x64_recs["assemble"], pin=dup_pin)
        plan = rsr.plan_resume(candidate, "sign", {"arm64": (arm_pins, arm_recs), "x86_64": (x64_pins, x64_recs)})
        self.assertEqual(plan["arm64"]["next"], "blocked")
        self.assertEqual(plan["arm64"]["error"], "arm64/assemble/duplicate-id")
        self.assertEqual(plan["x86_64"]["next"], "blocked")
        self.assertEqual(plan["x86_64"]["error"], "x86_64/assemble/duplicate-id")

    def test_publish_resume_holds_siblings_when_any_arch_is_blocked(self):
        candidate = make_candidate("release")
        arm_pins, arm_recs = make_chain(candidate, "arm64", "verify", base_id=100)
        x64_pins, x64_recs = make_chain(candidate, "x86_64", "verify", base_id=200)
        # Break x86_64 verify launch evidence
        x64_recs["verify"] = replace(x64_recs["verify"], launches=())
        plan = rsr.plan_resume(candidate, "publish", {"arm64": (arm_pins, arm_recs), "x86_64": (x64_pins, x64_recs)})
        self.assertEqual(plan["x86_64"]["next"], "blocked")
        self.assertEqual(plan["x86_64"]["error"], "x86_64/verify/launches")
        self.assertEqual(plan["arm64"]["next"], "hold")

    def test_fail_closed_blockers_for_integrity_and_lineage(self):
        candidate = make_candidate("rc")
        base_pins, base_recs = make_chain(candidate, "universal", "verify", base_id=300)

        # 1. Missing prerequisite pin before resume_from
        plan = rsr.plan_resume(candidate, "sign", {"universal": ({}, {})})
        self.assertEqual(plan["universal"]["error"], "universal/compile/pin")

        # 2. Untrusted/expired receipt
        recs = dict(base_recs)
        recs["sign"] = replace(recs["sign"], valid=False)
        plan = rsr.plan_resume(candidate, "verify", {"universal": (base_pins, recs)})
        self.assertEqual(plan["universal"]["error"], "universal/sign/trust-or-expiry")

        # 3. Notarize signer-attempt mismatch
        pins = dict(base_pins)
        recs = dict(base_recs)
        bad_notarize_pin = replace(pins["notarize"], attempt=pins["sign"].attempt + 1)
        pins["notarize"] = bad_notarize_pin
        recs["notarize"] = replace(
            recs["notarize"],
            pin=bad_notarize_pin,
            name=rsr.checkpoint_artifact_name(candidate, "universal", "notarize", pins),
        )
        plan = rsr.plan_resume(candidate, "verify", {"universal": (pins, recs)})
        self.assertEqual(plan["universal"]["error"], "universal/notarize/signer-attempt")

        # 4. Verify payload drift from notarized DMG
        pins = dict(base_pins)
        recs = dict(base_recs)
        bad_verify_pin = replace(pins["verify"], payload=hex64("f"))
        pins["verify"] = bad_verify_pin
        recs["verify"] = replace(recs["verify"], pin=bad_verify_pin)
        plan = rsr.plan_resume(candidate, "publish", {"universal": (pins, recs)})
        self.assertEqual(plan["universal"]["error"], "universal/verify/payload")

        # 5. Missing universal slice
        recs = dict(base_recs)
        recs["assemble"] = replace(recs["assemble"], slices=("arm64",))
        plan = rsr.plan_resume(candidate, "sign", {"universal": (base_pins, recs)})
        self.assertEqual(plan["universal"]["error"], "universal/assemble/slices")

    def test_warm_plan_is_credential_free_skips_verified_and_blocks_on_drift(self):
        candidate = make_candidate("nightly-next")
        arm_pins, arm_recs = make_chain(candidate, "arm64", "assemble", base_id=100)
        x64_pins, x64_recs = make_chain(candidate, "x86_64", "sign", base_id=200)
        warm = rsr.plan_warm(
            candidate,
            "sign",
            {"arm64": (arm_pins, arm_recs), "x86_64": (x64_pins, x64_recs)},
        )
        self.assertEqual(warm["arm64"]["warm"], "ready")
        self.assertFalse(warm["arm64"]["credentials_required"])
        self.assertEqual(warm["arm64"]["actions"], list(rsr.WARM_ACTIONS["sign"]))
        self.assertEqual(warm["x86_64"]["warm"], "already-verified")
        self.assertEqual(warm["x86_64"]["actions"], [])
        self.assertFalse(warm["x86_64"]["credentials_required"])

        # Drifted receipt fails closed in warm mode too
        bad_recs = dict(arm_recs)
        bad_recs["assemble"] = replace(bad_recs["assemble"], status="failure")
        blocked_warm = rsr.plan_warm(candidate, "sign", {"arm64": (arm_pins, bad_recs)})
        self.assertEqual(blocked_warm["arm64"]["warm"], "blocked")
        self.assertEqual(blocked_warm["arm64"]["error"], "arm64/assemble/status")
        self.assertEqual(blocked_warm["arm64"]["actions"], [])

    def test_cli_resume_warm_blocked_and_invalid_manifest_exit_codes(self):
        candidate = make_candidate("release")
        lanes = {
            "arm64": make_chain(candidate, "arm64", "notarize", base_id=100),
            "x86_64": make_chain(candidate, "x86_64", "notarize", base_id=200),
        }
        manifest = serialize_manifest(candidate, lanes)
        with tempfile.TemporaryDirectory() as tmp:
            mpath = Path(tmp) / "manifest.json"
            mpath.write_text(json.dumps(manifest), encoding="utf-8")

            out = io.StringIO()
            with patch("sys.stdout", out):
                rc = rsr.main(["resume", "--manifest", str(mpath), "--stage", "verify", "--json"])
            self.assertEqual(rc, 0)
            parsed = json.loads(out.getvalue())
            self.assertEqual(parsed["lanes"]["arm64"]["next"], "verify")
            self.assertEqual(parsed["lanes"]["x86_64"]["next"], "verify")

            out = io.StringIO()
            with patch("sys.stdout", out):
                rc = rsr.main(["warm", "--manifest", str(mpath), "--stage", "verify", "--archs", "arm64", "--json"])
            self.assertEqual(rc, 0)
            parsed = json.loads(out.getvalue())
            self.assertEqual(list(parsed["lanes"].keys()), ["arm64"])
            self.assertEqual(parsed["lanes"]["arm64"]["warm"], "ready")
            self.assertFalse(parsed["lanes"]["arm64"]["credentials_required"])

            # Blocked exit code = 2 when asking to resume publish before verify exists
            out = io.StringIO()
            with patch("sys.stdout", out):
                rc = rsr.main(["resume", "--manifest", str(mpath), "--stage", "publish", "--json"])
            self.assertEqual(rc, 2)

            # Invalid schema exit code = 64
            mpath.write_text(json.dumps({"schema": "wrong/0"}), encoding="utf-8")
            err = io.StringIO()
            with patch("sys.stderr", err):
                rc = rsr.main(["resume", "--manifest", str(mpath), "--stage", "compile"])
            self.assertEqual(rc, 64)

    def test_hex_digest_and_candidate_type_mismatch_precedence(self):
        self.assertTrue(rsr._hex_digest("0123456789abcdef" * 4, 64))
        self.assertFalse(rsr._hex_digest("0123456789abcdeF" * 4, 64))
        self.assertFalse(rsr._hex_digest("", 0))
        self.assertFalse(rsr._hex_digest(1234, 4))

        candidate = make_candidate("release")
        pins, recs = make_chain(candidate, "arm64", "compile", base_id=100)
        # bool is a subclass of int; exact type mismatch on candidate.run must fail closed.
        bad_cand = replace(candidate, run=True)
        recs["compile"] = replace(recs["compile"], candidate=bad_cand)
        plan = rsr.plan_resume(candidate, "assemble", {"arm64": (pins, recs)})
        self.assertEqual(plan["arm64"]["next"], "blocked")
        self.assertEqual(plan["arm64"]["error"], "arm64/compile/run")


if __name__ == "__main__":
    unittest.main()
