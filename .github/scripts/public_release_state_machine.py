#!/usr/bin/env python3
"""Typed public macOS release and publication state machine (RFD 0026 Option B).

Replaces ad-hoc workflow YAML conditionals and inline bash branching with:
- Sum-typed Phase, ReleaseMode, EventKind, RefusalReason, and EffectKind enums.
- Exhaustive Phase x EventKind TRANSITION_TABLE with zero default arm and
  explicitly named refusals, exportable as canonical JSON.
- Pure, deterministic reducer `step(state, event, *, now)` using an explicit
  virtual clock timestamp and emitting declarative side-effect intents.
- HMAC-SHA256 + SHA-256 authenticated persisted phase checkpoints for safe
  multi-arch resume (including partial-arch failure recovery and resume-from-sign)
  with fail-closed tamper detection.
- CLI subcommands (`resolve-variants`, `compose-appcasts`, `export-table`,
  `plan-resume`) invoked directly by release workflows.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
from enum import Enum
import hashlib
import hmac
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from typing import Any, Iterable, Mapping, Sequence

SCHEMA_VERSION = "cmux-public-release-state-machine/1"
CHECKPOINT_SCHEMA_VERSION = "cmux-public-release-checkpoint/1"
REPO = "manaflow-ai/cmux"

VALID_VARIANTS: tuple[str, ...] = ("arm64", "x86_64", "universal")
VARIANT_ARCHES: dict[str, str] = {
    "arm64": "arm64",
    "x86_64": "x86_64",
    "universal": "arm64 x86_64",
}
DMG_FOR_VARIANT: dict[str, str] = {
    "arm64": "cmux-macos-arm64.dmg",
    "x86_64": "cmux-macos-x86_64.dmg",
    "universal": "cmux-macos.dmg",
}

TAG_RE = re.compile(r"^v[0-9]+(?:\.[0-9]+){2,3}$")
SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
SHA64_RE = re.compile(r"^[0-9a-f]{64}$")
PREFIXED_SHA64_RE = re.compile(r"^(?:sha256:)?[0-9a-f]{64}$")
DIGITS_RE = re.compile(r"^[1-9][0-9]{0,18}$")


class ReleaseMode(str, Enum):
    PREPARE = "prepare"
    CHECK = "check"
    PUBLISH = "publish"


class Phase(str, Enum):
    RESOLVE_INPUTS = "resolve_inputs"
    BUILD_UNSIGNED = "build_unsigned"
    PREFLIGHT_VERIFY = "preflight_verify"
    SIGN = "sign"
    NOTARIZE = "notarize"
    STAPLE_AND_VERIFY = "staple_and_verify"
    DRAFT_BIND = "draft_bind"
    PUBLISH_CHECK = "publish_check"
    PUBLISH = "publish"
    PUBLISHED = "published"
    CHECKED = "checked"
    FAILED = "failed"
    ROLLED_BACK = "rolled_back"


ORDERED_PIPELINE_PHASES: tuple[Phase, ...] = (
    Phase.RESOLVE_INPUTS,
    Phase.BUILD_UNSIGNED,
    Phase.PREFLIGHT_VERIFY,
    Phase.SIGN,
    Phase.NOTARIZE,
    Phase.STAPLE_AND_VERIFY,
    Phase.DRAFT_BIND,
    Phase.PUBLISH_CHECK,
    Phase.PUBLISH,
)

ARCH_PIPELINE_PHASES: tuple[Phase, ...] = (
    Phase.BUILD_UNSIGNED,
    Phase.PREFLIGHT_VERIFY,
    Phase.SIGN,
    Phase.NOTARIZE,
    Phase.STAPLE_AND_VERIFY,
    Phase.DRAFT_BIND,
)

TERMINAL_PHASES: frozenset[Phase] = frozenset({
    Phase.PUBLISHED,
    Phase.CHECKED,
    Phase.ROLLED_BACK,
})

_PIPELINE_INDEX: dict[Phase, int] = {phase: idx for idx, phase in enumerate(ORDERED_PIPELINE_PHASES)}


class EventKind(str, Enum):
    INPUTS_RESOLVED = "inputs_resolved"
    BUILD_UNSIGNED_COMPLETED = "build_unsigned_completed"
    PREFLIGHT_VERIFIED = "preflight_verified"
    SIGN_COMPLETED = "sign_completed"
    NOTARIZE_COMPLETED = "notarize_completed"
    STAPLE_AND_VERIFY_COMPLETED = "staple_and_verify_completed"
    DRAFT_BOUND = "draft_bound"
    PUBLISH_CHECK_PASSED = "publish_check_passed"
    PUBLISH_COMPLETED = "publish_completed"
    PHASE_FAILED = "phase_failed"
    RESUME_FROM_CHECKPOINT = "resume_from_checkpoint"
    ROLLBACK_REQUESTED = "rollback_requested"


PER_ARCH_EVENT_PHASE: dict[EventKind, Phase] = {
    EventKind.BUILD_UNSIGNED_COMPLETED: Phase.BUILD_UNSIGNED,
    EventKind.PREFLIGHT_VERIFIED: Phase.PREFLIGHT_VERIFY,
    EventKind.SIGN_COMPLETED: Phase.SIGN,
    EventKind.NOTARIZE_COMPLETED: Phase.NOTARIZE,
    EventKind.STAPLE_AND_VERIFY_COMPLETED: Phase.STAPLE_AND_VERIFY,
    EventKind.DRAFT_BOUND: Phase.DRAFT_BIND,
}


class RefusalReason(str, Enum):
    WRONG_PHASE = "wrong_phase"
    ALREADY_TERMINAL = "already_terminal"
    CHECK_MODE_FORBIDS_PUBLISH = "check_mode_forbids_publish"
    PREPARE_MODE_FORBIDS_PUBLISH = "prepare_mode_forbids_publish"
    IMMUTABLE_PUBLISHED_RELEASE = "immutable_published_release"
    DRAFT_MISMATCH = "draft_mismatch"
    ARCH_INCOMPLETE = "arch_incomplete"
    UNKNOWN_VARIANT = "unknown_variant"
    STALE_GENERATION = "stale_generation"
    TAMPERED_CHECKPOINT = "tampered_checkpoint"
    UNVERIFIED_PREREQUISITE = "unverified_prerequisite"
    DIGEST_MISMATCH = "digest_mismatch"
    INVALID_IDENTITY = "invalid_identity"
    ROLLBACK_NOT_ALLOWED = "rollback_not_allowed"


class EffectKind(str, Enum):
    EMIT_GITHUB_OUTPUTS = "emit_github_outputs"
    SAVE_PHASE_CHECKPOINT = "save_phase_checkpoint"
    START_UNSIGNED_BUILD = "start_unsigned_build"
    RUN_PREFLIGHT_VERIFY = "run_preflight_verify"
    RUN_CODESIGN = "run_codesign"
    SUBMIT_NOTARIZATION = "submit_notarization"
    RUN_STAPLE_AND_VERIFY = "run_staple_and_verify"
    STAGE_DRAFT_BINDING = "stage_draft_binding"
    RUN_PUBLISH_CHECK = "run_publish_check"
    FINALIZE_PUBLIC_RELEASE = "finalize_public_release"
    UPLOAD_R2_APPCASTS = "upload_r2_appcasts"
    CLEANUP_STAGED_DRAFT = "cleanup_staged_draft"
    RECORD_AUDIT_LOG = "record_audit_log"
    HALT_RELEASE = "halt_release"


MUTATING_PUBLISH_EFFECTS: frozenset[EffectKind] = frozenset({
    EffectKind.FINALIZE_PUBLIC_RELEASE,
    EffectKind.UPLOAD_R2_APPCASTS,
})


@dataclass(frozen=True)
class TransitionCell:
    source: Phase
    event: EventKind
    target: Phase | None
    refusal: RefusalReason | None
    guard: str
    description: str


def _build_transition_table() -> dict[tuple[Phase, EventKind], TransitionCell]:
    table: dict[tuple[Phase, EventKind], TransitionCell] = {}

    def allow(src: Phase, ev: EventKind, dst: Phase, guard: str, desc: str) -> None:
        table[(src, ev)] = TransitionCell(
            source=src,
            event=ev,
            target=dst,
            refusal=None,
            guard=guard,
            description=desc,
        )

    def refuse(src: Phase, ev: EventKind, reason: RefusalReason, desc: str) -> None:
        table[(src, ev)] = TransitionCell(
            source=src,
            event=ev,
            target=None,
            refusal=reason,
            guard="none",
            description=desc,
        )

    # 1. RESOLVE_INPUTS
    for ev in EventKind:
        if ev == EventKind.INPUTS_RESOLVED:
            allow(
                Phase.RESOLVE_INPUTS,
                ev,
                Phase.BUILD_UNSIGNED,
                "valid_release_identity",
                "Bind validated release inputs and enter unsigned build phase.",
            )
        elif ev == EventKind.RESUME_FROM_CHECKPOINT:
            allow(
                Phase.RESOLVE_INPUTS,
                ev,
                Phase.BUILD_UNSIGNED,
                "authenticated_checkpoint_verified",
                "Restore verified checkpoint and advance directly to the next incomplete barrier phase.",
            )
        elif ev == EventKind.PHASE_FAILED:
            allow(
                Phase.RESOLVE_INPUTS,
                ev,
                Phase.FAILED,
                "record_failure",
                "Record input resolution failure and halt.",
            )
        elif ev == EventKind.ROLLBACK_REQUESTED:
            allow(
                Phase.RESOLVE_INPUTS,
                ev,
                Phase.ROLLED_BACK,
                "pre_publish_rollback",
                "Abort release before any artifacts or drafts are staged.",
            )
        else:
            refuse(
                Phase.RESOLVE_INPUTS,
                ev,
                RefusalReason.WRONG_PHASE,
                f"Cannot apply {ev.value} before release inputs are resolved.",
            )

    # 2. Active per-architecture pipeline phases:
    #    build_unsigned -> preflight_verify -> sign -> notarize -> staple_and_verify -> draft_bind
    for phase in ARCH_PIPELINE_PHASES:
        p_idx = _PIPELINE_INDEX[phase]
        for ev in EventKind:
            if ev in PER_ARCH_EVENT_PHASE:
                ev_phase = PER_ARCH_EVENT_PHASE[ev]
                ev_idx = _PIPELINE_INDEX[ev_phase]
                if ev_idx >= p_idx:
                    next_phase = ORDERED_PIPELINE_PHASES[ev_idx + 1]
                    allow(
                        phase,
                        ev,
                        next_phase,
                        f"variant_ready_for_{ev_phase.value}",
                        f"Record {ev_phase.value} completion for one variant and recompute barrier phase.",
                    )
                else:
                    refuse(
                        phase,
                        ev,
                        RefusalReason.WRONG_PHASE,
                        f"All variants have already advanced past {ev_phase.value}.",
                    )
            elif ev == EventKind.PHASE_FAILED:
                allow(
                    phase,
                    ev,
                    Phase.FAILED,
                    "record_failure",
                    f"Record failure during {phase.value} while preserving completed variant checkpoints.",
                )
            elif ev == EventKind.ROLLBACK_REQUESTED:
                allow(
                    phase,
                    ev,
                    Phase.ROLLED_BACK,
                    "pre_publish_rollback",
                    f"Roll back unpublished staged assets from {phase.value}.",
                )
            else:
                refuse(
                    phase,
                    ev,
                    RefusalReason.WRONG_PHASE,
                    f"Event {ev.value} is not allowed while aggregate barrier phase is {phase.value}.",
                )

    # 3. PUBLISH_CHECK
    for ev in EventKind:
        if ev == EventKind.PUBLISH_CHECK_PASSED:
            allow(
                Phase.PUBLISH_CHECK,
                ev,
                Phase.PUBLISH,
                "publish_check_identity_and_mode",
                "Advance to publish in publish mode, or terminate cleanly at checked in check/prepare modes.",
            )
        elif ev == EventKind.PHASE_FAILED:
            allow(
                Phase.PUBLISH_CHECK,
                ev,
                Phase.FAILED,
                "record_failure",
                "Halt publication after publish_check failure while preserving draft checkpoints.",
            )
        elif ev == EventKind.ROLLBACK_REQUESTED:
            allow(
                Phase.PUBLISH_CHECK,
                ev,
                Phase.ROLLED_BACK,
                "pre_publish_rollback",
                "Roll back unpublished draft before public finalization.",
            )
        else:
            refuse(
                Phase.PUBLISH_CHECK,
                ev,
                RefusalReason.WRONG_PHASE,
                f"Event {ev.value} is refused while awaiting publish_check.",
            )

    # 4. PUBLISH
    for ev in EventKind:
        if ev == EventKind.PUBLISH_COMPLETED:
            allow(
                Phase.PUBLISH,
                ev,
                Phase.PUBLISHED,
                "publish_mode_and_release_match",
                "Finalize immutable public release and mark release published.",
            )
        elif ev == EventKind.PHASE_FAILED:
            allow(
                Phase.PUBLISH,
                ev,
                Phase.FAILED,
                "record_failure",
                "Record finalization failure and halt for inspection or resume.",
            )
        elif ev == EventKind.ROLLBACK_REQUESTED:
            refuse(
                Phase.PUBLISH,
                ev,
                RefusalReason.ROLLBACK_NOT_ALLOWED,
                "Cannot roll back while publish finalization is in flight; record explicit failure first.",
            )
        else:
            refuse(
                Phase.PUBLISH,
                ev,
                RefusalReason.WRONG_PHASE,
                f"Event {ev.value} is not valid during publish finalization.",
            )

    # 5. FAILED (recoverable via authenticated checkpoint resume or safe pre-publish rollback)
    for ev in EventKind:
        if ev == EventKind.RESUME_FROM_CHECKPOINT:
            allow(
                Phase.FAILED,
                ev,
                Phase.BUILD_UNSIGNED,
                "authenticated_checkpoint_verified",
                "Resume from verified checkpoint after failure, skipping already completed variant phases.",
            )
        elif ev == EventKind.ROLLBACK_REQUESTED:
            allow(
                Phase.FAILED,
                ev,
                Phase.ROLLED_BACK,
                "pre_publish_rollback",
                "Roll back staged unpublished draft after failure.",
            )
        else:
            refuse(
                Phase.FAILED,
                ev,
                RefusalReason.WRONG_PHASE,
                f"Release is halted in failed state; resume from checkpoint or roll back instead of {ev.value}.",
            )

    # 6. PUBLISHED (immutable terminal state)
    for ev in EventKind:
        if ev == EventKind.ROLLBACK_REQUESTED:
            refuse(
                Phase.PUBLISHED,
                ev,
                RefusalReason.IMMUTABLE_PUBLISHED_RELEASE,
                "Published releases are immutable and cannot be rolled back.",
            )
        else:
            refuse(
                Phase.PUBLISHED,
                ev,
                RefusalReason.ALREADY_TERMINAL,
                "Release is already published.",
            )

    # 7. CHECKED (terminal state for check/dry-run and prepare-verified flows)
    for ev in EventKind:
        if ev == EventKind.PUBLISH_COMPLETED:
            refuse(
                Phase.CHECKED,
                ev,
                RefusalReason.CHECK_MODE_FORBIDS_PUBLISH,
                "Dry-run check/prepare mode forbids public release finalization.",
            )
        else:
            refuse(
                Phase.CHECKED,
                ev,
                RefusalReason.ALREADY_TERMINAL,
                "Release check completed in terminal checked state.",
            )

    # 8. ROLLED_BACK (terminal state)
    for ev in EventKind:
        refuse(
            Phase.ROLLED_BACK,
            ev,
            RefusalReason.ALREADY_TERMINAL,
            "Release was already rolled back.",
        )

    return table


TRANSITION_TABLE: dict[tuple[Phase, EventKind], TransitionCell] = _build_transition_table()


def export_transition_table() -> dict[str, Any]:
    """Export the full Phase x EventKind transition table as deterministic canonical data."""
    rows = []
    for phase in Phase:
        for ev in EventKind:
            cell = TRANSITION_TABLE[(phase, ev)]
            rows.append({
                "source": cell.source.value,
                "event": cell.event.value,
                "target": cell.target.value if cell.target is not None else None,
                "refusal": cell.refusal.value if cell.refusal is not None else None,
                "guard": cell.guard,
                "description": cell.description,
            })
    return {
        "schema": SCHEMA_VERSION,
        "phases": [p.value for p in Phase],
        "ordered_phases": [p.value for p in ORDERED_PIPELINE_PHASES],
        "terminal_phases": sorted(p.value for p in TERMINAL_PHASES),
        "events": [e.value for e in EventKind],
        "refusals": [r.value for r in RefusalReason],
        "transitions": rows,
    }


@dataclass(frozen=True)
class ReleaseIdentity:
    tag: str
    source_sha: str
    run_id: str
    attempt: int
    mode: ReleaseMode
    variants: tuple[str, ...]
    primary_variant: str
    draft_id: str
    ref: str
    event_name: str
    repo: str = REPO
    build_number: str = ""


@dataclass(frozen=True)
class VariantProgress:
    variant: str
    completed_phase: Phase = Phase.RESOLVE_INPUTS
    unsigned_digest: str = ""
    remote_daemon_digest: str = ""
    slices: tuple[str, ...] = ()
    info_plist_version: str = ""
    build_number: str = ""
    sparkle_pub_key_digest: str = ""
    signed_digest: str = ""
    entitlements_digest: str = ""
    submission_id: str = ""
    notarized_digest: str = ""
    dmg_name: str = ""
    dmg_size: int = 0
    dmg_digest: str = ""
    appcast_sha256: str = ""
    ed_signature: str = ""
    libintl_verified: bool = False
    draft_id: str = ""
    artifact_id: str = ""
    artifact_digest: str = ""
    receipt_digest: str = ""


@dataclass(frozen=True)
class FailureRecord:
    failed_phase: Phase
    variant: str
    reason: str
    retryable: bool
    failed_at: int


@dataclass(frozen=True)
class PublishCheckRecord:
    draft_id: str
    tag: str
    source_sha: str
    build_number: str
    composed_feeds: tuple[str, ...]
    expected_assets: tuple[str, ...]
    previous_feed_hashes: tuple[tuple[str, str], ...]
    make_latest: bool
    checked_at: int


@dataclass(frozen=True)
class ReleaseState:
    phase: Phase
    generation: int
    identity: ReleaseIdentity | None
    variants: tuple[tuple[str, VariantProgress], ...]
    publish_check: PublishCheckRecord | None
    failure: FailureRecord | None
    published_release_id: str
    published_feeds: tuple[str, ...]
    updated_at: int
    history: tuple[str, ...]

    def variant_map(self) -> dict[str, VariantProgress]:
        return dict(self.variants)


@dataclass(frozen=True)
class Effect:
    kind: EffectKind
    params: tuple[tuple[str, Any], ...] = ()

    def param_map(self) -> dict[str, Any]:
        return dict(self.params)


@dataclass(frozen=True)
class ReleaseEvent:
    kind: EventKind
    generation: int
    payload: Mapping[str, Any]


@dataclass(frozen=True)
class StepResult:
    state: ReleaseState
    effects: tuple[Effect, ...]
    accepted: bool
    refusal: RefusalReason | None
    detail: str


class CheckpointTamperError(ValueError):
    """Raised when a serialized checkpoint fails structural or cryptographic verification."""


def initial_state(*, now: int) -> ReleaseState:
    return ReleaseState(
        phase=Phase.RESOLVE_INPUTS,
        generation=0,
        identity=None,
        variants=(),
        publish_check=None,
        failure=None,
        published_release_id="",
        published_feeds=(),
        updated_at=now,
        history=(),
    )


def _effect(kind: EffectKind, **kwargs: Any) -> Effect:
    return Effect(kind=kind, params=tuple(sorted(kwargs.items())))


def _refuse(state: ReleaseState, reason: RefusalReason, detail: str) -> StepResult:
    return StepResult(state=state, effects=(), accepted=False, refusal=reason, detail=detail)


def _accept(state: ReleaseState, effects: Sequence[Effect], detail: str) -> StepResult:
    return StepResult(state=state, effects=tuple(effects), accepted=True, refusal=None, detail=detail)


def _is_valid_sha64(value: Any) -> bool:
    return isinstance(value, str) and bool(SHA64_RE.fullmatch(value))


def _is_valid_prefixed_sha64(value: Any) -> bool:
    return isinstance(value, str) and bool(PREFIXED_SHA64_RE.fullmatch(value))


def _expected_slices_for(variant: str) -> tuple[str, ...]:
    if variant == "universal":
        return ("arm64", "x86_64")
    if variant in ("arm64", "x86_64"):
        return (variant,)
    raise ValueError(f"unknown variant: {variant!r}")


def _next_phase_for_variant(completed: Phase) -> Phase:
    idx = _PIPELINE_INDEX[completed]
    if completed == Phase.DRAFT_BIND:
        return Phase.PUBLISH_CHECK
    return ORDERED_PIPELINE_PHASES[idx + 1]


def _compute_barrier_phase(
    identity: ReleaseIdentity,
    variants: Mapping[str, VariantProgress],
    publish_check: PublishCheckRecord | None,
) -> Phase:
    next_phases = [_next_phase_for_variant(variants[v].completed_phase) for v in identity.variants]
    barrier = min(next_phases, key=lambda p: _PIPELINE_INDEX[p])
    if barrier == Phase.PUBLISH_CHECK and publish_check is not None:
        return Phase.PUBLISH if identity.mode == ReleaseMode.PUBLISH else Phase.CHECKED
    return barrier


def _validate_identity_payload(payload: Mapping[str, Any]) -> ReleaseIdentity:
    tag = str(payload.get("tag", ""))
    source_sha = str(payload.get("source_sha", ""))
    run_id = str(payload.get("run_id", ""))
    attempt = payload.get("attempt")
    raw_mode = str(payload.get("mode", ""))
    raw_variants = payload.get("variants")
    primary_variant = str(payload.get("primary_variant", ""))
    draft_id = str(payload.get("draft_id", ""))
    ref = str(payload.get("ref", ""))
    event_name = str(payload.get("event_name", ""))
    repo = str(payload.get("repo", REPO))

    if repo != REPO:
        raise ValueError("unexpected repository")
    if not TAG_RE.fullmatch(tag):
        raise ValueError(f"invalid release tag: {tag!r}")
    if not SHA40_RE.fullmatch(source_sha):
        raise ValueError(f"invalid source sha: {source_sha!r}")
    if not DIGITS_RE.fullmatch(run_id):
        raise ValueError(f"invalid run_id: {run_id!r}")
    if type(attempt) is not int or attempt <= 0:
        raise ValueError(f"invalid attempt: {attempt!r}")
    try:
        mode = ReleaseMode(raw_mode)
    except ValueError as exc:
        raise ValueError(f"invalid release mode: {raw_mode!r}") from exc
    if not isinstance(raw_variants, (list, tuple)) or not raw_variants:
        raise ValueError("variants must be a non-empty list")
    variants_list: list[str] = []
    for item in raw_variants:
        if not isinstance(item, str) or item not in VALID_VARIANTS or item in variants_list:
            raise ValueError(f"invalid or duplicate variant: {item!r}")
        variants_list.append(item)
    variants = tuple(variants_list)
    if primary_variant not in variants:
        raise ValueError(f"primary_variant {primary_variant!r} not in {variants!r}")
    if draft_id and not DIGITS_RE.fullmatch(draft_id):
        raise ValueError(f"invalid draft_id: {draft_id!r}")
    allowed_ref = ref == "refs/heads/main" or ref.startswith("refs/heads/rc/") or ref.startswith("refs/tags/v")
    if not allowed_ref:
        raise ValueError(f"disallowed release ref: {ref!r}")
    if event_name not in ("push", "workflow_dispatch"):
        raise ValueError(f"disallowed event_name: {event_name!r}")

    return ReleaseIdentity(
        tag=tag,
        source_sha=source_sha,
        run_id=run_id,
        attempt=attempt,
        mode=mode,
        variants=variants,
        primary_variant=primary_variant,
        draft_id=draft_id,
        ref=ref,
        event_name=event_name,
        repo=repo,
    )


def _serialize_variant(vp: VariantProgress) -> dict[str, Any]:
    return {
        "variant": vp.variant,
        "completed_phase": vp.completed_phase.value,
        "unsigned_digest": vp.unsigned_digest,
        "remote_daemon_digest": vp.remote_daemon_digest,
        "slices": list(vp.slices),
        "info_plist_version": vp.info_plist_version,
        "build_number": vp.build_number,
        "sparkle_pub_key_digest": vp.sparkle_pub_key_digest,
        "signed_digest": vp.signed_digest,
        "entitlements_digest": vp.entitlements_digest,
        "submission_id": vp.submission_id,
        "notarized_digest": vp.notarized_digest,
        "dmg_name": vp.dmg_name,
        "dmg_size": vp.dmg_size,
        "dmg_digest": vp.dmg_digest,
        "appcast_sha256": vp.appcast_sha256,
        "ed_signature": vp.ed_signature,
        "libintl_verified": vp.libintl_verified,
        "draft_id": vp.draft_id,
        "artifact_id": vp.artifact_id,
        "artifact_digest": vp.artifact_digest,
        "receipt_digest": vp.receipt_digest,
    }


def serialize_state(state: ReleaseState) -> dict[str, Any]:
    identity_dict: dict[str, Any] | None = None
    if state.identity is not None:
        ident = state.identity
        identity_dict = {
            "tag": ident.tag,
            "source_sha": ident.source_sha,
            "run_id": ident.run_id,
            "attempt": ident.attempt,
            "mode": ident.mode.value,
            "variants": list(ident.variants),
            "primary_variant": ident.primary_variant,
            "draft_id": ident.draft_id,
            "ref": ident.ref,
            "event_name": ident.event_name,
            "repo": ident.repo,
            "build_number": ident.build_number,
        }
    publish_check_dict: dict[str, Any] | None = None
    if state.publish_check is not None:
        pc = state.publish_check
        publish_check_dict = {
            "draft_id": pc.draft_id,
            "tag": pc.tag,
            "source_sha": pc.source_sha,
            "build_number": pc.build_number,
            "composed_feeds": list(pc.composed_feeds),
            "expected_assets": list(pc.expected_assets),
            "previous_feed_hashes": dict(pc.previous_feed_hashes),
            "make_latest": pc.make_latest,
            "checked_at": pc.checked_at,
        }
    failure_dict: dict[str, Any] | None = None
    if state.failure is not None:
        f = state.failure
        failure_dict = {
            "failed_phase": f.failed_phase.value,
            "variant": f.variant,
            "reason": f.reason,
            "retryable": f.retryable,
            "failed_at": f.failed_at,
        }
    return {
        "phase": state.phase.value,
        "generation": state.generation,
        "identity": identity_dict,
        "variants": {k: _serialize_variant(v) for k, v in state.variants},
        "publish_check": publish_check_dict,
        "failure": failure_dict,
        "published_release_id": state.published_release_id,
        "published_feeds": list(state.published_feeds),
        "updated_at": state.updated_at,
        "history": list(state.history),
    }


def _deserialize_state(raw: Mapping[str, Any]) -> ReleaseState:
    if not isinstance(raw, Mapping):
        raise CheckpointTamperError("checkpoint state must be an object")
    try:
        phase = Phase(raw["phase"])
    except (KeyError, ValueError) as exc:
        raise CheckpointTamperError("invalid phase in checkpoint") from exc
    generation = raw.get("generation")
    if type(generation) is not int or generation < 0:
        raise CheckpointTamperError("invalid generation in checkpoint")
    updated_at = raw.get("updated_at")
    if type(updated_at) is not int or updated_at < 0:
        raise CheckpointTamperError("invalid updated_at in checkpoint")

    raw_ident = raw.get("identity")
    if not isinstance(raw_ident, Mapping):
        raise CheckpointTamperError("checkpoint missing identity")
    try:
        ident = _validate_identity_payload(raw_ident)
    except ValueError as exc:
        raise CheckpointTamperError(f"invalid identity in checkpoint: {exc}") from exc
    build_number = str(raw_ident.get("build_number", ""))
    if build_number and not DIGITS_RE.fullmatch(build_number):
        raise CheckpointTamperError("invalid build_number in checkpoint identity")
    ident = ReleaseIdentity(
        tag=ident.tag,
        source_sha=ident.source_sha,
        run_id=ident.run_id,
        attempt=ident.attempt,
        mode=ident.mode,
        variants=ident.variants,
        primary_variant=ident.primary_variant,
        draft_id=ident.draft_id,
        ref=ident.ref,
        event_name=ident.event_name,
        repo=ident.repo,
        build_number=build_number,
    )

    raw_variants = raw.get("variants")
    if not isinstance(raw_variants, Mapping) or set(raw_variants.keys()) != set(ident.variants):
        raise CheckpointTamperError("checkpoint variants mismatch identity")
    variants_items: list[tuple[str, VariantProgress]] = []
    for vname in ident.variants:
        vr = raw_variants[vname]
        if not isinstance(vr, Mapping) or vr.get("variant") != vname:
            raise CheckpointTamperError(f"invalid variant entry {vname}")
        try:
            comp_phase = Phase(vr["completed_phase"])
        except (KeyError, ValueError) as exc:
            raise CheckpointTamperError(f"invalid completed_phase for {vname}") from exc
        if comp_phase not in _PIPELINE_INDEX or _PIPELINE_INDEX[comp_phase] > _PIPELINE_INDEX[Phase.DRAFT_BIND]:
            raise CheckpointTamperError(f"out-of-range completed_phase for {vname}")
        vp = VariantProgress(
            variant=vname,
            completed_phase=comp_phase,
            unsigned_digest=str(vr.get("unsigned_digest", "")),
            remote_daemon_digest=str(vr.get("remote_daemon_digest", "")),
            slices=tuple(str(s) for s in vr.get("slices", ())),
            info_plist_version=str(vr.get("info_plist_version", "")),
            build_number=str(vr.get("build_number", "")),
            sparkle_pub_key_digest=str(vr.get("sparkle_pub_key_digest", "")),
            signed_digest=str(vr.get("signed_digest", "")),
            entitlements_digest=str(vr.get("entitlements_digest", "")),
            submission_id=str(vr.get("submission_id", "")),
            notarized_digest=str(vr.get("notarized_digest", "")),
            dmg_name=str(vr.get("dmg_name", "")),
            dmg_size=int(vr.get("dmg_size", 0)),
            dmg_digest=str(vr.get("dmg_digest", "")),
            appcast_sha256=str(vr.get("appcast_sha256", "")),
            ed_signature=str(vr.get("ed_signature", "")),
            libintl_verified=bool(vr.get("libintl_verified", False)),
            draft_id=str(vr.get("draft_id", "")),
            artifact_id=str(vr.get("artifact_id", "")),
            artifact_digest=str(vr.get("artifact_digest", "")),
            receipt_digest=str(vr.get("receipt_digest", "")),
        )
        # Verify digest chain continuity matches claimed completed_phase.
        if _PIPELINE_INDEX[comp_phase] >= _PIPELINE_INDEX[Phase.BUILD_UNSIGNED] and not _is_valid_sha64(vp.unsigned_digest):
            raise CheckpointTamperError(f"missing unsigned_digest for {vname}")
        if _PIPELINE_INDEX[comp_phase] >= _PIPELINE_INDEX[Phase.SIGN] and not _is_valid_sha64(vp.signed_digest):
            raise CheckpointTamperError(f"missing signed_digest for {vname}")
        if _PIPELINE_INDEX[comp_phase] >= _PIPELINE_INDEX[Phase.NOTARIZE] and not _is_valid_sha64(vp.notarized_digest):
            raise CheckpointTamperError(f"missing notarized_digest for {vname}")
        if _PIPELINE_INDEX[comp_phase] >= _PIPELINE_INDEX[Phase.STAPLE_AND_VERIFY] and not _is_valid_sha64(vp.dmg_digest):
            raise CheckpointTamperError(f"missing dmg_digest for {vname}")
        if _PIPELINE_INDEX[comp_phase] >= _PIPELINE_INDEX[Phase.DRAFT_BIND] and not _is_valid_sha64(vp.receipt_digest):
            raise CheckpointTamperError(f"missing receipt_digest for {vname}")
        variants_items.append((vname, vp))

    pc_record: PublishCheckRecord | None = None
    raw_pc = raw.get("publish_check")
    if raw_pc is not None:
        if not isinstance(raw_pc, Mapping):
            raise CheckpointTamperError("invalid publish_check in checkpoint")
        raw_hashes = raw_pc.get("previous_feed_hashes")
        if not isinstance(raw_hashes, Mapping):
            raise CheckpointTamperError("invalid previous_feed_hashes in checkpoint")
        pc_record = PublishCheckRecord(
            draft_id=str(raw_pc.get("draft_id", "")),
            tag=str(raw_pc.get("tag", "")),
            source_sha=str(raw_pc.get("source_sha", "")),
            build_number=str(raw_pc.get("build_number", "")),
            composed_feeds=tuple(str(x) for x in raw_pc.get("composed_feeds", ())),
            expected_assets=tuple(str(x) for x in raw_pc.get("expected_assets", ())),
            previous_feed_hashes=tuple(sorted((str(k), str(v)) for k, v in raw_hashes.items())),
            make_latest=bool(raw_pc.get("make_latest", False)),
            checked_at=int(raw_pc.get("checked_at", 0)),
        )

    failure_record: FailureRecord | None = None
    raw_failure = raw.get("failure")
    if raw_failure is not None:
        if not isinstance(raw_failure, Mapping):
            raise CheckpointTamperError("invalid failure in checkpoint")
        try:
            failed_phase = Phase(raw_failure["failed_phase"])
        except (KeyError, ValueError) as exc:
            raise CheckpointTamperError("invalid failed_phase in checkpoint") from exc
        failure_record = FailureRecord(
            failed_phase=failed_phase,
            variant=str(raw_failure.get("variant", "")),
            reason=str(raw_failure.get("reason", "")),
            retryable=bool(raw_failure.get("retryable", False)),
            failed_at=int(raw_failure.get("failed_at", 0)),
        )

    history = tuple(str(x) for x in raw.get("history", ()))
    published_feeds = tuple(str(x) for x in raw.get("published_feeds", ()))
    return ReleaseState(
        phase=phase,
        generation=generation,
        identity=ident,
        variants=tuple(variants_items),
        publish_check=pc_record,
        failure=failure_record,
        published_release_id=str(raw.get("published_release_id", "")),
        published_feeds=published_feeds,
        updated_at=updated_at,
        history=history,
    )


def _key_bytes(key: bytes | str) -> bytes:
    if isinstance(key, bytes):
        raw = key
    elif isinstance(key, str):
        raw = key.encode("utf-8")
    else:
        raise CheckpointTamperError("verification key must be bytes or str")
    if not raw:
        raise CheckpointTamperError("empty verification key")
    return raw


def seal_checkpoint(state: ReleaseState, *, key: bytes | str, now: int) -> dict[str, Any]:
    """Create a canonical SHA-256 + HMAC-SHA256 authenticated checkpoint envelope."""
    if state.identity is None:
        raise ValueError("cannot seal checkpoint before inputs are resolved")
    body = {
        "schema": CHECKPOINT_SCHEMA_VERSION,
        "sealed_at": now,
        "state": serialize_state(state),
    }
    canonical = json.dumps(body, sort_keys=True, separators=(",", ":")).encode("utf-8")
    content_sha = hashlib.sha256(canonical).hexdigest()
    mac = hmac.new(_key_bytes(key), canonical, hashlib.sha256).hexdigest()
    return {
        **body,
        "content_sha256": content_sha,
        "hmac_sha256": mac,
    }


def verify_and_load_checkpoint(checkpoint: Mapping[str, Any], *, key: bytes | str) -> ReleaseState:
    """Verify checkpoint integrity and HMAC seal in constant time, or raise CheckpointTamperError."""
    if not isinstance(checkpoint, Mapping):
        raise CheckpointTamperError("checkpoint must be a mapping")
    if checkpoint.get("schema") != CHECKPOINT_SCHEMA_VERSION:
        raise CheckpointTamperError("unknown checkpoint schema")
    sealed_at = checkpoint.get("sealed_at")
    if type(sealed_at) is not int or sealed_at <= 0:
        raise CheckpointTamperError("invalid sealed_at")
    got_sha = checkpoint.get("content_sha256")
    got_mac = checkpoint.get("hmac_sha256")
    if not (_is_valid_sha64(got_sha) and _is_valid_sha64(got_mac)):
        raise CheckpointTamperError("missing or malformed checkpoint digests")
    raw_state = checkpoint.get("state")
    if not isinstance(raw_state, Mapping):
        raise CheckpointTamperError("missing state object")

    body = {
        "schema": checkpoint["schema"],
        "sealed_at": sealed_at,
        "state": raw_state,
    }
    canonical = json.dumps(body, sort_keys=True, separators=(",", ":")).encode("utf-8")
    expected_sha = hashlib.sha256(canonical).hexdigest()
    expected_mac = hmac.new(_key_bytes(key), canonical, hashlib.sha256).hexdigest()
    if not hmac.compare_digest(expected_sha, str(got_sha)):
        raise CheckpointTamperError("checkpoint content digest mismatch")
    if not hmac.compare_digest(expected_mac, str(got_mac)):
        raise CheckpointTamperError("checkpoint HMAC verification failed")

    return _deserialize_state(raw_state)


def _with_variant(
    state: ReleaseState,
    variant_name: str,
    updated: VariantProgress,
    *,
    identity: ReleaseIdentity,
    now: int,
    history_entry: str,
) -> ReleaseState:
    vmap = state.variant_map()
    vmap[variant_name] = updated
    ordered_variants = tuple((v, vmap[v]) for v in identity.variants)
    next_phase = _compute_barrier_phase(identity, vmap, state.publish_check)
    return ReleaseState(
        phase=next_phase,
        generation=state.generation + 1,
        identity=identity,
        variants=ordered_variants,
        publish_check=state.publish_check,
        failure=None,
        published_release_id=state.published_release_id,
        published_feeds=state.published_feeds,
        updated_at=now,
        history=state.history + (history_entry,),
    )


def _step_per_arch(state: ReleaseState, event: ReleaseEvent, *, now: int) -> StepResult:
    assert state.identity is not None
    ident = state.identity
    payload = event.payload
    variant = payload.get("variant")
    if not isinstance(variant, str) or variant not in ident.variants:
        return _refuse(state, RefusalReason.UNKNOWN_VARIANT, f"variant {variant!r} is not in {ident.variants!r}")

    vmap = state.variant_map()
    current = vmap[variant]
    target_phase = PER_ARCH_EVENT_PHASE[event.kind]
    expected_prev = ORDERED_PIPELINE_PHASES[_PIPELINE_INDEX[target_phase] - 1]
    if current.completed_phase != expected_prev:
        return _refuse(
            state,
            RefusalReason.UNVERIFIED_PREREQUISITE,
            f"variant {variant} is at {current.completed_phase.value}, expected {expected_prev.value} before {target_phase.value}",
        )

    if event.kind == EventKind.BUILD_UNSIGNED_COMPLETED:
        unsigned_digest = payload.get("unsigned_digest")
        remote_daemon_digest = payload.get("remote_daemon_digest")
        raw_slices = payload.get("slices")
        expected_slices = _expected_slices_for(variant)
        if not (_is_valid_sha64(unsigned_digest) and _is_valid_sha64(remote_daemon_digest)):
            return _refuse(state, RefusalReason.DIGEST_MISMATCH, "invalid unsigned or remote daemon digest")
        if not isinstance(raw_slices, (list, tuple)) or tuple(raw_slices) != expected_slices:
            return _refuse(
                state,
                RefusalReason.DIGEST_MISMATCH,
                f"slices {raw_slices!r} do not match expected {expected_slices!r} for {variant}",
            )
        updated_vp = VariantProgress(
            variant=variant,
            completed_phase=Phase.BUILD_UNSIGNED,
            unsigned_digest=str(unsigned_digest),
            remote_daemon_digest=str(remote_daemon_digest),
            slices=expected_slices,
        )
        next_state = _with_variant(
            state,
            variant,
            updated_vp,
            identity=ident,
            now=now,
            history_entry=f"build_unsigned:{variant}@{now}",
        )
        return _accept(
            next_state,
            (
                _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.BUILD_UNSIGNED.value, variant=variant),
                _effect(EffectKind.RUN_PREFLIGHT_VERIFY, variant=variant, unsigned_digest=updated_vp.unsigned_digest),
            ),
            f"{variant} unsigned build recorded",
        )

    if event.kind == EventKind.PREFLIGHT_VERIFIED:
        unsigned_digest = payload.get("unsigned_digest")
        info_ver = str(payload.get("info_plist_version", ""))
        build_num = str(payload.get("build_number", ""))
        spk_digest = payload.get("sparkle_pub_key_digest")
        if unsigned_digest != current.unsigned_digest:
            return _refuse(state, RefusalReason.DIGEST_MISMATCH, "preflight unsigned_digest mismatch")
        if info_ver != ident.tag.removeprefix("v"):
            return _refuse(state, RefusalReason.DRAFT_MISMATCH, f"Info.plist version {info_ver!r} != tag {ident.tag!r}")
        if not DIGITS_RE.fullmatch(build_num) or not _is_valid_sha64(spk_digest):
            return _refuse(state, RefusalReason.INVALID_IDENTITY, "invalid build_number or Sparkle public key digest")
        if ident.build_number and ident.build_number != build_num:
            return _refuse(
                state,
                RefusalReason.DRAFT_MISMATCH,
                f"variant {variant} build_number {build_num} != {ident.build_number}",
            )
        new_ident = ReleaseIdentity(
            tag=ident.tag,
            source_sha=ident.source_sha,
            run_id=ident.run_id,
            attempt=ident.attempt,
            mode=ident.mode,
            variants=ident.variants,
            primary_variant=ident.primary_variant,
            draft_id=ident.draft_id,
            ref=ident.ref,
            event_name=ident.event_name,
            repo=ident.repo,
            build_number=build_num,
        )
        updated_vp = VariantProgress(
            variant=variant,
            completed_phase=Phase.PREFLIGHT_VERIFY,
            unsigned_digest=current.unsigned_digest,
            remote_daemon_digest=current.remote_daemon_digest,
            slices=current.slices,
            info_plist_version=info_ver,
            build_number=build_num,
            sparkle_pub_key_digest=str(spk_digest),
        )
        next_state = _with_variant(
            state,
            variant,
            updated_vp,
            identity=new_ident,
            now=now,
            history_entry=f"preflight_verify:{variant}@{now}",
        )
        return _accept(
            next_state,
            (
                _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.PREFLIGHT_VERIFY.value, variant=variant),
                _effect(EffectKind.RUN_CODESIGN, variant=variant, unsigned_digest=current.unsigned_digest),
            ),
            f"{variant} preflight verified",
        )

    if event.kind == EventKind.SIGN_COMPLETED:
        unsigned_digest = payload.get("unsigned_digest")
        signed_digest = payload.get("signed_digest")
        entitlements_digest = payload.get("entitlements_digest")
        if unsigned_digest != current.unsigned_digest:
            return _refuse(state, RefusalReason.DIGEST_MISMATCH, "sign unsigned_digest mismatch")
        if not (_is_valid_sha64(signed_digest) and _is_valid_sha64(entitlements_digest)):
            return _refuse(state, RefusalReason.DIGEST_MISMATCH, "invalid signed or entitlements digest")
        updated_vp = VariantProgress(
            variant=variant,
            completed_phase=Phase.SIGN,
            unsigned_digest=current.unsigned_digest,
            remote_daemon_digest=current.remote_daemon_digest,
            slices=current.slices,
            info_plist_version=current.info_plist_version,
            build_number=current.build_number,
            sparkle_pub_key_digest=current.sparkle_pub_key_digest,
            signed_digest=str(signed_digest),
            entitlements_digest=str(entitlements_digest),
        )
        next_state = _with_variant(
            state,
            variant,
            updated_vp,
            identity=ident,
            now=now,
            history_entry=f"sign:{variant}@{now}",
        )
        return _accept(
            next_state,
            (
                _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.SIGN.value, variant=variant),
                _effect(EffectKind.SUBMIT_NOTARIZATION, variant=variant, signed_digest=updated_vp.signed_digest),
            ),
            f"{variant} codesigned",
        )

    if event.kind == EventKind.NOTARIZE_COMPLETED:
        signed_digest = payload.get("signed_digest")
        submission_id = str(payload.get("submission_id", "")).strip()
        notarized_digest = payload.get("notarized_digest")
        if signed_digest != current.signed_digest:
            return _refuse(state, RefusalReason.DIGEST_MISMATCH, "notarize signed_digest mismatch")
        if not submission_id or not _is_valid_sha64(notarized_digest):
            return _refuse(state, RefusalReason.DIGEST_MISMATCH, "missing submission_id or invalid notarized_digest")
        updated_vp = VariantProgress(
            variant=variant,
            completed_phase=Phase.NOTARIZE,
            unsigned_digest=current.unsigned_digest,
            remote_daemon_digest=current.remote_daemon_digest,
            slices=current.slices,
            info_plist_version=current.info_plist_version,
            build_number=current.build_number,
            sparkle_pub_key_digest=current.sparkle_pub_key_digest,
            signed_digest=current.signed_digest,
            entitlements_digest=current.entitlements_digest,
            submission_id=submission_id,
            notarized_digest=str(notarized_digest),
        )
        next_state = _with_variant(
            state,
            variant,
            updated_vp,
            identity=ident,
            now=now,
            history_entry=f"notarize:{variant}@{now}",
        )
        return _accept(
            next_state,
            (
                _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.NOTARIZE.value, variant=variant),
                _effect(EffectKind.RUN_STAPLE_AND_VERIFY, variant=variant, notarized_digest=updated_vp.notarized_digest),
            ),
            f"{variant} notarized ({submission_id})",
        )

    if event.kind == EventKind.STAPLE_AND_VERIFY_COMPLETED:
        notarized_digest = payload.get("notarized_digest")
        dmg_name = str(payload.get("dmg_name", ""))
        dmg_size = payload.get("dmg_size")
        dmg_digest = payload.get("dmg_digest")
        appcast_sha256 = payload.get("appcast_sha256")
        ed_signature = str(payload.get("ed_signature", "")).strip()
        libintl_verified = payload.get("libintl_verified")
        if notarized_digest != current.notarized_digest:
            return _refuse(state, RefusalReason.DIGEST_MISMATCH, "staple notarized_digest mismatch")
        if dmg_name != DMG_FOR_VARIANT[variant]:
            return _refuse(state, RefusalReason.DRAFT_MISMATCH, f"unexpected DMG name {dmg_name!r} for {variant}")
        if type(dmg_size) is not int or dmg_size <= 0:
            return _refuse(state, RefusalReason.DIGEST_MISMATCH, "invalid dmg_size")
        if not (_is_valid_sha64(dmg_digest) and _is_valid_sha64(appcast_sha256) and ed_signature and libintl_verified is True):
            return _refuse(state, RefusalReason.UNVERIFIED_PREREQUISITE, "incomplete staple/appcast/libintl verification")
        updated_vp = VariantProgress(
            variant=variant,
            completed_phase=Phase.STAPLE_AND_VERIFY,
            unsigned_digest=current.unsigned_digest,
            remote_daemon_digest=current.remote_daemon_digest,
            slices=current.slices,
            info_plist_version=current.info_plist_version,
            build_number=current.build_number,
            sparkle_pub_key_digest=current.sparkle_pub_key_digest,
            signed_digest=current.signed_digest,
            entitlements_digest=current.entitlements_digest,
            submission_id=current.submission_id,
            notarized_digest=current.notarized_digest,
            dmg_name=dmg_name,
            dmg_size=dmg_size,
            dmg_digest=str(dmg_digest),
            appcast_sha256=str(appcast_sha256),
            ed_signature=ed_signature,
            libintl_verified=True,
        )
        next_state = _with_variant(
            state,
            variant,
            updated_vp,
            identity=ident,
            now=now,
            history_entry=f"staple_and_verify:{variant}@{now}",
        )
        return _accept(
            next_state,
            (
                _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.STAPLE_AND_VERIFY.value, variant=variant),
                _effect(EffectKind.STAGE_DRAFT_BINDING, variant=variant, draft_id=ident.draft_id, dmg_digest=updated_vp.dmg_digest),
            ),
            f"{variant} stapled and verified",
        )

    # EventKind.DRAFT_BOUND
    tag = str(payload.get("tag", ""))
    source_sha = str(payload.get("source_sha", ""))
    draft_id = str(payload.get("draft_id", ""))
    dmg_digest = payload.get("dmg_digest")
    artifact_id = str(payload.get("artifact_id", ""))
    artifact_digest = payload.get("artifact_digest")
    receipt_digest = payload.get("receipt_digest")

    if tag != ident.tag or source_sha != ident.source_sha:
        return _refuse(state, RefusalReason.DRAFT_MISMATCH, "draft_bind tag/source_sha mismatch")
    if ident.draft_id and draft_id != ident.draft_id:
        return _refuse(state, RefusalReason.DRAFT_MISMATCH, f"draft_id {draft_id!r} != pinned {ident.draft_id!r}")
    if dmg_digest != current.dmg_digest:
        return _refuse(state, RefusalReason.DIGEST_MISMATCH, "draft_bind dmg_digest mismatch")
    if not (DIGITS_RE.fullmatch(artifact_id) and _is_valid_prefixed_sha64(artifact_digest) and _is_valid_sha64(receipt_digest)):
        return _refuse(state, RefusalReason.DIGEST_MISMATCH, "invalid artifact pin or receipt digest")

    updated_vp = VariantProgress(
        variant=variant,
        completed_phase=Phase.DRAFT_BIND,
        unsigned_digest=current.unsigned_digest,
        remote_daemon_digest=current.remote_daemon_digest,
        slices=current.slices,
        info_plist_version=current.info_plist_version,
        build_number=current.build_number,
        sparkle_pub_key_digest=current.sparkle_pub_key_digest,
        signed_digest=current.signed_digest,
        entitlements_digest=current.entitlements_digest,
        submission_id=current.submission_id,
        notarized_digest=current.notarized_digest,
        dmg_name=current.dmg_name,
        dmg_size=current.dmg_size,
        dmg_digest=current.dmg_digest,
        appcast_sha256=current.appcast_sha256,
        ed_signature=current.ed_signature,
        libintl_verified=current.libintl_verified,
        draft_id=draft_id,
        artifact_id=artifact_id,
        artifact_digest=str(artifact_digest),
        receipt_digest=str(receipt_digest),
    )
    next_state = _with_variant(
        state,
        variant,
        updated_vp,
        identity=ident,
        now=now,
        history_entry=f"draft_bind:{variant}@{now}",
    )
    effects = [_effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.DRAFT_BIND.value, variant=variant)]
    if next_state.phase == Phase.PUBLISH_CHECK:
        effects.append(_effect(EffectKind.RUN_PUBLISH_CHECK, tag=ident.tag, draft_id=ident.draft_id, mode=ident.mode.value))
    return _accept(next_state, effects, f"{variant} bound to draft {draft_id or '(unpinned)'}")


def step(state: ReleaseState, event: ReleaseEvent, *, now: int) -> StepResult:
    """Pure, deterministic state machine reducer (RFD 0026 Option B).

    Uses direct lookup into the exhaustive Phase x EventKind TRANSITION_TABLE
    with zero default arm. Never performs I/O or reads wall-clock time.
    """
    cell = TRANSITION_TABLE[(state.phase, event.kind)]
    if cell.refusal is not None:
        return _refuse(state, cell.refusal, cell.description)

    if event.generation != state.generation:
        return _refuse(
            state,
            RefusalReason.STALE_GENERATION,
            f"event generation {event.generation} != current state generation {state.generation}",
        )

    payload = event.payload

    if event.kind == EventKind.INPUTS_RESOLVED:
        try:
            ident = _validate_identity_payload(payload)
        except ValueError as exc:
            return _refuse(state, RefusalReason.INVALID_IDENTITY, str(exc))
        variants = tuple((v, VariantProgress(variant=v)) for v in ident.variants)
        next_state = ReleaseState(
            phase=Phase.BUILD_UNSIGNED,
            generation=state.generation + 1,
            identity=ident,
            variants=variants,
            publish_check=None,
            failure=None,
            published_release_id="",
            published_feeds=(),
            updated_at=now,
            history=state.history + (f"resolve_inputs:{ident.tag}:{ident.mode.value}@{now}",),
        )
        effects = (
            _effect(
                EffectKind.EMIT_GITHUB_OUTPUTS,
                mode=ident.mode.value,
                variants=" ".join(ident.variants),
                primary_variant=ident.primary_variant,
            ),
            _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.RESOLVE_INPUTS.value),
            _effect(EffectKind.START_UNSIGNED_BUILD, variants=ident.variants, source_sha=ident.source_sha),
        )
        return _accept(next_state, effects, f"resolved inputs for {ident.tag} ({ident.mode.value})")

    if event.kind == EventKind.RESUME_FROM_CHECKPOINT:
        ckpt = payload.get("checkpoint")
        key = payload.get("verification_key")
        try:
            restored = verify_and_load_checkpoint(ckpt, key=key)
        except CheckpointTamperError as exc:
            return _refuse(state, RefusalReason.TAMPERED_CHECKPOINT, str(exc))
        assert restored.identity is not None
        if restored.phase in TERMINAL_PHASES:
            return _refuse(state, RefusalReason.ALREADY_TERMINAL, f"checkpoint is already terminal ({restored.phase.value})")

        vmap = restored.variant_map()
        raw_target = payload.get("target_phase")
        if raw_target is not None and str(raw_target).strip() != "":
            try:
                target = Phase(str(raw_target))
            except ValueError:
                return _refuse(state, RefusalReason.UNVERIFIED_PREREQUISITE, f"unknown target_phase {raw_target!r}")
            if target not in _PIPELINE_INDEX or target == Phase.RESOLVE_INPUTS:
                return _refuse(state, RefusalReason.UNVERIFIED_PREREQUISITE, f"cannot resume directly at {target.value}")
            required_prev_idx = _PIPELINE_INDEX[target] - 1
            for vname in restored.identity.variants:
                if _PIPELINE_INDEX[vmap[vname].completed_phase] < required_prev_idx:
                    return _refuse(
                        state,
                        RefusalReason.UNVERIFIED_PREREQUISITE,
                        f"variant {vname} completed {vmap[vname].completed_phase.value}, below prerequisite for {target.value}",
                    )

        barrier = _compute_barrier_phase(restored.identity, vmap, restored.publish_check)
        next_gen = max(state.generation, restored.generation) + 1
        resumed_state = ReleaseState(
            phase=barrier,
            generation=next_gen,
            identity=restored.identity,
            variants=restored.variants,
            publish_check=restored.publish_check,
            failure=None,
            published_release_id=restored.published_release_id,
            published_feeds=restored.published_feeds,
            updated_at=now,
            history=restored.history + (f"resume:{barrier.value}@{now}",),
        )
        skipped_variants = tuple(
            v for v in restored.identity.variants if vmap[v].completed_phase == Phase.DRAFT_BIND
        )
        effects = (
            _effect(
                EffectKind.RECORD_AUDIT_LOG,
                action="resume_from_checkpoint",
                resumed_phase=barrier.value,
                skipped_variants=skipped_variants,
            ),
            _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=barrier.value),
        )
        return _accept(resumed_state, effects, f"resumed authenticated checkpoint at {barrier.value}")

    if event.kind in PER_ARCH_EVENT_PHASE:
        return _step_per_arch(state, event, now=now)

    if event.kind == EventKind.PUBLISH_CHECK_PASSED:
        assert state.identity is not None
        ident = state.identity
        vmap = state.variant_map()
        for vname in ident.variants:
            if vmap[vname].completed_phase != Phase.DRAFT_BIND:
                return _refuse(state, RefusalReason.ARCH_INCOMPLETE, f"variant {vname} has not completed draft_bind")

        tag = str(payload.get("tag", ""))
        source_sha = str(payload.get("source_sha", ""))
        draft_id = str(payload.get("draft_id", ""))
        build_number = str(payload.get("build_number", ""))
        raw_feeds = payload.get("composed_feeds")
        raw_assets = payload.get("expected_assets")
        raw_prev_hashes = payload.get("previous_feed_hashes")
        make_latest = bool(payload.get("make_latest", False))

        if tag != ident.tag or source_sha != ident.source_sha:
            return _refuse(state, RefusalReason.DRAFT_MISMATCH, "publish_check tag/source_sha mismatch")
        if ident.draft_id and draft_id != ident.draft_id:
            return _refuse(state, RefusalReason.DRAFT_MISMATCH, f"publish_check draft_id {draft_id!r} != {ident.draft_id!r}")
        if ident.build_number and build_number != ident.build_number:
            return _refuse(state, RefusalReason.DRAFT_MISMATCH, f"publish_check build_number {build_number!r} != {ident.build_number!r}")
        if not isinstance(raw_feeds, (list, tuple)) or not raw_feeds:
            return _refuse(state, RefusalReason.UNVERIFIED_PREREQUISITE, "composed_feeds must be non-empty")
        if not isinstance(raw_assets, (list, tuple)) or not raw_assets:
            return _refuse(state, RefusalReason.UNVERIFIED_PREREQUISITE, "expected_assets must be non-empty")
        if not isinstance(raw_prev_hashes, Mapping):
            return _refuse(state, RefusalReason.UNVERIFIED_PREREQUISITE, "previous_feed_hashes must be a mapping")
        for fname, digest in raw_prev_hashes.items():
            if not isinstance(fname, str) or not _is_valid_sha64(digest):
                return _refuse(state, RefusalReason.DIGEST_MISMATCH, f"invalid previous feed hash for {fname!r}")

        pc_record = PublishCheckRecord(
            draft_id=draft_id,
            tag=tag,
            source_sha=source_sha,
            build_number=build_number,
            composed_feeds=tuple(str(x) for x in raw_feeds),
            expected_assets=tuple(str(x) for x in raw_assets),
            previous_feed_hashes=tuple(sorted((str(k), str(v)) for k, v in raw_prev_hashes.items())),
            make_latest=make_latest,
            checked_at=now,
        )

        # Dry-run check mode and prepare mode NEVER emit mutating publish effects.
        if ident.mode in (ReleaseMode.CHECK, ReleaseMode.PREPARE):
            checked_state = ReleaseState(
                phase=Phase.CHECKED,
                generation=state.generation + 1,
                identity=ident,
                variants=state.variants,
                publish_check=pc_record,
                failure=None,
                published_release_id="",
                published_feeds=(),
                updated_at=now,
                history=state.history + (f"publish_check_terminal:{ident.mode.value}@{now}",),
            )
            effects = (
                _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.CHECKED.value),
                _effect(EffectKind.RECORD_AUDIT_LOG, action="publish_check_passed_dry_run", mode=ident.mode.value, tag=ident.tag),
            )
            return _accept(checked_state, effects, f"publish_check passed in non-mutating {ident.mode.value} mode")

        next_state = ReleaseState(
            phase=Phase.PUBLISH,
            generation=state.generation + 1,
            identity=ident,
            variants=state.variants,
            publish_check=pc_record,
            failure=None,
            published_release_id="",
            published_feeds=(),
            updated_at=now,
            history=state.history + (f"publish_check_passed:{ident.tag}@{now}",),
        )
        effects = (
            _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.PUBLISH.value),
            _effect(
                EffectKind.FINALIZE_PUBLIC_RELEASE,
                tag=ident.tag,
                draft_id=draft_id,
                make_latest=make_latest,
                expected_assets=pc_record.expected_assets,
            ),
            _effect(
                EffectKind.UPLOAD_R2_APPCASTS,
                tag=ident.tag,
                feeds=pc_record.composed_feeds,
                make_latest=make_latest,
            ),
        )
        return _accept(next_state, effects, f"publish_check passed; ready to publish {ident.tag}")

    if event.kind == EventKind.PUBLISH_COMPLETED:
        assert state.identity is not None
        ident = state.identity
        if ident.mode == ReleaseMode.CHECK:
            return _refuse(state, RefusalReason.CHECK_MODE_FORBIDS_PUBLISH, "check mode cannot finalize publication")
        if ident.mode == ReleaseMode.PREPARE:
            return _refuse(state, RefusalReason.PREPARE_MODE_FORBIDS_PUBLISH, "prepare mode cannot finalize publication")
        if state.publish_check is None:
            return _refuse(state, RefusalReason.UNVERIFIED_PREREQUISITE, "publish_check missing before publish completion")

        release_id = str(payload.get("release_id", ""))
        tag = str(payload.get("tag", ""))
        raw_feeds = payload.get("published_feeds")
        if tag != ident.tag or not DIGITS_RE.fullmatch(release_id):
            return _refuse(state, RefusalReason.DRAFT_MISMATCH, "published release tag or release_id mismatch")
        if ident.draft_id and release_id != ident.draft_id:
            return _refuse(state, RefusalReason.DRAFT_MISMATCH, f"published release_id {release_id} != draft_id {ident.draft_id}")
        if not isinstance(raw_feeds, (list, tuple)):
            return _refuse(state, RefusalReason.UNVERIFIED_PREREQUISITE, "published_feeds must be a list")

        published_state = ReleaseState(
            phase=Phase.PUBLISHED,
            generation=state.generation + 1,
            identity=ident,
            variants=state.variants,
            publish_check=state.publish_check,
            failure=None,
            published_release_id=release_id,
            published_feeds=tuple(str(x) for x in raw_feeds),
            updated_at=now,
            history=state.history + (f"published:{ident.tag}:{release_id}@{now}",),
        )
        effects = (
            _effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.PUBLISHED.value),
            _effect(EffectKind.RECORD_AUDIT_LOG, action="published", tag=ident.tag, release_id=release_id),
        )
        return _accept(published_state, effects, f"published release {ident.tag} (id {release_id})")

    if event.kind == EventKind.PHASE_FAILED:
        raw_failed = str(payload.get("failed_phase", state.phase.value))
        try:
            failed_phase = Phase(raw_failed)
        except ValueError:
            failed_phase = state.phase
        variant = str(payload.get("variant", ""))
        reason = str(payload.get("reason", "unspecified failure"))
        retryable = bool(payload.get("retryable", True))
        failure = FailureRecord(
            failed_phase=failed_phase,
            variant=variant,
            reason=reason,
            retryable=retryable,
            failed_at=now,
        )
        failed_state = ReleaseState(
            phase=Phase.FAILED,
            generation=state.generation + 1,
            identity=state.identity,
            variants=state.variants,
            publish_check=state.publish_check,
            failure=failure,
            published_release_id=state.published_release_id,
            published_feeds=state.published_feeds,
            updated_at=now,
            history=state.history + (f"failed:{failed_phase.value}:{variant or 'global'}@{now}",),
        )
        effects: list[Effect] = [
            _effect(EffectKind.HALT_RELEASE, failed_phase=failed_phase.value, variant=variant, reason=reason, retryable=retryable),
        ]
        if state.identity is not None:
            effects.append(_effect(EffectKind.SAVE_PHASE_CHECKPOINT, phase=Phase.FAILED.value, failed_phase=failed_phase.value))
        return _accept(failed_state, effects, f"failed in {failed_phase.value}: {reason}")

    if event.kind == EventKind.ROLLBACK_REQUESTED:
        reason = str(payload.get("reason", "rollback requested"))
        cleanup_draft = bool(payload.get("cleanup_draft", True))
        rolled_back_state = ReleaseState(
            phase=Phase.ROLLED_BACK,
            generation=state.generation + 1,
            identity=state.identity,
            variants=state.variants,
            publish_check=state.publish_check,
            failure=state.failure,
            published_release_id="",
            published_feeds=(),
            updated_at=now,
            history=state.history + (f"rolled_back@{now}",),
        )
        effects_list: list[Effect] = [
            _effect(EffectKind.RECORD_AUDIT_LOG, action="rollback", reason=reason),
        ]
        if cleanup_draft and state.identity is not None and state.identity.draft_id:
            effects_list.append(
                _effect(
                    EffectKind.CLEANUP_STAGED_DRAFT,
                    draft_id=state.identity.draft_id,
                    tag=state.identity.tag,
                    reason=reason,
                )
            )
        return _accept(rolled_back_state, effects_list, f"rolled back pre-publish state: {reason}")

    raise AssertionError(f"unhandled transition cell ({state.phase}, {event.kind})")


# ---------------------------------------------------------------------------
# Typed workflow orchestration helpers wired into .github/workflows/release.yml
# ---------------------------------------------------------------------------

@dataclass(frozen=True)
class VariantMatrixResolution:
    mode: str
    matrix: tuple[dict[str, str], ...]
    variants: str
    primary_variant: str

    @property
    def compile_once(self) -> bool:
        return len(self.matrix) >= 2

    @property
    def matrix_json(self) -> str:
        return json.dumps(list(self.matrix), separators=(",", ":"))


def resolve_variant_matrix(
    *,
    event_name: str,
    input_variants: str,
    reuse_mode: str,
    missing_variants: str,
) -> VariantMatrixResolution:
    """Resolve the release build matrix identically to release.yml's resolve-variants job."""
    mode = "all"
    if event_name == "workflow_dispatch" and input_variants.strip():
        mode = input_variants.strip()

    missing_list = [tok for tok in missing_variants.split() if tok]
    if event_name == "push" and reuse_mode.strip() == "partial" and missing_list:
        matrix_items: list[dict[str, str]] = []
        for variant in missing_list:
            if variant not in VARIANT_ARCHES:
                raise ValueError(f"Unsupported missing release variant: {variant}")
            matrix_items.append({"variant": variant, "arch": VARIANT_ARCHES[variant]})
        return VariantMatrixResolution(
            mode="partial",
            matrix=tuple(matrix_items),
            variants="arm64 x86_64 universal",
            primary_variant=missing_list[0],
        )

    presets: dict[str, tuple[tuple[str, ...], str]] = {
        "all": (("arm64", "x86_64", "universal"), "arm64"),
        "split": (("arm64", "x86_64"), "arm64"),
        "arm64": (("arm64",), "arm64"),
        "x86_64": (("x86_64",), "x86_64"),
        "universal": (("universal",), "universal"),
    }
    if mode not in presets:
        raise ValueError(f"Unsupported release variants mode: {mode}")
    chosen_variants, primary = presets[mode]
    matrix_items = [{"variant": v, "arch": VARIANT_ARCHES[v]} for v in chosen_variants]
    return VariantMatrixResolution(
        mode=mode,
        matrix=tuple(matrix_items),
        variants=" ".join(chosen_variants),
        primary_variant=primary,
    )


@dataclass(frozen=True)
class AppcastCompositionPlan:
    composer_args: tuple[str, ...]
    copy_universal_to: tuple[str, ...]
    feeds: tuple[str, ...]


def plan_appcast_composition(available_variants: Iterable[str]) -> AppcastCompositionPlan:
    """Pure decision table for composing stable Sparkle appcast feeds from staged variants."""
    present = set(available_variants)
    unknown = present - set(VALID_VARIANTS)
    if unknown:
        raise ValueError(f"Unknown appcast variants: {sorted(unknown)}")
    has_arm = "arm64" in present
    has_x64 = "x86_64" in present
    has_uni = "universal" in present

    if has_uni and has_arm and has_x64:
        return AppcastCompositionPlan(
            composer_args=(
                "--universal", "appcast-universal.xml",
                "--arm64", "appcast-arm64.xml",
                "--x86_64", "appcast-x86_64.xml",
                "--out", "appcast.xml",
            ),
            copy_universal_to=(),
            feeds=("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"),
        )
    if has_arm and has_x64:
        return AppcastCompositionPlan(
            composer_args=(
                "--arm64", "appcast-arm64.xml",
                "--x86_64", "appcast-x86_64.xml",
                "--out", "appcast.xml",
            ),
            copy_universal_to=(),
            feeds=("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"),
        )
    if has_uni:
        return AppcastCompositionPlan(
            composer_args=(),
            copy_universal_to=("appcast.xml", "appcast-arm64.xml", "appcast-x86_64.xml"),
            feeds=("appcast-arm64.xml", "appcast-x86_64.xml", "appcast.xml"),
        )
    if has_arm:
        return AppcastCompositionPlan(
            composer_args=(),
            copy_universal_to=(),
            feeds=("appcast-arm64.xml",),
        )
    if has_x64:
        return AppcastCompositionPlan(
            composer_args=(),
            copy_universal_to=(),
            feeds=("appcast-x86_64.xml",),
        )
    raise ValueError("No variant appcasts found in release-stage")


def execute_appcast_composition(
    *,
    stage_dir: Path,
    composer_script: Path,
    github_output: Path | None,
) -> AppcastCompositionPlan:
    available = [v for v in VALID_VARIANTS if (stage_dir / f"appcast-{v}.xml").is_file()]
    plan = plan_appcast_composition(available)
    if plan.composer_args:
        subprocess.run(
            [sys.executable, str(composer_script.resolve()), *plan.composer_args],
            cwd=str(stage_dir),
            check=True,
        )
    if plan.copy_universal_to:
        src = stage_dir / "appcast-universal.xml"
        for dest_name in plan.copy_universal_to:
            shutil.copyfile(src, stage_dir / dest_name)

    appcast_path = stage_dir / "appcast.xml"
    if appcast_path.is_file():
        content = appcast_path.read_text(encoding="utf-8")
        if not content.strip() or "sparkle:edSignature" not in content:
            raise ValueError("Composed appcast.xml is empty or missing sparkle:edSignature")

    feeds_str = " ".join(plan.feeds)
    if github_output is not None:
        with github_output.open("a", encoding="utf-8") as handle:
            handle.write(f"feeds={feeds_str}\n")
    print(f"Composed stable feeds: {feeds_str}")
    return plan


def _cmd_resolve_variants(env: Mapping[str, str]) -> int:
    resolved = resolve_variant_matrix(
        event_name=env.get("EVENT_NAME", ""),
        input_variants=env.get("INPUT_VARIANTS", ""),
        reuse_mode=env.get("REUSE_MODE", ""),
        missing_variants=env.get("MISSING_VARIANTS", ""),
    )
    out_path = env.get("GITHUB_OUTPUT", "")
    if out_path:
        with open(out_path, "a", encoding="utf-8") as handle:
            handle.write(f"mode={resolved.mode}\n")
            handle.write(f"matrix={resolved.matrix_json}\n")
            handle.write(f"variants={resolved.variants}\n")
            handle.write(f"primary_variant={resolved.primary_variant}\n")
            handle.write(f"compile_once={'true' if resolved.compile_once else 'false'}\n")
    if resolved.mode == "partial":
        missing = " ".join(item["variant"] for item in resolved.matrix)
        print(f"Release variant mode: partial (building missing only: {missing}; primary={resolved.primary_variant})")
    else:
        print(f"Release variant mode: {resolved.mode} ({resolved.variants}; primary={resolved.primary_variant})")
    return 0


def _cmd_plan_resume(args: argparse.Namespace) -> int:
    raw = json.loads(Path(args.checkpoint).read_text(encoding="utf-8"))
    key = os.environ.get(args.key_env, "")
    state = verify_and_load_checkpoint(raw, key=key)
    assert state.identity is not None
    vmap = state.variant_map()
    barrier = _compute_barrier_phase(state.identity, vmap, state.publish_check)
    plan = {
        "schema": SCHEMA_VERSION,
        "tag": state.identity.tag,
        "source_sha": state.identity.source_sha,
        "mode": state.identity.mode.value,
        "draft_id": state.identity.draft_id,
        "next_phase": barrier.value,
        "variants": {
            v: {
                "completed_phase": vmap[v].completed_phase.value,
                "next_phase": _next_phase_for_variant(vmap[v].completed_phase).value,
            }
            for v in state.identity.variants
        },
    }
    print(json.dumps(plan, sort_keys=True))
    return 0


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("resolve-variants", help="Resolve release variant matrix and emit GITHUB_OUTPUT")

    compose_p = sub.add_parser("compose-appcasts", help="Compose stable Sparkle appcast feeds")
    compose_p.add_argument("--stage-dir", type=Path, default=Path("release-stage"))
    compose_p.add_argument(
        "--composer",
        type=Path,
        default=Path(__file__).resolve().parents[2] / "scripts/ci/compose_stable_appcast.py",
    )
    compose_p.add_argument("--github-output", type=Path, default=None)

    sub.add_parser("export-table", help="Export canonical RFD 0026 transition table JSON")

    resume_p = sub.add_parser("plan-resume", help="Verify a sealed checkpoint and print resume plan JSON")
    resume_p.add_argument("--checkpoint", required=True)
    resume_p.add_argument("--key-env", default="RELEASE_CHECKPOINT_HMAC_KEY")

    args = parser.parse_args(argv)
    if args.command == "resolve-variants":
        return _cmd_resolve_variants(os.environ)
    if args.command == "compose-appcasts":
        execute_appcast_composition(
            stage_dir=args.stage_dir,
            composer_script=args.composer,
            github_output=args.github_output,
        )
        return 0
    if args.command == "export-table":
        print(json.dumps(export_transition_table(), sort_keys=True, indent=2))
        return 0
    if args.command == "plan-resume":
        return _cmd_plan_resume(args)
    raise AssertionError(f"unknown command: {args.command}")


if __name__ == "__main__":
    raise SystemExit(main())
