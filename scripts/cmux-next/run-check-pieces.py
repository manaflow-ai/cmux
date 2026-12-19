#!/usr/bin/env python3
"""Run every piece of a package script and fail at the end, so one red guard never hides the rest.

`bun run check` in webviews was one `&&` chain: a red text-focus guard (AddDeviceView.swift, 2026-10-22)
stopped it before fmt, lint and the type check, so a local run, the web-bundles dispatch and iroh-v2
never reported those. The chain now lives in `check:pieces`, which CI (ci-web.yml) and the pre-push
lint (scripts/web_lint_prepush.py check_pieces) already run piece by piece; `check` runs this.

  python3 ../scripts/cmux-next/run-check-pieces.py [SCRIPT] [--jobs N] [--heavy-jobs N]

Run from the package directory; SCRIPT defaults to `check:pieces`.

Mutating/codegen prerequisites (such as `protocol:codegen`) run sequentially as barriers before
downstream read-only checks fan out concurrently up to `--jobs` / `CMUX_WEB_CHECK_JOBS` (default:
`min(8, usable_cores)`). Heavy type-aware checks (`vp check`, `vp lint`, `tsc`/`tsgo`) start first
and are bounded separately by `--heavy-jobs` / `CMUX_WEB_CHECK_HEAVY_JOBS` (or core & memory limits)
to avoid OOMing workers. `--jobs 1` preserves exact serial execution.

Prints each piece's output under a header in deterministic script order, then one line per red piece.
Exits 1 when any piece failed.
"""
from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import subprocess
import sys
import threading
from dataclasses import dataclass
from pathlib import Path

DEFAULT_MAX_JOBS = 8
JOBS_ENV = "CMUX_WEB_CHECK_JOBS"
HEAVY_JOBS_ENV = "CMUX_WEB_CHECK_HEAVY_JOBS"
# Peak memory of a type-aware check (tsgolint / vp check / vp lint), matching scripts/web_lint_prepush.py.
HEAVY_PEAK_GIB = 9.0
MAX_SCRIPT_DEPTH = 8

PRIORITY_VP_HEAVY = 0
PRIORITY_TSC_HEAVY = 1
PRIORITY_LIGHT = 2

SCRIPT_REF_RE = re.compile(r"\b(?:bun|npm|pnpm|yarn)\s+run\s+([\w:.-]+)")
SUBCMD_SPLIT_RE = re.compile(r"\s*(?:&&|\|\||;)\s*")
MUTATING_FLAG_RE = re.compile(r"(?:^|\s)(?:--fix|--write|--update-baseline|--bless)(?:\s|=|$)")
CHECK_ONLY_FLAG_RE = re.compile(r"(?:^|\s)(?:--check|--dry-run)(?:\s|=|$)")
MUTATING_SCRIPT_NAME_RE = re.compile(
    r"(?:(?:^|:)(?:codegen|gen|strings|build|fix|postinstall)(?:$|:)|-codegen(?:$|:))"
)
FIX_SCRIPT_NAME_RE = re.compile(r"(?:^|:)fix(?:$|:)")
MUTATING_GENERATOR_TOKEN_RE = re.compile(
    r"(?:^|[\s/])(?:[\w.-]*-codegen(?:\.[\w.-]+)?|codegen(?:\.[\w.-]+)?|gen-[\w.-]+\.(?:[mc]?[jt]s|py|sh))(?:\s|$)"
)
VP_BUILD_RE = re.compile(r"^\s*vp\s+build\b")
VP_FMT_RE = re.compile(r"^\s*vp\s+fmt\b")
VP_HEAVY_RE = re.compile(r"(?:^|&&|;|\|\|)\s*vp\s+(?:lint|check)\b")
TSC_HEAVY_RE = re.compile(
    r"(?:^|&&|;|\|\|)\s*(?:(?:bunx|npx|bun\s+x)\s+)?(?:tsc|tsgo|oxlint(?=\s[^\n&;|]*--type-(?:aware|check)\b))\b"
)

_UNSET = object()


@dataclass(frozen=True)
class PieceResult:
    piece: str
    returncode: int
    stdout: bytes
    stderr: bytes


def load_scripts(package: Path) -> dict[str, str]:
    raw = json.loads((package / "package.json").read_text(encoding="utf-8")).get("scripts", {})
    return raw if isinstance(raw, dict) else {}


def pieces(package: Path, script: str, scripts: dict[str, str] | None = None) -> list[str]:
    script_map = load_scripts(package) if scripts is None else scripts
    body = script_map.get(script)
    if not isinstance(body, str) or not body.strip():
        raise SystemExit(f"run-check-pieces: {package / 'package.json'} has no {script!r} script")
    return [piece.strip() for piece in body.split("&&") if piece.strip()]


def cgroup_cpu_quota(proc_cgroup: str = "/proc/self/cgroup", root: str = "/sys/fs/cgroup") -> int | None:
    """Least integer CPU core quota across cgroup v2 ancestors (cpu.max), or None."""
    try:
        line = next((ln for ln in Path(proc_cgroup).read_text(encoding="utf-8").splitlines()
                     if ln.startswith("0::")), None)
    except OSError:
        return None
    if line is None:
        return None
    best = None
    top = Path(root)
    level = top / line[3:].strip().lstrip("/")
    while True:
        try:
            parts = (level / "cpu.max").read_text(encoding="utf-8").split()
            if len(parts) >= 2 and parts[0] != "max":
                quota, period = int(parts[0]), int(parts[1])
                if quota > 0 and period > 0:
                    cores = max(1, quota // period)
                    best = cores if best is None else min(best, cores)
        except (OSError, ValueError):
            pass
        if level == top or top not in level.parents:
            break
        level = level.parent
    return best


def usable_cores() -> int:
    """Cores this process may run on (affinity/cpu_count bounded by cgroup v2 cpu.max), at least 1."""
    cores = None
    if hasattr(os, "sched_getaffinity"):
        try:
            cores = len(os.sched_getaffinity(0))
        except OSError:
            cores = None
    if not cores:
        cores = os.cpu_count() or 2
    quota = cgroup_cpu_quota()
    if quota is not None:
        cores = min(cores, quota)
    return max(1, cores)


def cgroup_headroom_gib(proc_cgroup: str = "/proc/self/cgroup", root: str = "/sys/fs/cgroup") -> float | None:
    """Least (memory.max - memory.current) in GiB across cgroup v2 ancestors, or None."""
    try:
        line = next((ln for ln in Path(proc_cgroup).read_text(encoding="utf-8").splitlines()
                     if ln.startswith("0::")), None)
    except OSError:
        return None
    if line is None:
        return None
    best = None
    top = Path(root)
    level = top / line[3:].strip().lstrip("/")
    while True:
        try:
            limit = (level / "memory.max").read_text(encoding="utf-8").strip()
            if limit != "max":
                current = int((level / "memory.current").read_text(encoding="utf-8").strip())
                room = (int(limit) - current) / (1024 ** 3)
                best = room if best is None else min(best, room)
        except (OSError, ValueError):
            pass
        if level == top or top not in level.parents:
            break
        level = level.parent
    return None if best is None else max(0.0, best)


def vm_stat_available_gib(text: str) -> float | None:
    """Free + inactive + speculative memory in GiB from macOS vm_stat output, or None."""
    size = re.search(r"page size of (\d+) bytes", text)
    if not size:
        return None
    pages = 0
    for name in ("free", "inactive", "speculative"):
        found = re.search(rf"^Pages {name}:\s+(\d+)\.", text, re.M)
        if not found:
            return None
        pages += int(found.group(1))
    return pages * int(size.group(1)) / (1024 ** 3)


def available_gib(meminfo: str = "/proc/meminfo", cgroup: bool = True) -> float | None:
    """Available memory in GiB (MemAvailable or macOS vm_stat, bounded by cgroup v2 headroom)."""
    free = None
    try:
        with open(meminfo, encoding="utf-8") as handle:
            for line in handle:
                if line.startswith("MemAvailable:"):
                    free = int(line.split()[1]) / (1024 * 1024)
                    break
    except (OSError, ValueError, IndexError):
        free = None
    if free is None and sys.platform == "darwin":
        try:
            text = subprocess.run(["vm_stat"], capture_output=True, text=True, timeout=5).stdout
            free = vm_stat_available_gib(text)
        except (OSError, subprocess.SubprocessError):
            free = None
    room = cgroup_headroom_gib() if cgroup else None
    if room is None:
        return free
    return room if free is None else min(free, room)


def default_jobs(cores: int | None = None) -> int:
    return min(DEFAULT_MAX_JOBS, max(1, usable_cores() if cores is None else cores))


def default_heavy_jobs(jobs: int, cores: int | None = None, free_gib: float | None | object = _UNSET) -> int:
    core_count = usable_cores() if cores is None else max(1, cores)
    slots = min(max(1, jobs), max(1, core_count // 2))
    mem = available_gib() if free_gib is _UNSET else free_gib
    if mem is None:
        slots = min(slots, 2)
    else:
        slots = min(slots, max(1, int(mem // HEAVY_PEAK_GIB)))
    return max(1, slots)


def is_mutating_piece(piece: str, scripts: dict[str, str], seen: tuple[str, ...] = ()) -> bool:
    """True when PIECE writes generated files or mutates the workspace and must run as a serial barrier."""
    if len(seen) >= MAX_SCRIPT_DEPTH:
        return False
    for subcmd in SUBCMD_SPLIT_RE.split(piece):
        cmd = subcmd.strip()
        if not cmd:
            continue
        if MUTATING_FLAG_RE.search(cmd):
            return True
        if VP_BUILD_RE.search(cmd):
            return True
        if VP_FMT_RE.search(cmd) and not CHECK_ONLY_FLAG_RE.search(cmd):
            return True
        refs = SCRIPT_REF_RE.findall(cmd)
        if refs:
            for name in refs:
                if FIX_SCRIPT_NAME_RE.search(name):
                    return True
                if not name.startswith("check:") and MUTATING_SCRIPT_NAME_RE.search(name):
                    if not CHECK_ONLY_FLAG_RE.search(cmd):
                        return True
                body = scripts.get(name)
                if name not in seen and isinstance(body, str) and is_mutating_piece(body, scripts, (*seen, name)):
                    return True
            continue
        if MUTATING_GENERATOR_TOKEN_RE.search(cmd) and not CHECK_ONLY_FLAG_RE.search(cmd):
            return True
    return False


def piece_priority(piece: str, scripts: dict[str, str], seen: tuple[str, ...] = ()) -> int:
    """Lower values start first and share heavy_gate: 0=vp lint/check, 1=tsc/tsgo, 2=light."""
    best = PRIORITY_LIGHT
    if VP_HEAVY_RE.search(piece):
        return PRIORITY_VP_HEAVY
    if TSC_HEAVY_RE.search(piece):
        best = PRIORITY_TSC_HEAVY
    if len(seen) >= MAX_SCRIPT_DEPTH:
        return best
    for name in SCRIPT_REF_RE.findall(piece):
        body = scripts.get(name)
        if name not in seen and isinstance(body, str):
            best = min(best, piece_priority(body, scripts, (*seen, name)))
            if best == PRIORITY_VP_HEAVY:
                return best
    return best


def is_heavy_piece(piece: str, scripts: dict[str, str]) -> bool:
    return piece_priority(piece, scripts) < PRIORITY_LIGHT


def partition_stages(piece_list: list[str], scripts: dict[str, str]) -> list[tuple[bool, list[str]]]:
    """Split PIECE_LIST into (is_serial, pieces) stages preserving order around mutating barriers."""
    stages: list[tuple[bool, list[str]]] = []
    batch: list[str] = []
    for piece in piece_list:
        if is_mutating_piece(piece, scripts):
            if batch:
                stages.append((False, batch))
                batch = []
            stages.append((True, [piece]))
        else:
            batch.append(piece)
    if batch:
        stages.append((False, batch))
    return stages


def _write_stream(stream, data: bytes) -> None:
    if not data:
        return
    if hasattr(stream, "buffer"):
        stream.flush()
        stream.buffer.write(data)
        stream.buffer.flush()
    else:
        stream.write(data.decode("utf-8", errors="replace"))
        stream.flush()


def emit_result(result: PieceResult) -> None:
    _write_stream(sys.stdout, f"==> {result.piece}\n".encode("utf-8"))
    if result.stdout:
        out = result.stdout if result.stdout.endswith(b"\n") else result.stdout + b"\n"
        _write_stream(sys.stdout, out)
    if result.stderr:
        err = result.stderr if result.stderr.endswith(b"\n") else result.stderr + b"\n"
        _write_stream(sys.stderr, err)


def run_piece_serial(piece: str, package: Path, env: dict[str, str]) -> int:
    print(f"==> {piece}", flush=True)
    return subprocess.run(piece, shell=True, cwd=package, env=env).returncode


def run_piece_buffered(piece: str, package: Path, env: dict[str, str]) -> PieceResult:
    proc = subprocess.run(
        piece,
        shell=True,
        cwd=package,
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    return PieceResult(piece=piece, returncode=proc.returncode, stdout=proc.stdout, stderr=proc.stderr)


def run_batch_parallel(
    batch: list[str],
    scripts: dict[str, str],
    package: Path,
    env: dict[str, str],
    jobs: int,
    heavy_jobs: int,
) -> list[str]:
    if len(batch) <= 1 or jobs <= 1:
        return [piece for piece in batch if run_piece_serial(piece, package, env) != 0]

    priorities = [piece_priority(piece, scripts) for piece in batch]
    heavy_flags = [priority < PRIORITY_LIGHT for priority in priorities]
    heavy_count = sum(heavy_flags)
    slots = threading.BoundedSemaphore(jobs)
    heavy_gate = threading.BoundedSemaphore(max(1, min(jobs, heavy_jobs)))

    def worker(index: int) -> tuple[int, PieceResult]:
        if not heavy_flags[index]:
            with slots:
                return index, run_piece_buffered(batch[index], package, env)
        # Acquire heavy_gate before slots so queued heavy checks never starve light checks.
        with heavy_gate, slots:
            return index, run_piece_buffered(batch[index], package, env)

    order = sorted(range(len(batch)), key=lambda i: (priorities[i], i))
    max_workers = max(1, min(len(batch), jobs + heavy_count))

    completed: dict[int, PieceResult] = {}
    next_to_emit = 0
    red: list[str] = []

    with concurrent.futures.ThreadPoolExecutor(max_workers=max_workers) as pool:
        futures = [pool.submit(worker, index) for index in order]
        for future in concurrent.futures.as_completed(futures):
            index, result = future.result()
            completed[index] = result
            while next_to_emit in completed:
                ready = completed.pop(next_to_emit)
                emit_result(ready)
                if ready.returncode != 0:
                    red.append(ready.piece)
                next_to_emit += 1

    return red


def _parse_positive_int(raw: str, source: str) -> int:
    try:
        value = int(raw)
    except ValueError as exc:
        raise SystemExit(f"run-check-pieces: {source} must be a positive integer, got {raw!r}") from exc
    if value < 1:
        raise SystemExit(f"run-check-pieces: {source} must be a positive integer, got {raw!r}")
    return value


def resolve_jobs(cli_jobs: int | None, env: dict[str, str]) -> int:
    if cli_jobs is not None:
        return cli_jobs
    raw = env.get(JOBS_ENV, "").strip()
    if raw:
        return _parse_positive_int(raw, JOBS_ENV)
    return default_jobs()


def resolve_heavy_jobs(cli_heavy_jobs: int | None, jobs: int, env: dict[str, str]) -> int:
    if cli_heavy_jobs is not None:
        return min(jobs, cli_heavy_jobs)
    raw = env.get(HEAVY_JOBS_ENV, "").strip()
    if raw:
        return min(jobs, _parse_positive_int(raw, HEAVY_JOBS_ENV))
    return default_heavy_jobs(jobs)


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        prog="run-check-pieces.py",
        description="Run every piece of a package.json script chain and fail at the end.",
    )
    parser.add_argument("script", nargs="?", default="check:pieces", help="package.json script name (default: check:pieces)")
    parser.add_argument("-j", "--jobs", type=lambda s: _parse_positive_int(s, "--jobs"), default=None,
                        help=f"max concurrent read-only checks (overrides {JOBS_ENV}; 1 runs strictly serially)")
    parser.add_argument("--heavy-jobs", type=lambda s: _parse_positive_int(s, "--heavy-jobs"), default=None,
                        help=f"max concurrent heavy type-aware checks (overrides {HEAVY_JOBS_ENV})")
    return parser.parse_args(argv[1:])


def main(argv: list[str]) -> int:
    args = parse_args(argv)
    package = Path.cwd()
    env = dict(os.environ, PATH=f"{package / 'node_modules' / '.bin'}{os.pathsep}{os.environ.get('PATH', '')}")
    scripts = load_scripts(package)
    piece_list = pieces(package, args.script, scripts)
    jobs = resolve_jobs(args.jobs, env)
    heavy_jobs = resolve_heavy_jobs(args.heavy_jobs, jobs, env)

    red: list[str] = []
    if jobs <= 1:
        for piece in piece_list:
            if run_piece_serial(piece, package, env) != 0:
                red.append(piece)
    else:
        for is_serial, stage_pieces in partition_stages(piece_list, scripts):
            if is_serial or len(stage_pieces) <= 1:
                for piece in stage_pieces:
                    if run_piece_serial(piece, package, env) != 0:
                        red.append(piece)
            else:
                red.extend(run_batch_parallel(stage_pieces, scripts, package, env, jobs, heavy_jobs))

    if red:
        print(f"\n{len(red)} red:", file=sys.stderr)
        for piece in red:
            print(f"  {piece}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
