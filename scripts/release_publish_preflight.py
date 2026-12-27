#!/usr/bin/env python3
"""Fast (<5 s), strictly read-only Publish & Feed Safety Preflight for cmux releases.

Runs BEFORE any stable-next.yml, publish-prepared-release.yml, or release.yml publish step
touches a signing runner, R2 bucket, or public Sparkle feed.

Checks (all read-only, bounded by --budget-seconds):
  1. version_monotonicity:
     Verifies the candidate marketing version and Sparkle CFBundleVersion strictly advance
     past the live appcast feed and do not collide with any existing published GitHub tag
     or release.
  2. asset_completeness_and_channel_safety:
     Verifies exact required variant assets for the requested mode (arm64, x86_64,
     universal, split, all), SHA-256 digest matches, non-empty size bounds, required
     Mach-O architecture slices, notarization + staple receipt presence, non-empty release
     notes, and zero channel/bundle-ID cross-contamination (e.g., refusing a Nightly-signed
     or RC-branch-stamped DMG/appcast for Stable publication).
  3. signing_notarization_readiness:
     Verifies trusted signer pool online headroom and non-expired signing certificate and
     notarization API key credential contracts BEFORE queuing a Mac.

Outputs crisp machine-readable JSON (schema: cmux-release-publish-preflight/v1) and/or a
1-line-per-check operator report (PASS / FAIL / WARN + exact fix command).
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass, field
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import time
from typing import Any, Callable, Mapping, Sequence
import urllib.error
import urllib.request
import xml.etree.ElementTree as ET


SCHEMA_VERSION = "cmux-release-publish-preflight/v1"
SPARKLE_NS = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
_TAG_SHORT_VER = f"{SPARKLE_NS}shortVersionString"
_TAG_VER = f"{SPARKLE_NS}version"
_TAG_CHANNEL = f"{SPARKLE_NS}channel"
_HAS_FILE_DIGEST = hasattr(hashlib, "file_digest")
_HEX_LOWER = "0123456789abcdef"

DEFAULT_BUDGET_SECONDS = 4.5
DEFAULT_MIN_ASSET_BYTES = 1024 * 1024  # 1 MiB minimum for a real signed DMG
DEFAULT_MAX_ASSET_BYTES = 2 * 1024 * 1024 * 1024  # 2 GiB ceiling
DEFAULT_CERT_MIN_HEADROOM_DAYS = 14
DEFAULT_SIGNER_MIN_ONLINE = 1

VARIANT_MATRIX: dict[str, tuple[str, ...]] = {
    "all": ("arm64", "x86_64", "universal"),
    "split": ("arm64", "x86_64"),
    "arm64": ("arm64",),
    "x86_64": ("x86_64",),
    "universal": ("universal",),
}

REQUIRED_ARCH_SLICES: dict[str, tuple[str, ...]] = {
    "arm64": ("arm64",),
    "x86_64": ("x86_64",),
    "universal": ("arm64", "x86_64"),
}
_REQUIRED_ARCH_SETS: dict[str, frozenset[str]] = {
    variant: frozenset(slices) for variant, slices in REQUIRED_ARCH_SLICES.items()
}

VARIANT_DMG_NAME: dict[str, str] = {
    "arm64": "cmux-macos-arm64.dmg",
    "x86_64": "cmux-macos-x86_64.dmg",
    "universal": "cmux-macos.dmg",
}

CHANNEL_CONTRACTS: dict[str, dict[str, Any]] = {
    "stable": {
        "allowed_bundle_ids": ("com.cmuxterm.app",),
        "forbidden_bundle_id_tokens": ("nightly", "dev", "debug", "rc", "canary"),
        "forbidden_filename_tokens": ("nightly", "canary", "dev-build", "-rc", "rc-"),
        "forbidden_branch_prefixes": ("rc/", "nightly", "feat-", "pr-"),
        "allow_prerelease_tag": False,
    },
    "stable-next": {
        "allowed_bundle_ids": ("com.cmuxterm.app.next", "com.cmuxterm.app"),
        "forbidden_bundle_id_tokens": ("nightly", "dev", "debug", "rc", "canary"),
        "forbidden_filename_tokens": ("nightly", "canary", "dev-build"),
        "forbidden_branch_prefixes": ("rc/", "feat-", "pr-"),
        "allow_prerelease_tag": False,
    },
    "rc": {
        "allowed_bundle_ids": ("com.cmuxterm.app", "com.cmuxterm.app.next"),
        "forbidden_bundle_id_tokens": ("nightly", "dev", "debug"),
        "forbidden_filename_tokens": ("nightly", "dev-build"),
        "forbidden_branch_prefixes": ("feat-", "pr-"),
        "allow_prerelease_tag": True,
    },
    "nightly": {
        "allowed_bundle_ids": ("com.cmuxterm.app.nightly", "com.cmuxterm.app.next.nightly"),
        "forbidden_bundle_id_tokens": (),
        "forbidden_filename_tokens": (),
        "forbidden_branch_prefixes": (),
        "allow_prerelease_tag": True,
    },
}

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
SEMVER_RE = re.compile(r"^v?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:\.(\d+))?(?:-([0-9A-Za-z.-]+))?$")


@dataclass
class CheckResult:
    name: str
    status: str  # PASS | WARN | FAIL
    summary: str
    fix_command: str = ""
    details: dict[str, Any] = field(default_factory=dict)


@dataclass
class PreflightReport:
    schema: str
    status: str  # PASS | WARN | FAIL
    channel: str
    variants_mode: str
    target_version: str
    target_build: str
    within_budget: bool
    elapsed_ms: int
    budget_ms: int
    checks: list[CheckResult]
    exit_code: int

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema": self.schema,
            "status": self.status,
            "channel": self.channel,
            "variants_mode": self.variants_mode,
            "target_version": self.target_version,
            "target_build": self.target_build,
            "within_budget": self.within_budget,
            "elapsed_ms": self.elapsed_ms,
            "budget_ms": self.budget_ms,
            "exit_code": self.exit_code,
            "checks": [asdict(c) for c in self.checks],
        }


def parse_version_tuple(version: str) -> tuple[tuple[int, ...], int, str]:
    """Parse a release version into a comparable tuple.

    Returns ((major, minor, patch, build), is_release, prerelease_str) where
    is_release is 1 for final releases and 0 for prereleases (so 1.2.3 > 1.2.3-rc.1).
    """
    m = SEMVER_RE.fullmatch(version.strip())
    if not m:
        raise ValueError(f"invalid version string: {version!r}")
    nums = tuple(int(g) if g is not None else 0 for g in m.groups()[:4])
    pre = m.group(5) or ""
    return (nums, 0 if pre else 1, pre)


def _is_sha256_hex(value: str) -> bool:
    return len(value) == 64 and not value.strip(_HEX_LOWER)


def parse_build_number(raw: Any) -> int:
    text = str(raw).strip()
    if not text or text[0] == "0" or not (text.isascii() and text.isdigit()):
        raise ValueError(f"invalid Sparkle CFBundleVersion: {raw!r}")
    return int(text)


def parse_appcast_items(xml_text: str) -> list[dict[str, Any]]:
    """Extract Sparkle items (shortVersionString, version/build, url, channel) from appcast XML."""
    root = ET.fromstring(xml_text)
    items: list[dict[str, Any]] = []
    for item in root.iter("item"):
        if item is root:
            continue
        enclosure = None
        short_el: str | None = None
        ver_el: str | None = None
        channel_el: str | None = None
        for child in item:
            tag = child.tag
            if tag == "enclosure" and enclosure is None:
                enclosure = child
            elif tag == _TAG_SHORT_VER and short_el is None:
                short_el = child.text or ""
            elif tag == _TAG_VER and ver_el is None:
                ver_el = child.text or ""
            elif tag == _TAG_CHANNEL and channel_el is None:
                channel_el = child.text or ""
        short_ver = (
            short_el
            or (enclosure.attrib.get(_TAG_SHORT_VER) if enclosure is not None else None)
            or ""
        ).strip()
        build_ver = (
            ver_el
            or (enclosure.attrib.get(_TAG_VER) if enclosure is not None else None)
            or ""
        ).strip()
        url = (enclosure.attrib.get("url") if enclosure is not None else "") or ""
        items.append(
            {
                "short_version": short_ver,
                "build": build_ver,
                "url": url.strip(),
                "channel": (channel_el or "").strip(),
            }
        )
    return items


def check_version_monotonicity(
    *,
    channel: str,
    target_tag: str,
    target_version: str,
    target_build: str,
    appcast_xml: str | None,
    existing_tags: Sequence[str],
    existing_releases: Sequence[Mapping[str, Any]],
) -> CheckResult:
    """Verify marketing version, Sparkle CFBundleVersion, and tag uniqueness."""
    errors: list[str] = []
    warnings: list[str] = []
    details: dict[str, Any] = {
        "target_tag": target_tag,
        "target_version": target_version,
        "target_build": target_build,
    }

    contract = CHANNEL_CONTRACTS.get(channel)
    if contract is None:
        return CheckResult(
            name="version_monotonicity",
            status="FAIL",
            summary=f"unsupported release channel {channel!r}",
            fix_command="Pass --channel stable|stable-next|rc|nightly",
            details=details,
        )

    try:
        cand_ver_key = parse_version_tuple(target_version)
    except ValueError as exc:
        errors.append(str(exc))
        cand_ver_key = None

    try:
        cand_build = parse_build_number(target_build)
    except ValueError as exc:
        errors.append(str(exc))
        cand_build = None

    if cand_ver_key is not None and not contract["allow_prerelease_tag"] and cand_ver_key[1] == 0:
        errors.append(
            f"prerelease version {target_version!r} is forbidden on channel {channel!r}"
        )

    normalized_tag = target_tag.strip()
    if normalized_tag:
        if normalized_tag in existing_tags:
            errors.append(f"tag {normalized_tag!r} already exists in repository")
        for rel in existing_releases:
            rel_tag = str(rel.get("tag_name") or rel.get("tagName") or "").strip()
            is_draft = bool(rel.get("draft", False))
            if rel_tag == normalized_tag and not is_draft:
                errors.append(f"published release already exists for tag {normalized_tag!r}")
                break

    live_max_build: int | None = None
    live_max_version: tuple[tuple[int, ...], int, str] | None = None
    live_max_version_str = ""
    if appcast_xml is None:
        warnings.append("no live appcast supplied; skipped live feed comparison")
    else:
        try:
            items = parse_appcast_items(appcast_xml)
        except ET.ParseError as exc:
            errors.append(f"live appcast XML is malformed: {exc}")
            items = []
        details["live_appcast_items"] = len(items)
        for item in items:
            if item["build"]:
                try:
                    b = parse_build_number(item["build"])
                    if live_max_build is None or b > live_max_build:
                        live_max_build = b
                except ValueError:
                    warnings.append(f"unparseable live appcast build {item['build']!r}")
            if item["short_version"]:
                try:
                    vk = parse_version_tuple(item["short_version"])
                    if live_max_version is None or vk > live_max_version:
                        live_max_version = vk
                        live_max_version_str = item["short_version"]
                except ValueError:
                    warnings.append(f"unparseable live appcast version {item['short_version']!r}")

        details["live_max_build"] = live_max_build
        details["live_max_short_version"] = live_max_version_str
        if cand_build is not None and live_max_build is not None and cand_build <= live_max_build:
            errors.append(
                f"CFBundleVersion {cand_build} must be strictly greater than live appcast build {live_max_build}"
            )
        if cand_ver_key is not None and live_max_version is not None and cand_ver_key <= live_max_version:
            errors.append(
                f"version {target_version} must strictly advance past live appcast version {live_max_version_str}"
            )

    if errors:
        next_build = (live_max_build + 1) if live_max_build is not None else "NEXT_BUILD"
        return CheckResult(
            name="version_monotonicity",
            status="FAIL",
            summary="; ".join(errors),
            fix_command=(
                f"Bump CFBundleShortVersionString and CFBundleVersion (>= {next_build}) "
                f"and use an unused release tag before publishing."
            ),
            details=details,
        )
    if warnings:
        return CheckResult(
            name="version_monotonicity",
            status="WARN",
            summary=f"{target_version} (build {target_build}) ok with warnings: {'; '.join(warnings)}",
            fix_command="Pass --appcast-url or --appcast-file to verify monotonicity against the live feed.",
            details=details,
        )
    return CheckResult(
        name="version_monotonicity",
        status="PASS",
        summary=(
            f"{target_version} (build {target_build}) strictly advances past live "
            f"{live_max_version_str or 'empty'} (build {live_max_build or 0}) with unused tag {normalized_tag or '(none)'}"
        ),
        details=details,
    )


def _compute_file_sha256(path: Path) -> str:
    with path.open("rb") as fh:
        if _HAS_FILE_DIGEST:
            return hashlib.file_digest(fh, "sha256").hexdigest()
        h = hashlib.sha256()
        buf = bytearray(1024 * 1024)
        view = memoryview(buf)
        while True:
            n = fh.readinto(buf)
            if not n:
                break
            h.update(view[:n])
        return h.hexdigest()


def check_asset_completeness_and_channel_safety(
    *,
    channel: str,
    variants_mode: str,
    manifest: Mapping[str, Any] | None,
    min_asset_bytes: int = DEFAULT_MIN_ASSET_BYTES,
    max_asset_bytes: int = DEFAULT_MAX_ASSET_BYTES,
) -> CheckResult:
    """Verify variant assets, SHA-256 digests, Mach-O slices, receipts, notes, and channel isolation."""
    if channel not in CHANNEL_CONTRACTS:
        return CheckResult(
            name="asset_completeness_and_channel_safety",
            status="FAIL",
            summary=f"unsupported channel {channel!r}",
            fix_command="Pass --channel stable|stable-next|rc|nightly",
        )
    if variants_mode not in VARIANT_MATRIX:
        return CheckResult(
            name="asset_completeness_and_channel_safety",
            status="FAIL",
            summary=f"unsupported variants mode {variants_mode!r}",
            fix_command="Pass --variants all|split|arm64|x86_64|universal",
        )
    if not manifest:
        return CheckResult(
            name="asset_completeness_and_channel_safety",
            status="FAIL",
            summary="no candidate asset manifest provided",
            fix_command="Pass --manifest <candidate-manifest.json> with signed variant metadata and receipts.",
        )

    contract = CHANNEL_CONTRACTS[channel]
    expected_variants = VARIANT_MATRIX[variants_mode]
    errors: list[str] = []
    checked_variants: list[str] = []

    release_notes = str(manifest.get("release_notes") or "").strip()
    if not release_notes:
        errors.append("release_notes is empty")

    source_branch = str(manifest.get("source_branch") or "").strip()
    forbidden_branch_prefixes = contract["forbidden_branch_prefixes"]
    if source_branch and forbidden_branch_prefixes and source_branch.startswith(forbidden_branch_prefixes):
        errors.append(
            f"channel cross-contamination: source_branch {source_branch!r} is forbidden for {channel!r} publish"
        )

    manifest_channel = str(manifest.get("channel") or "").strip()
    if manifest_channel and manifest_channel != channel:
        errors.append(
            f"channel cross-contamination: manifest declares channel {manifest_channel!r}, expected {channel!r}"
        )

    assets = manifest.get("assets")
    if not isinstance(assets, Mapping):
        errors.append("manifest.assets must be a mapping keyed by variant name")
        assets = {}

    # Pre-stat local files once (1 lstat instead of is_file + is_symlink + stat) and hash
    # multiple local release artifacts concurrently (hashlib.file_digest releases the GIL in C).
    local_meta: dict[str, tuple[Path, int | None]] = {}
    hash_jobs: list[tuple[str, Path]] = []
    for variant in expected_variants:
        entry = assets.get(variant)
        if not isinstance(entry, Mapping):
            continue
        local_path_raw = entry.get("path")
        if not local_path_raw:
            continue
        local_path = Path(str(local_path_raw))
        try:
            st = os.lstat(local_path)
        except OSError:
            local_meta[variant] = (local_path, None)
            continue
        if not stat.S_ISREG(st.st_mode):
            local_meta[variant] = (local_path, None)
            continue
        local_meta[variant] = (local_path, st.st_size)
        declared_sha = str(entry.get("sha256") or "").strip().lower().removeprefix("sha256:")
        if _is_sha256_hex(declared_sha):
            hash_jobs.append((variant, local_path))

    computed_hashes: dict[str, str] = {}
    if len(hash_jobs) >= 2:
        with ThreadPoolExecutor(max_workers=len(hash_jobs)) as pool:
            futures = [(variant, pool.submit(_compute_file_sha256, path)) for variant, path in hash_jobs]
            for variant, fut in futures:
                computed_hashes[variant] = fut.result()
    elif len(hash_jobs) == 1:
        variant, path = hash_jobs[0]
        computed_hashes[variant] = _compute_file_sha256(path)

    for variant in expected_variants:
        entry = assets.get(variant)
        if not isinstance(entry, Mapping):
            errors.append(f"missing required variant asset {variant!r} for mode {variants_mode!r}")
            continue
        checked_variants.append(variant)

        filename = str(entry.get("filename") or "").strip()
        expected_filename = VARIANT_DMG_NAME[variant]
        if not filename:
            errors.append(f"{variant}: missing filename (expected {expected_filename})")
        else:
            lower_fn = filename.lower()
            for tok in contract["forbidden_filename_tokens"]:
                if tok in lower_fn:
                    errors.append(
                        f"{variant}: channel cross-contamination in filename {filename!r} (contains {tok!r})"
                    )
                    break

        bundle_id = str(entry.get("bundle_id") or "").strip()
        if not bundle_id:
            errors.append(f"{variant}: missing bundle_id")
        else:
            if bundle_id not in contract["allowed_bundle_ids"]:
                errors.append(
                    f"{variant}: channel cross-contamination: bundle_id {bundle_id!r} not in {contract['allowed_bundle_ids']}"
                )
            lower_bid = bundle_id.lower()
            for tok in contract["forbidden_bundle_id_tokens"]:
                if tok in lower_bid:
                    errors.append(
                        f"{variant}: forbidden bundle_id token {tok!r} in {bundle_id!r} for channel {channel!r}"
                    )
                    break

        # Size bounds
        size_bytes = entry.get("size_bytes")
        if not isinstance(size_bytes, int) or size_bytes < min_asset_bytes or size_bytes > max_asset_bytes:
            errors.append(
                f"{variant}: size_bytes {size_bytes!r} outside allowed bounds [{min_asset_bytes}, {max_asset_bytes}]"
            )

        # SHA-256 digest contract (plus optional local file hash verification)
        declared_sha = str(entry.get("sha256") or "").strip().lower().removeprefix("sha256:")
        expected_sha = str(entry.get("expected_sha256") or declared_sha).strip().lower().removeprefix("sha256:")
        declared_sha_ok = _is_sha256_hex(declared_sha)
        if not declared_sha_ok:
            errors.append(f"{variant}: invalid or missing sha256 digest {entry.get('sha256')!r}")
        elif expected_sha and declared_sha != expected_sha:
            errors.append(f"{variant}: sha256 mismatch (got {declared_sha[:12]}, expected {expected_sha[:12]})")

        if variant in local_meta:
            local_path, actual_size = local_meta[variant]
            if actual_size is None:
                errors.append(f"{variant}: local asset path missing or symlink: {local_path}")
            else:
                if isinstance(size_bytes, int) and actual_size != size_bytes:
                    errors.append(f"{variant}: local file size {actual_size} != declared {size_bytes}")
                if declared_sha_ok:
                    actual_sha = computed_hashes[variant]
                    if actual_sha != declared_sha:
                        errors.append(
                            f"{variant}: local file sha256 {actual_sha[:12]} != declared {declared_sha[:12]}"
                        )

        # Mach-O slices contract
        raw_slices = entry.get("macho_slices")
        actual_slices = {str(s).strip() for s in raw_slices} if isinstance(raw_slices, list) else set()
        required_slices = _REQUIRED_ARCH_SETS[variant]
        missing_slices = sorted(required_slices - actual_slices)
        extra_slices = sorted(actual_slices - required_slices)
        if missing_slices:
            errors.append(f"{variant}: missing Mach-O slices {missing_slices} (got {sorted(actual_slices)})")
        if extra_slices:
            errors.append(f"{variant}: unexpected Mach-O slices {extra_slices} for {variant}")

        # Notarization & staple receipt contract
        notarization = entry.get("notarization")
        if not isinstance(notarization, Mapping):
            errors.append(f"{variant}: missing notarization receipt metadata")
        else:
            notary_status = str(notarization.get("status") or "").strip().lower()
            submission_id = str(notarization.get("submission_id") or "").strip()
            stapled = bool(notarization.get("stapled", False))
            syspolicy_ok = bool(notarization.get("syspolicy_ok", True))
            if notary_status != "accepted":
                errors.append(f"{variant}: notarization status is {notary_status!r} (expected 'accepted')")
            if not submission_id:
                errors.append(f"{variant}: missing notarization submission_id")
            if not stapled:
                errors.append(f"{variant}: notarization ticket is not stapled")
            if not syspolicy_ok:
                errors.append(f"{variant}: syspolicy_check did not pass")

    details = {
        "expected_variants": list(expected_variants),
        "checked_variants": checked_variants,
        "source_branch": source_branch,
        "release_notes_bytes": len(release_notes.encode("utf-8")),
    }
    if errors:
        return CheckResult(
            name="asset_completeness_and_channel_safety",
            status="FAIL",
            summary="; ".join(errors),
            fix_command=(
                f"Rebuild or re-stage the missing/invalid {channel} variant(s) via "
                f"gh workflow run release.yml -f variants={variants_mode} and regenerate the signed manifest."
            ),
            details=details,
        )
    return CheckResult(
        name="asset_completeness_and_channel_safety",
        status="PASS",
        summary=(
            f"all {len(expected_variants)} variant(s) ({', '.join(expected_variants)}) passed "
            f"SHA-256, size, Mach-O slice, notarization/staple, release-notes, and {channel!r} channel checks"
        ),
        details=details,
    )


def _parse_iso_utc(raw: str) -> datetime:
    text = raw.strip()
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    dt = datetime.fromisoformat(text)
    if dt.tzinfo is None:
        dt = dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def check_signing_notarization_readiness(
    *,
    readiness: Mapping[str, Any] | None,
    now_utc: datetime,
    min_online_signers: int = DEFAULT_SIGNER_MIN_ONLINE,
    min_cert_headroom_days: int = DEFAULT_CERT_MIN_HEADROOM_DAYS,
) -> CheckResult:
    """Verify trusted signer pool online headroom and non-expired signing/notarization credentials."""
    if not readiness:
        return CheckResult(
            name="signing_notarization_readiness",
            status="WARN",
            summary="no signer/credential readiness snapshot provided; skipped live pool & expiry check",
            fix_command="Pass --readiness-file <readiness.json> to verify signer pool headroom and credential expiry.",
        )

    errors: list[str] = []
    warnings: list[str] = []
    details: dict[str, Any] = {}

    pool = readiness.get("signer_pool")
    if not isinstance(pool, Mapping):
        errors.append("missing signer_pool readiness section")
    else:
        online = int(pool.get("online", 0))
        idle = int(pool.get("idle", 0))
        busy = int(pool.get("busy", 0))
        details["signer_pool"] = {"online": online, "idle": idle, "busy": busy}
        if online < min_online_signers:
            errors.append(
                f"trusted signer pool has {online} online runner(s), below required minimum {min_online_signers}"
            )
        elif idle == 0:
            warnings.append(f"all {online} online trusted signer runner(s) are currently busy (idle=0)")

    creds = readiness.get("credentials")
    if not isinstance(creds, Mapping):
        errors.append("missing credentials readiness section")
    else:
        # Developer ID signing certificate
        cert = creds.get("signing_certificate")
        if not isinstance(cert, Mapping):
            errors.append("missing signing_certificate metadata")
        else:
            if not bool(cert.get("present", False)):
                errors.append("Apple Developer ID signing certificate secret is not configured")
            exp_raw = str(cert.get("expires_at") or "").strip()
            if not exp_raw:
                errors.append("signing_certificate.expires_at is missing")
            else:
                try:
                    exp_dt = _parse_iso_utc(exp_raw)
                    remaining_days = (exp_dt - now_utc).total_seconds() / 86400.0
                    details["signing_cert_days_remaining"] = round(remaining_days, 2)
                    if remaining_days <= 0:
                        errors.append(f"signing certificate expired at {exp_raw}")
                    elif remaining_days < min_cert_headroom_days:
                        warnings.append(
                            f"signing certificate expires in {remaining_days:.1f}d (< {min_cert_headroom_days}d headroom)"
                        )
                except ValueError:
                    errors.append(f"unparseable signing_certificate.expires_at {exp_raw!r}")

        # App Store Connect notarization API key
        notary = creds.get("notary_api_key")
        if not isinstance(notary, Mapping):
            errors.append("missing notary_api_key metadata")
        else:
            required_fields = ("key_id_present", "issuer_id_present", "private_key_present")
            missing = [f for f in required_fields if not bool(notary.get(f, False))]
            if missing:
                errors.append(f"notarization API key contract incomplete: missing {', '.join(missing)}")
            if bool(notary.get("revoked", False)):
                errors.append("notarization API key is marked revoked")
            exp_raw = str(notary.get("expires_at") or "").strip()
            if exp_raw:
                try:
                    exp_dt = _parse_iso_utc(exp_raw)
                    remaining_days = (exp_dt - now_utc).total_seconds() / 86400.0
                    details["notary_key_days_remaining"] = round(remaining_days, 2)
                    if remaining_days <= 0:
                        errors.append(f"notarization API key expired at {exp_raw}")
                    elif remaining_days < min_cert_headroom_days:
                        warnings.append(
                            f"notarization API key expires in {remaining_days:.1f}d (< {min_cert_headroom_days}d headroom)"
                        )
                except ValueError:
                    errors.append(f"unparseable notary_api_key.expires_at {exp_raw!r}")

        # Sparkle EdDSA key + R2 write contract
        sparkle_ok = bool(creds.get("sparkle_key_present", True))
        r2_ok = bool(creds.get("r2_credentials_present", True))
        if not sparkle_ok:
            errors.append("Sparkle EdDSA private key secret is missing")
        if not r2_ok:
            errors.append("R2 feed publication credentials are missing")

    if errors:
        return CheckResult(
            name="signing_notarization_readiness",
            status="FAIL",
            summary="; ".join(errors),
            fix_command=(
                "Restore trusted signer runner capacity or rotate expired signing/notarization "
                "credentials in the release environment before dispatching a Mac build."
            ),
            details=details,
        )
    if warnings:
        return CheckResult(
            name="signing_notarization_readiness",
            status="WARN",
            summary="; ".join(warnings),
            fix_command="Inspect signer queue headroom and schedule certificate/key rotation.",
            details=details,
        )
    return CheckResult(
        name="signing_notarization_readiness",
        status="PASS",
        summary=(
            f"trusted signer pool online ({details['signer_pool']['idle']}/{details['signer_pool']['online']} idle) "
            f"and signing/notarization credentials valid"
        ),
        details=details,
    )


def fetch_url_text(url: str, timeout: float) -> str:
    req = urllib.request.Request(url, headers={"User-Agent": "cmux-release-publish-preflight/1"})
    with urllib.request.urlopen(req, timeout=max(0.5, timeout)) as resp:
        return resp.read().decode("utf-8", errors="replace")


def run_preflight(
    *,
    channel: str,
    variants_mode: str,
    target_tag: str,
    target_version: str,
    target_build: str,
    appcast_xml: str | None = None,
    appcast_url: str | None = None,
    existing_tags: Sequence[str] = (),
    existing_releases: Sequence[Mapping[str, Any]] = (),
    manifest: Mapping[str, Any] | None = None,
    readiness: Mapping[str, Any] | None = None,
    budget_seconds: float = DEFAULT_BUDGET_SECONDS,
    strict_warnings: bool = False,
    min_asset_bytes: int = DEFAULT_MIN_ASSET_BYTES,
    max_asset_bytes: int = DEFAULT_MAX_ASSET_BYTES,
    min_online_signers: int = DEFAULT_SIGNER_MIN_ONLINE,
    min_cert_headroom_days: int = DEFAULT_CERT_MIN_HEADROOM_DAYS,
    clock: Callable[[], float] = time.monotonic,
    now_provider: Callable[[], datetime] = lambda: datetime.now(timezone.utc),
    url_fetcher: Callable[[str, float], str] = fetch_url_text,
) -> PreflightReport:
    """Execute all publish & feed safety checks under a bounded wall-clock budget."""
    started = clock()
    deadline = started + budget_seconds
    checks: list[CheckResult] = []

    resolved_appcast = appcast_xml
    if resolved_appcast is None and appcast_url:
        remaining = deadline - clock()
        if remaining <= 0:
            checks.append(
                CheckResult(
                    name="version_monotonicity",
                    status="FAIL",
                    summary=f"budget exceeded ({budget_seconds:.2f}s) before fetching live appcast {appcast_url}",
                    fix_command="Re-run with a reachable appcast mirror or pass --appcast-file.",
                )
            )
        else:
            try:
                resolved_appcast = url_fetcher(appcast_url, remaining)
            except (urllib.error.URLError, TimeoutError, OSError) as exc:
                checks.append(
                    CheckResult(
                        name="version_monotonicity",
                        status="FAIL",
                        summary=f"failed to fetch live appcast {appcast_url}: {exc}",
                        fix_command="Verify feed reachability or supply --appcast-file for offline verification.",
                    )
                )

    if not any(c.name == "version_monotonicity" for c in checks):
        checks.append(
            check_version_monotonicity(
                channel=channel,
                target_tag=target_tag,
                target_version=target_version,
                target_build=target_build,
                appcast_xml=resolved_appcast,
                existing_tags=existing_tags,
                existing_releases=existing_releases,
            )
        )

    if clock() > deadline:
        checks.append(
            CheckResult(
                name="asset_completeness_and_channel_safety",
                status="FAIL",
                summary=f"budget exceeded ({budget_seconds:.2f}s) before asset verification",
                fix_command="Reduce local asset hashing or pre-compute digests in the manifest.",
            )
        )
    else:
        checks.append(
            check_asset_completeness_and_channel_safety(
                channel=channel,
                variants_mode=variants_mode,
                manifest=manifest,
                min_asset_bytes=min_asset_bytes,
                max_asset_bytes=max_asset_bytes,
            )
        )

    if clock() > deadline:
        checks.append(
            CheckResult(
                name="signing_notarization_readiness",
                status="FAIL",
                summary=f"budget exceeded ({budget_seconds:.2f}s) before readiness check",
                fix_command="Supply a cached --readiness-file snapshot.",
            )
        )
    else:
        checks.append(
            check_signing_notarization_readiness(
                readiness=readiness,
                now_utc=now_provider(),
                min_online_signers=min_online_signers,
                min_cert_headroom_days=min_cert_headroom_days,
            )
        )

    elapsed_s = max(0.0, clock() - started)
    within_budget = elapsed_s <= budget_seconds
    statuses = {c.status for c in checks}
    if "FAIL" in statuses or not within_budget:
        overall = "FAIL"
        exit_code = 2
    elif "WARN" in statuses:
        overall = "WARN"
        exit_code = 3 if strict_warnings else 0
    else:
        overall = "PASS"
        exit_code = 0

    return PreflightReport(
        schema=SCHEMA_VERSION,
        status=overall,
        channel=channel,
        variants_mode=variants_mode,
        target_version=target_version,
        target_build=str(target_build),
        within_budget=within_budget,
        elapsed_ms=int(round(elapsed_s * 1000)),
        budget_ms=int(round(budget_seconds * 1000)),
        checks=checks,
        exit_code=exit_code,
    )


def format_report_lines(report: PreflightReport) -> str:
    lines = [
        f"PUBLISH PREFLIGHT [{report.status}] channel={report.channel} variants={report.variants_mode} "
        f"target={report.target_version} (build {report.target_build}) "
        f"elapsed={report.elapsed_ms}ms/{report.budget_ms}ms"
    ]
    for check in report.checks:
        line = f"  [{check.status}] {check.name}: {check.summary}"
        if check.fix_command:
            line += f" | fix: {check.fix_command}"
        lines.append(line)
    return "\n".join(lines)


def _load_json_file(path: str | None) -> Any:
    if not path:
        return None
    return json.loads(Path(path).read_text(encoding="utf-8"))


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--channel", required=True, choices=sorted(CHANNEL_CONTRACTS))
    p.add_argument("--variants", default="all", choices=sorted(VARIANT_MATRIX))
    p.add_argument("--tag", default="", help="Intended release tag (e.g. v1.2.3)")
    p.add_argument("--version", required=True, help="Candidate CFBundleShortVersionString")
    p.add_argument("--build", required=True, help="Candidate Sparkle CFBundleVersion (positive integer)")
    p.add_argument("--appcast-file", help="Path to live appcast XML snapshot for offline comparison")
    p.add_argument("--appcast-url", help="Live appcast XML URL (fetched within --budget-seconds)")
    p.add_argument("--existing-tags-file", help="JSON list of existing repository tag names")
    p.add_argument("--existing-releases-file", help="JSON list of existing GitHub release objects")
    p.add_argument("--manifest", help="Path to candidate signed-assets manifest JSON")
    p.add_argument("--readiness-file", help="Path to signer pool & credential readiness JSON")
    p.add_argument("--budget-seconds", type=float, default=DEFAULT_BUDGET_SECONDS)
    p.add_argument("--min-asset-bytes", type=int, default=DEFAULT_MIN_ASSET_BYTES)
    p.add_argument("--min-online-signers", type=int, default=DEFAULT_SIGNER_MIN_ONLINE)
    p.add_argument("--min-cert-headroom-days", type=int, default=DEFAULT_CERT_MIN_HEADROOM_DAYS)
    p.add_argument("--strict-warnings", action="store_true", help="Exit 3 on WARN")
    p.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON report")
    p.add_argument("--json-out", help="Also write JSON report to this file")
    return p


def main(argv: Sequence[str] | None = None) -> int:
    args = build_arg_parser().parse_args(argv)
    appcast_xml = Path(args.appcast_file).read_text(encoding="utf-8") if args.appcast_file else None
    existing_tags = _load_json_file(args.existing_tags_file) or []
    existing_releases = _load_json_file(args.existing_releases_file) or []
    manifest = _load_json_file(args.manifest)
    readiness = _load_json_file(args.readiness_file)

    report = run_preflight(
        channel=args.channel,
        variants_mode=args.variants,
        target_tag=args.tag,
        target_version=args.version,
        target_build=args.build,
        appcast_xml=appcast_xml,
        appcast_url=args.appcast_url,
        existing_tags=existing_tags,
        existing_releases=existing_releases,
        manifest=manifest,
        readiness=readiness,
        budget_seconds=args.budget_seconds,
        strict_warnings=args.strict_warnings,
        min_asset_bytes=args.min_asset_bytes,
        min_online_signers=args.min_online_signers,
        min_cert_headroom_days=args.min_cert_headroom_days,
    )
    if args.json_out:
        Path(args.json_out).write_text(json.dumps(report.to_dict(), indent=2, sort_keys=True) + "\n", encoding="utf-8")
    if args.as_json:
        print(json.dumps(report.to_dict(), indent=2, sort_keys=True))
    else:
        print(format_report_lines(report))
    return report.exit_code


if __name__ == "__main__":
    sys.exit(main())
