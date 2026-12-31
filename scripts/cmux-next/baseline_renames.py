"""One rename map for every baseline keyed by path: a file that moved is the same code, so its row follows it.

A push that moves code between paths or crates (2026-11-24: acpmux's TUI split into the acpmux-tui crate) kept every
violation it moved, yet each path-keyed baseline read the moved lines as a new file's debt: the pre-push gate judges
the push against the INSTALLED baselines, which have rows for the old paths only, and check-spawn-owner's CI mode
(`--base-ref`) refused a row its base did not have. Both read this map. A new path takes its old path's row only while
the old path has no row of its own left, and never more than the old row held; the push's own baseline still caps it
(a row it did not carry is not taken).

The map is git's rename detection (`git diff -M`: content identical or nearly so, across folders and crates), plus
MOVED_BASELINE_PATHS: seams git does not report as a rename (a file split into a child module).
"""

from __future__ import annotations

import subprocess

# new path -> old path, for a move git does not see as a rename. A new path inherits only from its named old path.
MOVED_BASELINE_PATHS = {
    # #85428 moved main.rs's run modes (1 spawn: the local owner event loop) into run_modes.rs.
    "cmux-tui/crates/cmux-tui/src/run_modes.rs":
        "cmux-tui/crates/cmux-tui/src/main.rs",
    "cmux-tui/crates/cmux-remote/src/identity/auth_database.rs":
        "cmux-tui/crates/cmux-remote/src/identity.rs",
    "cmux-tui/crates/acpmux/src/hub/permissions/inbound.rs":
        "cmux-tui/crates/acpmux/src/hub/permissions.rs",
    # #63597 split daemon.rs's detached start into daemon/detached_spawn.rs; daemon.rs keeps a row.
    "cmux-tui/crates/acpmux/src/daemon/detached_spawn.rs":
        "cmux-tui/crates/acpmux/src/daemon.rs",
    # #66779 moved bg_run.rs's runner and its process starts into bg_supervisor.rs; bg_run.rs keeps a file.
    "cmux-tui/crates/acpmux/src/bg_supervisor.rs":
        "cmux-tui/crates/acpmux/src/bg_run.rs",
    # huge-split-acpmux-hub moved hosts.rs's permission re-ask (2 spawns) into hosts/permission_reask.rs;
    # hosts.rs keeps a row of 5.
    "cmux-tui/crates/acpmux/src/hub/hosts/permission_reask.rs":
        "cmux-tui/crates/acpmux/src/hub/hosts.rs",
    # huge-split-acpmux-hub moved turns.rs's run_prompt (1 spawn) into turns/run_prompt.rs; turns.rs has none left.
    "cmux-tui/crates/acpmux/src/hub/turns/run_prompt.rs":
        "cmux-tui/crates/acpmux/src/hub/turns.rs",
    # huge-split-hub-carrier moved HubCarrier's dial path (1 spawn) into hub_carrier_dial.rs and its relay
    # serving (1 spawn) into hub_carrier_serving.rs; hub_carrier.rs has none left.
    "cmux-tui/crates/acpmux/src/hub_carrier_dial.rs":
        "cmux-tui/crates/acpmux/src/hub_carrier.rs",
    "cmux-tui/crates/acpmux/src/hub_carrier_serving.rs":
        "cmux-tui/crates/acpmux/src/hub_carrier.rs",
    # huge-split-acpmux-hub moved turns.rs's pdf attachments root into turns/prompt_blocks.rs.
    "cmux-tui/crates/acpmux/src/hub/turns/prompt_blocks.rs":
        "cmux-tui/crates/acpmux/src/hub/turns.rs",
    # #75167 moved server/mod.rs's socket accept loop (1 spawn) into server/unix_serve.rs; mod.rs keeps a row of 6.
    "cmux-tui/crates/acpmux/src/server/unix_serve.rs":
        "cmux-tui/crates/acpmux/src/server/mod.rs",
    # Wave 56B split subsession_worktree.rs into acpmux-placement/src/subsession_worktree/{mod,lifecycle}.rs.
    "cmux-tui/crates/acpmux-placement/src/subsession_worktree/mod.rs":
        "cmux-tui/crates/acpmux/src/subsession_worktree.rs",
    "cmux-tui/crates/acpmux-placement/src/subsession_worktree/lifecycle.rs":
        "cmux-tui/crates/acpmux/src/subsession_worktree.rs",
    "cmux-tui/crates/acpmux-placement/src/placement/registry_queries.rs":
        "cmux-tui/crates/acpmux/src/placement.rs",
    # The process start-time lookup moved from the daemon into the session crate.
    "cmux-tui/crates/acpmux-session/src/proc_start.rs":
        "cmux-tui/crates/acpmux/src/daemon/owner_exit.rs",
}


def diff_args(base: str, head: str | None = None) -> list[str]:
    """The `git diff` arguments that list BASE..HEAD's renames (HEAD None: the work tree's tracked files)."""
    return ["diff", "--no-ext-diff", "--no-color", "-M", "--diff-filter=R", "--name-status", "-z", base,
            *([head] if head else []), "--"]


def parse(output: bytes) -> dict[str, str]:
    """{new path: old path} of `git diff -M --name-status -z` OUTPUT (diff_args), plus MOVED_BASELINE_PATHS."""
    moved = dict(MOVED_BASELINE_PATHS)
    fields = output.decode("utf-8", "surrogateescape").split("\0")
    i = 0
    while i + 2 < len(fields):
        status, old, new = fields[i], fields[i + 1], fields[i + 2]
        if not status.startswith("R"):
            break
        moved[new] = old
        i += 3
    return moved


def renames(repo: str, base: str, head: str | None = None) -> dict[str, str]:
    """{new path: old path} for REPO's BASE..HEAD; a git that cannot answer gives the explicit seams only."""
    result = subprocess.run(["git", "-C", repo, *diff_args(base, head)], capture_output=True)
    return parse(result.stdout) if result.returncode == 0 else dict(MOVED_BASELINE_PATHS)
