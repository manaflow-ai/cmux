"""Standalone Rust leaf-test loop: no product binary build primes the target."""
from __future__ import annotations

import hashlib
import json
import math
import os
import re
import subprocess
import tempfile
import time
from pathlib import Path

from benchlib.bench import Bench, BenchError, Context

SCHEMA = "rust-leaf-rebuild/v2"
PHASES = ("target-cold", "resident", "one-edit")
_TEST_OK_RE = re.compile(r"test (.+) \.\.\. ok")
_TEST_SUMMARY_RE = re.compile(r"^test result: ok\. (\d+) passed; (\d+) failed; (\d+) ignored;")


def git(root: Path, *args: str) -> str:
    return subprocess.check_output(["git", "-C", str(root), *args], text=True, timeout=30).strip()


def parse_test_log(log: Path, expected: int) -> tuple[list[str], int]:
    names, artifacts, summaries = [], 0, []
    loads = json.loads
    test_ok_fullmatch = _TEST_OK_RE.fullmatch
    summary_match = _TEST_SUMMARY_RE.match
    with open(log, "r", encoding="utf-8", errors="replace") as fh:
        for raw_line in fh:
            line = raw_line.rstrip("\r\n")
            if line.startswith("{"):
                if '"compiler-artifact"' not in line and "\\u" not in line:
                    continue
                try:
                    event = loads(line)
                except ValueError:
                    continue
                if isinstance(event, dict) and event.get("reason") == "compiler-artifact" and event.get("fresh") is False:
                    artifacts += 1
            elif line.startswith("test "):
                if line.endswith(" ... ok"):
                    match = test_ok_fullmatch(line)
                    if match:
                        names.append(match[1])
                elif line.startswith("test result: ok."):
                    match = summary_match(line)
                    if match:
                        summaries.append(tuple(map(int, match.groups())))
    if summaries != [(expected, 0, 0)] or len(names) != expected or len(set(names)) != expected:
        raise BenchError(f"rust-leaf-rebuild: expected {expected} distinct passing tests in {log}")
    return sorted(names), artifacts


class RustLeafRebuild(Bench):
    name = "rust-leaf-rebuild"
    summary = "Independent Rust lib tests: target-cold, resident and one-file edit without a product build"
    units = "s, count"
    owner = "Rust compile isolation (RFD 0280)"
    hosts = ("anywhere",)
    harness = "scripts/bench/benches/rust_leaf_rebuild.py"
    version = "2"

    def run(self, ctx: Context) -> None:
        if ctx.arg("disposable") != "1" or not ctx.arg("checkout"):
            raise BenchError("rust-leaf-rebuild: explicitly supply a clean disposable checkout and disposable=1")
        root = Path(ctx.arg("checkout")).resolve()
        sha = git(root, "rev-parse", "HEAD")
        if ctx.build.get("sha") != sha or git(root, "status", "--porcelain"):
            raise BenchError("rust-leaf-rebuild: checkout must be clean and match --build SHA")
        package, source, selector, workload = (ctx.arg(key) for key in ("package", "source", "filter", "workload"))
        if not all((package, source, selector, workload)) or selector.startswith("-") or not re.fullmatch(r"[\w-]+", package):
            raise BenchError("rust-leaf-rebuild: package, source, filter and stable workload are required")
        expected, rounds, timeout = (int(ctx.arg(k, default)) for k, default in
                                     (("expected", "0"), ("rounds", "3"), ("timeout", "1800")))
        if min(expected, rounds, timeout) < 1:
            raise BenchError("rust-leaf-rebuild: positive expected, rounds and timeout required")
        path = root / source
        if (not path.is_file() or path.resolve() != path or path.suffix != ".rs" or
                (root / "cmux-tui") not in path.parents or Path(source).is_absolute()):
            raise BenchError("rust-leaf-rebuild: source must be a regular repo-relative Rust file under cmux-tui")
        git(root, "--literal-pathspecs", "ls-files", "--error-unmatch", "--", source)
        if root == ctx.workdir.resolve() or root in ctx.workdir.resolve().parents:
            raise BenchError("rust-leaf-rebuild: benchmark outputs must be outside the source checkout")
        if ctx.dry_run:
            print(f"dry run: {sha} {package} {selector} {rounds} edit rounds in a fresh target")
            raise BenchError("dry run")
        original = path.read_bytes()
        rows, inventory = [], None
        # Only the target is cold: the registry and native dependencies may already be warm.
        with tempfile.TemporaryDirectory(prefix="target-", dir=ctx.workdir) as target:
            env = {**os.environ, "CARGO_TARGET_DIR": target, "CARGO_BUILD_BUILD_DIR": target,
                   "RUSTC_WRAPPER": "", "RUSTC_WORKSPACE_WRAPPER": ""}
            cwd = root / "cmux-tui"
            rustc = subprocess.check_output(["rustc", "-Vv"], cwd=cwd, env=env, text=True, timeout=30).strip()
            cargo = subprocess.check_output(["cargo", "-V"], cwd=cwd, env=env, text=True, timeout=30).strip()
            command = ["cargo", "test", "--locked", "-p", package, "--lib", "--message-format=json", selector]

            def measure(phase: str, index: int) -> None:
                nonlocal inventory
                log = ctx.workdir / f"{phase}-{index}.log"
                start = time.monotonic()
                with log.open("w", encoding="utf-8") as output:
                    result = subprocess.run(command, cwd=cwd, env=env, stdout=output,
                                            stderr=subprocess.STDOUT, timeout=timeout)
                elapsed = time.monotonic() - start
                if result.returncode:
                    raise BenchError(f"rust-leaf-rebuild: Cargo exited {result.returncode}; {log}")
                names, artifacts = parse_test_log(log, expected)
                if inventory is None:
                    inventory = names
                if names != inventory:
                    raise BenchError(f"rust-leaf-rebuild: test inventory changed; {log}")
                if phase in ("target-cold", "one-edit") and artifacts == 0:
                    raise BenchError(f"rust-leaf-rebuild: no non-fresh artifacts for {phase}; {log}")
                if phase != "settle":
                    rows.append({"phase": phase, "round": index, "seconds": elapsed, "nonfresh_artifacts": artifacts})

            measure("target-cold", 0)
            measure("resident", 0)
            for index in range(1, rounds + 1):
                edited = original + f"\nconst _: [u8; {index}] = [0; {index}];\n".encode()
                path.write_bytes(edited)
                try:
                    measure("one-edit", index)
                finally:
                    if path.read_bytes() != edited:
                        raise BenchError("rust-leaf-rebuild: edited source changed outside the benchmark; inspect checkout")
                    path.write_bytes(original)
                if index < rounds:
                    measure("settle", index)
        if git(root, "status", "--porcelain"):
            raise BenchError("rust-leaf-rebuild: checkout changed during benchmark")
        receipt = ctx.workdir / "rust-leaf-rebuild.json"
        receipt.write_text(json.dumps({"schema": SCHEMA, "sha": sha, "workload": workload, "package": package,
                                      "source": source, "filter": selector, "rustc": rustc, "cargo": cargo,
                                      "host": dict(ctx.host), "expected": expected, "test_names": inventory, "rounds": rounds, "rows": rows}))
        self.ingest(ctx, receipt)

    def ingest(self, ctx: Context, path: Path) -> None:
        try:
            doc = json.loads(path.read_text())
            names, host = doc["test_names"], doc["host"]
            if (doc["schema"] != SCHEMA or doc["sha"] != ctx.build.get("sha") or
                    type(doc["expected"]) is not int or doc["expected"] < 1 or
                    type(doc["rounds"]) is not int or doc["rounds"] < 1 or
                    not isinstance(names, list) or len(names) != doc["expected"] or
                    not all(isinstance(name, str) and name for name in names) or len(set(names)) != len(names)):
                raise ValueError("invalid identity or inventory")
            if (not isinstance(host, dict) or host.get("role") != "anywhere" or
                    not all(isinstance(host.get(key), str) and host[key] for key in ("name", "os", "chip")) or
                    not all(isinstance(doc[key], str) and doc[key] for key in ("rustc", "cargo", "workload", "filter"))):
                raise ValueError("missing measured host or toolchain")
            if ctx.arg("capture_host") and ctx.arg("capture_host") != host["name"]:
                raise ValueError("capture host disagrees with receipt")
            by_phase = {phase: [row for row in doc["rows"] if row["phase"] == phase] for phase in PHASES}
            if (len(doc["rows"]) != doc["rounds"] + 2 or
                    [row["round"] for row in by_phase["target-cold"]] != [0] or
                    [row["round"] for row in by_phase["resident"]] != [0] or
                    [row["round"] for row in by_phase["one-edit"]] != list(range(1, doc["rounds"] + 1))):
                raise ValueError("incomplete phase inventory")
            for row in doc["rows"]:
                if (not math.isfinite(row["seconds"]) or row["seconds"] < 0 or
                        type(row["nonfresh_artifacts"]) is not int or row["nonfresh_artifacts"] < 0 or
                        (row["phase"] != "resident" and row["nonfresh_artifacts"] == 0)):
                    raise ValueError("invalid measurement")
            def digest(value):
                return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()

            # Compare matches rows by labels. Keep unlike test inventories, compiler
            # versions and workers separate, even if their workload/filter names match.
            ctx.host = {key: host[key] for key in ("name", "role", "os", "chip")}
            labels = {"workload": doc["workload"], "filter": doc["filter"],
                      "inventory": digest(sorted(names)), "toolchain": digest([doc["rustc"], doc["cargo"]]),
                      "worker": digest(ctx.host)}
            for phase in PHASES:
                for field, unit in (("seconds", "s"), ("nonfresh_artifacts", "count")):
                    ctx.row(field, unit=unit, samples=[row[field] for row in by_phase[phase]],
                            labels={**labels, "phase": phase})
        except (OSError, ValueError, KeyError, TypeError) as error:
            raise BenchError(f"rust-leaf-rebuild: invalid receipt {path}: {error}") from error


BENCH = RustLeafRebuild()
