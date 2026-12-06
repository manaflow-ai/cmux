"""Move a tag's saved state aside for a clean start, and keep only the newest `KEEP` moved-aside copies.

The live harnesses (resize, clickthrough, status-indicators, ...) start from an empty state and used to rename the
tag's folder to `<state>.old-<epoch>` and never remove it: air-blue 2026-12-02 held 30+ such copies of ~45 MiB each
under ~/Library/Application Support/cmux-next/tags (1.8 GiB). The bound is here, in the writer: after the rename, every
`<state>.old-*` beyond the newest KEEP (default 2, CMUX_ASIDE_STATE_KEEP) is removed. Only this tag's own siblings
that this module's naming made (`.old-` + digits) are touched; a symlink is unlinked, never followed.
"""
import glob
import os
import re
import shutil
import time

KEEP = max(0, int(os.environ.get("CMUX_ASIDE_STATE_KEEP", "2") or 2))
_SUFFIX = re.compile(r"\.old-(\d+)$")


def prune_aside(state, keep=None):
    keep = KEEP if keep is None else keep
    found = []
    for path in glob.glob(glob.escape(state) + ".old-*"):
        m = _SUFFIX.search(path)
        if m:
            found.append((int(m.group(1)), path))
    found.sort()
    doomed = found[:-keep] if keep else found
    for _, path in doomed:
        if os.path.islink(path):
            os.unlink(path)
        else:
            shutil.rmtree(path, ignore_errors=True)
    return [p for _, p in doomed]


def move_aside(state, keep=None):
    """Rename `state` to `<state>.old-<epoch>`, then prune older copies. Returns the new name."""
    new = f"{state}.old-{int(time.time())}"
    os.rename(state, new)
    prune_aside(state, keep)
    return new
