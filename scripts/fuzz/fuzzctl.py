#!/usr/bin/env python3
"""Find, run and triage the cargo-fuzz targets of cmux-tui's crates, and run the Miri and TSan passes.

Leo, 2026-12-15: "there's more wrt optimizing and good code and verification".

Layout it reads (the fastpath-verify conventions):
  cmux-tui/crates/<crate>/fuzz/Cargo.toml                 a cargo-fuzz workspace of its own
  cmux-tui/crates/<crate>/fuzz/fuzz_targets/<target>.rs    one target each ([[bin]] name = file stem)
  cmux-tui/crates/<crate>/fuzz/corpus/<target>/            the seed corpus (optional)
  cmux-tui/crates/<crate>/tests/fuzz_regressions/<target>/ every crash found so far, named by its sha1; the
                                                          crate's own test replays each file through the property

Commands (run from anywhere in the repository):
  list [--changed-from REF] [--json]
      the targets, or only those of crates a change since REF touched (any file under the crate's directory).
  run [--seconds N | --budget N] [--changed-from REF] [--sanitizer address|none] [--ub] [--out DIR] [--promote]
      build each crate's targets, then fuzz each for N seconds (--budget: N seconds split evenly across the
      targets) over a scratch corpus plus the seed corpus and the regressions. A crash, leak, OOM or slow input
      (libFuzzer `-timeout`, a worst-case input is a finding too) is minimized with `cargo fuzz tmin`, written to
      OUT/findings/<crate>/<target>/<sha1>, and with --promote copied to the crate's tests/fuzz_regressions/
      <target>/<sha1>. OUT/findings.json lists them. --ub is the "UBSan" build Rust has: no ASan, debug assertions
      and overflow checks on (`-s none -a`, RUSTFLAGS -Coverflow-checks=on).
      Exit: 0 nothing found, 1 a finding, 2 a target did not build or the tooling failed.
  miri [--crates A,B]
      `cargo +nightly miri test` over each crate's differential and regression tests (sanitizers.toml [miri]).
  tsan [--crates A,B]
      the crate's tests under ThreadSanitizer (-Zsanitizer=thread -Zbuild-std) (sanitizers.toml [tsan]).
  check-router
      fail when a crate with a fuzz dir is missing from scripts/ci/pr_router.json's fuzz-pr.yml `affects`, so its
      src changes would not start the pull request smoke run (the nightly runs this).
  deep [--cases N]
      every crate's tests/differential_*.rs and tests/fuzz_regression*.rs, plus sanitizers.toml [deep] in-crate
      filters, in release mode with PROPTEST_CASES=N (default 100000).

The scheduled job (.github/workflows/fuzz-sanitizer-daily.yml) and the pull request smoke job
(.github/workflows/fuzz-pr.yml) call only this file, so a run on a fleet box is the same command:
  cmux-ci test --route fleet -- python3 scripts/fuzz/fuzzctl.py run --seconds 10
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import time
import tomllib
from dataclasses import asdict, dataclass
from pathlib import Path

CRATES = "cmux-tui/crates"
CONFIG = "scripts/fuzz/sanitizers.toml"
FINDING_PREFIXES = ("crash-", "leak-", "oom-", "timeout-", "slow-unit-")
GHOSTTY_PACKAGES = {"ghostty-vt-sys"}


def repo_root() -> Path:
    out = subprocess.run(["git", "rev-parse", "--show-toplevel"], capture_output=True, text=True, check=True)
    return Path(out.stdout.strip())


@dataclass
class Target:
    crate: str          # the directory name under cmux-tui/crates
    target: str         # the cargo-fuzz [[bin]] name
    crate_dir: str      # repo-relative
    needs_ghostty: bool  # its build reaches ghostty-vt-sys (needs zig and the ghostty-next submodule)

    @property
    def fuzz_dir(self) -> str:
        return f"{self.crate_dir}/fuzz"

    @property
    def regressions(self) -> str:
        return f"{self.crate_dir}/tests/fuzz_regressions/{self.target}"

    @property
    def corpus(self) -> str:
        return f"{self.fuzz_dir}/corpus/{self.target}"


def _manifest(path: Path) -> dict:
    try:
        return tomllib.loads(path.read_text(encoding="utf-8"))
    except (OSError, tomllib.TOMLDecodeError):
        return {}


def _path_deps(manifest_dir: Path, manifest: dict) -> list[Path]:
    deps = []
    tables = [manifest.get(k, {}) for k in ("dependencies", "dev-dependencies", "build-dependencies")]
    for target in manifest.get("target", {}).values():
        if isinstance(target, dict):
            tables += [target.get(k, {}) for k in ("dependencies", "dev-dependencies", "build-dependencies")]
    for table in tables:
        for spec in table.values():
            if isinstance(spec, dict) and isinstance(spec.get("path"), str):
                deps.append((manifest_dir / spec["path"]).resolve())
    return deps


def reaches_ghostty(fuzz_dir: Path) -> bool:
    """Whether the fuzz workspace's path dependencies reach ghostty-vt-sys (non-dev edges below the root)."""
    seen: set[Path] = set()
    queue = [fuzz_dir.resolve()]
    while queue:
        directory = queue.pop()
        if directory in seen:
            continue
        seen.add(directory)
        manifest = _manifest(directory / "Cargo.toml")
        if manifest.get("package", {}).get("name") in GHOSTTY_PACKAGES:
            return True
        queue.extend(_path_deps(directory, manifest))
    return False


def target_names(fuzz_dir: Path) -> list[str]:
    manifest = _manifest(fuzz_dir / "Cargo.toml")
    names = [b["name"] for b in manifest.get("bin", []) if isinstance(b, dict) and isinstance(b.get("name"), str)]
    if not names:
        names = [p.stem for p in (fuzz_dir / "fuzz_targets").glob("*.rs")]
    return sorted(set(names))


def discover(root: Path) -> list[Target]:
    found = []
    for manifest in sorted((root / CRATES).glob("*/fuzz/Cargo.toml")):
        fuzz_dir = manifest.parent
        crate_dir = fuzz_dir.parent
        rel = str(crate_dir.relative_to(root))
        ghostty = reaches_ghostty(fuzz_dir)
        for name in target_names(fuzz_dir):
            found.append(Target(crate_dir.name, name, rel, ghostty))
    return found


def changed_paths(root: Path, base: str) -> list[str] | None:
    out = subprocess.run(["git", "diff", "--name-only", f"{base}...HEAD"], cwd=root, capture_output=True, text=True)
    if out.returncode != 0:
        out = subprocess.run(["git", "diff", "--name-only", base, "HEAD"], cwd=root, capture_output=True, text=True)
    if out.returncode != 0:
        return None
    return [line for line in out.stdout.splitlines() if line]


def select(root: Path, base: str | None) -> list[Target]:
    targets = discover(root)
    if not base:
        return targets
    paths = changed_paths(root, base)
    if paths is None:
        print(f"fuzzctl: could not diff against {base}; every target is selected", file=sys.stderr)
        return targets
    # The fuzz tooling itself: a change to it runs every target.
    if any(p in ("scripts/fuzz/fuzzctl.py", "scripts/fuzz/sanitizers.toml") for p in paths):
        return targets
    return [t for t in targets if any(p == t.crate_dir or p.startswith(t.crate_dir + "/") for p in paths)]


# ---- run ----------------------------------------------------------------------------------------------------

def _cargo_fuzz(args: list[str], cwd: Path, env: dict, log: Path, timeout: float) -> int:
    cmd = ["cargo", "+nightly", "fuzz", *args]
    print("+", " ".join(cmd), f"(in {cwd})", flush=True)
    with log.open("ab") as sink:
        try:
            proc = subprocess.run(cmd, cwd=cwd, env=env, stdout=sink, stderr=subprocess.STDOUT, timeout=timeout)
            return proc.returncode
        except subprocess.TimeoutExpired:
            sink.write(f"\nfuzzctl: {' '.join(cmd)} passed its {timeout:.0f} s wall limit\n".encode())
            return 124


def _flags(args) -> list[str]:
    flags = ["--sanitizer", "none" if args.ub else args.sanitizer]
    if args.ub:
        flags.append("--debug-assertions")
    return flags


def _env(args) -> dict:
    env = dict(os.environ)
    if args.ub:
        env["RUSTFLAGS"] = (env.get("RUSTFLAGS", "") + " -Coverflow-checks=on").strip()
    # Each crate's fuzz workspace builds into one target dir per flavor, so the ASan and UB builds never mix.
    if args.target_dir:
        flavor = "ub" if args.ub else args.sanitizer
        env["CARGO_TARGET_DIR"] = str(Path(args.target_dir) / flavor)
    return env


def _tail(path: Path, lines: int = 40) -> str:
    try:
        return "\n".join(path.read_text(errors="replace").splitlines()[-lines:])
    except OSError:
        return ""


def run(args) -> int:
    root = repo_root()
    targets = select(root, args.changed_from)
    out = Path(args.out).resolve()
    out.mkdir(parents=True, exist_ok=True)
    report = {"targets": [], "findings": [], "build_failures": []}
    if not targets:
        print("fuzzctl: no fuzz target is selected (no cmux-tui/crates/*/fuzz, or none the change touched)")
        (out / "findings.json").write_text(json.dumps(report, indent=2) + "\n")
        return 0
    seconds = args.seconds if args.seconds else max(10, int(args.budget / len(targets)))
    env = _env(args)
    flags = _flags(args)
    print(f"fuzzctl: {len(targets)} target(s), {seconds} s each, flags {' '.join(flags)}")
    built: dict[str, bool] = {}
    for t in targets:
        crate_dir = root / t.crate_dir
        logs = out / "logs" / t.crate
        logs.mkdir(parents=True, exist_ok=True)
        if t.crate not in built:
            log = logs / "build.log"
            code = _cargo_fuzz(["build", *flags], crate_dir, env, log, args.build_timeout)
            built[t.crate] = code == 0
            if code != 0:
                print(f"::error title=fuzz build::{t.crate}/fuzz did not build (exit {code})\n{_tail(log)}")
                report["build_failures"].append({"crate": t.crate, "exit": code, "log": str(log)})
        if not built[t.crate]:
            continue
        scratch = out / "corpus" / t.crate / t.target
        artifacts = out / "artifacts" / t.crate / t.target
        scratch.mkdir(parents=True, exist_ok=True)
        artifacts.mkdir(parents=True, exist_ok=True)
        dirs = [str(scratch)] + [str(root / d) for d in (t.corpus, t.regressions) if (root / d).is_dir()]
        log = logs / f"{t.target}.log"
        started = time.monotonic()
        code = _cargo_fuzz(
            ["run", *flags, t.target, *dirs, "--",
             f"-max_total_time={seconds}", f"-timeout={args.input_timeout}", f"-rss_limit_mb={args.rss_mb}",
             f"-artifact_prefix={artifacts}/", "-print_final_stats=1"],
            crate_dir, env, log, seconds + args.build_timeout)
        entry = {**asdict(t), "seconds": seconds, "exit": code, "wall_s": round(time.monotonic() - started, 1),
                 "log": str(log)}
        report["targets"].append(entry)
        files = sorted(p for p in artifacts.iterdir() if p.is_file() and p.name.startswith(FINDING_PREFIXES))
        if code != 0 and not files:
            print(f"::warning title=fuzz {t.target}::exited {code} with no artifact\n{_tail(log)}")
        for raw in files:
            report["findings"].append(triage(root, t, raw, out, flags, env, args))
        print(f"fuzzctl: {t.crate}/{t.target}: exit {code}, {len(files)} finding(s), {entry['wall_s']} s")
    (out / "findings.json").write_text(json.dumps(report, indent=2) + "\n")
    summary(report)
    if report["findings"]:
        return 1
    return 2 if report["build_failures"] else 0


def triage(root: Path, t: Target, raw: Path, out: Path, flags: list[str], env: dict, args) -> dict:
    """Minimize one finding and file it under OUT/findings (and the crate's regressions with --promote)."""
    kind = raw.name.split("-", 1)[0]
    minimized = raw.with_name("minimized-" + raw.name)
    log = out / "logs" / t.crate / f"{t.target}.tmin.log"
    if kind == "crash" and args.tmin_runs > 0:
        _cargo_fuzz(["tmin", *flags, "-r", str(args.tmin_runs), t.target, str(raw), "--",
                     f"-exact_artifact_path={minimized}", f"-timeout={args.input_timeout}"],
                    root / t.crate_dir, env, log, args.build_timeout)
    data = (minimized if minimized.is_file() and minimized.stat().st_size else raw).read_bytes()
    sha = hashlib.sha1(data).hexdigest()
    kept = out / "findings" / t.crate / t.target / sha
    kept.parent.mkdir(parents=True, exist_ok=True)
    kept.write_bytes(data)
    finding = {"crate": t.crate, "target": t.target, "kind": kind, "sha1": sha, "bytes": len(data),
               "raw": str(raw), "file": str(kept), "regression": f"{t.regressions}/{sha}",
               "minimized": minimized.is_file()}
    if args.promote:
        dest = root / t.regressions / sha
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
    print(f"::error title=fuzz {t.target} {kind}::{t.crate}/{t.target}: {kind} input {sha} ({len(data)} bytes)"
          f" -> {t.regressions}/{sha}")
    return finding


def summary(report: dict) -> None:
    path = os.environ.get("GITHUB_STEP_SUMMARY")
    lines = ["### Fuzz targets", "", "| crate | target | seconds | exit | wall s |", "|---|---|---|---|---|"]
    lines += [f"| {t['crate']} | {t['target']} | {t['seconds']} | {t['exit']} | {t['wall_s']} |"
              for t in report["targets"]]
    if report["findings"]:
        lines += ["", "#### Findings", "", "| target | kind | bytes | regression file |", "|---|---|---|---|"]
        lines += [f"| {f['target']} | {f['kind']} | {f['bytes']} | `{f['regression']}` |" for f in report["findings"]]
    for b in report["build_failures"]:
        lines.append(f"- {b['crate']}/fuzz did not build (exit {b['exit']})")
    text = "\n".join(lines) + "\n"
    if path:
        with open(path, "a", encoding="utf-8") as sink:
            sink.write(text)
    else:
        print(text)


# ---- miri and tsan --------------------------------------------------------------------------------------------

def load_config(root: Path) -> dict:
    return _manifest(root / CONFIG)


def package_name(root: Path, crate: str) -> str:
    return _manifest(root / CRATES / crate / "Cargo.toml").get("package", {}).get("name", crate)


def verification_tests(root: Path, crate: str) -> list[str]:
    """The integration tests the fast-path conventions name: tests/differential_*.rs and tests/fuzz_regression*.rs."""
    tests = root / CRATES / crate / "tests"
    names = [p.stem for p in tests.glob("differential_*.rs")] + [p.stem for p in tests.glob("fuzz_regression*.rs")]
    return sorted(set(names))


def _run_logged(cmd: list[str], cwd: Path, env: dict, timeout: float) -> int:
    print("+", " ".join(cmd), flush=True)
    try:
        return subprocess.run(cmd, cwd=cwd, env=env, timeout=timeout).returncode
    except subprocess.TimeoutExpired:
        print(f"::error::{' '.join(cmd)} passed its {timeout:.0f} s limit")
        return 124


def sanitizer_pass(args, kind: str) -> int:
    root = repo_root()
    config = load_config(root).get(kind, {})
    entries = config.get("crate", [])
    if args.crates:
        wanted = set(args.crates.split(","))
        entries = [e for e in entries if e.get("name") in wanted]
    failures, ran = [], 0
    for entry in entries:
        crate = entry["name"]
        if not (root / CRATES / crate / "Cargo.toml").is_file():
            print(f"fuzzctl {kind}: {crate} is not a crate here; skipped")
            continue
        pkg = package_name(root, crate)
        env = dict(os.environ)
        env.update({k: str(v) for k, v in config.get("env", {}).items()})
        env.update({k: str(v) for k, v in entry.get("env", {}).items()})
        if kind == "miri":
            tests = verification_tests(root, crate)
            selectors = [["--test", name] for name in tests]
            if entry.get("lib_filter") and _src_mentions(root / CRATES / crate / "src", entry["lib_filter"]):
                selectors.append(["--lib", "--", entry["lib_filter"]])
            if not selectors:
                print(f"fuzzctl miri: {crate} has no differential or regression test yet; skipped")
                continue
            cmds = []
            for sel in selectors:
                if sel[0] == "--lib":
                    cmds.append(["cargo", "+nightly", "miri", "test", "-p", pkg, "--lib", *sel[1:]])
                else:
                    cmds.append(["cargo", "+nightly", "miri", "test", "-p", pkg, *sel])
        else:
            env["RUSTFLAGS"] = (env.get("RUSTFLAGS", "") + " -Zsanitizer=thread").strip()
            env["RUSTDOCFLAGS"] = (env.get("RUSTDOCFLAGS", "") + " -Zsanitizer=thread").strip()
            env.setdefault("CARGO_TARGET_DIR", str(root / "cmux-tui" / "target" / "tsan"))
            filt = entry.get("filter", "")
            cmds = [["cargo", "+nightly", "test", "-Zbuild-std", "--target", args.triple, "-p", pkg,
                     *entry.get("args", ["--lib"]), "--",
                     *([filt] if filt else []),
                     *[a for sk in config.get("skip", []) + entry.get("skip", []) for a in ("--skip", sk)]]]
        for cmd in cmds:
            ran += 1
            code = _run_logged(cmd, root / "cmux-tui", env, args.timeout)
            if code != 0:
                failures.append(f"{crate}: {' '.join(cmd[2:])} exit {code}")
                print(f"::error title={kind} {crate}::{' '.join(cmd)} exited {code}")
    print(f"fuzzctl {kind}: {ran} run(s), {len(failures)} failed")
    for f in failures:
        print("  " + f)
    return 1 if failures else 0


def _glob_regex(glob: str) -> "re.Pattern":
    import re
    out, i = "", 0
    while i < len(glob):
        if glob.startswith("**/", i):
            out, i = out + "(?:.*/)?", i + 3
        elif glob.startswith("**", i):
            out, i = out + ".*", i + 2
        elif glob[i] == "*":
            out, i = out + "[^/]*", i + 1
        elif glob[i] == "?":
            out, i = out + "[^/]", i + 1
        else:
            out, i = out + re.escape(glob[i]), i + 1
    return re.compile("^" + out + "$")


def check_router() -> int:
    root = repo_root()
    config = json.loads((root / "scripts/ci/pr_router.json").read_text())["callees"].get("fuzz-pr.yml", {})
    globs = [_glob_regex(g) for g in config.get("affects", [])]
    missing = sorted({t.crate for t in discover(root)
                      if not any(g.match(f"{t.crate_dir}/src/lib.rs") for g in globs)})
    for crate in missing:
        print(f"::error title=fuzz routing::{CRATES}/{crate} has fuzz targets but scripts/ci/pr_router.json's "
              f"fuzz-pr.yml affects does not cover {CRATES}/{crate}/**: add it (and the same line to `paths`)")
    print(f"fuzzctl check-router: {len(missing)} crate(s) with fuzz targets not routed")
    return 1 if missing else 0


def _src_mentions(src: Path, needle: str) -> bool:
    """Whether any .rs file under src holds needle (a cheap stand-in for "a test name matches the filter")."""
    for f in src.rglob("*.rs"):
        try:
            if needle in f.read_text(encoding="utf-8", errors="replace"):
                return True
        except OSError:
            continue
    return False


def deep(args) -> int:
    """The proptests at the scheduled job's case count."""
    root = repo_root()
    crates = sorted(p.parent.parent.name for p in (root / CRATES).glob("*/tests/*.rs")
                    if p.stem.startswith(("differential_", "fuzz_regression")))
    lib_filters = {e["name"]: e["lib_filter"] for e in load_config(root).get("deep", {}).get("crate", [])
                   if e.get("lib_filter")}
    env = dict(os.environ, PROPTEST_CASES=str(args.cases))
    failures, ran = [], 0
    for crate in sorted(set(crates) | set(lib_filters)):
        if not (root / CRATES / crate / "Cargo.toml").is_file():
            continue
        pkg = package_name(root, crate)
        cmds = [["cargo", "test", "--release", "-p", pkg, "--test", name] for name in verification_tests(root, crate)]
        if crate in lib_filters:
            if _src_mentions(root / CRATES / crate / "src", lib_filters[crate]):
                cmds.append(["cargo", "test", "--release", "-p", pkg, "--lib", "--", lib_filters[crate]])
            else:
                # A release build of a large crate (acpmux: 32 min) to run zero tests is the whole job's time.
                print(f"fuzzctl deep: no `{lib_filters[crate]}` test in {crate}/src yet; its --lib pass skipped")
        for cmd in cmds:
            ran += 1
            code = _run_logged(cmd, root / "cmux-tui", env, args.timeout)
            if code != 0:
                failures.append(f"{crate}: {' '.join(cmd[2:])} exit {code}")
                print(f"::error title=proptest {crate}::{' '.join(cmd)} exited {code} at PROPTEST_CASES={args.cases}")
    print(f"fuzzctl deep: {ran} run(s), {len(failures)} failed")
    for f in failures:
        print("  " + f)
    return 1 if failures else 0


# ---- cli ----------------------------------------------------------------------------------------------------

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    ls = sub.add_parser("list")
    ls.add_argument("--changed-from")
    ls.add_argument("--json", action="store_true")
    r = sub.add_parser("run")
    group = r.add_mutually_exclusive_group()
    group.add_argument("--seconds", type=int, default=0)
    group.add_argument("--budget", type=int, default=0)
    r.add_argument("--changed-from")
    r.add_argument("--sanitizer", default="address", choices=["address", "none", "memory", "thread", "leak"])
    r.add_argument("--ub", action="store_true")
    r.add_argument("--out", default=os.environ.get("RUNNER_TEMP", "/tmp") + "/fuzz-out")
    r.add_argument("--target-dir")
    r.add_argument("--promote", action="store_true")
    r.add_argument("--input-timeout", type=int, default=10)
    r.add_argument("--rss-mb", type=int, default=4096)
    r.add_argument("--build-timeout", type=int, default=1800)
    r.add_argument("--tmin-runs", type=int, default=2000)
    for name in ("miri", "tsan"):
        s = sub.add_parser(name)
        s.add_argument("--crates")
        s.add_argument("--timeout", type=int, default=3600)
        s.add_argument("--triple", default="x86_64-unknown-linux-gnu")
    sub.add_parser("check-router")
    sw = sub.add_parser("swift-suites", help="the [swift] suites whose file is in the tree, comma-separated")
    d = sub.add_parser("deep")
    d.add_argument("--cases", type=int, default=100000)
    d.add_argument("--timeout", type=int, default=3600)
    args = parser.parse_args(argv)
    if args.cmd == "deep":
        return deep(args)
    if args.cmd == "check-router":
        return check_router()
    if args.cmd == "swift-suites":
        root = repo_root()
        swift = load_config(root).get("swift", {})
        tests = root / swift.get("package", "Packages/macOS/CmuxNext") / "Tests"
        present = [s for s in swift.get("suites", []) if next(tests.glob(f"*/{s}.swift"), None)]
        for s in swift.get("suites", []):
            if s not in present:
                print(f"fuzzctl swift-suites: {s} is not in the tree; skipped", file=sys.stderr)
        print(",".join(present))
        return 0
    if args.cmd == "list":
        targets = select(repo_root(), args.changed_from)
        if args.json:
            print(json.dumps({"targets": [asdict(t) for t in targets],
                              "crates": sorted({t.crate for t in targets}),
                              "needs_ghostty": any(t.needs_ghostty for t in targets)}))
        else:
            for t in targets:
                print(f"{t.crate}\t{t.target}\t{'ghostty' if t.needs_ghostty else '-'}")
        return 0
    if args.cmd == "run":
        if not args.seconds and not args.budget:
            args.seconds = 10
        return run(args)
    return sanitizer_pass(args, args.cmd)


if __name__ == "__main__":
    sys.exit(main())
