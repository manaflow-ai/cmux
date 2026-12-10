#!/usr/bin/env python3
"""Repository fetches never recurse into submodules.

`git fetch REMOTE SHA` runs with git's default `fetch.recurseSubmodules=on-demand`. Even a fetch of one named commit
then fetches, inside each submodule, every pin in the history it brings in. One ghostty pin that was later force-pushed
away (`fatal: remote error: upload-pack: not our ref 51cad05...`, `Errors during submodule fetch: ghostty`) then fails
the whole fetch. cmux#60058's launch-ready measurement died that way after 17 hours in the queue, and the split-plan
advisory (cmux#48862) did too. Each script and workflow here fetches commits to read history or to check out its own
tree; `git submodule update` fetches what a checkout needs. So every shell `git fetch` in scripts/ and in
.github/workflows passes `--no-recurse-submodules` (or `--recurse-submodules=no`). A fetch that really wants
submodule commits goes in ALLOWED with the reason.

Programs that build git's argv as a list (Python and Rust: `git("fetch", ...)`, `["fetch", ...]`) hold to the same rule
through a ratchet. In a blobless (`--filter=blob:none`) clone, on-demand recursion also parses every ref tip the clone
had before the fetch; a tip whose commit is absent is fetched lazily, one tip per round trip, with no negotiation, so
each brings that commit's whole history of commits and trees (about 665k objects, 150 MB here). Two such fetches in a
Mac's main cmux checkout (one from ios_verify.py's PR fetch, one from the dev launcher's base fetch) ran 3.5 h and
left 533 duplicate history packs, 81 GiB, with the disk at 11 GiB free. PROGRAM_FETCH_BASELINE counts the argv
fetches per file that still lack the flag; a file may only go down. A new one fails: add `--no-recurse-submodules`.

Usage: python3 tests/test_fetch_no_recurse_submodules.py
"""
from __future__ import annotations

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FETCH = re.compile(r"""\bgit(?:\s+-C\s+(?:"[^"]*"|'[^']*'|\S+)|\s+-c\s+\S+)*\s+fetch(?=[\s\\]|$)""")
MESSAGE = re.compile(r"\b(echo|printf|die|log|warn|note)\b")
# "path:text" fragments of fetches that need submodule commits, each with its reason.
ALLOWED: dict[str, str] = {
    # The language-boundaries check guards itself: a change to it needs Leo's leo-approved-port label.
    ".github/workflows/language-boundaries.yml:git fetch --no-tags --filter=blob:none":
        "a self-guarded check; its own PR",
}

ARGV_FETCH = re.compile(r"""["']fetch["']\s*[,\]]""")
# Argv fetches without --no-recurse-submodules, per file, as of this ratchet; lower a count when you fix one.
PROGRAM_FETCH_BASELINE: dict[str, int] = {
    "cmux-tui/crates/acpmux/src/auto_session/import/folder.rs": 3,
    "cmux-tui/crates/acpmux/src/auto_session/import/mirror.rs": 1,
    "cmux-tui/crates/acpmux/src/collate.rs": 1,
    "cmux-tui/crates/acpmux/src/placement/fork_merge.rs": 1,
    "cmux-tui/crates/cmux-git-cache/src/mirror.rs": 1,
    "cmux-tui/crates/cmux-tui/src/cli/ext/remix.rs": 1,
    "cmux-tui/crates/cmux-tui/src/cli/ext/source.rs": 1,
    "cmux-tui/crates/cmux-tui/src/link/seed_cli/fetch.rs": 1,
    "cmux-tui/crates/cmux-worktree-care/src/restore.rs": 1,
    "scripts/check-test-determinism.py": 1,
    "scripts/ci/affected_tests_replay.py": 2,
    "scripts/ci/app_build_bisect.py": 1,
    "scripts/ci/base_red_excuse.py": 1,
    "scripts/ci/ci_receipt.py": 1,
    "scripts/ci/cmux_machine_channel_head_built.py": 1,
    "scripts/ci/cmux_machine_channel_pr_head.py": 1,
    "scripts/ci/cmux_next_base_merge_carry.py": 1,
    "scripts/ci/cmux_next_route.py": 1,
    "scripts/ci/cmux_tui_channel_keeper.py": 1,
    "scripts/ci/cmux_tui_manifest_sweep.py": 1,
    "scripts/ci/compile_preflight.py": 2,
    "scripts/ci/dev_landing_place.py": 1,
    "scripts/ci/fast_tier_current_base.py": 1,
    "scripts/ci/head_tier.py": 2,
    "scripts/ci/ios_internal_builder.py": 2,
    "scripts/ci/ios_internal_notes.py": 1,
    "scripts/ci/ios_internal_yolo.py": 1,
    "scripts/ci/merge_main.py": 1,
    "scripts/ci/merged_before_compile.py": 1,
    "scripts/ci/next_batch.py": 1,
    "scripts/ci/nightly_ghostty_helper_reuse.py": 1,
    "scripts/ci/nightly_next_train.py": 4,
    "scripts/ci/nightly_next_train_drive.py": 1,
    "scripts/ci/nightly_publish_guard.py": 1,
    "scripts/ci/post_merge_batch.py": 1,
    "scripts/ci/pr_media_privacy.py": 1,
    "scripts/ci/pr_red_checks_comment.py": 1,
    "scripts/ci/protocol_skew_check.py": 1,
    "scripts/ci/prune_pr_media.py": 2,
    "scripts/ci/revert_pr.py": 1,
    "scripts/ci/submodule_forward_only.py": 2,
    "scripts/ci/swiftpm_prefetch_binary_artifacts.py": 1,
    "scripts/ci/warm-verdict-worker.py": 1,
    "scripts/ci/warm_distance.py": 2,
    "scripts/ci/web_test_verdict.py": 1,
    "scripts/cmux-next/austins-day/packs.py": 1,
    "scripts/cmux-next/base_autofix_pushed_exports.py": 1,
    "scripts/cmux-next/daemon-swap-check.py": 1,
    "scripts/cmux-next/ffi_caller_ratchet.py": 1,
    "scripts/cmux-next/fresh-merge.py": 1,
    "scripts/cmux-next/hot-verify.py": 2,
    "scripts/cmux-next/idle-cpu-run.py": 1,
    "scripts/cmux-next/media/whats-new-clips.py": 1,
    "scripts/cmux-next/notices/ghosttykit_repin.py": 1,
    "scripts/cmux-next/notices/vt_link_graph.py": 1,
    "scripts/cmux-next/perf-cron-arch-report.py": 1,
    "scripts/cmux-next/perf-cron.py": 1,
    "scripts/cmux-next/push_range.py": 1,
    "scripts/cmux-next/swift-logic-pr-status.py": 3,
    "scripts/cmux-next/ui-preview-worker.py": 3,
    "scripts/github_git_gate.py": 1,
    "scripts/measure/collate-agents.py": 1,
    "scripts/measure/screen-stream-eval/rate-sweep.py": 1,
    "scripts/measure/screen-stream-eval/rd-netem-linux.py": 1,
    "scripts/pr-media.py": 1,
    "scripts/static-analysis/ratchet.py": 1,
    "scripts/web_lint_prepush.py": 1,
}


def program_files() -> list[str]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "scripts", "cmux-tui/crates"],
                         capture_output=True, text=True, check=True).stdout.split()
    return [name for name in out if name.endswith((".py", ".rs")) and "/tests/" not in name
            and not Path(name).name.startswith("test_") and not name.endswith("tests.rs")]


def program_fetch_counts() -> dict[str, int]:
    """Argv-built git fetches (the flag may sit on the next lines of the same call) without the flag, per file."""
    counts: dict[str, int] = {}
    for name in program_files():
        path = ROOT / name
        if not path.is_file():
            continue
        lines = path.read_text(errors="ignore").splitlines()
        for number, line in enumerate(lines):
            if not ARGV_FETCH.search(line) or "git" not in line.lower():
                continue
            if line.lstrip().startswith(("#", "//")):
                continue
            if "recurse-submodules" in " ".join(lines[number:number + 4]):
                continue
            counts[name] = counts.get(name, 0) + 1
    return counts


def program_offenders() -> list[str]:
    bad = []
    counts = program_fetch_counts()
    for name, count in sorted(counts.items()):
        known = PROGRAM_FETCH_BASELINE.get(name, 0)
        if count > known:
            bad.append(f"{name}: {count} argv git fetch(es) without --no-recurse-submodules (baseline {known})")
    for name, known in sorted(PROGRAM_FETCH_BASELINE.items()):
        if counts.get(name, 0) < known:
            bad.append(f"{name}: now {counts.get(name, 0)}, lower PROGRAM_FETCH_BASELINE from {known}")
    return bad


def shell_files() -> list[Path]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "scripts", ".github/workflows"],
                         capture_output=True, text=True, check=True).stdout.split()
    files = []
    for name in out:
        path = ROOT / name
        if not path.is_file():
            continue
        if name.endswith((".sh", ".bash", ".yml", ".yaml")):
            files.append(path)
        elif "." not in path.name:
            first = path.read_bytes()[:200].split(b"\n")[0]
            if first.startswith(b"#!") and b"sh" in first:
                files.append(path)
    return files


def offenders() -> list[str]:
    bad = []
    for path in shell_files():
        try:
            lines = path.read_text().splitlines()
        except UnicodeDecodeError:
            continue
        rel = path.relative_to(ROOT).as_posix()
        for number, line in enumerate(lines, 1):
            text = line.lstrip()
            if text.startswith(("#", "- name:", "name:", "description:")) or "recurse-submodules" in line:
                continue
            match = FETCH.search(line)
            if not match:
                continue
            comment = line.find(" #")
            if comment != -1 and comment < match.start():
                continue
            if MESSAGE.search(line[:match.start()]):
                continue
            if any(rel == key.split(":", 1)[0] and key.split(":", 1)[1] in line for key in ALLOWED):
                continue
            bad.append(f"{rel}:{number}: {text[:160]}")
    return bad


def main() -> int:
    bad = offenders() + program_offenders()
    if bad:
        print(f"{len(bad)} git fetch(es) recurse into submodules; pass --no-recurse-submodules "
              "(tests/test_fetch_no_recurse_submodules.py says why):", file=sys.stderr)
        print("\n".join(bad), file=sys.stderr)
        return 1
    print("every scripts/ and workflow git fetch passes --no-recurse-submodules")
    return 0


if __name__ == "__main__":
    sys.exit(main())
