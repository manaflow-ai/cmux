#!/usr/bin/env python3
"""Need labels and the carriers behind them: the one place a tool asks "is this job on Blacksmith?".

Leo, 2026-12-09: "we need to make sure we still keep them [blacksmith and namespace], but just absorb them into our
traits/union. just deprecate the old gcp ones in favour of ours".

A workflow names a need (`cmux-need-mac26-6c`); the `cmux-need-*` pools in .github/runners.json map it to the carrier
shapes that serve it (Blacksmith first, Namespace where it has the same shape; cmux-ci
tools/owned-runners/tools/need_traits.py declares the traits). The runner_pools writer publishes that mapping in
`vars.RUNNER_POOLS`, so `fromJSON(vars.RUNNER_POOLS || '{}')['cmux-need-mac26-6c']` resolves, when GitHub creates the
job, to the vendor label the job ran on before.

Tools that used to find Blacksmith jobs by the vendor name in a workflow's text (the CI_BLACKSMITH_MACOS switch check,
the nightly checks, the Blacksmith label lint, the janitor) ask this module instead:

- carrier(label): which carrier serves a concrete runner label (a job's labels at run time, a pool member);
- need_carriers(need): the carriers a need's pool maps to;
- resolve_reads(text): the workflow text with every need read replaced by its pool's first member, quoted, so a check
  that reads workflow text sees the same label GitHub resolves for a job.

Linux x64 jobs never read a need from a variable (tests/test_ci_linux_runs_on_no_variable.py): they name a literal
owned label and overflow through the CI_OVERFLOW_LINUX switch. A need read in a workflow is for macOS, Windows and ARM,
which no owned runner registers yet.
"""

from __future__ import annotations

import functools
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
RUNNERS = ROOT / ".github" / "runners.json"

NEED = re.compile(r"cmux-need-[a-z0-9]+(?:-[a-z0-9]+)*")
# fromJSON(vars.RUNNER_POOLS || '{}')['cmux-need-mac26-6c'], with or without the `|| '{}'` default.
NEED_READ = re.compile(r"fromJSON\(\s*vars\.RUNNER_POOLS\s*(?:\|\|\s*'\{\}'\s*)?\)\[\s*'(cmux-need-[a-z0-9-]+)'\s*\]")

BLACKSMITH = re.compile(r"blacksmith-\d+vcpu-[a-z0-9.-]+")
BLACKSMITH_MACOS = re.compile(r"blacksmith-\d+vcpu-macos-[a-z0-9.-]+")
NAMESPACE = re.compile(r"nscloud-[a-z0-9.-]+|namespace-profile-[a-z0-9.-]+")
HOSTED = re.compile(r"ubuntu-[0-9.]+(?:-arm)?|ubuntu-latest|macos-[0-9a-z.-]+|windows-[0-9a-z.-]+")


@functools.lru_cache(maxsize=4)
def _pools(path: str) -> dict[str, list[str]]:
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    return {name: list(spec.get("members") or []) for name, spec in (data.get("pools") or {}).items()
            if NEED.fullmatch(name) and isinstance(spec, dict)}


def pools(path: Path = RUNNERS) -> dict[str, list[str]]:
    """need -> its pool's members, in order, from .github/runners.json."""
    return dict(_pools(str(path)))


def carrier(label: str) -> str:
    """The carrier that serves a concrete runner LABEL: blacksmith, namespace, hosted or owned."""
    label = str(label or "").strip().strip("'\"")
    if BLACKSMITH.fullmatch(label):
        return "blacksmith"
    if NAMESPACE.fullmatch(label):
        return "namespace"
    if HOSTED.fullmatch(label):
        return "hosted"
    return "owned"


def need_carriers(need: str, path: Path = RUNNERS) -> list[str]:
    """The carriers NEED's pool maps to, in its members' order; [] for a need with no pool (owned-registered)."""
    out: list[str] = []
    for member in pools(path).get(need, []):
        c = carrier(member)
        if c not in out:
            out.append(c)
    return out


def resolves_to(need: str, path: Path = RUNNERS) -> str | None:
    """The label NEED's pool resolves to (its first member), None for a need with no pool."""
    members = pools(path).get(need) or []
    return members[0] if members else None


def on_blacksmith(label_or_need: str, path: Path = RUNNERS) -> bool:
    """Whether a label, or a need through its pool, can land a job on Blacksmith."""
    value = str(label_or_need or "").strip().strip("'\"")
    if NEED.fullmatch(value):
        return "blacksmith" in need_carriers(value, path)
    return carrier(value) == "blacksmith"


def on_blacksmith_macos(label_or_need: str, path: Path = RUNNERS) -> bool:
    """Whether a label, or a need through its pool, is a Blacksmith macOS VM (the CI_BLACKSMITH_MACOS switch's set)."""
    value = str(label_or_need or "").strip().strip("'\"")
    if NEED.fullmatch(value):
        return any(BLACKSMITH_MACOS.fullmatch(m) for m in pools(path).get(value, []))
    return bool(BLACKSMITH_MACOS.fullmatch(value))


def resolve_reads(text: str, path: Path = RUNNERS) -> str:
    """TEXT with each need read replaced by its pool's first member as a quoted literal (unknown needs stay)."""
    def sub(m: re.Match) -> str:
        label = resolves_to(m.group(1), path)
        return f"'{label}'" if label else m.group(0)
    return NEED_READ.sub(sub, text)


def main(argv: list[str] | None = None) -> int:
    import sys  # noqa: PLC0415
    args = list(sys.argv[1:] if argv is None else argv)
    if not args:
        print(json.dumps({need: {"members": m, "carriers": need_carriers(need)} for need, m in pools().items()},
                         indent=2))
        return 0
    for value in args:
        print(f"{value}\t{','.join(need_carriers(value)) if NEED.fullmatch(value) else carrier(value)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
