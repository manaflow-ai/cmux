#!/usr/bin/env python3
"""Fails when the Chromium cmux-next ships is too old.

Reads the pinned Chromium version from scripts/cmux-next/cef-manifest.json and
the latest Chrome stable version for macOS (Google's version history API, or
--stable for tests and offline runs). The pin may be at most one stable
milestone behind: Chrome stable 157 accepts Chromium 156 or newer. Chrome's
security fixes ship in stable first; a pin two milestones behind lacks them
(the pwn.ai GPU sandbox escape, CVE-2026-106378, was fixed in 155 while cmux
shipped 154).

A pin may also carry backported fixes ("backports": ["CVE-..."]) in the
manifest; they are printed, never counted as currency.

Exit 0: current enough. Exit 1: too old. Exit 2: the check could not run.
"""
import argparse
import datetime as dt
import json
import pathlib
import re
import sys
import urllib.request

API = "https://versionhistory.googleapis.com/v1/chrome/platforms/mac/channels/stable/versions?pageSize=20"
CEF_MAJOR_RE = re.compile(r"^cef-(\d+)\.")
# Chromium silently disables Certificate Transparency enforcement once its
# compiled-in CT log list ages past 10 weeks (70 days) without a Component
# Updater refresh (CMUX-2529 / Chrome Root Program policy).
MAX_CT_LOG_LIST_AGE_DAYS = 70
# Chrome 2027 Merkle Tree Certificates (IETF PLANTS) milestone tracking horizon.
MTC_TRACKING_MILESTONE = 159


def parse_iso_date(value: str) -> dt.date:
    if not isinstance(value, str) or not value.strip():
        raise ValueError(f"not an ISO-8601 date: {value!r}")
    text = value.strip()
    if text[-1:] in ("Z", "z"):
        text = text[:-1] + "+00:00"
    try:
        if any(sep in text for sep in ("T", "t", " ")):
            parsed = dt.datetime.fromisoformat(text)
            if parsed.tzinfo is not None:
                parsed = parsed.astimezone(dt.timezone.utc)
            return parsed.date()
        return dt.date.fromisoformat(text)
    except ValueError as exc:
        raise ValueError(f"not an ISO-8601 date: {value!r}") from exc


def parse_version(version: str) -> tuple[int, int, int, int]:
    if not isinstance(version, str):
        raise ValueError(f"not a Chromium version: {version!r}")
    parts = version.strip().split(".")
    if len(parts) != 4 or not all(p.isascii() and p.isdigit() for p in parts):
        raise ValueError(f"not a Chromium version: {version!r}")
    return tuple(int(p) for p in parts)  # type: ignore[return-value]


def parse_cef_major(version: str) -> int | None:
    if not isinstance(version, str):
        return None
    match = CEF_MAJOR_RE.match(version.strip())
    return int(match.group(1)) if match else None


def major(version: str) -> int:
    return parse_version(version)[0]


def latest_stable(timeout: float) -> str:
    with urllib.request.urlopen(API, timeout=timeout) as response:
        data = json.load(response)
    versions = [v["version"] for v in data.get("versions", []) if "version" in v]
    if not versions:
        raise ValueError("the stable channel lists no versions")
    return max(versions, key=parse_version)


def main() -> int:
    root = pathlib.Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--manifest", default=str(root / "cef-manifest.json"))
    parser.add_argument("--stable", help="latest Chrome stable version (default: ask Google's API)")
    parser.add_argument("--allowed-behind", type=int, default=1)
    parser.add_argument(
        "--fail-on-patch-lag",
        action="store_true",
        help="fail whenever the pinned Chromium is older than latest Chrome stable (major or patch)",
    )
    parser.add_argument(
        "--max-ct-age-days",
        type=int,
        default=MAX_CT_LOG_LIST_AGE_DAYS,
        help="fail when manifest built_at / ct_log_list_timestamp is at least this many days old (default: 70)",
    )
    parser.add_argument(
        "--built-at",
        help="override manifest built_at / ct_log_list_timestamp ISO-8601 date (YYYY-MM-DD or RFC 3339)",
    )
    parser.add_argument(
        "--today",
        help="override today's UTC date (YYYY-MM-DD) for deterministic CT freshness checks",
    )
    parser.add_argument(
        "--require-ct-timestamp",
        action="store_true",
        help="fail if manifest built_at / ct_log_list_timestamp is missing on arm64 or x86_64",
    )
    parser.add_argument("--timeout", type=float, default=20)
    args = parser.parse_args()

    try:
        if args.max_ct_age_days <= 0:
            raise ValueError(f"--max-ct-age-days must be positive, got {args.max_ct_age_days}")
        manifest = json.loads(pathlib.Path(args.manifest).read_text())
        if not isinstance(manifest, dict):
            raise ValueError("manifest is not a JSON object")
        pinned = manifest["chromium"]
        stable = args.stable if args.stable is not None else latest_stable(args.timeout)
        pin_v = parse_version(pinned)
        top_v = parse_version(stable)
        behind = top_v[0] - pin_v[0]
        patch_behind = behind == 0 and pin_v < top_v
        x86 = manifest.get("x86_64")
        if x86 is not None and not isinstance(x86, dict):
            raise ValueError("manifest x86_64 entry is not a JSON object")
        x86_pinned = None
        x86_v = None
        x86_major = None
        if x86 is not None:
            if "chromium" in x86 and x86["chromium"] is not None:
                x86_pinned = x86["chromium"]
                x86_v = parse_version(x86_pinned)
                x86_major = x86_v[0]
            elif x86.get("version"):
                x86_major = parse_cef_major(x86["version"])
        today = parse_iso_date(args.today) if args.today is not None else dt.datetime.now(dt.timezone.utc).date()

        def pick_ct_timestamp(obj: dict, override: str | None = None) -> dt.date | None:
            if override is not None:
                return parse_iso_date(override)
            for key in ("ct_log_list_timestamp", "built_at"):
                if key in obj and obj[key] is not None:
                    return parse_iso_date(obj[key])
            return None

        built_at = pick_ct_timestamp(manifest, args.built_at)
        x86_built_at = pick_ct_timestamp(x86) if x86 is not None else None
    except Exception as error:  # noqa: BLE001 - report any input failure the same way
        print(f"check-chromium-currency: cannot check: {error}", file=sys.stderr)
        return 2

    backports = manifest.get("backports") or []
    patch_note = f" (patch behind on M{pin_v[0]}: {pinned} < {stable})" if patch_behind else ""
    print(
        f"pinned Chromium {pinned} ({manifest.get('version', '?')}), Chrome stable {stable}: "
        f"{max(behind, 0)} milestone(s) behind{patch_note}"
    )
    if backports:
        print("backported fixes: " + ", ".join(backports))
    effective_mtc_major = min(pin_v[0], x86_major) if x86_major is not None else pin_v[0]
    mtc_state = (
        f"on-track (M{effective_mtc_major} >= M{MTC_TRACKING_MILESTONE})"
        if effective_mtc_major >= MTC_TRACKING_MILESTONE
        else f"behind MTC tracking floor M{MTC_TRACKING_MILESTONE} (at M{effective_mtc_major})"
    )
    print(f"2027 Merkle Tree Certificates (MTC) readiness: {mtc_state}")

    failures: list[str] = []
    if built_at is None:
        if args.require_ct_timestamp or x86_built_at is not None:
            failures.append(
                "arm64 manifest lacks built_at / ct_log_list_timestamp required to enforce the "
                f"{args.max_ct_age_days}-day Chromium CT log list expiry cliff (CMUX-2529)."
            )
    else:
        ct_age_days = (today - built_at).days
        print(f"arm64 CT log list age: {ct_age_days} day(s) (built_at={built_at.isoformat()}, limit={args.max_ct_age_days}d)")
        if ct_age_days < -1:
            failures.append(
                f"arm64 CEF CT timestamp {built_at.isoformat()} is in the future relative to {today.isoformat()} (CMUX-2529)."
            )
        elif ct_age_days >= args.max_ct_age_days:
            failures.append(
                f"arm64 CEF build date {built_at.isoformat()} is {ct_age_days} days old "
                f"(>= {args.max_ct_age_days}d Chromium CT log list expiry cliff; CMUX-2529). "
                "Roll CEF or refresh CT log list."
            )
    if x86 is not None:
        if x86_built_at is None:
            if args.require_ct_timestamp or (built_at is not None and args.built_at is None):
                failures.append(
                    "x86_64 manifest lacks built_at / ct_log_list_timestamp required to enforce the "
                    f"{args.max_ct_age_days}-day Chromium CT log list expiry cliff (CMUX-2529)."
                )
        else:
            x86_ct_age = (today - x86_built_at).days
            print(f"x86_64 CT log list age: {x86_ct_age} day(s) (built_at={x86_built_at.isoformat()}, limit={args.max_ct_age_days}d)")
            if x86_ct_age < -1:
                failures.append(
                    f"x86_64 CEF CT timestamp {x86_built_at.isoformat()} is in the future relative to {today.isoformat()} (CMUX-2529)."
                )
            elif x86_ct_age >= args.max_ct_age_days:
                failures.append(
                    f"x86_64 CEF build date {x86_built_at.isoformat()} is {x86_ct_age} days old "
                    f"(>= {args.max_ct_age_days}d Chromium CT log list expiry cliff; CMUX-2529)."
                )
    if behind > args.allowed_behind:
        failures.append(
            f"Chromium {pinned} is {behind} milestones behind stable {stable} "
            f"(at most {args.allowed_behind} allowed). Move the CEF fork to a newer Chromium branch."
        )
    elif args.fail_on_patch_lag and pin_v < top_v:
        failures.append(
            f"Chromium {pinned} is behind stable {stable}. "
            "Roll the CEF fork to pick up the latest security fixes."
        )

    if x86 is not None:
        x86_version = x86.get("version")
        if x86_version and manifest.get("version") and x86_version != manifest.get("version"):
            print(f"x86_64 pin {x86_version} differs from arm64 pin {manifest.get('version')}")
        if x86_pinned is not None and x86_v is not None:
            x86_behind = top_v[0] - x86_v[0]
            x86_patch_behind = x86_behind == 0 and x86_v < top_v
            x86_patch_note = (
                f" (patch behind on M{x86_v[0]}: {x86_pinned} < {stable})" if x86_patch_behind else ""
            )
            print(
                f"x86_64 Chromium {x86_pinned} ({x86_version or '?'}), Chrome stable {stable}: "
                f"{max(x86_behind, 0)} milestone(s) behind{x86_patch_note}"
            )
            if x86_behind > args.allowed_behind:
                failures.append(
                    f"x86_64 Chromium {x86_pinned} is {x86_behind} milestones behind stable {stable} "
                    f"(at most {args.allowed_behind} allowed)."
                )
            elif args.fail_on_patch_lag and x86_v < top_v:
                failures.append(
                    f"x86_64 Chromium {x86_pinned} is behind stable {stable}."
                )
        elif x86_major is not None:
            x86_behind = top_v[0] - x86_major
            print(
                f"x86_64 CEF major M{x86_major} ({x86_version}), Chrome stable {stable}: "
                f"{max(x86_behind, 0)} milestone(s) behind"
            )
            if x86_behind > args.allowed_behind:
                failures.append(
                    f"x86_64 pin {x86_version} (M{x86_major}) is {x86_behind} milestones behind "
                    f"stable {stable} (at most {args.allowed_behind} allowed)."
                )
            elif args.fail_on_patch_lag and x86_behind > 0:
                failures.append(
                    f"x86_64 pin {x86_version} (M{x86_major}) is behind stable {stable}."
                )

    if failures:
        for msg in failures:
            print(f"FAIL: {msg}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
