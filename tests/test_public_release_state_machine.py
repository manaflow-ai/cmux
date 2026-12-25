#!/usr/bin/env python3
"""Deterministic virtual-clock & chaos tests for the typed public release state machine.

Covers RFD 0026 Option B invariants:
- Exhaustive Phase x EventKind transition table (no default arm, every refusal named)
- Canonical JSON transition table export
- Full multi-arch happy path:
    resolve_inputs -> build_unsigned -> preflight_verify -> sign -> notarize
    -> staple_and_verify -> draft_bind -> publish_check -> publish -> published
- Partial-arch failure preserving completed variant checkpoints and resuming only missing work
- Resume-from-sign checkpoint (skipping compile/build_unsigned) with prerequisite digest verification
- Draft/tag/SHA/build mismatch refusal
- Authenticated checkpoint tamper detection (field mutation, seal mutation, wrong key)
- Rollback safety (pre-publish cleanup allowed; immutable published release refuses rollback)
- Dry-run mode=check guarantees (zero mutating publish effects, transitions to checked)
- Seeded virtual-clock chaos exploration (500 walks)
- CLI integration (resolve-variants, compose-appcasts, export-table, plan-resume) and release.yml wiring
"""
from __future__ import annotations

import copy
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
MODULE_PATH = ROOT / ".github/scripts/public_release_state_machine.py"
WORKFLOW_PATH = ROOT / ".github/workflows/release.yml"

SOURCE_SHA = "a" * 40
OTHER_SHA = "b" * 40
HMAC_KEY = b"test-checkpoint-hmac-key-v1"
WRONG_KEY = b"wrong-checkpoint-hmac-key-v1"


def _load_module():
    spec = importlib.util.spec_from_file_location("public_release_state_machine", MODULE_PATH)
    if spec is None or spec.loader is None:
        raise ImportError(f"missing state machine module at {MODULE_PATH}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


def _sha256_hex(label: str) -> str:
    return hashlib.sha256(label.encode("utf-8")).hexdigest()


class VirtualClock:
    """Deterministic monotonic virtual clock for reproducible chaos and replay tests."""

    def __init__(self, start: int = 1_760_000_000) -> None:
        self.now = start

    def tick(self, delta: int = 10) -> int:
        self.now += delta
        return self.now


class PublicReleaseStateMachineTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.sm = _load_module()

    def _make_inputs_event(
        self,
        *,
        mode: str = "publish",
        variants: tuple[str, ...] = ("arm64", "x86_64", "universal"),
        tag: str = "v2.0.0",
        source_sha: str = SOURCE_SHA,
        draft_id: str = "9001",
        ref: str = "refs/heads/rc/v2.0.0",
        event_name: str = "workflow_dispatch",
        generation: int = 0,
    ):
        return self.sm.ReleaseEvent(
            kind=self.sm.EventKind.INPUTS_RESOLVED,
            generation=generation,
            payload={
                "tag": tag,
                "source_sha": source_sha,
                "run_id": "49745019304",
                "attempt": 1,
                "mode": mode,
                "variants": list(variants),
                "primary_variant": variants[0],
                "draft_id": draft_id,
                "ref": ref,
                "event_name": event_name,
                "repo": "manaflow-ai/cmux",
            },
        )

    def _advance_variant(
        self,
        state,
        clock: VirtualClock,
        variant: str,
        *,
        through: str = "draft_bind",
        tag: str = "v2.0.0",
        build_number: str = "2000",
        draft_id: str = "9001",
    ):
        sm = self.sm
        unsigned_digest = _sha256_hex(f"unsigned:{variant}")
        daemon_digest = _sha256_hex(f"daemon:{variant}")
        signed_digest = _sha256_hex(f"signed:{variant}")
        notarized_digest = _sha256_hex(f"notarized:{variant}")
        dmg_digest = _sha256_hex(f"dmg:{variant}")
        appcast_digest = _sha256_hex(f"appcast:{variant}")
        artifact_digest = _sha256_hex(f"artifact:{variant}")
        receipt_digest = _sha256_hex(f"receipt:{variant}")
        slices = ("arm64", "x86_64") if variant == "universal" else (variant,)
        dmg_name = "cmux-macos.dmg" if variant == "universal" else f"cmux-macos-{variant}.dmg"

        sequence = [
            (
                "build_unsigned",
                sm.EventKind.BUILD_UNSIGNED_COMPLETED,
                {
                    "variant": variant,
                    "unsigned_digest": unsigned_digest,
                    "remote_daemon_digest": daemon_digest,
                    "slices": list(slices),
                },
            ),
            (
                "preflight_verify",
                sm.EventKind.PREFLIGHT_VERIFIED,
                {
                    "variant": variant,
                    "unsigned_digest": unsigned_digest,
                    "info_plist_version": tag.removeprefix("v"),
                    "build_number": build_number,
                    "sparkle_pub_key_digest": _sha256_hex("sparkle-pub-key"),
                },
            ),
            (
                "sign",
                sm.EventKind.SIGN_COMPLETED,
                {
                    "variant": variant,
                    "unsigned_digest": unsigned_digest,
                    "signed_digest": signed_digest,
                    "entitlements_digest": _sha256_hex("entitlements"),
                },
            ),
            (
                "notarize",
                sm.EventKind.NOTARIZE_COMPLETED,
                {
                    "variant": variant,
                    "signed_digest": signed_digest,
                    "submission_id": f"sub-{variant}-1",
                    "notarized_digest": notarized_digest,
                },
            ),
            (
                "staple_and_verify",
                sm.EventKind.STAPLE_AND_VERIFY_COMPLETED,
                {
                    "variant": variant,
                    "notarized_digest": notarized_digest,
                    "dmg_name": dmg_name,
                    "dmg_size": 123_456_789,
                    "dmg_digest": dmg_digest,
                    "appcast_sha256": appcast_digest,
                    "ed_signature": "ed25519-sig-" + variant,
                    "libintl_verified": True,
                },
            ),
            (
                "draft_bind",
                sm.EventKind.DRAFT_BOUND,
                {
                    "variant": variant,
                    "tag": tag,
                    "source_sha": SOURCE_SHA,
                    "draft_id": draft_id,
                    "dmg_digest": dmg_digest,
                    "artifact_id": "1001" if variant == "arm64" else ("1002" if variant == "x86_64" else "1003"),
                    "artifact_digest": "sha256:" + artifact_digest,
                    "receipt_digest": receipt_digest,
                },
            ),
        ]

        effects_all = []
        for phase_name, kind, payload in sequence:
            res = sm.step(
                state,
                sm.ReleaseEvent(kind=kind, generation=state.generation, payload=payload),
                now=clock.tick(),
            )
            self.assertTrue(res.accepted, f"{variant} failed at {phase_name}: {res.refusal} {res.detail}")
            state = res.state
            effects_all.extend(res.effects)
            if phase_name == through:
                break
        return state, effects_all

    def _publish_check_event(
        self,
        state,
        *,
        tag: str = "v2.0.0",
        source_sha: str = SOURCE_SHA,
        draft_id: str = "9001",
        build_number: str = "2000",
        make_latest: bool = True,
    ):
        return self.sm.ReleaseEvent(
            kind=self.sm.EventKind.PUBLISH_CHECK_PASSED,
            generation=state.generation,
            payload={
                "tag": tag,
                "source_sha": source_sha,
                "draft_id": draft_id,
                "build_number": build_number,
                "composed_feeds": ["appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"],
                "expected_assets": [
                    "cmux-macos-arm64.dmg",
                    "cmux-macos-x86_64.dmg",
                    "cmux-macos.dmg",
                    "appcast-arm64.xml",
                    "appcast-x86_64.xml",
                    "appcast.xml",
                ],
                "previous_feed_hashes": {
                    "appcast-arm64.xml": _sha256_hex("prev-arm64"),
                    "appcast-x86_64.xml": _sha256_hex("prev-x86_64"),
                    "appcast.xml": _sha256_hex("prev-universal"),
                },
                "make_latest": make_latest,
            },
        )

    def test_transition_table_covers_entire_cartesian_product_with_no_default_arm(self) -> None:
        sm = self.sm
        expected_pairs = {(phase, event) for phase in sm.Phase for event in sm.EventKind}
        self.assertEqual(set(sm.TRANSITION_TABLE.keys()), expected_pairs)
        for (phase, event), cell in sm.TRANSITION_TABLE.items():
            self.assertEqual(cell.source, phase)
            self.assertEqual(cell.event, event)
            self.assertTrue(
                (cell.target is not None) ^ (cell.refusal is not None),
                f"cell ({phase}, {event}) must declare exactly one of target or refusal",
            )
            self.assertTrue(cell.description.strip())

        exported = sm.export_transition_table()
        self.assertEqual(exported["schema"], sm.SCHEMA_VERSION)
        self.assertEqual(exported["ordered_phases"], [p.value for p in sm.ORDERED_PIPELINE_PHASES])
        self.assertEqual(len(exported["transitions"]), len(expected_pairs))
        self.assertEqual(
            json.dumps(exported, sort_keys=True),
            json.dumps(sm.export_transition_table(), sort_keys=True),
        )

    def test_happy_path_all_phases_multi_arch_publish(self) -> None:
        sm = self.sm
        clock = VirtualClock()
        state = sm.initial_state(now=clock.now)
        self.assertEqual(state.phase, sm.Phase.RESOLVE_INPUTS)

        res = sm.step(state, self._make_inputs_event(mode="publish"), now=clock.tick())
        self.assertTrue(res.accepted)
        state = res.state
        self.assertEqual(state.phase, sm.Phase.BUILD_UNSIGNED)

        for variant in ("arm64", "x86_64", "universal"):
            state, _ = self._advance_variant(state, clock, variant, through="draft_bind")
        self.assertEqual(state.phase, sm.Phase.PUBLISH_CHECK)

        res = sm.step(state, self._publish_check_event(state), now=clock.tick())
        self.assertTrue(res.accepted)
        state = res.state
        self.assertEqual(state.phase, sm.Phase.PUBLISH)
        effect_kinds = {e.kind for e in res.effects}
        self.assertIn(sm.EffectKind.FINALIZE_PUBLIC_RELEASE, effect_kinds)
        self.assertIn(sm.EffectKind.UPLOAD_R2_APPCASTS, effect_kinds)

        res = sm.step(
            state,
            sm.ReleaseEvent(
                kind=sm.EventKind.PUBLISH_COMPLETED,
                generation=state.generation,
                payload={
                    "release_id": "9001",
                    "tag": "v2.0.0",
                    "published_feeds": ["appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"],
                    "make_latest": True,
                },
            ),
            now=clock.tick(),
        )
        self.assertTrue(res.accepted)
        self.assertEqual(res.state.phase, sm.Phase.PUBLISHED)
        self.assertEqual(res.state.published_release_id, "9001")

    def test_partial_arch_failure_preserves_completed_arch_and_resumes_missing_only(self) -> None:
        sm = self.sm
        clock = VirtualClock()
        state = sm.step(sm.initial_state(now=clock.now), self._make_inputs_event(mode="publish"), now=clock.tick()).state

        state, _ = self._advance_variant(state, clock, "arm64", through="draft_bind")
        state, _ = self._advance_variant(state, clock, "x86_64", through="preflight_verify")
        fail_res = sm.step(
            state,
            sm.ReleaseEvent(
                kind=sm.EventKind.PHASE_FAILED,
                generation=state.generation,
                payload={
                    "variant": "x86_64",
                    "failed_phase": "sign",
                    "reason": "keychain unlock transient error",
                    "retryable": True,
                },
            ),
            now=clock.tick(),
        )
        self.assertTrue(fail_res.accepted)
        failed_state = fail_res.state
        self.assertEqual(failed_state.phase, sm.Phase.FAILED)
        self.assertIsNotNone(failed_state.failure)
        self.assertEqual(failed_state.variant_map()["arm64"].completed_phase, sm.Phase.DRAFT_BIND)
        self.assertEqual(failed_state.variant_map()["x86_64"].completed_phase, sm.Phase.PREFLIGHT_VERIFY)
        self.assertEqual(failed_state.variant_map()["universal"].completed_phase, sm.Phase.RESOLVE_INPUTS)

        ckpt = sm.seal_checkpoint(failed_state, key=HMAC_KEY, now=clock.tick())
        resume_res = sm.step(
            sm.initial_state(now=clock.tick()),
            sm.ReleaseEvent(
                kind=sm.EventKind.RESUME_FROM_CHECKPOINT,
                generation=0,
                payload={"checkpoint": ckpt, "verification_key": HMAC_KEY},
            ),
            now=clock.tick(),
        )
        self.assertTrue(resume_res.accepted, f"resume failed: {resume_res.refusal} {resume_res.detail}")
        resumed = resume_res.state
        self.assertEqual(resumed.phase, sm.Phase.BUILD_UNSIGNED)
        self.assertEqual(resumed.variant_map()["arm64"].completed_phase, sm.Phase.DRAFT_BIND)
        self.assertEqual(resumed.variant_map()["x86_64"].completed_phase, sm.Phase.PREFLIGHT_VERIFY)
        self.assertGreater(resumed.generation, failed_state.generation)

        x64_unsigned = resumed.variant_map()["x86_64"].unsigned_digest
        for kind, payload in [
            (
                sm.EventKind.SIGN_COMPLETED,
                {
                    "variant": "x86_64",
                    "unsigned_digest": x64_unsigned,
                    "signed_digest": _sha256_hex("signed:x86_64"),
                    "entitlements_digest": _sha256_hex("entitlements"),
                },
            ),
            (
                sm.EventKind.NOTARIZE_COMPLETED,
                {
                    "variant": "x86_64",
                    "signed_digest": _sha256_hex("signed:x86_64"),
                    "submission_id": "sub-x86_64-2",
                    "notarized_digest": _sha256_hex("notarized:x86_64"),
                },
            ),
            (
                sm.EventKind.STAPLE_AND_VERIFY_COMPLETED,
                {
                    "variant": "x86_64",
                    "notarized_digest": _sha256_hex("notarized:x86_64"),
                    "dmg_name": "cmux-macos-x86_64.dmg",
                    "dmg_size": 120_000_000,
                    "dmg_digest": _sha256_hex("dmg:x86_64"),
                    "appcast_sha256": _sha256_hex("appcast:x86_64"),
                    "ed_signature": "ed25519-sig-x86_64",
                    "libintl_verified": True,
                },
            ),
            (
                sm.EventKind.DRAFT_BOUND,
                {
                    "variant": "x86_64",
                    "tag": "v2.0.0",
                    "source_sha": SOURCE_SHA,
                    "draft_id": "9001",
                    "dmg_digest": _sha256_hex("dmg:x86_64"),
                    "artifact_id": "2002",
                    "artifact_digest": "sha256:" + _sha256_hex("artifact:x86_64"),
                    "receipt_digest": _sha256_hex("receipt:x86_64"),
                },
            ),
        ]:
            step_res = sm.step(resumed, sm.ReleaseEvent(kind=kind, generation=resumed.generation, payload=payload), now=clock.tick())
            self.assertTrue(step_res.accepted, f"x86_64 resume step failed: {step_res.refusal} {step_res.detail}")
            resumed = step_res.state

        premature = sm.step(resumed, self._publish_check_event(resumed), now=clock.tick())
        self.assertFalse(premature.accepted)
        self.assertEqual(premature.refusal, sm.RefusalReason.WRONG_PHASE)

        resumed, _ = self._advance_variant(resumed, clock, "universal", through="draft_bind")
        self.assertEqual(resumed.phase, sm.Phase.PUBLISH_CHECK)

    def test_resume_from_sign_skips_build_unsigned_and_verifies_unsigned_digest(self) -> None:
        sm = self.sm
        clock = VirtualClock()
        state = sm.step(
            sm.initial_state(now=clock.now),
            self._make_inputs_event(mode="prepare", variants=("arm64",)),
            now=clock.tick(),
        ).state
        state, _ = self._advance_variant(state, clock, "arm64", through="preflight_verify")
        self.assertEqual(state.phase, sm.Phase.SIGN)

        ckpt = sm.seal_checkpoint(state, key=HMAC_KEY, now=clock.tick())
        resume_res = sm.step(
            sm.initial_state(now=clock.tick()),
            sm.ReleaseEvent(
                kind=sm.EventKind.RESUME_FROM_CHECKPOINT,
                generation=0,
                payload={"checkpoint": ckpt, "target_phase": "sign", "verification_key": HMAC_KEY},
            ),
            now=clock.tick(),
        )
        self.assertTrue(resume_res.accepted)
        resumed = resume_res.state
        self.assertEqual(resumed.phase, sm.Phase.SIGN)

        bad_sign = sm.step(
            resumed,
            sm.ReleaseEvent(
                kind=sm.EventKind.SIGN_COMPLETED,
                generation=resumed.generation,
                payload={
                    "variant": "arm64",
                    "unsigned_digest": _sha256_hex("tampered-unsigned"),
                    "signed_digest": _sha256_hex("signed:arm64"),
                    "entitlements_digest": _sha256_hex("entitlements"),
                },
            ),
            now=clock.tick(),
        )
        self.assertFalse(bad_sign.accepted)
        self.assertEqual(bad_sign.refusal, sm.RefusalReason.DIGEST_MISMATCH)

        early_state = sm.step(
            sm.initial_state(now=clock.tick()),
            self._make_inputs_event(mode="prepare", variants=("arm64",)),
            now=clock.tick(),
        ).state
        early_ckpt = sm.seal_checkpoint(early_state, key=HMAC_KEY, now=clock.tick())
        bad_resume = sm.step(
            sm.initial_state(now=clock.tick()),
            sm.ReleaseEvent(
                kind=sm.EventKind.RESUME_FROM_CHECKPOINT,
                generation=0,
                payload={"checkpoint": early_ckpt, "target_phase": "sign", "verification_key": HMAC_KEY},
            ),
            now=clock.tick(),
        )
        self.assertFalse(bad_resume.accepted)
        self.assertEqual(bad_resume.refusal, sm.RefusalReason.UNVERIFIED_PREREQUISITE)

    def test_draft_and_identity_mismatch_refused(self) -> None:
        sm = self.sm
        clock = VirtualClock()
        state = sm.step(
            sm.initial_state(now=clock.now),
            self._make_inputs_event(mode="publish", variants=("arm64",), draft_id="9001"),
            now=clock.tick(),
        ).state
        state, _ = self._advance_variant(state, clock, "arm64", through="staple_and_verify")

        bad_draft = sm.step(
            state,
            sm.ReleaseEvent(
                kind=sm.EventKind.DRAFT_BOUND,
                generation=state.generation,
                payload={
                    "variant": "arm64",
                    "tag": "v2.0.0",
                    "source_sha": SOURCE_SHA,
                    "draft_id": "9999",
                    "dmg_digest": _sha256_hex("dmg:arm64"),
                    "artifact_id": "1001",
                    "artifact_digest": "sha256:" + _sha256_hex("artifact:arm64"),
                    "receipt_digest": _sha256_hex("receipt:arm64"),
                },
            ),
            now=clock.tick(),
        )
        self.assertFalse(bad_draft.accepted)
        self.assertEqual(bad_draft.refusal, sm.RefusalReason.DRAFT_MISMATCH)
        self.assertEqual(bad_draft.effects, ())

        state, _ = self._advance_variant(
            sm.step(
                sm.initial_state(now=clock.tick()),
                self._make_inputs_event(mode="publish", variants=("arm64",), draft_id="9001"),
                now=clock.tick(),
            ).state,
            clock,
            "arm64",
            through="draft_bind",
        )
        for overrides in (
            {"draft_id": "9999"},
            {"source_sha": OTHER_SHA},
            {"tag": "v2.0.1"},
            {"build_number": "9999"},
        ):
            bad_check = sm.step(state, self._publish_check_event(state, **overrides), now=clock.tick())
            self.assertFalse(bad_check.accepted, f"expected refusal for {overrides}")
            self.assertEqual(bad_check.refusal, sm.RefusalReason.DRAFT_MISMATCH)
            self.assertEqual(bad_check.effects, ())

    def test_tamper_detection_rejects_any_checkpoint_modification(self) -> None:
        sm = self.sm
        clock = VirtualClock()
        state = sm.step(
            sm.initial_state(now=clock.now),
            self._make_inputs_event(mode="publish", variants=("arm64",)),
            now=clock.tick(),
        ).state
        state, _ = self._advance_variant(state, clock, "arm64", through="sign")
        valid_ckpt = sm.seal_checkpoint(state, key=HMAC_KEY, now=clock.tick())

        res = sm.step(
            sm.initial_state(now=clock.tick()),
            sm.ReleaseEvent(
                kind=sm.EventKind.RESUME_FROM_CHECKPOINT,
                generation=0,
                payload={"checkpoint": valid_ckpt, "verification_key": WRONG_KEY},
            ),
            now=clock.tick(),
        )
        self.assertFalse(res.accepted)
        self.assertEqual(res.refusal, sm.RefusalReason.TAMPERED_CHECKPOINT)

        mutations = [
            lambda d: d["state"].__setitem__("phase", "publish"),
            lambda d: d["state"]["identity"].__setitem__("draft_id", "8888"),
            lambda d: d["state"]["identity"].__setitem__(
                "mode", "check" if d["state"]["identity"]["mode"] == "publish" else "publish"
            ),
            lambda d: d["state"]["variants"]["arm64"].__setitem__("signed_digest", _sha256_hex("forged")),
            lambda d: d.__setitem__("sealed_at", d["sealed_at"] + 1),
            lambda d: d.__setitem__("content_sha256", "0" * 64),
            lambda d: d.__setitem__("hmac_sha256", "f" * 64),
        ]
        for idx, mutate in enumerate(mutations):
            tampered = copy.deepcopy(valid_ckpt)
            mutate(tampered)
            bad = sm.step(
                sm.initial_state(now=clock.tick()),
                sm.ReleaseEvent(
                    kind=sm.EventKind.RESUME_FROM_CHECKPOINT,
                    generation=0,
                    payload={"checkpoint": tampered, "verification_key": HMAC_KEY},
                ),
                now=clock.tick(),
            )
            self.assertFalse(bad.accepted, f"mutation #{idx} unexpectedly accepted")
            self.assertEqual(bad.refusal, sm.RefusalReason.TAMPERED_CHECKPOINT, f"mutation #{idx}")

    def test_rollback_safety_pre_publish_vs_immutable_published(self) -> None:
        sm = self.sm
        clock = VirtualClock()
        state = sm.step(
            sm.initial_state(now=clock.now),
            self._make_inputs_event(mode="publish", variants=("arm64",), draft_id="9001"),
            now=clock.tick(),
        ).state
        state, _ = self._advance_variant(state, clock, "arm64", through="draft_bind")

        failed = sm.step(
            state,
            sm.ReleaseEvent(
                kind=sm.EventKind.PHASE_FAILED,
                generation=state.generation,
                payload={"variant": "", "failed_phase": "publish_check", "reason": "feed hash drift", "retryable": True},
            ),
            now=clock.tick(),
        ).state
        rb = sm.step(
            failed,
            sm.ReleaseEvent(
                kind=sm.EventKind.ROLLBACK_REQUESTED,
                generation=failed.generation,
                payload={"reason": "abort stale draft", "cleanup_draft": True},
            ),
            now=clock.tick(),
        )
        self.assertTrue(rb.accepted)
        self.assertEqual(rb.state.phase, sm.Phase.ROLLED_BACK)
        self.assertIn(sm.EffectKind.CLEANUP_STAGED_DRAFT, {e.kind for e in rb.effects})
        self.assertTrue(sm.MUTATING_PUBLISH_EFFECTS.isdisjoint({e.kind for e in rb.effects}))

        pub_state = sm.step(state, self._publish_check_event(state), now=clock.tick()).state
        pub_state = sm.step(
            pub_state,
            sm.ReleaseEvent(
                kind=sm.EventKind.PUBLISH_COMPLETED,
                generation=pub_state.generation,
                payload={
                    "release_id": "9001",
                    "tag": "v2.0.0",
                    "published_feeds": ["appcast-arm64.xml"],
                    "make_latest": True,
                },
            ),
            now=clock.tick(),
        ).state
        self.assertEqual(pub_state.phase, sm.Phase.PUBLISHED)

        refused_rb = sm.step(
            pub_state,
            sm.ReleaseEvent(
                kind=sm.EventKind.ROLLBACK_REQUESTED,
                generation=pub_state.generation,
                payload={"reason": "attempt rollback after publish", "cleanup_draft": True},
            ),
            now=clock.tick(),
        )
        self.assertFalse(refused_rb.accepted)
        self.assertEqual(refused_rb.refusal, sm.RefusalReason.IMMUTABLE_PUBLISHED_RELEASE)
        self.assertEqual(refused_rb.state.phase, sm.Phase.PUBLISHED)
        self.assertEqual(refused_rb.effects, ())

    def test_dry_run_mode_check_never_mutates_or_publishes(self) -> None:
        sm = self.sm
        clock = VirtualClock()
        state = sm.step(
            sm.initial_state(now=clock.now),
            self._make_inputs_event(mode="check", variants=("arm64",)),
            now=clock.tick(),
        ).state
        state, all_effects = self._advance_variant(state, clock, "arm64", through="draft_bind")
        self.assertEqual(state.phase, sm.Phase.PUBLISH_CHECK)

        check_res = sm.step(state, self._publish_check_event(state), now=clock.tick())
        self.assertTrue(check_res.accepted)
        self.assertEqual(check_res.state.phase, sm.Phase.CHECKED)
        all_effects.extend(check_res.effects)
        for effect in all_effects:
            self.assertNotIn(effect.kind, sm.MUTATING_PUBLISH_EFFECTS)

        refused = sm.step(
            check_res.state,
            sm.ReleaseEvent(
                kind=sm.EventKind.PUBLISH_COMPLETED,
                generation=check_res.state.generation,
                payload={"release_id": "9001", "tag": "v2.0.0", "published_feeds": [], "make_latest": False},
            ),
            now=clock.tick(),
        )
        self.assertFalse(refused.accepted)
        self.assertEqual(refused.refusal, sm.RefusalReason.CHECK_MODE_FORBIDS_PUBLISH)
        self.assertEqual(refused.effects, ())

    def test_stale_generation_events_are_refused(self) -> None:
        sm = self.sm
        clock = VirtualClock()
        state = sm.step(
            sm.initial_state(now=clock.now),
            self._make_inputs_event(mode="publish", variants=("arm64",)),
            now=clock.tick(),
        ).state
        stale = sm.step(
            state,
            sm.ReleaseEvent(
                kind=sm.EventKind.BUILD_UNSIGNED_COMPLETED,
                generation=state.generation - 1,
                payload={
                    "variant": "arm64",
                    "unsigned_digest": _sha256_hex("unsigned:arm64"),
                    "remote_daemon_digest": _sha256_hex("daemon:arm64"),
                    "slices": ["arm64"],
                },
            ),
            now=clock.tick(),
        )
        self.assertFalse(stale.accepted)
        self.assertEqual(stale.refusal, sm.RefusalReason.STALE_GENERATION)

    def test_seeded_virtual_clock_chaos_walks_preserve_all_safety_invariants(self) -> None:
        sm = self.sm
        rng = random.Random(20261216)

        for walk_id in range(500):
            clock = VirtualClock(start=1_760_000_000 + walk_id * 1000)
            mode = rng.choice(["prepare", "check", "publish"])
            variants = rng.choice([("arm64",), ("arm64", "x86_64"), ("arm64", "x86_64", "universal")])
            state = sm.initial_state(now=clock.now)
            saved_checkpoints: list[dict] = []

            for _ in range(30):
                variant = rng.choice(variants)
                ev_kind = rng.choice(list(sm.EventKind))
                gen = state.generation if rng.random() > 0.1 else max(0, state.generation - 1)

                if ev_kind == sm.EventKind.INPUTS_RESOLVED:
                    ev = self._make_inputs_event(mode=mode, variants=variants, generation=gen)
                elif ev_kind == sm.EventKind.BUILD_UNSIGNED_COMPLETED:
                    ev = sm.ReleaseEvent(
                        kind=ev_kind,
                        generation=gen,
                        payload={
                            "variant": variant,
                            "unsigned_digest": _sha256_hex(f"u:{walk_id}:{variant}"),
                            "remote_daemon_digest": _sha256_hex(f"d:{walk_id}:{variant}"),
                            "slices": ["arm64", "x86_64"] if variant == "universal" else [variant],
                        },
                    )
                elif ev_kind == sm.EventKind.PREFLIGHT_VERIFIED:
                    vp = state.variant_map().get(variant)
                    ev = sm.ReleaseEvent(
                        kind=ev_kind,
                        generation=gen,
                        payload={
                            "variant": variant,
                            "unsigned_digest": vp.unsigned_digest if vp and vp.unsigned_digest else _sha256_hex("bad"),
                            "info_plist_version": "2.0.0",
                            "build_number": "2000",
                            "sparkle_pub_key_digest": _sha256_hex("spk"),
                        },
                    )
                elif ev_kind == sm.EventKind.SIGN_COMPLETED:
                    vp = state.variant_map().get(variant)
                    ev = sm.ReleaseEvent(
                        kind=ev_kind,
                        generation=gen,
                        payload={
                            "variant": variant,
                            "unsigned_digest": vp.unsigned_digest if vp and vp.unsigned_digest else _sha256_hex("bad"),
                            "signed_digest": _sha256_hex(f"s:{walk_id}:{variant}"),
                            "entitlements_digest": _sha256_hex("ent"),
                        },
                    )
                elif ev_kind == sm.EventKind.NOTARIZE_COMPLETED:
                    vp = state.variant_map().get(variant)
                    ev = sm.ReleaseEvent(
                        kind=ev_kind,
                        generation=gen,
                        payload={
                            "variant": variant,
                            "signed_digest": vp.signed_digest if vp and vp.signed_digest else _sha256_hex("bad"),
                            "submission_id": f"sub-{walk_id}-{variant}",
                            "notarized_digest": _sha256_hex(f"n:{walk_id}:{variant}"),
                        },
                    )
                elif ev_kind == sm.EventKind.STAPLE_AND_VERIFY_COMPLETED:
                    vp = state.variant_map().get(variant)
                    ev = sm.ReleaseEvent(
                        kind=ev_kind,
                        generation=gen,
                        payload={
                            "variant": variant,
                            "notarized_digest": vp.notarized_digest if vp and vp.notarized_digest else _sha256_hex("bad"),
                            "dmg_name": sm.DMG_FOR_VARIANT[variant],
                            "dmg_size": 100_000,
                            "dmg_digest": _sha256_hex(f"dmg:{walk_id}:{variant}"),
                            "appcast_sha256": _sha256_hex(f"ac:{walk_id}:{variant}"),
                            "ed_signature": "sig",
                            "libintl_verified": True,
                        },
                    )
                elif ev_kind == sm.EventKind.DRAFT_BOUND:
                    vp = state.variant_map().get(variant)
                    ev = sm.ReleaseEvent(
                        kind=ev_kind,
                        generation=gen,
                        payload={
                            "variant": variant,
                            "tag": "v2.0.0",
                            "source_sha": SOURCE_SHA,
                            "draft_id": "9001" if rng.random() > 0.15 else "9999",
                            "dmg_digest": vp.dmg_digest if vp and vp.dmg_digest else _sha256_hex("bad"),
                            "artifact_id": "101",
                            "artifact_digest": "sha256:" + _sha256_hex(f"art:{walk_id}:{variant}"),
                            "receipt_digest": _sha256_hex(f"rec:{walk_id}:{variant}"),
                        },
                    )
                elif ev_kind == sm.EventKind.PUBLISH_CHECK_PASSED:
                    ev = self._publish_check_event(
                        state,
                        draft_id="9001" if rng.random() > 0.15 else "9999",
                    )
                elif ev_kind == sm.EventKind.PUBLISH_COMPLETED:
                    ev = sm.ReleaseEvent(
                        kind=ev_kind,
                        generation=gen,
                        payload={
                            "release_id": "9001",
                            "tag": "v2.0.0",
                            "published_feeds": ["appcast.xml"],
                            "make_latest": True,
                        },
                    )
                elif ev_kind == sm.EventKind.PHASE_FAILED:
                    ev = sm.ReleaseEvent(
                        kind=ev_kind,
                        generation=gen,
                        payload={"variant": variant, "failed_phase": state.phase.value, "reason": "chaos", "retryable": True},
                    )
                elif ev_kind == sm.EventKind.RESUME_FROM_CHECKPOINT:
                    if saved_checkpoints:
                        ckpt = copy.deepcopy(rng.choice(saved_checkpoints))
                        if rng.random() < 0.25:
                            ckpt["hmac_sha256"] = "0" * 64
                        ev = sm.ReleaseEvent(
                            kind=ev_kind,
                            generation=gen,
                            payload={"checkpoint": ckpt, "verification_key": HMAC_KEY},
                        )
                    else:
                        continue
                else:
                    ev = sm.ReleaseEvent(
                        kind=sm.EventKind.ROLLBACK_REQUESTED,
                        generation=gen,
                        payload={"reason": "chaos rollback", "cleanup_draft": True},
                    )

                prev = state
                t = clock.tick(rng.randint(1, 30))
                res = sm.step(state, ev, now=t)
                replay = sm.step(prev, ev, now=t)
                self.assertEqual(res, replay)

                if not res.accepted:
                    self.assertIsNotNone(res.refusal)
                    self.assertEqual(res.state, prev)
                    self.assertEqual(res.effects, ())
                else:
                    self.assertIsNone(res.refusal)

                state = res.state

                if mode in ("check", "prepare"):
                    self.assertNotEqual(state.phase, sm.Phase.PUBLISHED)
                    for eff in res.effects:
                        self.assertNotIn(eff.kind, sm.MUTATING_PUBLISH_EFFECTS)

                if state.phase == sm.Phase.PUBLISHED:
                    self.assertIsNotNone(state.publish_check)
                    for v in variants:
                        self.assertEqual(state.variant_map()[v].completed_phase, sm.Phase.DRAFT_BIND)

                if prev.phase in sm.TERMINAL_PHASES:
                    self.assertEqual(state.phase, prev.phase)

                if state.identity is not None and state.phase not in sm.TERMINAL_PHASES and rng.random() < 0.35:
                    saved_checkpoints.append(sm.seal_checkpoint(state, key=HMAC_KEY, now=clock.tick()))

    def test_resolve_variants_cli_matches_all_release_modes(self) -> None:
        sm = self.sm
        cases = [
            ("push", "", "", "", "all", "arm64 x86_64 universal", "arm64", 3),
            ("workflow_dispatch", "all", "", "", "all", "arm64 x86_64 universal", "arm64", 3),
            ("workflow_dispatch", "split", "", "", "split", "arm64 x86_64", "arm64", 2),
            ("workflow_dispatch", "arm64", "", "", "arm64", "arm64", "arm64", 1),
            ("workflow_dispatch", "x86_64", "", "", "x86_64", "x86_64", "x86_64", 1),
            ("workflow_dispatch", "universal", "", "", "universal", "universal", "universal", 1),
            ("push", "", "partial", "x86_64", "partial", "arm64 x86_64 universal", "x86_64", 1),
            ("push", "", "partial", "x86_64 universal", "partial", "arm64 x86_64 universal", "x86_64", 2),
        ]
        for event_name, input_variants, reuse_mode, missing_variants, exp_mode, exp_variants, exp_primary, exp_len in cases:
            with tempfile.TemporaryDirectory() as tmp:
                out_path = Path(tmp) / "github_output"
                env = {
                    **os.environ,
                    "EVENT_NAME": event_name,
                    "INPUT_VARIANTS": input_variants,
                    "REUSE_MODE": reuse_mode,
                    "MISSING_VARIANTS": missing_variants,
                    "GITHUB_OUTPUT": str(out_path),
                }
                proc = subprocess.run(
                    [sys.executable, "-IB", str(MODULE_PATH), "resolve-variants"],
                    env=env,
                    capture_output=True,
                    text=True,
                    check=True,
                )
                self.assertIn(f"Release variant mode: {exp_mode}", proc.stdout)
                parsed = dict(line.split("=", 1) for line in out_path.read_text().splitlines())
                self.assertEqual(parsed["mode"], exp_mode)
                self.assertEqual(parsed["variants"], exp_variants)
                self.assertEqual(parsed["primary_variant"], exp_primary)
                matrix = json.loads(parsed["matrix"])
                self.assertEqual(len(matrix), exp_len)

        with self.assertRaises(ValueError):
            sm.resolve_variant_matrix(
                event_name="workflow_dispatch",
                input_variants="invalid-mode",
                reuse_mode="",
                missing_variants="",
            )

    def test_compose_appcasts_cli_all_combinations_and_fail_closed(self) -> None:
        sm = self.sm
        self.assertEqual(
            sm.plan_appcast_composition(["arm64", "x86_64", "universal"]).feeds,
            ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"),
        )
        self.assertEqual(
            sm.plan_appcast_composition(["arm64", "x86_64"]).feeds,
            ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"),
        )
        uni_plan = sm.plan_appcast_composition(["universal"])
        self.assertEqual(uni_plan.feeds, ("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"))
        self.assertEqual(uni_plan.copy_universal_to, ("appcast.xml", "appcast-arm64.xml", "appcast-x86_64.xml"))
        self.assertEqual(sm.plan_appcast_composition(["arm64"]).feeds, ("appcast-arm64.xml",))
        self.assertEqual(sm.plan_appcast_composition(["x86_64"]).feeds, ("appcast-x86_64.xml",))
        with self.assertRaises(ValueError):
            sm.plan_appcast_composition([])

        with tempfile.TemporaryDirectory() as tmp:
            stage = Path(tmp) / "release-stage"
            stage.mkdir()
            out_path = Path(tmp) / "github_output"
            sample_xml = (
                '<rss><channel><item><enclosure sparkle:edSignature="abc123" /></item></channel></rss>\n'
            )
            (stage / "appcast-universal.xml").write_text(sample_xml)
            subprocess.run(
                [
                    sys.executable,
                    "-IB",
                    str(MODULE_PATH),
                    "compose-appcasts",
                    "--stage-dir",
                    str(stage),
                    "--github-output",
                    str(out_path),
                ],
                check=True,
                capture_output=True,
                text=True,
            )
            self.assertEqual(out_path.read_text().strip(), "feeds=appcast-arm64.xml appcast-x86_64.xml appcast.xml")
            for name in ("appcast.xml", "appcast-arm64.xml", "appcast-x86_64.xml"):
                self.assertEqual((stage / name).read_text(), sample_xml)

            (stage / "appcast-universal.xml").write_text("<rss><channel></channel></rss>\n")
            proc = subprocess.run(
                [
                    sys.executable,
                    "-IB",
                    str(MODULE_PATH),
                    "compose-appcasts",
                    "--stage-dir",
                    str(stage),
                    "--github-output",
                    str(out_path),
                ],
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(proc.returncode, 0)

    def test_release_workflow_delegates_variant_resolution_and_appcast_composition_to_state_machine(self) -> None:
        text = WORKFLOW_PATH.read_text()
        self.assertIn("python3 -IB .github/scripts/public_release_state_machine.py resolve-variants", text)
        self.assertIn(
            'python3 -IB .github/scripts/public_release_state_machine.py compose-appcasts --stage-dir release-stage --github-output "$GITHUB_OUTPUT"',
            text,
        )


if __name__ == "__main__":
    unittest.main()
