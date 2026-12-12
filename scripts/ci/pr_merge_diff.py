"""Changed paths from the pull request merge commit."""

from __future__ import annotations

import subprocess


def changed_files(cwd: str | None = None) -> list[str] | None:
    """Every path the merge commit changes against its first parent (the base tip), both sides of a rename;
    None when there is no merge commit or git fails."""
    try:
        parents = subprocess.run(["git", "rev-list", "--parents", "-n", "1", "HEAD"], cwd=cwd, check=True,
                                 capture_output=True, text=True).stdout.split()
        if len(parents) != 3:
            return None
        out = subprocess.run(["git", "diff", "--name-only", "--no-renames", "-z", "HEAD^1", "HEAD"], cwd=cwd,
                             check=True, capture_output=True, text=True).stdout
    except (OSError, subprocess.CalledProcessError):
        return None
    return [p for p in out.split("\0") if p]
