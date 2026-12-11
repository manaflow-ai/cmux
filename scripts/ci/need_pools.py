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

Some jobs may not read any variable for their runner: a fork pull request's branch and a job holding a secret or an App
key (tests/test_ci_fork_runner_routing.py: "runs where no variable can move it"), a nightly publisher
(tests/test_ci_publisher_mac_jobs_move.py), a Linux pull-request gate (tests/test_ci_linux_runs_on_no_variable.py).
Those name their need as a literal pin, `'cmux-need-mac26-6c-isolated' && 'blacksmith-6vcpu-macos-26'`: the need is
the job's ask, the label after it is its pool's first member written in at commit time (`need_pools.py pin --write`
rewrites every pin from the mapping), and the expression evaluates to that label with no variable read. A need ending
in -isolated is a one-job machine that is not self-hosted (no owned runner, no label the persistent Linux pool
registers): the property a fork or secret job needs, held by tests/test_ci_need_pins.py.
"""

from __future__ import annotations

import functools
import json
import re
import sys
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
    return unpin(NEED_READ.sub(sub, text), path)


# A literal pin: a need literal and, after `&&`, the carrier label its pool maps to (see the module docstring).
PIN = re.compile(r"'(cmux-need-[a-z0-9]+(?:-[a-z0-9]+)*)'\s*&&\s*'([A-Za-z0-9_.-]+)'")
# A vendor label written as a bare operand of && / || / ( ... ): what pin() turns into a pin. A label compared with
# (== / !=), passed to a call (`, '`), or already pinned is left alone.
BARE_VENDOR = re.compile(r"((?:&&|\|\||\()\s*)'((?:blacksmith-\d+vcpu|nscloud|namespace-profile)-[A-Za-z0-9_.-]+)'"
                         r"(?=\s*(?:\|\||\)|}}|&&))")
# A vendor label a runner value is compared with (`vars.MACOS_RUNNER_PR == 'blacksmith-6vcpu-macos-26'`): pin()
# writes the pin in parentheses, `== ('cmux-need-mac26-6c-isolated' && 'blacksmith-6vcpu-macos-26')`, the same string.
COMPARED_VENDOR = re.compile(r"((?:==|!=)\s*)'((?:blacksmith-\d+vcpu|nscloud|namespace-profile)-[A-Za-z0-9_.-]+)'")
# A runner line whose exact text another test pins (tests/test_ci_fast_checks_failover.py's admission expression)
# carries this comment and keeps its vendor labels; the comment names the test.
KEPT_MARK = "# vendor-kept:"
# A line whose value is a runner label (tests/test_ci_no_provider_named_runs_on.py LABEL_KEY), or an expression item of
# a list under one: the lines pin() rewrites. Report text, `if:` conditions and concurrency groups stay as they are.
RUNNER_LINE = re.compile(r"^\s*(?:-\s*)?(?:runs-on|runner|runs_on|pool|labels|[A-Za-z_]*RUNNER[A-Za-z_]*|[A-Z_]*_POOL|"
                         r"runner_label|label)\s*:|^\s*-\s+\$\{\{", re.I)
# Labels the persistent Linux pool registers (tests/test_ci_fork_runner_routing.py POOL_REGISTERED_LABELS): never a
# member of an -isolated need.
POOL_REGISTERED = frozenset({"cmux-linux", "cmux-fleet-linux-x64"} |
                            {f"blacksmith-{n}vcpu-ubuntu-2404" for n in (2, 4, 8, 16, 32)})


def pins(text: str) -> list[tuple[str, str]]:
    """(need, label) for each literal pin in TEXT."""
    return [(m.group(1), m.group(2)) for m in PIN.finditer(text)]


def unpin(text: str, path: Path = RUNNERS) -> str:
    """TEXT with each pin whose label is a member of its need's pool replaced by that label alone: what GitHub
    evaluates the pin to, for a check that reads runner labels from workflow text."""
    table = pools(path)
    return PIN.sub(lambda m: f"'{m.group(2)}'" if m.group(2) in table.get(m.group(1), []) else m.group(0), text)


_UNPINNED_READERS: set[str] = set()


def _module_file(frame) -> str:
    name = frame.f_globals.get("__file__") or ""
    return str(Path(name).resolve()) if name else ""


def read_workflows_unpinned() -> None:
    """For a test that judges runner labels by workflow text: from here on, Path.read_text of a
    .github/workflows/*.yml file returns it unpinned (unpin), the labels GitHub evaluates the pins to, while the read
    runs under the calling module (any frame of the read's stack). Only that module: one pytest process collects every
    test file, and a process-wide patch made tests/test_ci_need_pins.py, tests/test_ci_no_provider_named_runs_on.py and
    tests/test_ci_change_areas.py read unpinned text too (cmux#78724's merge run, 5 reds where per-file runs had none).
    The pins themselves are judged by tests/test_ci_need_pins.py."""
    _UNPINNED_READERS.add(_module_file(sys._getframe(1)))
    if getattr(Path.read_text, "_unpinned", False):
        return
    original = Path.read_text

    def read_text(self, *args, **kwargs):
        text = original(self, *args, **kwargs)
        if self.suffix not in (".yml", ".yaml") or self.resolve().parts[-3:-1] != (".github", "workflows"):
            return text
        frame = sys._getframe(1)
        while frame is not None:
            if _module_file(frame) in _UNPINNED_READERS:
                return unpin(text)
            frame = frame.f_back
        return text

    read_text._unpinned = True
    Path.read_text = read_text


def asks(text: str, path: Path = RUNNERS) -> str:
    """TEXT with each pin whose label is a member of its need's pool replaced by the need alone: what the job asks
    for, for a check that refuses vendor labels a workflow names itself (the vendor label of a valid pin is the
    mapping's, not the workflow's)."""
    table = pools(path)
    return PIN.sub(lambda m: f"'{m.group(1)}'" if m.group(2) in table.get(m.group(1), []) else m.group(0), text)


def pin_need(label: str, path: Path = RUNNERS) -> str | None:
    """The need a bare vendor LABEL is pinned under: the need whose pool leads with LABEL, an -isolated one for a label
    the persistent pool does not register (macOS, Windows, arm64: one-job VMs), else the size need."""
    led = sorted(n for n, members in pools(path).items() if members and members[0] == label)
    isolated = [n for n in led if n.endswith("-isolated")]
    plain = [n for n in led if not n.endswith("-isolated")]
    if label not in POOL_REGISTERED and isolated:
        return isolated[0]
    return (plain or isolated or [None])[0]


def pin(text: str, path: Path = RUNNERS) -> str:
    """TEXT with every existing pin's label set to its need's pool's first member, and every bare vendor operand on a
    runner line pinned under pin_need()."""
    def repin(m: re.Match) -> str:
        label = resolves_to(m.group(1), path)
        return f"'{m.group(1)}' && '{label}'" if label else m.group(0)
    text = PIN.sub(repin, text)

    def bare(m: re.Match) -> str:
        need = pin_need(m.group(2), path)
        return f"{m.group(1)}'{need}' && '{m.group(2)}'" if need else m.group(0)
    out = []
    for line in text.splitlines(keepends=True):
        if "${{" in line and RUNNER_LINE.match(line) and KEPT_MARK not in line:
            protected = PIN.sub(lambda m: "\0" * len(m.group(0)), line)
            spans = [m for m in BARE_VENDOR.finditer(protected)]
            for m in reversed(spans):
                line = line[:m.start()] + bare(m) + line[m.end():]

            def compared(m: re.Match) -> str:
                need = pin_need(m.group(2), path)
                return f"{m.group(1)}('{need}' && '{m.group(2)}')" if need else m.group(0)
            line = COMPARED_VENDOR.sub(compared, line)
        out.append(line)
    return "".join(out)


def main(argv: list[str] | None = None) -> int:
    import sys  # noqa: PLC0415
    args = list(sys.argv[1:] if argv is None else argv)
    if args[:1] == ["pin"]:
        write = "--write" in args
        changed = []
        for name in [a for a in args[1:] if a != "--write"]:
            f = Path(name)
            before = f.read_text(encoding="utf-8")
            after = pin(before)
            if after != before:
                changed.append(name)
                if write:
                    f.write_text(after, encoding="utf-8")
        print("\n".join(changed))
        return 1 if changed and not write else 0
    if not args:
        print(json.dumps({need: {"members": m, "carriers": need_carriers(need)} for need, m in pools().items()},
                         indent=2))
        return 0
    for value in args:
        print(f"{value}\t{','.join(need_carriers(value)) if NEED.fullmatch(value) else carrier(value)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
