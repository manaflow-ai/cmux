#!/usr/bin/env python3
"""Typed Nightly release state machine, RFD 0283 pointer engine, and workflow step executors.

Implements the RFD 0026 Option B state-machine shape (sum-typed Phase/Event/Effect enums,
one pure `step(state, event, *, now_s)` transition function, and an explicit transition table
exported as canonical JSON with zero wildcard arms and named TransitionRefusal errors).

Designed to be invoked in two ways with zero GitHub Actions coupling:
1. Directly by a standalone CI controller (RFD 0272 / RFD 0283) via `NightlyController`,
   `decide_pointer_move`, `evaluate_decide_gates`, `evaluate_tail_verdict`, and `VirtualClock`.
2. From `.github/workflows/nightly.yml` via single-line CLI subcommands so inline YAML
   decision, validation, packaging, and notarization wrappers stay out of workflow YAML.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass, replace
from enum import Enum
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from typing import Any, Mapping, Optional, Sequence


SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
RC_REF_RE = re.compile(r"^refs/heads/rc/v[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$")
APPLE_DMG_ACCEPT_RE = re.compile(
    r"^Apple accepted the DMG around the stapled app \(submission ([a-fA-F0-9-]+)\)$"
)


class Track(str, Enum):
    NIGHTLY = "nightly"
    NIGHTLY_NEXT = "nightly-next"
    RC = "rc"


class RunMode(str, Enum):
    PUSH = "push"
    SCHEDULE = "schedule"
    DISPATCH = "dispatch"
    RC_DRY = "rc_dry"
    RC_PREPARE = "rc_prepare"
    UNSIGNED_RESUME = "unsigned_resume"
    REPUBLISH = "republish"
    RECOVERY = "recovery"
    POST_PUBLISH_TAIL = "post_publish_tail"
    XCODE_VERIFY = "xcode_verify"


class Phase(str, Enum):
    IDLE = "idle"
    PREFLIGHT = "preflight"
    DECIDING = "deciding"
    ADMITTING_SOURCE = "admitting_source"
    RESOLVING_BUILD = "resolving_build"
    PREBUILDING = "prebuilding"
    BUILDING = "building"
    HEDGING = "hedging"
    SIGNING_NOTARIZING = "signing_notarizing"
    RECOVERING = "recovering"
    REPUBLISHING = "republishing"
    PUBLISHING = "publishing"
    POINTER_MOVING = "pointer_moving"
    POST_PUBLISH = "post_publish"
    RETRYING = "retrying"
    REPORTING_FAILURE = "reporting_failure"
    # Terminal phases: no outgoing transitions permitted.
    SKIPPED = "skipped"
    PUBLISHED = "published"
    FAILED = "failed"
    SUPERSEDED = "superseded"
    REFUSED = "refused"


TERMINAL_PHASES: frozenset[Phase] = frozenset(
    {
        Phase.SKIPPED,
        Phase.PUBLISHED,
        Phase.FAILED,
        Phase.SUPERSEDED,
        Phase.REFUSED,
    }
)


class EventKind(str, Enum):
    RUN_STARTED = "run_started"
    PREFLIGHT_PASSED = "preflight_passed"
    PREFLIGHT_FAILED = "preflight_failed"
    DECIDE_SKIP = "decide_skip"
    DECIDE_BUILD = "decide_build"
    DECIDE_ONE_JOB = "decide_one_job"
    DECIDE_RECOVERY = "decide_recovery"
    DECIDE_REPUBLISH = "decide_republish"
    DECIDE_POINTER_REUSE = "decide_pointer_reuse"
    SOURCE_ADMITTED = "source_admitted"
    SOURCE_ALREADY_PUBLISHED = "source_already_published"
    SOURCE_SUPERSEDED = "source_superseded"
    BUILD_RESOLVED = "build_resolved"
    BUILD_ALREADY_PUBLISHED = "build_already_published"
    BUILD_SUPERSEDED = "build_superseded"
    PREBUILD_STARTED = "prebuild_started"
    PREBUILD_SUCCEEDED = "prebuild_succeeded"
    PREBUILD_FAILED = "prebuild_failed"
    HEDGE_PLACED = "hedge_placed"
    HEDGE_WON = "hedge_won"
    HEDGE_SKIPPED = "hedge_skipped"
    BUILD_SUCCEEDED = "build_succeeded"
    BUILD_FAILED = "build_failed"
    WEBVIEW_RED = "webview_red"
    SIGN_NOTARIZE_SUCCEEDED = "sign_notarize_succeeded"
    SIGN_NOTARIZE_FAILED = "sign_notarize_failed"
    SIGN_NOTARIZE_PAUSED = "sign_notarize_paused"
    RECOVERY_FOUND = "recovery_found"
    RECOVERY_NONE = "recovery_none"
    RECOVERY_SUCCEEDED = "recovery_succeeded"
    RECOVERY_FAILED = "recovery_failed"
    REPUBLISH_SUCCEEDED = "republish_succeeded"
    REPUBLISH_FAILED = "republish_failed"
    PUBLISH_SUCCEEDED = "publish_succeeded"
    PUBLISH_REFUSED = "publish_refused"
    PUBLISH_STALE_TAG = "publish_stale_tag"
    PUBLISH_FAILED = "publish_failed"
    POINTER_MOVED = "pointer_moved"
    POINTER_HELD_MONOTONIC = "pointer_held_monotonic"
    POINTER_NO_MANIFEST = "pointer_no_manifest"
    POST_PUBLISH_SUCCEEDED = "post_publish_succeeded"
    POST_PUBLISH_FAILED = "post_publish_failed"
    RETRY_SCHEDULED = "retry_scheduled"
    RETRY_EXHAUSTED = "retry_exhausted"
    FAILURE_REPORTED = "failure_reported"
    FAILURE_ISSUE_CLOSED = "failure_issue_closed"
    RUN_CANCELLED = "run_cancelled"


class EffectKind(str, Enum):
    EMIT_OUTPUTS = "emit_outputs"
    SKIP_WITH_REASON = "skip_with_reason"
    LEAVE_BUILD_SLOT = "leave_build_slot"
    PLACE_HEDGE = "place_hedge"
    HALT_NOTARY_PAUSED = "halt_notary_paused"
    MOVE_POINTER = "move_pointer"
    WRITE_PUBLISHED_RECORD = "write_published_record"
    DISPATCH_RETRY = "dispatch_retry"
    OPEN_FAILURE_ISSUE = "open_failure_issue"
    CLOSE_FAILURE_ISSUE = "close_failure_issue"
    RECORD_REFUSAL = "record_refusal"
    START_BUILD = "start_build"
    START_SIGN_NOTARIZE = "start_sign_notarize"
    START_RECOVERY = "start_recovery"
    START_REPUBLISH = "start_republish"
    START_PUBLISH = "start_publish"
    START_POST_PUBLISH = "start_post_publish"


@dataclass(frozen=True)
class Effect:
    kind: EffectKind
    payload: tuple[tuple[str, Any], ...] = ()

    def as_dict(self) -> dict[str, Any]:
        return {"kind": self.kind.value, "payload": dict(self.payload)}


class TransitionRefusal(ValueError):
    """Named refusal for an illegal (Phase, EventKind) transition (RFD 0026)."""

    def __init__(self, phase: Phase, event: EventKind, reason: str) -> None:
        self.phase = phase
        self.event = event
        self.reason = reason
        super().__init__(f"refused transition ({phase.value}, {event.value}): {reason}")


# Explicit transition table as data: zero wildcard/default arms, no outgoing edges from TERMINAL_PHASES.
TRANSITIONS: dict[tuple[Phase, EventKind], Phase] = {
    (Phase.IDLE, EventKind.RUN_STARTED): Phase.PREFLIGHT,
    # Preflight
    (Phase.PREFLIGHT, EventKind.PREFLIGHT_PASSED): Phase.DECIDING,
    (Phase.PREFLIGHT, EventKind.PREFLIGHT_FAILED): Phase.FAILED,
    (Phase.PREFLIGHT, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Decide
    (Phase.DECIDING, EventKind.DECIDE_SKIP): Phase.SKIPPED,
    (Phase.DECIDING, EventKind.DECIDE_BUILD): Phase.RESOLVING_BUILD,
    (Phase.DECIDING, EventKind.DECIDE_ONE_JOB): Phase.ADMITTING_SOURCE,
    (Phase.DECIDING, EventKind.DECIDE_RECOVERY): Phase.RECOVERING,
    (Phase.DECIDING, EventKind.DECIDE_REPUBLISH): Phase.REPUBLISHING,
    (Phase.DECIDING, EventKind.DECIDE_POINTER_REUSE): Phase.POINTER_MOVING,
    (Phase.DECIDING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Source admission (one-job push / manual admission)
    (Phase.ADMITTING_SOURCE, EventKind.SOURCE_ADMITTED): Phase.RESOLVING_BUILD,
    (Phase.ADMITTING_SOURCE, EventKind.SOURCE_ALREADY_PUBLISHED): Phase.SKIPPED,
    (Phase.ADMITTING_SOURCE, EventKind.SOURCE_SUPERSEDED): Phase.SUPERSEDED,
    (Phase.ADMITTING_SOURCE, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Build resolution
    (Phase.RESOLVING_BUILD, EventKind.BUILD_RESOLVED): Phase.BUILDING,
    (Phase.RESOLVING_BUILD, EventKind.PREBUILD_STARTED): Phase.PREBUILDING,
    (Phase.RESOLVING_BUILD, EventKind.BUILD_ALREADY_PUBLISHED): Phase.SKIPPED,
    (Phase.RESOLVING_BUILD, EventKind.BUILD_SUPERSEDED): Phase.SUPERSEDED,
    (Phase.RESOLVING_BUILD, EventKind.WEBVIEW_RED): Phase.REPORTING_FAILURE,
    (Phase.RESOLVING_BUILD, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Off-signer prebuild
    (Phase.PREBUILDING, EventKind.PREBUILD_SUCCEEDED): Phase.SIGNING_NOTARIZING,
    (Phase.PREBUILDING, EventKind.PREBUILD_FAILED): Phase.BUILDING,
    (Phase.PREBUILDING, EventKind.WEBVIEW_RED): Phase.REPORTING_FAILURE,
    (Phase.PREBUILDING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Primary build
    (Phase.BUILDING, EventKind.BUILD_SUCCEEDED): Phase.SIGNING_NOTARIZING,
    (Phase.BUILDING, EventKind.HEDGE_PLACED): Phase.HEDGING,
    (Phase.BUILDING, EventKind.HEDGE_SKIPPED): Phase.BUILDING,
    (Phase.BUILDING, EventKind.BUILD_FAILED): Phase.RETRYING,
    (Phase.BUILDING, EventKind.WEBVIEW_RED): Phase.REPORTING_FAILURE,
    (Phase.BUILDING, EventKind.BUILD_SUPERSEDED): Phase.SUPERSEDED,
    (Phase.BUILDING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Hedge build racing alongside primary
    (Phase.HEDGING, EventKind.HEDGE_WON): Phase.SIGNING_NOTARIZING,
    (Phase.HEDGING, EventKind.BUILD_SUCCEEDED): Phase.SIGNING_NOTARIZING,
    (Phase.HEDGING, EventKind.BUILD_FAILED): Phase.RETRYING,
    (Phase.HEDGING, EventKind.BUILD_SUPERSEDED): Phase.SUPERSEDED,
    (Phase.HEDGING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Sign & notarize
    (Phase.SIGNING_NOTARIZING, EventKind.SIGN_NOTARIZE_SUCCEEDED): Phase.PUBLISHING,
    (Phase.SIGNING_NOTARIZING, EventKind.SIGN_NOTARIZE_PAUSED): Phase.SKIPPED,
    (Phase.SIGNING_NOTARIZING, EventKind.SIGN_NOTARIZE_FAILED): Phase.RETRYING,
    (Phase.SIGNING_NOTARIZING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Sealed checkpoint recovery
    (Phase.RECOVERING, EventKind.RECOVERY_FOUND): Phase.RECOVERING,
    (Phase.RECOVERING, EventKind.RECOVERY_NONE): Phase.SKIPPED,
    (Phase.RECOVERING, EventKind.RECOVERY_SUCCEEDED): Phase.PUBLISHING,
    (Phase.RECOVERING, EventKind.RECOVERY_FAILED): Phase.REPORTING_FAILURE,
    (Phase.RECOVERING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Republish verified build
    (Phase.REPUBLISHING, EventKind.REPUBLISH_SUCCEEDED): Phase.POST_PUBLISH,
    (Phase.REPUBLISHING, EventKind.REPUBLISH_FAILED): Phase.REPORTING_FAILURE,
    (Phase.REPUBLISHING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Publish
    (Phase.PUBLISHING, EventKind.PUBLISH_SUCCEEDED): Phase.POST_PUBLISH,
    (Phase.PUBLISHING, EventKind.PUBLISH_REFUSED): Phase.REFUSED,
    (Phase.PUBLISHING, EventKind.PUBLISH_STALE_TAG): Phase.REPORTING_FAILURE,
    (Phase.PUBLISHING, EventKind.PUBLISH_FAILED): Phase.RETRYING,
    (Phase.PUBLISHING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # RFD 0283 pointer move over write-once builds/app/<digest>/manifest.json
    (Phase.POINTER_MOVING, EventKind.POINTER_MOVED): Phase.POST_PUBLISH,
    (Phase.POINTER_MOVING, EventKind.POINTER_HELD_MONOTONIC): Phase.SKIPPED,
    (Phase.POINTER_MOVING, EventKind.POINTER_NO_MANIFEST): Phase.BUILDING,
    (Phase.POINTER_MOVING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Post-publish tail (deltas, release notes, reel, failure issue close)
    (Phase.POST_PUBLISH, EventKind.POST_PUBLISH_SUCCEEDED): Phase.PUBLISHED,
    (Phase.POST_PUBLISH, EventKind.POST_PUBLISH_FAILED): Phase.REPORTING_FAILURE,
    (Phase.POST_PUBLISH, EventKind.FAILURE_ISSUE_CLOSED): Phase.PUBLISHED,
    (Phase.POST_PUBLISH, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Retry decision
    (Phase.RETRYING, EventKind.RETRY_SCHEDULED): Phase.SKIPPED,
    (Phase.RETRYING, EventKind.RETRY_EXHAUSTED): Phase.REPORTING_FAILURE,
    (Phase.RETRYING, EventKind.RUN_CANCELLED): Phase.FAILED,
    # Failure reporting
    (Phase.REPORTING_FAILURE, EventKind.FAILURE_REPORTED): Phase.FAILED,
    (Phase.REPORTING_FAILURE, EventKind.RUN_CANCELLED): Phase.FAILED,
}


def export_transition_table() -> dict[str, Any]:
    """Export the state machine transition table as deterministic JSON data."""
    rows = [
        {"from": src.value, "event": ev.value, "to": dst.value}
        for (src, ev), dst in sorted(
            TRANSITIONS.items(), key=lambda item: (item[0][0].value, item[0][1].value)
        )
    ]
    return {
        "schema_version": 1,
        "phases": [p.value for p in Phase],
        "terminal_phases": sorted(p.value for p in TERMINAL_PHASES),
        "events": [e.value for e in EventKind],
        "effects": [e.value for e in EffectKind],
        "transitions": rows,
    }


class VirtualClock:
    """Deterministic virtual clock for state-machine tests and dry-run controllers."""

    def __init__(self, start_s: float = 0.0) -> None:
        self._now_s = float(start_s)

    @property
    def now_s(self) -> float:
        return self._now_s

    def advance(self, delta_s: float) -> float:
        if delta_s < 0:
            raise ValueError(f"VirtualClock cannot move backwards by {delta_s}")
        self._now_s += float(delta_s)
        return self._now_s

    def set(self, timestamp_s: float) -> float:
        if timestamp_s < self._now_s:
            raise ValueError(f"VirtualClock cannot move backwards ({timestamp_s} < {self._now_s})")
        self._now_s = float(timestamp_s)
        return self._now_s


@dataclass(frozen=True)
class NightlyEvent:
    kind: EventKind
    payload: tuple[tuple[str, Any], ...] = ()

    @classmethod
    def make(cls, kind: EventKind, **kwargs: Any) -> "NightlyEvent":
        return cls(kind=kind, payload=tuple(sorted(kwargs.items())))

    def get(self, key: str, default: Any = None) -> Any:
        for k, v in self.payload:
            if k == key:
                return v
        return default


@dataclass(frozen=True)
class AuditRecord:
    from_phase: Phase
    event: EventKind
    to_phase: Phase
    at_s: float
    effect_kinds: tuple[EffectKind, ...]


@dataclass(frozen=True)
class NightlyState:
    phase: Phase = Phase.IDLE
    track: Track = Track.NIGHTLY_NEXT
    mode: RunMode = RunMode.PUSH
    head_sha: str = ""
    build_sha: str = ""
    published_sha: str = ""
    last_published_at_s: Optional[float] = None
    started_at_s: Optional[float] = None
    phase_entered_at_s: float = 0.0
    job_end_epoch_s: Optional[float] = None
    push_min_interval_s: float = 7200.0
    loop_retry_count: int = 0
    max_loop_retries: int = 2
    notary_paused: bool = False
    webview_red_sha: str = ""
    hedge_placed: bool = False
    hedge_host: str = ""
    pointer_sha: str = ""
    pointer_digest: str = ""
    reason: str = ""
    history: tuple[AuditRecord, ...] = ()


def step(
    state: NightlyState,
    event: NightlyEvent,
    *,
    now_s: float,
) -> tuple[NightlyState, tuple[Effect, ...]]:
    """Pure RFD 0026 transition function: (State, Event, now_s) -> (NextState, Effects)."""
    if state.phase in TERMINAL_PHASES:
        raise TransitionRefusal(
            state.phase,
            event.kind,
            f"phase {state.phase.value} is terminal and accepts no further events",
        )
    key = (state.phase, event.kind)
    if key not in TRANSITIONS:
        raise TransitionRefusal(
            state.phase,
            event.kind,
            f"event {event.kind.value} is not allowed from phase {state.phase.value}",
        )

    next_phase = TRANSITIONS[key]
    updates: dict[str, Any] = {
        "phase": next_phase,
        "phase_entered_at_s": float(now_s),
    }
    effects: list[Effect] = []

    if event.kind == EventKind.RUN_STARTED:
        updates["started_at_s"] = float(now_s)
    elif event.kind in (EventKind.DECIDE_BUILD, EventKind.DECIDE_ONE_JOB):
        if event.get("build_sha"):
            updates["build_sha"] = str(event.get("build_sha"))
        effects.append(Effect(EffectKind.START_BUILD, (("build_sha", updates.get("build_sha", state.build_sha)),)))
    elif event.kind == EventKind.DECIDE_SKIP:
        reason = str(event.get("reason", "skipped by decide"))
        updates["reason"] = reason
        effects.append(Effect(EffectKind.SKIP_WITH_REASON, (("reason", reason),)))
    elif event.kind == EventKind.DECIDE_RECOVERY:
        effects.append(Effect(EffectKind.START_RECOVERY))
    elif event.kind == EventKind.DECIDE_REPUBLISH:
        effects.append(Effect(EffectKind.START_REPUBLISH))
    elif event.kind == EventKind.DECIDE_POINTER_REUSE:
        if event.get("target_digest"):
            updates["pointer_digest"] = str(event.get("target_digest"))
    elif event.kind in (EventKind.SOURCE_ADMITTED, EventKind.BUILD_RESOLVED, EventKind.RECOVERY_FOUND):
        if event.get("build_sha"):
            updates["build_sha"] = str(event.get("build_sha"))
    elif event.kind in (EventKind.SOURCE_SUPERSEDED, EventKind.BUILD_SUPERSEDED):
        reason = str(event.get("reason", "superseded by newer push"))
        updates["reason"] = reason
        effects.append(Effect(EffectKind.LEAVE_BUILD_SLOT, (("reason", reason),)))
    elif event.kind in (EventKind.SOURCE_ALREADY_PUBLISHED, EventKind.BUILD_ALREADY_PUBLISHED):
        reason = str(event.get("reason", "already published"))
        updates["reason"] = reason
        effects.append(Effect(EffectKind.SKIP_WITH_REASON, (("reason", reason),)))
    elif event.kind == EventKind.HEDGE_PLACED:
        host = str(event.get("hedge_host", ""))
        updates["hedge_placed"] = True
        updates["hedge_host"] = host
        effects.append(Effect(EffectKind.PLACE_HEDGE, (("hedge_host", host),)))
    elif event.kind in (EventKind.BUILD_SUCCEEDED, EventKind.HEDGE_WON, EventKind.PREBUILD_SUCCEEDED):
        effects.append(Effect(EffectKind.START_SIGN_NOTARIZE))
    elif event.kind == EventKind.SIGN_NOTARIZE_PAUSED:
        reason = str(event.get("reason", "NIGHTLY_NEXT_NOTARY_PAUSED=1"))
        updates["reason"] = reason
        effects.append(Effect(EffectKind.HALT_NOTARY_PAUSED, (("reason", reason),)))
    elif event.kind in (EventKind.SIGN_NOTARIZE_SUCCEEDED, EventKind.RECOVERY_SUCCEEDED):
        effects.append(Effect(EffectKind.START_PUBLISH))
    elif event.kind in (EventKind.PUBLISH_SUCCEEDED, EventKind.REPUBLISH_SUCCEEDED):
        pub_sha = str(event.get("published_sha") or state.build_sha or state.head_sha)
        updates["published_sha"] = pub_sha
        updates["last_published_at_s"] = float(now_s)
        effects.append(Effect(EffectKind.WRITE_PUBLISHED_RECORD, (("published_sha", pub_sha),)))
        effects.append(Effect(EffectKind.START_POST_PUBLISH))
    elif event.kind == EventKind.POINTER_MOVED:
        target_sha = str(event.get("target_sha") or state.head_sha)
        target_digest = str(event.get("target_digest") or state.pointer_digest)
        updates["pointer_sha"] = target_sha
        updates["pointer_digest"] = target_digest
        updates["published_sha"] = target_sha
        updates["last_published_at_s"] = float(now_s)
        effects.append(
            Effect(
                EffectKind.MOVE_POINTER,
                (("target_digest", target_digest), ("target_sha", target_sha)),
            )
        )
        effects.append(Effect(EffectKind.WRITE_PUBLISHED_RECORD, (("published_sha", target_sha),)))
    elif event.kind == EventKind.POINTER_HELD_MONOTONIC:
        reason = str(event.get("reason", "pointer already at or ahead of candidate"))
        updates["reason"] = reason
        effects.append(Effect(EffectKind.SKIP_WITH_REASON, (("reason", reason),)))
    elif event.kind == EventKind.PUBLISH_REFUSED:
        reason = str(event.get("reason", "publish gate refused"))
        updates["reason"] = reason
        effects.append(Effect(EffectKind.RECORD_REFUSAL, (("reason", reason),)))
    elif event.kind == EventKind.WEBVIEW_RED:
        red_sha = str(event.get("red_sha") or state.build_sha or state.head_sha)
        updates["webview_red_sha"] = red_sha
        updates["reason"] = f"webviews red at {red_sha}"
        effects.append(Effect(EffectKind.OPEN_FAILURE_ISSUE, (("red_sha", red_sha),)))
    elif event.kind == EventKind.RETRY_SCHEDULED:
        next_count = state.loop_retry_count + 1
        updates["loop_retry_count"] = next_count
        effects.append(Effect(EffectKind.DISPATCH_RETRY, (("retry", next_count),)))
    elif event.kind in (
        EventKind.RETRY_EXHAUSTED,
        EventKind.POST_PUBLISH_FAILED,
        EventKind.PUBLISH_STALE_TAG,
        EventKind.RECOVERY_FAILED,
        EventKind.REPUBLISH_FAILED,
    ):
        reason = str(event.get("reason", event.kind.value))
        updates["reason"] = reason
        effects.append(Effect(EffectKind.OPEN_FAILURE_ISSUE, (("reason", reason),)))
    elif event.kind in (EventKind.POST_PUBLISH_SUCCEEDED, EventKind.FAILURE_ISSUE_CLOSED):
        effects.append(Effect(EffectKind.CLOSE_FAILURE_ISSUE, (("published_sha", state.published_sha),)))
    elif event.kind == EventKind.RUN_CANCELLED:
        updates["reason"] = "cancelled"

    audit = AuditRecord(
        from_phase=state.phase,
        event=event.kind,
        to_phase=next_phase,
        at_s=float(now_s),
        effect_kinds=tuple(e.kind for e in effects),
    )
    updates["history"] = state.history + (audit,)
    return replace(state, **updates), tuple(effects)


class NightlyController:
    """Standalone RFD 0272 / RFD 0283 controller driving `step` on a VirtualClock with zero YAML."""

    def __init__(self, initial: NightlyState, *, clock: Optional[VirtualClock] = None) -> None:
        self.state = initial
        self.clock = clock if clock is not None else VirtualClock(0.0)
        self.effects_log: list[Effect] = []

    def dispatch(self, kind: EventKind, **payload: Any) -> tuple[Effect, ...]:
        next_state, effects = step(self.state, NightlyEvent.make(kind, **payload), now_s=self.clock.now_s)
        self.state = next_state
        self.effects_log.extend(effects)
        return effects


# ---------------------------------------------------------------------------
# Virtual-clock policy evaluators (push throttle, hedge stall, rate-limit, retry, tail)
# ---------------------------------------------------------------------------


def is_push_throttled(
    last_published_at_s: Optional[float],
    now_s: float,
    min_interval_hours: float,
    *,
    force: bool = False,
) -> tuple[bool, float]:
    if force or last_published_at_s is None or min_interval_hours <= 0:
        return False, 0.0
    elapsed = now_s - last_published_at_s
    window = min_interval_hours * 3600.0
    if elapsed < window:
        return True, max(0.0, window - elapsed)
    return False, 0.0


def should_trigger_hedge(
    *,
    primary_started_at_s: float,
    now_s: float,
    in_setup: bool,
    setup_stall_s: float = 300.0,
    build_stall_s: float = 1800.0,
) -> tuple[bool, str]:
    elapsed = now_s - primary_started_at_s
    if in_setup:
        if elapsed >= setup_stall_s:
            return True, f"primary setup stalled {elapsed:.0f}s >= {setup_stall_s:.0f}s"
        return False, "primary within setup window"
    if elapsed >= build_stall_s:
        return True, f"primary build stalled {elapsed:.0f}s >= {build_stall_s:.0f}s"
    return False, "primary within build window"


@dataclass(frozen=True)
class RateLimitWait:
    should_wait: bool
    wait_s: float
    reason: str


def compute_rate_limit_wait(
    *,
    now_s: float,
    job_end_epoch_s: Optional[float],
    retry_after_s: Optional[float] = None,
    reset_epoch_s: Optional[float] = None,
    attempt: int = 1,
    max_window_s: float = 3900.0,
    safety_margin_s: float = 90.0,
) -> RateLimitWait:
    deadline_s = now_s + max_window_s
    if job_end_epoch_s is not None and job_end_epoch_s > 0:
        deadline_s = min(deadline_s, job_end_epoch_s - safety_margin_s)
    if now_s >= deadline_s:
        return RateLimitWait(False, 0.0, "rate-limit deadline already passed (JOB_END_EPOCH)")

    if retry_after_s is not None and retry_after_s > 0:
        wait_s = float(retry_after_s)
    elif reset_epoch_s is not None and reset_epoch_s > 0:
        wait_s = float(reset_epoch_s) - now_s + 2.0
    else:
        wait_s = float(min(60 * max(1, attempt), 300))

    remaining = deadline_s - now_s
    if wait_s > remaining:
        return RateLimitWait(
            False,
            0.0,
            f"wait {wait_s:.0f}s exceeds job deadline remaining {remaining:.0f}s (JOB_END_EPOCH)",
        )
    bounded = max(5.0, min(wait_s, 3660.0, remaining))
    return RateLimitWait(True, bounded, f"waiting {bounded:.0f}s for rate-limit reset")


@dataclass(frozen=True)
class RetryVerdict:
    should_retry: bool
    next_retry: int
    reason: str


def should_retry_nightly_next(
    *,
    preflight_ok: bool,
    ref: str,
    push_like: bool,
    superseded: bool,
    already_published: bool,
    admitted_published: bool,
    track: Track,
    should_build: bool,
    should_publish: bool,
    no_publish: bool,
    publish_succeeded: bool,
    one_job_succeeded: bool,
    presign_webview_red: bool,
    early_webview_red_sha: str,
    build_sha: str,
    current_loop_retry: int = 0,
    max_loop_retries: int = 2,
) -> RetryVerdict:
    if not preflight_ok:
        return RetryVerdict(False, current_loop_retry, "runner preflight did not succeed")
    if ref != "refs/heads/nightly-next" or track != Track.NIGHTLY_NEXT:
        return RetryVerdict(False, current_loop_retry, "retry loop applies only to nightly-next")
    if not push_like:
        return RetryVerdict(False, current_loop_retry, "run is not push-like")
    if superseded:
        return RetryVerdict(False, current_loop_retry, "build slot already superseded")
    if already_published or admitted_published or publish_succeeded or one_job_succeeded:
        return RetryVerdict(False, current_loop_retry, "build already published")
    if not (should_build and should_publish) or no_publish:
        return RetryVerdict(False, current_loop_retry, "run is not a publishable build")
    if presign_webview_red or (early_webview_red_sha and early_webview_red_sha == build_sha):
        return RetryVerdict(False, current_loop_retry, "webview check is red on build commit")
    if current_loop_retry >= max_loop_retries:
        return RetryVerdict(False, current_loop_retry, f"loop retry budget exhausted ({max_loop_retries})")
    return RetryVerdict(True, current_loop_retry + 1, "eligible for bounded nightly-next retry")


@dataclass(frozen=True)
class DecideGates:
    should_build: bool
    decision_reason: str
    should_publish: bool
    no_publish: bool
    manual_source_admission: bool
    push_like: bool
    optional_variants: str


def evaluate_decide_gates(
    *,
    repository: str,
    ref: str,
    event_name: str,
    loop_retry: str,
    unsigned_run: str,
    rc_dry: str,
    rc_prepare_pin: str,
    skip_unchanged: bool,
    saved_data_failed: bool,
    decide_should_build: bool,
    decide_should_publish: bool,
    decide_decision_reason: str,
    decide_rc_dry_run: bool,
    decide_no_publish: bool,
    decide_fast_build: bool,
    decide_build_only: bool,
    decide_continue_only: bool,
    decide_republish_run: str,
    decide_track: str,
    decide_one_job: bool,
    decide_optional_variants: str,
) -> DecideGates:
    should_build = (not skip_unchanged) and (not saved_data_failed) and decide_should_build
    if saved_data_failed:
        reason = "The saved-data check refused the update."
    elif skip_unchanged:
        reason = "The app input digest matches the published build."
    else:
        reason = decide_decision_reason
    should_publish = False if (rc_dry or decide_rc_dry_run or skip_unchanged) else decide_should_publish
    no_publish = True if rc_dry else decide_no_publish
    manual_source_admission = (
        repository == "manaflow-ai/cmux"
        and ref == "refs/heads/nightly-next"
        and event_name == "workflow_dispatch"
        and not loop_retry
        and not unsigned_run
        and decide_track == "nightly-next"
        and not decide_one_job
        and decide_should_build
        and decide_should_publish
        and not decide_no_publish
        and not decide_fast_build
        and not decide_build_only
        and not decide_continue_only
        and not decide_republish_run
    )
    push_like = event_name == "push" or bool(loop_retry) or decide_one_job
    optional_variants = "" if rc_prepare_pin else decide_optional_variants
    return DecideGates(
        should_build=should_build,
        decision_reason=reason,
        should_publish=should_publish,
        no_publish=no_publish,
        manual_source_admission=manual_source_admission,
        push_like=push_like,
        optional_variants=optional_variants,
    )


def decide_output_strings(
    *, github: Mapping[str, str], inputs: Mapping[str, str], decide: Mapping[str, str],
    skip_unchanged: str = "", saved_data_outcome: str = "", rc_prepare_pin: str = "",
) -> dict[str, str]:
    """Render the seven derived decide outputs for offline controller comparison.

    The typed policy consumes booleans. Actions also passes through unassigned
    outputs as empty strings. Preserve that distinction at the wire boundary.
    """
    def flag(name: str) -> bool:
        return decide.get(name, "").lower() == "true"

    dry = inputs.get("rc_dry", "")
    skip = skip_unchanged.lower() == "true"
    failed = saved_data_outcome.lower() == "failure"
    gates = evaluate_decide_gates(
        repository=github["repository"].lower(), ref=github["ref"].lower(),
        event_name=github["event_name"].lower(),
        loop_retry=inputs.get("nightly_next_loop_retry", ""),
        unsigned_run=inputs.get("nightly_next_unsigned_run", ""),
        rc_dry=dry, rc_prepare_pin=rc_prepare_pin, skip_unchanged=skip,
        saved_data_failed=failed, decide_should_build=flag("should_build"),
        decide_should_publish=flag("should_publish"),
        decide_decision_reason=decide.get("decision_reason", ""),
        decide_rc_dry_run=flag("rc_dry_run"), decide_no_publish=flag("no_publish"),
        decide_fast_build=flag("fast_build"), decide_build_only=flag("build_only"),
        decide_continue_only=flag("continue_only"),
        decide_republish_run=decide.get("republish_run", ""),
        decide_track=decide.get("track", "").lower(), decide_one_job=flag("one_job"),
        decide_optional_variants=decide.get("optional_variants", ""),
    )
    def wire_flag(name: str, value: bool, forced: bool) -> str:
        raw = decide.get(name, "")
        if forced or raw in ("true", "false"):
            return str(value).lower()
        return raw

    return {
        "should_build": wire_flag("should_build", gates.should_build, skip or failed) or "false",
        "decision_reason": gates.decision_reason,
        "should_publish": wire_flag("should_publish", gates.should_publish, bool(dry) or flag("rc_dry_run") or skip),
        "no_publish": wire_flag("no_publish", gates.no_publish, bool(dry)),
        "manual_source_admission": str(gates.manual_source_admission).lower(),
        "push_like": str(gates.push_like).lower(),
        "optional_variants": gates.optional_variants,
    }


@dataclass(frozen=True)
class TailVerdict:
    should_report_failure: bool
    should_close_failure_issue: bool
    reason: str


def evaluate_tail_verdict(
    *,
    preflight_failed: bool,
    should_publish: bool,
    cross_run: bool,
    post_publish_input: str,
    published_build_result: str,
    notary_test: bool,
    any_need_failed_or_cancelled: bool,
    feed_check_failed: bool,
    tag_status: str,
    refusal_reason: str,
    run_tail: bool,
    track: str,
    publish_result: str,
    publish_already_published: bool,
    publish_refused: bool,
    publish_source: str,
    push_clean: bool,
    deltas_ok: bool,
    notes_ok: bool,
) -> TailVerdict:
    notes_required = (
        published_build_result == "success"
        and run_tail
        and track == "nightly-next"
        and publish_result == "success"
        and not publish_already_published
        and not publish_refused
        and publish_source != "recovered"
    )
    notes_failed = notes_required and not notes_ok
    report_scope = should_publish or cross_run or (bool(post_publish_input) and published_build_result == "failure")
    has_failure = (
        any_need_failed_or_cancelled
        or feed_check_failed
        or tag_status == "stale"
        or bool(refusal_reason)
        or notes_failed
    )
    should_report = (not preflight_failed) and report_scope and (not notary_test) and has_failure
    should_close = (
        published_build_result == "success"
        and run_tail
        and should_publish
        and push_clean
        and (not any_need_failed_or_cancelled)
        and publish_result == "success"
        and (not publish_refused)
        and tag_status == "updated"
        and deltas_ok
        and (track != "nightly-next" or publish_source == "recovered" or notes_ok)
    )
    if should_report:
        reason = "notes failed" if notes_failed else (refusal_reason or "nightly failure detected")
    elif should_close:
        reason = "clean publish verified"
    else:
        reason = "no incident state change"
    return TailVerdict(should_report, should_close, reason)


# ---------------------------------------------------------------------------
# RFD 0283: NIGHTLY is a pointer over write-once builds/app/<digest>/manifest.json
# ---------------------------------------------------------------------------


@dataclass(frozen=True)
class CommitInput:
    sha: str
    app_input_digest: str


@dataclass(frozen=True)
class BuildManifest:
    digest: str
    commit_sha: str
    bundle_sha256: str
    bundle_name: str
    notarized: bool
    store: str
    url: str


@dataclass(frozen=True)
class PointerDecision:
    event_kind: EventKind
    target_sha: str
    target_digest: str
    manifest: Optional[BuildManifest]
    reused_parent_digest: bool
    skipped_commits: tuple[str, ...]
    reason: str


def decide_pointer_move(
    commits_newest_first: Sequence[CommitInput],
    manifests_by_digest: Mapping[str, BuildManifest],
    current_pointer_sha: str = "",
) -> PointerDecision:
    """Monotonically select the newest landed commit with a notarized write-once manifest."""
    rank_by_sha = {c.sha: idx for idx, c in enumerate(commits_newest_first)}
    current_rank = rank_by_sha.get(current_pointer_sha)
    skipped: list[str] = []

    for idx, commit in enumerate(commits_newest_first):
        manifest = manifests_by_digest.get(commit.app_input_digest)
        if manifest is None or not manifest.notarized:
            skipped.append(commit.sha)
            continue

        if current_rank is not None and idx >= current_rank:
            return PointerDecision(
                event_kind=EventKind.POINTER_HELD_MONOTONIC,
                target_sha=current_pointer_sha,
                target_digest=commit.app_input_digest,
                manifest=manifest,
                reused_parent_digest=manifest.commit_sha != commit.sha,
                skipped_commits=tuple(skipped),
                reason=(
                    f"monotonic pointer hold: candidate {commit.sha[:7]} (rank {idx}) "
                    f"is not newer than current {current_pointer_sha[:7]} (rank {current_rank})"
                ),
            )

        reused = manifest.commit_sha != commit.sha
        return PointerDecision(
            event_kind=EventKind.POINTER_MOVED,
            target_sha=commit.sha,
            target_digest=commit.app_input_digest,
            manifest=manifest,
            reused_parent_digest=reused,
            skipped_commits=tuple(skipped),
            reason=(
                f"advance pointer to {commit.sha[:7]} reusing manifest from {manifest.commit_sha[:7]}"
                if reused
                else f"advance pointer to {commit.sha[:7]} with digest {commit.app_input_digest[:12]}"
            ),
        )

    return PointerDecision(
        event_kind=EventKind.POINTER_NO_MANIFEST,
        target_sha="",
        target_digest="",
        manifest=None,
        reused_parent_digest=False,
        skipped_commits=tuple(skipped),
        reason="no notarized build manifest found in commit window",
    )


# ---------------------------------------------------------------------------
# Extracted nightly.yml step validators & executors
# ---------------------------------------------------------------------------


def _write_github_output(entries: Mapping[str, str]) -> None:
    out_path = os.environ.get("GITHUB_OUTPUT", "")
    if not out_path:
        return
    with open(out_path, "a", encoding="utf-8") as fh:
        for key, value in entries.items():
            fh.write(f"{key}={value}\n")


def _sha256_file(path: Path) -> str:
    with path.open("rb") as fh:
        if hasattr(hashlib, "file_digest"):
            return hashlib.file_digest(fh, "sha256").hexdigest()
        h = hashlib.sha256()
        while True:
            chunk = fh.read(1024 * 1024)
            if not chunk:
                break
            h.update(chunk)
        return h.hexdigest()


def validate_xcode_verification(
    inputs: Mapping[str, Any],
    *,
    repository: str,
    ref: str,
    run_attempt: str,
) -> None:
    parsed = dict(inputs)
    if (repository, ref, run_attempt) != ("manaflow-ai/cmux", "refs/heads/nightly-next", "1") or (
        parsed.pop("build_only", False) is not True
    ):
        raise ValueError("Xcode verification requires attempt 1 of a NIGHTLY NEXT build-only dispatch")
    parsed.pop("verify_xcode_27_2", None)
    defaults = {
        "probe_mode": "off",
        "notary_test_import_part": "none",
        "cache_backend": "default",
        "variants": "auto",
    }
    for name, value in parsed.items():
        if value not in (None, "", False, defaults.get(name)):
            raise ValueError(f"Xcode verification cannot be combined with {name}")


def validate_rc_preparation(
    inputs: Mapping[str, Any],
    *,
    event_name: str,
    ref: str,
    sha: str,
) -> str:
    parsed = dict(inputs)
    if (
        event_name != "workflow_dispatch"
        or not RC_REF_RE.fullmatch(ref)
        or parsed.pop("rc_dry", None) != f"prepare:{sha}"
    ):
        raise ValueError("Expected prepare:<exact SHA of the selected RC version branch>")
    if parsed.get("variants") not in ("arm64", "x86_64", "universal", "all"):
        raise ValueError("Select arm64, x86_64, universal or all for RC preparation")
    defaults = {
        "probe_mode": "off",
        "notary_test_import_part": "none",
        "cache_backend": "default",
    }
    for name, value in parsed.items():
        if name not in ("force", "variants") and value not in (None, "", False, defaults.get(name)):
            raise ValueError(f"RC preparation cannot be combined with {name}")
    return sha


def validate_rc_build_commit(
    rc_pin: str,
    source_commit: str,
    tip_sha: str,
    rc_selection: str,
    rc_matrix_json: str,
) -> None:
    if not rc_pin:
        return
    resolved = source_commit or tip_sha
    if resolved != rc_pin:
        raise ValueError("Resolved build differs from the pinned RC")
    expected = ["arm64", "universal", "x86_64"] if rc_selection == "all" else [rc_selection]
    if sorted(json.loads(rc_matrix_json)) != expected:
        raise ValueError("The decision helper did not select the requested RC variants")


def resolve_ci_infra_ref(env_sha: str, ci_infra_pin: str, mirror_dir: str) -> str:
    sha = (env_sha or "").strip()
    mirror_repo = Path(mirror_dir) / "cmux.git" if mirror_dir else None
    if not SHA40_RE.fullmatch(sha) and not ci_infra_pin and mirror_repo is not None and mirror_repo.is_dir():
        proc = subprocess.run(
            ["git", f"--git-dir={mirror_repo}", "rev-parse", "--verify", "-q", "refs/heads/ci-infra/stable^{commit}"],
            capture_output=True,
            text=True,
            check=False,
        )
        sha = proc.stdout.strip() if proc.returncode == 0 else ""
    return sha if SHA40_RE.fullmatch(sha) else ""


def _cmd_validate_xcode(_args: argparse.Namespace) -> int:
    try:
        validate_xcode_verification(
            json.loads(os.environ["PROBE_INPUTS"]),
            repository=os.environ["GITHUB_REPOSITORY"],
            ref=os.environ["GITHUB_REF"],
            run_attempt=os.environ["GITHUB_RUN_ATTEMPT"],
        )
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 1
    return 0


def _cmd_validate_rc_prepare(_args: argparse.Namespace) -> int:
    try:
        pin = validate_rc_preparation(
            json.loads(os.environ["DISPATCH"]),
            event_name=os.environ["GITHUB_EVENT_NAME"],
            ref=os.environ["GITHUB_REF"],
            sha=os.environ["GITHUB_SHA"],
        )
    except ValueError as exc:
        print(str(exc), file=sys.stderr)
        return 1
    _write_github_output({"pin": pin})
    return 0


def _cmd_resolve_ci_infra_ref(args: argparse.Namespace) -> int:
    sha = resolve_ci_infra_ref(
        os.environ.get("CI_INFRA_REF_SHA", ""),
        os.environ.get("CI_INFRA_PIN", ""),
        args.mirror_dir or "",
    )
    if sha:
        _write_github_output({"sha": sha})
        print(f"ci-infra/stable for this run: {sha[:12]}")
    else:
        print("no local ci-infra/stable commit: later jobs each resolve ci-infra/stable")
    return 0


def _cmd_choose_build_commit(_args: argparse.Namespace) -> int:
    rc_pin = os.environ.get("RC_PIN", "")
    if rc_pin:
        try:
            validate_rc_build_commit(
                rc_pin,
                os.environ.get("SOURCE_COMMIT", ""),
                os.environ.get("TIP_SHA", ""),
                os.environ.get("RC_SELECTION", ""),
                os.environ.get("RC_MATRIX", "[]"),
            )
        except ValueError as exc:
            print(str(exc), file=sys.stderr)
            return 1
    proc = subprocess.run(["bash", "scripts/ci/nightly-steps/resolve-choose-build-commit.sh"], check=False)
    return proc.returncode


def _cmd_pack_workflow_scripts(_args: argparse.Namespace) -> int:
    runner_temp = Path(os.environ["RUNNER_TEMP"])
    github_sha = os.environ["GITHUB_SHA"]
    target = runner_temp / "nightly-scripts" / "scripts-ci.tar"
    target.parent.mkdir(parents=True, exist_ok=True)
    sparse = subprocess.run(["git", "config", "--bool", "core.sparseCheckout"], capture_output=True, text=True)
    head = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True)
    attrs = ["--worktree-attributes"] if sparse.stdout.strip() == "true" and head.stdout.strip() == github_sha else []
    env = {**os.environ, "GIT_NO_LAZY_FETCH": "1"}
    subprocess.run(
        [
            "git",
            "archive",
            *attrs,
            "-o",
            str(target),
            github_sha,
            "scripts/ci",
            "scripts/prune_nightly_release_assets.py",
            "scripts/cmux-next/pkg",
            "scripts/import-apple-developer-id-intermediates.sh",
            "scripts/apple-developer-id-certs",
            "scripts/sparkle_generate_appcast.sh",
            "scripts/prebuild_sparkle_deltas.sh",
            "scripts/derive_sparkle_public_key.swift",
        ],
        env=env,
        check=True,
    )
    _write_github_output({"sha256": _sha256_file(target)})
    return 0


def _cmd_pack_signing_inputs(_args: argparse.Namespace) -> int:
    runner_temp = Path(os.environ["RUNNER_TEMP"])
    build_sha = os.environ["BUILD_SHA"]
    github_sha = os.environ["GITHUB_SHA"]
    work_dir = Path(tempfile.mkdtemp(prefix="signing-inputs.", dir=str(runner_temp)))
    archive = work_dir / "inputs.tar"

    for rev in (build_sha, github_sha):
        has = subprocess.run(["git", "cat-file", "-e", f"{rev}^{{commit}}"], capture_output=True)
        if has.returncode != 0:
            subprocess.run(
                [
                    "bash",
                    "scripts/ci/nightly-steps/net-retry.sh",
                    "--",
                    "git",
                    "fetch",
                    "--no-tags",
                    "--no-recurse-submodules",
                    "--depth=1",
                    "origin",
                    rev,
                ],
                check=True,
            )

    orig = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
    try:
        subprocess.run(["git", "checkout", "--detach", build_sha], check=True)
        sub = subprocess.run(
            ["git", "config", "-f", ".gitmodules", "--get", "submodule.ghostty-next.path"],
            capture_output=True,
        )
        if sub.returncode == 0:
            subprocess.run(["bash", "scripts/ci/init-submodule.sh", "ghostty-next"], check=True)

        p_arch = subprocess.Popen(
            ["git", "archive", "--prefix=.nightly-signing-control/", github_sha, "scripts", ".github/workflows/nightly.yml", ".github/scripts/nightly"],
            stdout=subprocess.PIPE,
        )
        p_tar = subprocess.Popen(["tar", "-xf", "-", "-C", str(work_dir)], stdin=p_arch.stdout)
        assert p_arch.stdout is not None
        p_arch.stdout.close()
        rc_tar = p_tar.wait()
        rc_arch = p_arch.wait()
        if rc_arch != 0 or rc_tar != 0:
            raise subprocess.CalledProcessError(rc_tar or rc_arch, "git archive | tar")

        subprocess.run(
            [
                "git",
                "archive",
                "-o",
                str(archive),
                build_sha,
                "LICENSE",
                ":(top,glob)*.entitlements",
                "cmux-tui/build-support/notices",
                "scripts",
                ":(exclude)scripts/verify-app-bundle-licenses.sh",
                ":(exclude)scripts/perf-bench",
                ":(exclude)scripts/bench",
                ":(exclude)scripts/gallery-matrix",
                ":(exclude)scripts/fuzz",
                ":(exclude)scripts/nightly-sim",
                ":(exclude)scripts/journeys",
            ],
            check=True,
        )
        shutil.copy2(
            work_dir / ".nightly-signing-control" / "scripts" / "verify-app-bundle-licenses.sh",
            Path("scripts") / "verify-app-bundle-licenses.sh",
        )
        signer_dir = work_dir / ".signer"
        signer_dir.mkdir(exist_ok=True)
        subprocess.run(
            [
                "bash",
                "scripts/verify-app-bundle-licenses.sh",
                "--source-facts",
                str(signer_dir / "license-source-facts.env"),
            ],
            check=True,
        )
        subprocess.run(
            [
                "tar",
                "-rf",
                str(archive),
                "scripts/verify-app-bundle-licenses.sh",
                "-C",
                str(work_dir),
                ".nightly-signing-control",
                ".signer/license-source-facts.env",
            ],
            check=True,
        )
        _write_github_output({"sha256": _sha256_file(archive), "path": str(archive)})
    finally:
        subprocess.run(["git", "checkout", "-f", "--detach", orig], capture_output=True, check=False)
    return 0


def _cmd_parse_signing_scripts(_args: argparse.Namespace) -> int:
    cwd = Path.cwd()
    checker = Path("scripts/ci/check-bash32-parse.sh")
    workflow = cwd / ".github" / "workflows" / "nightly.yml"
    control = cwd / ".nightly-signing-control"
    if control.is_dir():
        checker = control / checker
        workflow = control / ".github" / "workflows" / "nightly.yml"
    env = {**os.environ, "CMUX_PARSE_ROOT": str(cwd)}
    return subprocess.run([str(checker), str(workflow)], env=env, check=False).returncode


def _cmd_notary_paused_notice(_args: argparse.Namespace) -> int:
    print(
        "::notice title=nightly-next notarization paused::NIGHTLY_NEXT_NOTARY_PAUSED=1: "
        "the signed app was built, no notary submission was made and nothing is published."
    )
    summary = os.environ.get("GITHUB_STEP_SUMMARY", "")
    if summary:
        with open(summary, "a", encoding="utf-8") as fh:
            fh.write("### nightly-next notarization paused (NIGHTLY_NEXT_NOTARY_PAUSED=1): no notary submission, nothing published\n")
    return 0


def _cmd_notarize_dmg(args: argparse.Namespace) -> int:
    runner_temp = Path(os.environ["RUNNER_TEMP"])
    app_path = os.environ["CHANNEL_APP_PATH"]
    dmg_release = os.environ["NIGHTLY_DMG_RELEASE"]
    dmg_immutable = os.environ["NIGHTLY_DMG_IMMUTABLE"]
    build_num = os.environ["NIGHTLY_BUILD"]
    variant = os.environ.get("NIGHTLY_VARIANT", "")

    env = dict(os.environ)
    script = args.script
    if args.with_dmg_kit:
        kit = Path("scripts/create-dmg-kit.sh")
        if not kit.is_file():
            kit = Path(".nightly-signing-control") / kit
        env["PATH"] = f"{runner_temp / 'create-dmg-kit' / 'bin'}:{env.get('PATH', '')}"
        cmd = ["bash", str(kit), "run", script, app_path, dmg_release, dmg_immutable]
        accept_file = runner_temp / f"accepted-dmg-{variant}-{build_num}"
    else:
        cmd = [script, app_path, dmg_release, dmg_immutable]
        accept_file = runner_temp / f"accepted-dmg-{build_num}"

    proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True, env=env)
    assert proc.stdout is not None
    for line in proc.stdout:
        sys.stdout.write(line)
        sys.stdout.flush()
        match = APPLE_DMG_ACCEPT_RE.match(line.rstrip("\r\n"))
        if match:
            try:
                accept_file.write_text(match.group(1) + "\n", encoding="utf-8")
            except OSError:
                pass
    return proc.wait()


def _cmd_package_signer_shadow(_args: argparse.Namespace) -> int:
    app_path = Path(os.environ["CHANNEL_APP_PATH"])
    handoff = Path("prepared-app-handoff")
    handoff.mkdir(parents=True, exist_ok=True)
    out_file = handoff / "cmux-prepared-app.tar.gz"
    compressor = ["pigz", "-p", "8", "-1"] if shutil.which("pigz") else ["gzip", "-1"]
    p_tar = subprocess.Popen(["tar", "-C", str(app_path.parent), "-cf", "-", app_path.name], stdout=subprocess.PIPE)
    with out_file.open("wb") as fh:
        p_gz = subprocess.Popen(compressor, stdin=p_tar.stdout, stdout=fh)
        assert p_tar.stdout is not None
        p_tar.stdout.close()
        rc_gz = p_gz.wait()
        rc_tar = p_tar.wait()
    return rc_tar or rc_gz


def _cmd_export_table(_args: argparse.Namespace) -> int:
    print(json.dumps(export_transition_table(), indent=2, sort_keys=True))
    return 0


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="Typed Nightly release state machine and workflow step runner.")
    sub = parser.add_subparsers(dest="command", required=True)

    sub.add_parser("validate-xcode").set_defaults(func=_cmd_validate_xcode)
    sub.add_parser("validate-rc-prepare").set_defaults(func=_cmd_validate_rc_prepare)

    p_ref = sub.add_parser("resolve-ci-infra-ref")
    p_ref.add_argument("--mirror-dir", default="")
    p_ref.set_defaults(func=_cmd_resolve_ci_infra_ref)

    sub.add_parser("choose-build-commit").set_defaults(func=_cmd_choose_build_commit)
    sub.add_parser("pack-workflow-scripts").set_defaults(func=_cmd_pack_workflow_scripts)
    p_psi = sub.add_parser("pack-signing-inputs")
    p_psi.add_argument("--init-cmd", default="bash scripts/ci/init-submodule.sh ghostty-next")
    p_psi.add_argument("--facts-cmd", default="bash scripts/verify-app-bundle-licenses.sh --source-facts")
    p_psi.set_defaults(func=_cmd_pack_signing_inputs)
    sub.add_parser("parse-signing-scripts").set_defaults(func=_cmd_parse_signing_scripts)
    sub.add_parser("notary-paused-notice").set_defaults(func=_cmd_notary_paused_notice)

    p_not = sub.add_parser("notarize-dmg")
    p_not.add_argument("--with-dmg-kit", action="store_true")
    p_not.add_argument("--script", default="./scripts/ci/notarize-nightly-dmg.sh")
    p_not.set_defaults(func=_cmd_notarize_dmg)

    sub.add_parser("package-signer-shadow").set_defaults(func=_cmd_package_signer_shadow)
    sub.add_parser("export-table").set_defaults(func=_cmd_export_table)

    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
