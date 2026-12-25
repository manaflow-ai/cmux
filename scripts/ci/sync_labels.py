#!/usr/bin/env python3
"""Make the repository's labels match `.github/labels.json`.

Creates labels that are missing and updates color or description drift. It
never deletes: this repository carries a pile of CI plumbing labels that are
not in the manifest and must survive a sync.

    python3 scripts/ci/sync_labels.py --dry-run
    python3 scripts/ci/sync_labels.py            # needs a token with issues:write

Prints one line per label with what it did, so a workflow log shows the diff.
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent))
import job_deadline  # noqa: E402  (the job's end, JOB_END_EPOCH: a wait never runs into the runner's kill)


ROOT = Path(__file__).resolve().parents[2]
MANIFEST = ROOT / ".github" / "labels.json"
API = "https://api.github.com"


# How long one call may wait for the token's rate limit to refill before the
# sync fails. The repository token's hourly budget is shared by every workflow
# and is often spent minutes into the hour, so a refusal says when it refills
# and the sync waits for that instead of leaving main red on a label change
# nobody will push again. One hour plus slack covers a whole window.
RATE_WAIT_MAX_S = 3700
# A dropped connection or a 5xx is sent again after these pauses.
TRANSIENT_PAUSES_S = (5, 20, 60)


def rate_limit_wait_s(code: int, headers: Any, detail: str, now: float) -> float | None:
    """Seconds until a rate-limited call may be sent again, or None if it was not rate limited.

    A 403 is also what a missing permission returns, and that must fail at
    once: only a refusal that says it is a rate limit (a Retry-After header, a
    spent x-ratelimit-remaining, or GitHub's rate limit message) waits.
    """
    if code not in (403, 429):
        return None
    retry_after = headers.get("Retry-After") if headers is not None else None
    remaining = headers.get("x-ratelimit-remaining") if headers is not None else None
    reset = headers.get("x-ratelimit-reset") if headers is not None else None
    limited = code == 429 or retry_after is not None or remaining == "0" or "rate limit" in detail.lower()
    if not limited:
        return None
    if retry_after is not None:
        try:
            return max(1.0, float(retry_after))
        except ValueError:
            pass
    if remaining == "0" and reset is not None:
        try:
            # A few seconds past the reset, so the next send lands in the new window.
            return max(1.0, float(reset) - now + 5)
        except ValueError:
            pass
    # A secondary limit with no header: GitHub asks for at least a minute.
    return 60.0


def send(method: str, url: str, token: str, body: bytes | None) -> Any:
    req = urllib.request.Request(url, data=body, method=method)
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("Authorization", f"Bearer {token}")
    req.add_header("X-GitHub-Api-Version", "2022-11-28")
    if body is not None:
        req.add_header("Content-Type", "application/json")
    with urllib.request.urlopen(req, timeout=30) as response:
        text = response.read().decode()
        return json.loads(text) if text else None


def request(
    method: str,
    url: str,
    token: str,
    payload: dict[str, Any] | None = None,
    *,
    pause: Any = time.sleep,
    clock: Any = time.time,
    fits: Any = job_deadline.fits,
) -> Any:
    body = json.dumps(payload).encode() if payload is not None else None
    waited = 0.0
    transient = 0
    # Bounded: each pass either returns, raises, spends one of the transient
    # pauses, or adds a rate wait to a total capped at RATE_WAIT_MAX_S.
    for _ in range(64):
        try:
            return send(method, url, token, body)
        except urllib.error.HTTPError as error:
            detail = error.read().decode(errors="replace")
            wait = rate_limit_wait_s(error.code, error.headers, detail, clock())
            if wait is not None and waited + wait <= RATE_WAIT_MAX_S:
                # The job's deadline (JOB_END_EPOCH, set by the workflow) decides
                # whether the wait fits; fits() prints the named error when not.
                if not fits(wait, f"{method} {url}", reset_at=clock() + wait):
                    raise SystemExit(
                        f"{method} {url} failed: rate limited ({error.code}) and the {wait:.0f} s refill "
                        "does not fit before this job ends"
                    ) from error
                print(
                    f"{method} {url}: rate limited ({error.code}); waiting {wait:.0f} s for the limit to refill",
                    flush=True,
                )
                pause(wait)
                waited += wait
                continue
            if error.code >= 500 and transient < len(TRANSIENT_PAUSES_S):
                delay = TRANSIENT_PAUSES_S[transient]
                transient += 1
                print(f"{method} {url}: {error.code}; sending again in {delay} s", flush=True)
                pause(delay)
                continue
            raise SystemExit(f"{method} {url} failed: {error.code} {detail}") from error
        except (urllib.error.URLError, TimeoutError, ConnectionError) as error:
            # A dropped POST may have created the label, and sending it again
            # would then fail on 422 "already_exists"; only a read or an update
            # (both idempotent) is sent again.
            if method != "POST" and transient < len(TRANSIENT_PAUSES_S):
                delay = TRANSIENT_PAUSES_S[transient]
                transient += 1
                print(f"{method} {url}: {error}; sending again in {delay} s", flush=True)
                pause(delay)
                continue
            raise SystemExit(f"{method} {url} failed: {error}") from error
    raise SystemExit(f"{method} {url} failed: still refused after {waited:.0f} s of rate-limit waits")


def load_manifest(path: Path) -> list[dict[str, str]]:
    data = json.loads(path.read_text())
    labels = data.get("labels")
    if not isinstance(labels, list) or not labels:
        raise SystemExit(f"{path}: expected a non-empty 'labels' array")
    seen: set[str] = set()
    for entry in labels:
        name = entry.get("name")
        color = entry.get("color", "")
        description = entry.get("description", "")
        if not isinstance(name, str) or not name:
            raise SystemExit(f"{path}: every label needs a non-empty string name")
        if name.casefold() in seen:
            # GitHub treats label names case-insensitively, so `area: cloud`
            # and `Area: Cloud` are the same label: a sync would POST the
            # first and then hit a conflict on the second (or, if the label
            # already exists, apply whichever entry comes last). Keep the
            # manifest spelling for requests; only duplicate detection folds.
            raise SystemExit(f"{path}: duplicate label {name!r} (names are case-insensitive)")
        seen.add(name.casefold())
        if len(color) != 6 or any(character not in "0123456789abcdefABCDEF" for character in color):
            raise SystemExit(f"{path}: {name!r} needs a six-digit hex color, got {color!r}")
        if len(description) > 100:
            raise SystemExit(f"{path}: {name!r} description is {len(description)} chars; GitHub allows 100")
    return labels


def fetch_existing(repo: str, token: str) -> dict[str, dict[str, Any]]:
    """Existing labels, keyed by lowercased name.

    GitHub label names are case-insensitively unique: creating `area: cloud`
    when `Area: Cloud` exists is a 422, not a second label. Keying on the exact
    name would take the create path and fail the sync on the first such label,
    leaving every later label in the manifest unsynced. Lowercased keys find it
    instead, and the update path renames it to the manifest spelling.
    """
    existing: dict[str, dict[str, Any]] = {}
    page = 1
    while True:
        batch = request("GET", f"{API}/repos/{repo}/labels?per_page=100&page={page}", token)
        if not batch:
            break
        for label in batch:
            existing[str(label["name"]).lower()] = label
        if len(batch) < 100:
            break
        page += 1
    return existing


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, default=MANIFEST)
    parser.add_argument("--repo", default=os.environ.get("GH_REPO", "manaflow-ai/cmux"))
    parser.add_argument("--dry-run", action="store_true", help="validate and print the plan only")
    args = parser.parse_args(argv)

    labels = load_manifest(args.manifest)
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    if args.dry_run and not token:
        # Validation still works with no credentials, so a fork's CI can run it.
        print(f"{args.manifest}: {len(labels)} labels valid (no token, so no comparison)")
        return 0
    if not token:
        raise SystemExit("set GH_TOKEN or GITHUB_TOKEN to sync labels")

    existing = fetch_existing(args.repo, token)
    created = updated = unchanged = 0
    for entry in labels:
        name = str(entry["name"])
        color = str(entry["color"]).lower()
        description = str(entry.get("description", ""))
        current = existing.get(name.lower())
        if current is None:
            print(f"create  {name}")
            created += 1
            if not args.dry_run:
                request(
                    "POST",
                    f"{API}/repos/{args.repo}/labels",
                    token,
                    {"name": name, "color": color, "description": description},
                )
            continue
        drift = []
        if str(current.get("name", "")) != name:
            drift.append(f"name {current.get('name')} -> {name}")
        if str(current.get("color", "")).lower() != color:
            drift.append(f"color {current.get('color')} -> {color}")
        if str(current.get("description") or "") != description:
            drift.append("description")
        if not drift:
            unchanged += 1
            continue
        print(f"update  {name}  ({', '.join(drift)})")
        updated += 1
        if not args.dry_run:
            request(
                "PATCH",
                f"{API}/repos/{args.repo}/labels/{urllib.parse.quote(str(current['name']))}",
                token,
                {"new_name": name, "color": color, "description": description},
            )

    verb = "would be" if args.dry_run else "were"
    print(f"{created} created, {updated} updated, {unchanged} already matching ({verb} applied)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
