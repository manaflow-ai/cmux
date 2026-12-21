#!/usr/bin/env python3
"""A Mac job's `set -u` script expands an empty array only through the `${x[@]+"${x[@]}"}` guard.

macOS /bin/bash is 3.2, and Bash before 4.4 calls `"${x[@]}"` of an empty array an unbound variable under
`set -u`. A Mac runner's `bash` can be /bin/bash (cmux34-glaeda-20) or Homebrew's (glaeda-7), so the same step
passes on one runner and dies on the next. Chat move Nightly readback died that way on base for 6 h (run
46202356003: `line 27: args[@]: unbound variable`, a push run with no build input), after #65185 had fixed the
same line only in the Cloud MVP twin. This scans every workflow so the next copy is caught here, not on base.

Scope: jobs whose runs-on names a Mac, steps without a Homebrew shell, scripts that turn on nounset and start an
array empty (`x=()`). Comment lines are skipped.
"""

import re
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

NOUNSET = re.compile(r"^\s*set\s+-[a-zA-Z]*u", re.M)
EMPTY_ARRAY = re.compile(r"(?<![\w$])([A-Za-z_]\w*)=\(\s*\)")


def unguarded(run: str) -> list[str]:
    if not NOUNSET.search(run):
        return []
    body = "\n".join("" if line.lstrip().startswith("#") else line for line in run.split("\n"))
    hits = []
    for name in sorted(set(EMPTY_ARRAY.findall(body))):
        for m in re.finditer(r'(?<!\[@\]\+)"\$\{%s\[@\]\}"' % re.escape(name), body):
            hits.append(f'{name} (script line {body[: m.start()].count(chr(10)) + 1})')
    return hits


def findings() -> list[str]:
    out = []
    for wf in sorted(WORKFLOWS.glob("*.y*ml")):
        doc = _safe_load_yaml(wf.read_text(encoding="utf-8")) or {}
        for job_id, job in (doc.get("jobs") or {}).items():
            if not isinstance(job, dict) or "mac" not in str(job.get("runs-on", "")).lower():
                continue
            default_shell = str(((job.get("defaults") or {}).get("run") or {}).get("shell", ""))
            for step in job.get("steps") or []:
                run = step.get("run")
                if not isinstance(run, str) or "homebrew" in str(step.get("shell", default_shell)):
                    continue
                for hit in unguarded(run):
                    out.append(f"{wf.name}#{job_id} step {step.get('name') or step.get('id')!r}: {hit}")
    return out


class MacNounsetEmptyArrayTests(unittest.TestCase):
    def test_the_scan_catches_the_readback_line(self) -> None:
        script = 'set -uo pipefail\nargs=()\n# "${args[@]}" in a comment\nrun --key k "${args[@]}"\n'
        self.assertEqual(unguarded(script), ["args (script line 4)"])
        self.assertEqual(unguarded(script.replace('k "${args[@]}"', 'k ${args[@]+"${args[@]}"}')), [])
        self.assertEqual(unguarded(script.replace("set -uo pipefail", "set -o pipefail")), [])

    def test_no_mac_job_expands_an_empty_array_unguarded_under_nounset(self) -> None:
        self.assertEqual(
            findings(),
            [],
            'Bash 3.2 (macOS /bin/bash) calls an empty "${x[@]}" unbound under set -u; write ${x[@]+"${x[@]}"}',
        )


if __name__ == "__main__":
    unittest.main()
