#!/usr/bin/env python3
"""Unified per-architecture arbitrary-stage resume and pre-warm manifest planner.

Pure, read-only planner covering compile -> assemble -> sign -> notarize -> verify -> publish
across arm64, x86_64, and universal lanes for nightly-next, rc, stable-next, and release tracks.
Inputs are prevalidated evidence supplied by an independent trusted reader; this module never
accesses Actions APIs, opens archives, touches signing/notary credentials, or publishes artifacts.
"""
from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass, fields
import json
from pathlib import Path
import re
import sys
from typing import Any, Mapping, Sequence

SCHEMA = "cmux-release-stage-resume/1"
STAGES = ("compile", "assemble", "sign", "notarize", "verify", "publish")
_STAGES_SET = frozenset(STAGES)
_STAGE_INDEX = {stage: idx for idx, stage in enumerate(STAGES)}
_STAGES_AFTER = tuple(STAGES[idx + 1 :] for idx in range(len(STAGES)))
STAGE_ALIASES = {
    "prepare": "assemble",
    "smoke": "verify",
}
ARCHES = ("arm64", "x86_64", "universal")
_ARCHES_SET = frozenset(ARCHES)
_EXPECTED_SLICES: dict[str, tuple[str, ...]] = {
    "universal": ("arm64", "x86_64"),
    "arm64": ("arm64",),
    "x86_64": ("x86_64",),
}
TRACKS = ("nightly-next", "rc", "stable-next", "release")
_TRACKS_SET = frozenset(TRACKS)
_HEX_LOWER = "0123456789abcdef"

VERSION_RE = re.compile(r"^[0-9]+\.[0-9]+\.[0-9]+(?:[-.][0-9A-Za-z.-]+)?$")
BUILD_RE = re.compile(r"^[1-9][0-9]*$")
PUBLIC_TAG_RE = re.compile(r"^v[0-9]+\.[0-9]+\.[0-9]+(?:[-.][0-9A-Za-z.-]+)?$")

# Credential-free pre-warm actions that may run ahead of each target stage.
# Signing certificates, notary API keys, and publication write credentials are
# intentionally excluded from every warm plan.
WARM_ACTIONS: dict[str, tuple[str, ...]] = {
    "compile": (
        "verify-toolchain-and-sdk-manifest",
        "warm-zig-rust-node-caches",
        "prefetch-ghostty-helper-and-licenses",
        "prefetch-cmux-tui-companions",
    ),
    "assemble": (
        "fetch-verified-compile-checkpoint",
        "stage-ghostty-helper-and-licenses",
        "stage-immutable-ssh-daemon-assets",
    ),
    "sign": (
        "fetch-verified-assemble-checkpoint",
        "prefetch-chromium-framework-cache",
        "verify-unsigned-bundle-digest",
    ),
    "notarize": (
        "fetch-verified-sign-checkpoint",
        "prefetch-nearest-sparkle-delta-bases",
        "prefetch-release-notes-span",
    ),
    "verify": (
        "fetch-verified-notarize-checkpoint",
        "verify-notarized-dmg-sha256",
        "stage-fresh-home-launch-smoke-fixtures",
    ),
    "publish": (
        "fetch-verified-verify-checkpoint",
        "verify-dmg-and-appcast-digests",
        "verify-previous-feed-pins",
    ),
}


@dataclass(frozen=True)
class Candidate:
    source: str
    track: str
    tag: str
    version: str
    build: str
    run: int


@dataclass(frozen=True)
class Pin:
    attempt: int
    id: int
    archive: str
    payload: str


@dataclass(frozen=True)
class Receipt:
    candidate: Candidate
    arch: str
    stage: str
    pin: Pin
    parent: Pin | None
    name: str
    valid: bool
    status: str
    submission: str
    slices: tuple[str, ...]
    launches: tuple[str, ...]


def normalize_stage(stage: str) -> str:
    if not isinstance(stage, str):
        raise ValueError("stage must be a string")
    canonical = STAGE_ALIASES.get(stage, stage)
    if canonical not in _STAGES_SET:
        raise ValueError(f"unknown stage: {stage!r}")
    return canonical


def _positive(value: Any) -> bool:
    return type(value) is int and value > 0


def _hex_digest(value: Any, length: int = 64) -> bool:
    return type(value) is str and len(value) == length and bool(value) and not value.strip(_HEX_LOWER)


def validate_candidate(candidate: Candidate) -> None:
    if not isinstance(candidate, Candidate):
        raise ValueError("invalid candidate")
    if candidate.track not in _TRACKS_SET:
        raise ValueError(f"invalid release track: {candidate.track!r}")
    if not (
        _hex_digest(candidate.source, 40)
        and _positive(candidate.run)
        and isinstance(candidate.version, str)
        and VERSION_RE.fullmatch(candidate.version)
        and isinstance(candidate.build, str)
        and BUILD_RE.fullmatch(candidate.build)
        and isinstance(candidate.tag, str)
        and bool(candidate.tag)
    ):
        raise ValueError("invalid pinned release candidate identity")
    if candidate.track == "rc" and candidate.tag != "rc":
        raise ValueError("rc track requires tag rc")
    if candidate.track == "nightly-next" and candidate.tag != "nightly-next":
        raise ValueError("nightly-next track requires tag nightly-next")
    if candidate.track == "stable-next" and candidate.tag != "stable-next":
        raise ValueError("stable-next track requires tag stable-next")
    if candidate.track == "release" and not PUBLIC_TAG_RE.fullmatch(candidate.tag):
        raise ValueError("release track requires a vX.Y.Z tag")


def expected_slices(arch: str) -> tuple[str, ...]:
    slices = _EXPECTED_SLICES.get(arch)
    if slices is None:
        raise ValueError(f"unknown architecture: {arch!r}")
    return slices


def checkpoint_artifact_name(
    candidate: Candidate,
    arch: str,
    stage: str,
    pins: Mapping[str, Pin],
) -> str:
    stage = normalize_stage(stage)
    attempt = pins[stage].attempt
    if stage == "publish":
        return ""
    if candidate.track == "rc":
        if stage == "compile":
            return "cmux-nightly-unsigned-app"
        if stage == "assemble":
            return f"cmux-rc-prepared-app-{arch}-{candidate.source[:7]}"
        if stage == "sign":
            return (
                f"cmux-rc-signed-app-{arch}-{candidate.source}-"
                f"{candidate.tag}-{candidate.version}-{candidate.build}-{attempt}"
            )
        if stage == "notarize":
            return f"cmux-nightly-variant-{arch}-{candidate.source}-{attempt}"
        if stage == "verify":
            return f"cmux-nightly-tested-{arch}-{candidate.source}-{pins["sign"].attempt}-{attempt}"
    return (
        f"cmux-{candidate.track}-{stage}-{arch}-{candidate.source[:12]}-"
        f"{candidate.build}-{attempt}"
    )


def _normalize_stage_map(mapping: Mapping[str, Any], arch: str) -> dict[str, Any]:
    normalized: dict[str, Any] = {}
    for raw_stage, value in mapping.items():
        try:
            stage = normalize_stage(raw_stage)
        except ValueError as exc:
            raise ValueError(f"{arch}/unknown-stage") from exc
        if stage in normalized:
            raise ValueError(f"{arch}/duplicate-stage/{stage}")
        normalized[stage] = value
    return normalized


def _blocked(
    arch: str,
    stage: str,
    field_name: str,
    reuse: list[str],
    previous: Pin | None,
) -> dict[str, Any]:
    return {
        "next": "blocked",
        "reuse": list(reuse),
        "input": previous,
        "error": f"{arch}/{stage}/{field_name}",
    }


def _candidate_mismatch_field(want: Candidate, got: Candidate) -> str | None:
    if type(got.source) is not type(want.source) or got.source != want.source:
        return "source"
    if type(got.track) is not type(want.track) or got.track != want.track:
        return "track"
    if type(got.tag) is not type(want.tag) or got.tag != want.tag:
        return "tag"
    if type(got.version) is not type(want.version) or got.version != want.version:
        return "version"
    if type(got.build) is not type(want.build) or got.build != want.build:
        return "build"
    if type(got.run) is not type(want.run) or got.run != want.run:
        return "run"
    return None


def _plan_lane(
    candidate: Candidate,
    start_index: int,
    arch: str,
    pins: Mapping[str, Pin],
    records: Mapping[str, Receipt],
) -> dict[str, Any]:
    reuse: list[str] = []
    previous: Pin | None = None
    seen_ids: set[int] = set()
    slices_needed = expected_slices(arch)

    for index, stage in enumerate(STAGES):
        if stage not in pins and stage not in records:
            if index < start_index or any(s in pins or s in records for s in _STAGES_AFTER[index]):
                return _blocked(arch, stage, "pin", reuse, previous)
            action = stage
            if stage == "publish":
                action = "publisher-review" if start_index == index else "verified"
            return {"next": action, "reuse": list(reuse), "input": previous}

        pin = pins.get(stage)
        receipt = records.get(stage)
        if not isinstance(pin, Pin):
            return _blocked(arch, stage, "pin", reuse, previous)
        if not isinstance(receipt, Receipt):
            return _blocked(arch, stage, f"receipt/{pin.id}", reuse, previous)
        rc = receipt.candidate
        if rc is not candidate:
            if not isinstance(rc, Candidate):
                return _blocked(arch, stage, "candidate", reuse, previous)
            bad_field = _candidate_mismatch_field(candidate, rc)
            if bad_field is not None:
                return _blocked(arch, stage, bad_field, reuse, previous)
        try:
            receipt_stage = normalize_stage(receipt.stage)
        except ValueError:
            return _blocked(arch, stage, "stage", reuse, previous)
        if receipt.arch != arch or receipt_stage != stage:
            return _blocked(arch, stage, "arch" if receipt.arch != arch else "stage", reuse, previous)
        if receipt.slices != slices_needed and not (
            stage == "compile" and receipt.slices == ("arm64", "x86_64")
        ):
            return _blocked(arch, stage, "slices", reuse, previous)
        if receipt.valid is not True:
            return _blocked(arch, stage, "trust-or-expiry", reuse, previous)
        rpin = receipt.pin
        if not isinstance(rpin, Pin):
            return _blocked(arch, stage, "pin", reuse, previous)
        if not _positive(pin.attempt) or type(rpin.attempt) is not int or rpin.attempt != pin.attempt:
            return _blocked(arch, stage, "attempt", reuse, previous)
        if not _positive(pin.id) or type(rpin.id) is not int or rpin.id != pin.id:
            return _blocked(arch, stage, "id", reuse, previous)
        if not _hex_digest(pin.archive) or type(rpin.archive) is not str or rpin.archive != pin.archive:
            return _blocked(arch, stage, "archive", reuse, previous)
        if not _hex_digest(pin.payload) or type(rpin.payload) is not str or rpin.payload != pin.payload:
            return _blocked(arch, stage, "payload", reuse, previous)
        if pin.id in seen_ids:
            return _blocked(arch, stage, "id", reuse, previous)
        if previous != receipt.parent:
            return _blocked(arch, stage, "parent", reuse, previous)
        if previous is not None and pin.attempt < previous.attempt:
            return _blocked(arch, stage, "attempt", reuse, previous)
        if receipt.name != checkpoint_artifact_name(candidate, arch, stage, pins):
            return _blocked(arch, stage, "name", reuse, previous)
        if stage == "notarize":
            if pin.attempt != pins["sign"].attempt:
                return _blocked(arch, stage, "signer-attempt", reuse, previous)
            if not isinstance(receipt.submission, str) or not receipt.submission.strip():
                return _blocked(arch, stage, "submission", reuse, previous)
            if receipt.status != "accepted":
                return _blocked(arch, stage, "submission-status", reuse, previous)
        elif receipt.status != "success":
            return _blocked(arch, stage, "status", reuse, previous)
        if stage in ("verify", "publish") and (previous is None or pin.payload != previous.payload):
            return _blocked(arch, stage, "payload", reuse, previous)
        if stage == "verify" and receipt.launches != slices_needed:
            return _blocked(arch, stage, "launches", reuse, previous)

        seen_ids.add(pin.id)
        previous = pin
        reuse.append(stage)

    return {"next": "complete", "reuse": list(reuse), "input": previous}


def plan_resume(
    candidate: Candidate,
    resume_from: str,
    lanes: Mapping[str, tuple[Mapping[str, Pin], Mapping[str, Receipt]]],
) -> dict[str, dict[str, Any]]:
    """Plan per-architecture resume from any verified stage prefix, failing closed on drift."""
    canonical_start = normalize_stage(resume_from)
    if not lanes or not _ARCHES_SET.issuperset(lanes):
        raise ValueError("explicit architecture set required")
    validate_candidate(candidate)

    normalized_lanes: dict[str, tuple[dict[str, Pin], dict[str, Receipt]]] = {}
    out: dict[str, dict[str, Any]] = {}
    owners: dict[int, list[tuple[str, str]]] = {}

    start_index = _STAGE_INDEX[canonical_start]
    for arch, (raw_pins, raw_records) in lanes.items():
        pins = _normalize_stage_map(raw_pins, arch)
        records = _normalize_stage_map(raw_records, arch)
        normalized_lanes[arch] = (pins, records)
        lane_plan = _plan_lane(candidate, start_index, arch, pins, records)
        out[arch] = lane_plan
        for stage in lane_plan["reuse"]:
            owners.setdefault(pins[stage].id, []).append((arch, stage))

    for entries in owners.values():
        if len(entries) <= 1:
            continue
        # One verified fat unsigned archive can supply multiple lanes before assembly.
        if (
            all(stage == "compile" for _, stage in entries)
            and len(
                {
                    (normalized_lanes[a][0][stage], normalized_lanes[a][1][stage].slices)
                    for a, stage in entries
                }
            )
            == 1
        ):
            continue
        for arch, stage in entries:
            out[arch] = {
                "next": "blocked",
                "reuse": [],
                "input": None,
                "error": f"{arch}/{stage}/duplicate-id",
            }

    if canonical_start == "publish" and any(plan["next"] == "blocked" for plan in out.values()):
        for plan in out.values():
            if plan["next"] == "publisher-review":
                plan["next"] = "hold"

    return out


def plan_warm(
    candidate: Candidate,
    target_stage: str,
    lanes: Mapping[str, tuple[Mapping[str, Pin], Mapping[str, Receipt]]],
) -> dict[str, dict[str, Any]]:
    """Plan credential-free pre-warming ahead of any arbitrary target stage per architecture."""
    canonical_target = normalize_stage(target_stage)
    target_index = _STAGE_INDEX[canonical_target]
    resumed = plan_resume(candidate, canonical_target, lanes)
    out: dict[str, dict[str, Any]] = {}

    for arch, lane_plan in resumed.items():
        reuse = list(lane_plan["reuse"])
        if lane_plan["next"] == "blocked":
            out[arch] = {
                "target_stage": canonical_target,
                "warm": "blocked",
                "credentials_required": False,
                "reuse": reuse,
                "input": lane_plan.get("input"),
                "actions": [],
                "error": lane_plan["error"],
            }
            continue
        if canonical_target in reuse or lane_plan["next"] == "complete":
            out[arch] = {
                "target_stage": canonical_target,
                "warm": "already-verified",
                "credentials_required": False,
                "reuse": reuse,
                "input": lane_plan.get("input"),
                "actions": [],
            }
            continue
        # Only stages strictly at or after the first unfinished stage need warming.
        next_stage = lane_plan["next"]
        effective_stage = canonical_target if next_stage in ("publisher-review", "verified", "hold") else next_stage
        effective_index = _STAGE_INDEX[effective_stage]
        stage_actions = list(WARM_ACTIONS[canonical_target])
        out[arch] = {
            "target_stage": canonical_target,
            "warm": "ready" if effective_index >= target_index else "prerequisite-pending",
            "next_stage": next_stage,
            "credentials_required": False,
            "reuse": reuse,
            "input": lane_plan.get("input"),
            "actions": stage_actions,
        }

    return out


def _parse_pin(raw: Any) -> Pin:
    if not isinstance(raw, Mapping):
        raise ValueError("pin must be an object")
    return Pin(
        attempt=raw.get("attempt"),
        id=raw.get("id"),
        archive=raw.get("archive"),
        payload=raw.get("payload"),
    )


def _parse_candidate(raw: Any) -> Candidate:
    if not isinstance(raw, Mapping):
        raise ValueError("candidate must be an object")
    return Candidate(
        source=raw.get("source"),
        track=raw.get("track"),
        tag=raw.get("tag"),
        version=raw.get("version"),
        build=raw.get("build"),
        run=raw.get("run"),
    )


def _parse_receipt(raw: Any) -> Receipt:
    if not isinstance(raw, Mapping):
        raise ValueError("receipt must be an object")
    parent_raw = raw.get("parent")
    slices_raw = raw.get("slices", ())
    launches_raw = raw.get("launches", ())
    if not isinstance(slices_raw, list) or not isinstance(launches_raw, list):
        raise ValueError("receipt slices and launches must be arrays")
    return Receipt(
        candidate=_parse_candidate(raw.get("candidate")),
        arch=raw.get("arch"),
        stage=raw.get("stage"),
        pin=_parse_pin(raw.get("pin")),
        parent=None if parent_raw is None else _parse_pin(parent_raw),
        name=raw.get("name"),
        valid=raw.get("valid"),
        status=raw.get("status"),
        submission=raw.get("submission", ""),
        slices=tuple(slices_raw),
        launches=tuple(launches_raw),
    )


def load_manifest(
    data: Mapping[str, Any],
    *,
    archs: Sequence[str] | None = None,
) -> tuple[Candidate, dict[str, tuple[dict[str, Pin], dict[str, Receipt]]]]:
    if not isinstance(data, Mapping) or data.get("schema") != SCHEMA:
        raise ValueError(f"manifest schema must be {SCHEMA!r}")
    candidate = _parse_candidate(data.get("candidate"))
    validate_candidate(candidate)
    raw_lanes = data.get("lanes")
    if not isinstance(raw_lanes, Mapping) or not raw_lanes:
        raise ValueError("manifest must declare at least one architecture lane")

    selected = list(archs) if archs else list(raw_lanes.keys())
    lanes: dict[str, tuple[dict[str, Pin], dict[str, Receipt]]] = {}
    for arch in selected:
        if arch not in _ARCHES_SET:
            raise ValueError(f"unknown architecture: {arch!r}")
        if arch not in raw_lanes:
            raise ValueError(f"architecture {arch!r} absent from manifest")
        entry = raw_lanes[arch]
        if not isinstance(entry, Mapping):
            raise ValueError(f"lane {arch!r} must be an object")
        pins_raw = entry.get("pins", {})
        receipts_raw = entry.get("receipts", {})
        if not isinstance(pins_raw, Mapping) or not isinstance(receipts_raw, Mapping):
            raise ValueError(f"lane {arch!r} pins and receipts must be objects")
        pins = {k: _parse_pin(v) for k, v in pins_raw.items()}
        receipts = {k: _parse_receipt(v) for k, v in receipts_raw.items()}
        lanes[arch] = (pins, receipts)
    return candidate, lanes


def _serialize(obj: Any) -> Any:
    if isinstance(obj, Pin):
        return {
            "attempt": obj.attempt,
            "id": obj.id,
            "archive": obj.archive,
            "payload": obj.payload,
        }
    if isinstance(obj, dict):
        return {k: _serialize(v) for k, v in obj.items()}
    if isinstance(obj, list):
        return [_serialize(v) for v in obj]
    return obj


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Plan per-architecture arbitrary-stage resume or credential-free pre-warm."
    )
    sub = parser.add_subparsers(dest="command", required=True)
    for cmd in ("resume", "warm"):
        sp = sub.add_parser(cmd)
        sp.add_argument("--manifest", required=True, help="Path to JSON checkpoint manifest")
        sp.add_argument("--stage", required=True, help="Target stage (compile|assemble|sign|notarize|verify|publish)")
        sp.add_argument("--archs", default="", help="Comma-separated subset of arm64,x86_64,universal")
        sp.add_argument("--json", action="store_true", help="Emit JSON output")

    args = parser.parse_args(argv)
    try:
        raw = json.loads(Path(args.manifest).read_text(encoding="utf-8"))
        arch_list = [a.strip() for a in args.archs.split(",") if a.strip()] or None
        candidate, lanes = load_manifest(raw, archs=arch_list)
        if args.command == "resume":
            result = plan_resume(candidate, args.stage, lanes)
            blocked = any(p["next"] in ("blocked", "hold") for p in result.values())
        else:
            result = plan_warm(candidate, args.stage, lanes)
            blocked = any(p["warm"] == "blocked" for p in result.values())
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        print(f"release_stage_resume error: {exc}", file=sys.stderr)
        return 64

    payload = {
        "schema": SCHEMA,
        "command": args.command,
        "stage": normalize_stage(args.stage),
        "candidate": asdict(candidate),
        "lanes": _serialize(result),
    }
    if args.json:
        print(json.dumps(payload, indent=2, sort_keys=True))
    else:
        for arch, plan in payload["lanes"].items():
            state = plan.get("next") or plan.get("warm")
            reuse = ",".join(plan.get("reuse") or []) or "none"
            err = f" error={plan[error]}" if plan.get("error") else ""
            print(f"{arch}: {state} (reuse={reuse}){err}")
    return 2 if blocked else 0


if __name__ == "__main__":
    raise SystemExit(main())
