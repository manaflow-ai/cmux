#!/usr/bin/env python3
"""Reviewed-exemption markers can only go down: a committed count per marker, and a PR that raises one fails.

Leo, 2026-11-27: "what are minimally rigorous things we can be adding to the app ci situation to be proving
correctness and perf in fast fail open ways/targetted tests per type of situation that things touch based off
relevance."

The perf ratchets (check-main-actor-work.py, check-bridge-on-main.py, the webviews scroll-writer and whole-list
checks, the perf gate) each let a site out with a `// <marker>: <reason>` comment. Their own baselines count only
unmarked hits, so a marker is free: a PR that moves a JSON decode onto the main actor and adds
`// main-actor-ok: small` passes every check. This counts the markers themselves.

scripts/cmux-next/exemption-ratchet-baseline.json holds, per marker, the total and the per-file counts of
origin/feat-cmux-next. A marker whose total is above its baseline fails and names the files that grew; a total
below asks for `--update-baseline` (a note, never a failure, so a fix never waits on this file). A marker moved
between files is net zero and passes. `--update-baseline` only lowers totals; it never raises one.

The count is a `git grep` over tracked source (MARKERS' paths), so it has no noise: it blocks. main-actor-ok has no
comment any more (RFD 0226 piece 3): its count is the rows of scripts/cmux-next/main-actor-exemptions.toml per file,
a row without a ui_type counting the code lines it covers (`lines`, 1 unless it says more).
Override (a reviewed new exemption that cannot move off the hot path): a PR body line
`exemption-raise: <marker> <reason>` (read from --pr-body-file or $PR_BODY) lets that marker grow in this PR;
the run prints the reason so the reviewer sees it.

Usage: scripts/cmux-next/check-exemption-ratchet.py [--root <repo>] [--update-baseline] [--list] [--pr-body-file F]
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys

try:
    from toml_compat import load as load_toml
except ModuleNotFoundError:
    # `python -I script.py` omits the script directory from sys.path.
    sys.path.insert(0, os.path.dirname(os.path.realpath(__file__)))
    from toml_compat import load as load_toml

BASELINE = "scripts/cmux-next/exemption-ratchet-baseline.json"
SOURCE = ["Packages", "webviews/src", "cmux-tui/crates", "cmux-next-ios"]
# Checker fixtures and tests quote markers on purpose.
EXCLUDE = [":(exclude,glob)**/Tests/**", ":(exclude,glob)**/tests/**", ":(exclude,glob)**/test/**",
           ":(exclude,glob)**/__fixtures__/**", ":(exclude,glob)**/*.test.ts", ":(exclude,glob)**/*.test.tsx",
           ":(exclude,glob)**/*.test.mjs", ":(exclude,glob)**/*.spec.ts", ":(exclude,glob)**/*.spec.tsx"]
# marker -> the check whose exemption it is. retry-prompt-ok is not here: its rule keeps real prompts (a paid
# re-send, a sign-in code) by design, so new reviewed sites are expected (check-retry-prompts.py).
MARKERS = {
    "main-actor-ok": "scripts/cmux-next/check-main-actor-work.py",
    "bridge-ok": "scripts/cmux-next/check-bridge-on-main.py",
    "perf-gate-ok": "the perf gate",
    "scroll-writer-ok": "webviews scroll-writer check",
    "whole-list-ok": "webviews/scripts whole-list-rows check",
}
# RFD 0226 piece 3: main-actor-ok exemptions are rows of one owned file, not comments.
ROW_FILES = {"main-actor-ok": "scripts/cmux-next/main-actor-exemptions.toml"}
RAISE = re.compile(r"^\s*exemption-raise:\s*(?P<marker>[a-z-]+)\s+(?P<reason>\S.*)$", re.M)


def rows(root: str, marker: str) -> list[dict]:
    """MARKER's rows in its ROW_FILES file ([] when it has none)."""
    path = os.path.join(root, ROW_FILES[marker])
    if not os.path.exists(path):
        return []
    with open(path, "rb") as handle:
        return load_toml(handle).get("exemption", [])


_MARKER_RE_CACHE: dict[str, re.Pattern[str]] = {}


def _marker_re(marker: str) -> re.Pattern[str]:
    pat = _MARKER_RE_CACHE.get(marker)
    if pat is None:
        # Matches POSIX ERE `(//|#|/\*|\*)[[:space:]]*<marker>:[[:space:]]*[^[:space:]]` on a line.
        pat = _MARKER_RE_CACHE[marker] = re.compile(
            rf"(?://|#|/\*|\*)[ \t\r\f\v]*{re.escape(marker)}:[ \t\r\f\v]*[^ \t\r\f\v]"
        )
    return pat


_EXCLUDE_RE = re.compile(
    r"(?:^|/)(?:Tests|tests|test|__fixtures__)/"
    r"|\.(?:test\.(?:ts|tsx|mjs)|spec\.(?:ts|tsx))$"
)


def _rg_comment_markers(
    root: str, markers: list[str]
) -> tuple[dict[str, dict[str, int]], dict[str, list[str]]] | None:
    """Fast ripgrep fixed-string scan verified against git ls-files; returns None to fall back to git grep."""
    if shutil.which("rg") is None or not os.path.isdir(root):
        return None
    existing_sources = [s for s in SOURCE if os.path.isdir(os.path.join(root, s))]
    if not existing_sources:
        try:
            chk = subprocess.run(
                ["git", "-C", root, "rev-parse", "--git-dir"],
                capture_output=True,
                timeout=30,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None
        if chk.returncode != 0:
            return None
        return {m: {} for m in markers}, {m: [] for m in markers}
    cmd = [
        "rg", "--no-config", "--no-ignore", "--hidden", "--case-sensitive",
        "-n", "--no-heading", "--color=never", "-F",
        "-g", "!Tests/**", "-g", "!**/Tests/**",
        "-g", "!tests/**", "-g", "!**/tests/**",
        "-g", "!test/**", "-g", "!**/test/**",
        "-g", "!__fixtures__/**", "-g", "!**/__fixtures__/**",
        "-g", "!*.test.ts", "-g", "!*.test.tsx", "-g", "!*.test.mjs",
        "-g", "!*.spec.ts", "-g", "!*.spec.tsx",
        "-g", "!node_modules/**", "-g", "!**/node_modules/**",
        "-g", "!.git/**", "-g", "!**/.git/**",
        "-g", "!.build/**", "-g", "!**/.build/**",
        "-g", "!target/**", "-g", "!**/target/**",
    ]
    for m in markers:
        cmd.extend(["-e", f"{m}:"])
    cmd.extend(["--", *existing_sources])
    try:
        res = subprocess.run(cmd, cwd=root, capture_output=True, text=True, errors="replace", timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if res.returncode not in (0, 1):
        return None
    if res.returncode == 1 or not res.stdout:
        try:
            chk = subprocess.run(
                ["git", "-C", root, "rev-parse", "--git-dir"],
                capture_output=True,
                timeout=30,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None
        if chk.returncode != 0:
            return None
        return {m: {} for m in markers}, {m: [] for m in markers}

    parsed: list[tuple[str, int, str]] = []
    matched_paths: set[str] = set()
    for line in res.stdout.splitlines():
        rel, sep, rest = line.partition(":")
        if not sep:
            continue
        if rel.startswith("./"):
            rel = rel[2:]
        if _EXCLUDE_RE.search(rel):
            continue
        lineno_s, sep2, content = rest.partition(":")
        if not sep2 or not lineno_s.isdigit():
            continue
        parsed.append((rel, int(lineno_s), content))
        matched_paths.add(rel)

    if not matched_paths:
        try:
            chk = subprocess.run(
                ["git", "-C", root, "rev-parse", "--git-dir"],
                capture_output=True,
                timeout=30,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None
        if chk.returncode != 0:
            return None
        return {m: {} for m in markers}, {m: [] for m in markers}

    try:
        ls_res = subprocess.run(
            ["git", "-c", "core.quotePath=false", "-C", root, "ls-files", "-z", "--", *sorted(matched_paths)],
            capture_output=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if ls_res.returncode != 0:
        return None
    tracked_set = {p for p in ls_res.stdout.decode("utf-8", errors="surrogateescape").split("\0") if p}

    counts_by: dict[str, dict[str, int]] = {m: {} for m in markers}
    listings_by: dict[str, list[str]] = {m: [] for m in markers}
    compiled = [(m, f"{m}:", _marker_re(m)) for m in markers]
    parsed.sort(key=lambda item: (item[0], item[1]))
    for rel, lineno, content in parsed:
        if rel not in tracked_set:
            continue
        formatted = f"{rel}:{lineno}:{content}"
        for m, needle, pat in compiled:
            if needle in content and pat.search(content):
                per_file = counts_by[m]
                per_file[rel] = per_file.get(rel, 0) + 1
                listings_by[m].append(formatted)
    return {m: dict(sorted(per_file.items())) for m, per_file in counts_by.items()}, listings_by


def _grep_comment_markers(
    root: str, markers: list[str], *, strict: bool = True
) -> tuple[dict[str, dict[str, int]], dict[str, list[str]]]:
    """One fixed-string pass for all comment markers, filtered by the exact comment regex."""
    counts_by: dict[str, dict[str, int]] = {m: {} for m in markers}
    listings_by: dict[str, list[str]] = {m: [] for m in markers}
    if not markers:
        return counts_by, listings_by
    rg_hit = _rg_comment_markers(root, markers)
    if rg_hit is not None:
        return rg_hit
    cmd = ["git", "-c", "core.quotePath=false", "-C", root, "grep", "-nF"]
    for m in markers:
        cmd.extend(["-e", f"{m}:"])
    cmd.extend(["--", *SOURCE, *EXCLUDE])
    out = subprocess.run(cmd, capture_output=True, text=True, timeout=30)
    if out.returncode not in (0, 1):
        if strict:
            raise SystemExit(f"check-exemption-ratchet: git grep failed: {out.stderr.strip()}")
        return counts_by, listings_by
    compiled = [(m, f"{m}:", _marker_re(m)) for m in markers]
    for line in out.stdout.splitlines():
        path, sep, rest = line.partition(":")
        if not sep:
            continue
        _, sep2, content = rest.partition(":")
        if not sep2:
            continue
        for m, needle, pat in compiled:
            if needle in content and pat.search(content):
                per_file = counts_by[m]
                per_file[path] = per_file.get(path, 0) + 1
                listings_by[m].append(line)
    return {m: dict(sorted(per_file.items())) for m, per_file in counts_by.items()}, listings_by


def counts(root: str, marker: str) -> dict[str, int]:
    """{file: number of `// MARKER: <reason>` comments} over tracked source, or of MARKER's rows."""
    if marker in ROW_FILES:
        result: dict[str, int] = {}
        # A typed row (ui_type, Lawrence's rule) was never counted here: `main-actor-ok(NSView):` did not match.
        for row in rows(root, marker):
            if row.get("ui_type"):
                continue
            result[row["file"]] = result.get(row["file"], 0) + int(row.get("lines", 1))
        return dict(sorted(result.items()))
    return _grep_comment_markers(root, [marker], strict=True)[0][marker]


def listing(root: str, marker: str) -> list[str]:
    if marker in ROW_FILES:
        return [f"{row['file']}: {row['site']}" for row in rows(root, marker)]
    return _grep_comment_markers(root, [marker], strict=False)[1][marker]


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--root", default=None)
    parser.add_argument("--update-baseline", action="store_true", help="lower the totals that fell (never raises)")
    parser.add_argument("--list", action="store_true", help="print every marker site")
    parser.add_argument("--pr-body-file", default=None)
    parser.add_argument("--base-ref", default=None,
                        help="a ref whose committed baseline this one may not exceed (default origin/$GITHUB_BASE_REF,"
                             " else origin/feat-cmux-next); unreadable: warn and skip")
    args = parser.parse_args()
    root = args.root or subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True,
                                       check=True, timeout=30).stdout.strip()
    baseline_path = os.path.join(root, BASELINE)
    baseline: dict = {}
    if os.path.exists(baseline_path):
        with open(baseline_path, encoding="utf-8") as handle:
            baseline = json.load(handle)
    body = os.environ.get("PR_BODY", "")
    if args.pr_body_file and os.path.exists(args.pr_body_file):
        with open(args.pr_body_file, encoding="utf-8") as handle:
            body = handle.read()
    raises = {m.group("marker"): m.group("reason").strip() for m in RAISE.finditer(body)}

    comment_markers = [m for m in MARKERS if m not in ROW_FILES]
    base_ref = args.base_ref or f"origin/{os.environ.get('GITHUB_BASE_REF') or 'feat-cmux-next'}"
    shown: subprocess.CompletedProcess[str] | None = None
    if not args.update_baseline:
        with concurrent.futures.ThreadPoolExecutor(max_workers=2) as tp:
            f_grep = tp.submit(_grep_comment_markers, root, comment_markers, strict=True)
            f_show = tp.submit(
                subprocess.run,
                ["git", "-C", root, "show", f"{base_ref}:{BASELINE}"],
                capture_output=True,
                text=True,
                timeout=30,
            )
            grepped_counts, grepped_listings = f_grep.result()
            shown = f_show.result()
    else:
        grepped_counts, grepped_listings = _grep_comment_markers(root, comment_markers, strict=True)
    now = {
        marker: (counts(root, marker) if marker in ROW_FILES else grepped_counts[marker])
        for marker in MARKERS
    }
    if args.update_baseline:
        written = {}
        for marker, files in now.items():
            total = sum(files.values())
            old = baseline.get(marker)
            if old is not None and total > old["total"]:
                print(f"check-exemption-ratchet: {marker}: {total} above the baseline {old['total']}; not raised "
                      f"(a raise is a PR body `exemption-raise: {marker} <reason>`, then edit the file by hand)")
                written[marker] = old
                continue
            written[marker] = {"check": MARKERS[marker], "total": total, "files": files}
        os.makedirs(os.path.dirname(baseline_path), exist_ok=True)
        with open(baseline_path, "w", encoding="utf-8") as handle:
            json.dump(written, handle, indent=1, sort_keys=True)
            handle.write("\n")
        print("check-exemption-ratchet: baseline written: "
              + ", ".join(f"{m} {w['total']}" for m, w in sorted(written.items())))
        return 0

    def marker_listing(marker: str) -> list[str]:
        return listing(root, marker) if marker in ROW_FILES else grepped_listings[marker]

    if args.list:
        for marker in MARKERS:
            for line in marker_listing(marker):
                print(f"{marker}: {line}")

    failures, lowered = 0, []
    # A hand-raised baseline row is a raise too: the committed totals may not exceed the base branch's.
    if shown is None:
        shown = subprocess.run(
            ["git", "-C", root, "show", f"{base_ref}:{BASELINE}"],
            capture_output=True,
            text=True,
            timeout=30,
        )
    if shown.returncode != 0:
        print(f"check-exemption-ratchet: warn: no baseline at {base_ref}; the committed one is not compared to it")
    else:
        base = json.loads(shown.stdout)
        for marker, entry in baseline.items():
            was = base.get(marker, {}).get("total")
            if was is not None and entry["total"] > was:
                if marker in raises:
                    print(f"check-exemption-ratchet: {marker}: baseline raised {was} -> {entry['total']}, allowed by "
                          f"the PR body: exemption-raise: {marker} {raises[marker]}")
                    continue
                failures += 1
                print(f"exemption-ratchet violation: {BASELINE}: {marker} raised {was} -> {entry['total']} "
                      f"over {base_ref}'s")
    for marker, files in now.items():
        total = sum(files.values())
        entry = baseline.get(marker)
        if entry is None:
            print(f"check-exemption-ratchet: warn: {marker} has no baseline row; run --update-baseline")
            continue
        if total > entry["total"]:
            grew = [(f, n, entry["files"].get(f, 0)) for f, n in files.items() if n > entry["files"].get(f, 0)]
            if marker in raises:
                print(f"check-exemption-ratchet: {marker}: {total} above the baseline {entry['total']}, allowed by "
                      f"the PR body: exemption-raise: {marker} {raises[marker]}")
                continue
            failures += 1
            print(f"exemption-ratchet violation: {marker} ({entry['check']}): {total} marker(s), baseline "
                  f"{entry['total']}")
            lines_for_marker = marker_listing(marker)
            for f, n, was in grew:
                print(f"    {f}: {was} -> {n}")
                prefix = f + ":"
                for line in lines_for_marker:
                    if line.startswith(prefix):
                        print(f"        {line}")
        elif total < entry["total"]:
            lowered.append(f"{marker} {entry['total']} -> {total}")
    if failures:
        print(f"check-exemption-ratchet: {failures} marker total(s) went up. Reviewed exemptions only go down: fix "
              "the hit the marker hides (move the work off the main actor, cache the Rust answer, batch the rows) "
              "instead of marking it. Moving a marker between files is fine. A reviewed raise: add the PR body line "
              "`exemption-raise: <marker> <reason>`.")
        return 1
    totals = ", ".join(f"{m} {sum(f.values())}" for m, f in now.items())
    if lowered:
        print(f"check-exemption-ratchet: ok ({totals}); fell: {'; '.join(lowered)}: run "
              "scripts/cmux-next/check-exemption-ratchet.py --update-baseline and commit it.")
        return 0
    print(f"check-exemption-ratchet: ok ({totals})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
