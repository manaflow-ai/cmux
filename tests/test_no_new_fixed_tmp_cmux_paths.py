#!/usr/bin/env python3
"""A CI script must not name a new fixed /tmp/cmux-* path.

Fleet Macs run jobs as separate GUI accounts that share /tmp. A fixed name one account created
(`/tmp/cmux-last-debug-log-path`, `/tmp/cmux-reload-<tag>.log`) cannot be written by the next account:
"Permission denied" ended scale-fixture steps. Use `$TMPDIR`, `mktemp`, or a name with `$(id -u)`
(scripts/lib/reload-log-path.sh is the model).

This is a ratchet: tests/fixtures/fixed_tmp_cmux_baseline.json holds today's per-file counts. A file may
have fewer, never more, and a file not listed may have none. Fixing one lowers its count; update the
baseline in the same change (run with --write-baseline).
"""
import json, re, subprocess, sys, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BASE = ROOT / "tests/fixtures/fixed_tmp_cmux_baseline.json"
PAT = re.compile(r'(^|[^A-Za-z0-9_/$"{}.-])/tmp/cmux-')
ROOTS = ["scripts", ".github/workflows", ".github/actions"]


def counts():
    files = subprocess.check_output(["git", "-C", str(ROOT), "ls-files", "-z", "--", *ROOTS]).decode().split("\0")
    out = {}
    for f in filter(None, files):
        p = ROOT / f
        if f.endswith((".json", ".tsv", ".md")) or not p.is_file():
            continue
        try:
            text = p.read_text(errors="replace")
        except OSError:
            continue
        n = sum(1 for line in text.splitlines() if PAT.search(line))
        if n:
            out[f] = n
    return dict(sorted(out.items()))


class NoNewFixedTmpPaths(unittest.TestCase):
    def test_ratchet(self):
        base = json.loads(BASE.read_text())
        bad = [f"{f}: {n} fixed /tmp/cmux-* paths (allowed {base.get(f, 0)})"
               for f, n in counts().items() if n > base.get(f, 0)]
        self.assertEqual(bad, [], "fixed /tmp/cmux-* path in a CI script; use $TMPDIR, mktemp or a $(id -u) suffix")


if __name__ == "__main__":
    if "--write-baseline" in sys.argv:
        BASE.write_text(json.dumps(counts(), indent=0) + "\n")
    else:
        unittest.main()
