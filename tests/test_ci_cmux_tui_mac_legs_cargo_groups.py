#!/usr/bin/env python3
"""The cmux-tui macOS legs built on a Mac run their cargo invocations at once when the Mac has the memory.

.github/workflows/cmux-tui-build-package.yml builds the aarch64-apple-darwin leg of a tree on a
free owned mini when one is idle ("Build cmux-tui (native)"; x86_64-apple-darwin on main in
"Build cmux-tui (macOS cross)"). Those steps ran their six cargo builds one after another, so
each fat-LTO link (one core) ran alone: the mini legs of 2026-11-17/18 took 42.1, 53.7, and
62.5 and 65.0 min (cancelled by the job timeout), against 13-15 min (p50) for the same target
built on Linux, whose step runs the groups at once through scripts/ci/cargo-groups.sh. The NEXT
nightly waits for that tree at "Bundle the cmux-tui client": run 44243166776 waited 37.9 min
there for the 53.7 min mini leg of run 44240874997, and nightlies that waited 45 min on a
cancelled mini leg failed.

At once needs memory: on a 16 GB mini the six builds at once ran out of it (11 GB of swap,
critical pressure at 14 min, review of cmux#46073), where one after another took 33.8 min with a
largest process of 10.9 GB. So scripts/ci/cmux-tui-mac-cargo-builds.sh reads hw.memsize at run
time and runs them at once only at 40 GiB or more (the 48 GB minis), else one after another as
before.

At once also needs cores: a 48 GB mini admitted with 3 (CMUX_CI_CPU_BUDGET=3, CARGO_BUILD_JOBS=3)
ran the six groups at once in 2h01m (run 44947539922), cmux-tui-core and acpmux compiling in both
heavy groups' target directories over 3 time-sliced cores. So the script runs them at once only with
a CPU budget of 8 or more (CMUX_CI_CPU_BUDGET, else hw.ncpu), else one after another in one target
directory, where the heavy builds share what they build alike.

When running concurrently via scripts/ci/cargo-groups.sh (both scripts/ci/cmux-tui-mac-cargo-builds.sh
and scripts/ci/macos-cross.sh cmd_all), acpmux-standalone is folded into group 1 alongside cmux-tui
(mirroring the Linux musl legs, #67153) so the acpmux crate and its ~600 shared deps compile once
instead of twice. The two giant LTO bin links (cmux_tui, acpmux_standalone) take cargo-groups.sh's
giant lock below 64 GiB, and per-binary CAS hits omit acpmux-standalone from group 1 and restore it
afterwards via scripts/cmux-next/tui_binary_cas.py.

This runs each Mac build step's own script (and scripts/ci/macos-cross.sh all) with a fake cargo
that takes SLEEP seconds per call and a fake sysctl that reports FAKE_MEMSIZE and FAKE_NCPU, and
checks that:
- with 48 GiB and 8 or more cores the step folds acpmux-standalone into group 1 (5 cargo groups)
  and takes about one call's time, not the sum of five (the groups run at once);
- with 16 GiB, under 8 cores (CMUX_CI_CPU_BUDGET first, else hw.ncpu), or when sysctl cannot
  say, no two cargo calls overlap (one after another, 6 calls) and all build in one target directory;
- every binary and its .dSYM (CARGO_PROFILE_RELEASE_SPLIT_DEBUGINFO=packed) ends in
  target/<triple>/release, where "Stage binary" and the dSYM upload read them;
- acpmux is staged from acpmux-standalone, with the package-qualified shipping features for the target;
- CAS hits omit acpmux-standalone from group 1 and restore the binary, acpmux alias, and .dSYM;
- CARGO_GROUPS_GIANTS="cmux_tui acpmux_standalone" engages cargo-giant-lock.sh below 64 GiB.

lane = "manual" (no new CI tests, Lawrence 2026-10-23, lifted 2026-11-18).
Run: python3 tests/test_ci_cmux_tui_mac_legs_cargo_groups.py
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

TESTS = Path(__file__).resolve().parent
ROOT = TESTS.parent
sys.path.insert(0, str(TESTS))
import importlib.util as _gfe_util  # noqa: E402  private copy, never registered (PRIVATE_COPIES, tests/test_script_module_loads.py)
_gfe_spec = _gfe_util.spec_from_file_location("git_fixture_env", Path(__file__).resolve().parent / "git_fixture_env.py")
git_fixture_env = _gfe_util.module_from_spec(_gfe_spec)
_gfe_spec.loader.exec_module(git_fixture_env)
import workflow_jobs  # noqa: E402

WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-build-package.yml"
SLEEP = 2.0
CONCURRENT_CALLS = 5  # (cmux-tui+acpmux-standalone), cmux-holder, cmux-app-host, cmux-relay, chatmux-relay
SEQUENTIAL_CALLS = 6  # cmux-tui, cmux-holder, cmux-app-host, cmux-relay, chatmux-relay, acpmux-standalone
BINARIES = ("cmux-tui", "cmux-tui-hook", "cmux-tui-host", "cmux-holder", "cmux-app-host",
            "cmux-relay", "chatmux-relay", "acpmux-standalone")

FAKE_SYSCTL = r"""#!/usr/bin/env bash
# Fake sysctl: `sysctl -n hw.memsize` prints FAKE_MEMSIZE and `sysctl -n hw.ncpu` FAKE_NCPU; an
# empty value fails as on Linux.
case "$*" in
  "-n hw.memsize") v=${FAKE_MEMSIZE:-} ;;
  "-n hw.ncpu") v=${FAKE_NCPU:-} ;;
  *) v="" ;;
esac
[[ -n "$v" ]] || { echo "sysctl: unknown oid '$*'" >&2; exit 1; }
echo "$v"
"""
GIB = 1024 ** 3

FAKE_CARGO = r"""#!/usr/bin/env bash
# Fake cargo: `cargo build [-p PKG]... [--bin B]... [--manifest-path M] --release --locked --target T [--features=F]`.
set -euo pipefail
[[ "$1" == build ]] || { echo "fake cargo: unexpected $*" >&2; exit 2; }
shift
pkgs=() target="" bins=() features="" manifest=""
while (($#)); do
  case "$1" in
    -p) pkgs+=("$2"); shift ;;
    --bin) bins+=("$2"); shift ;;
    --target) target=$2; shift ;;
    --manifest-path) manifest=$2; shift ;;
    --features=*) features=${1#--features=} ;;
    --release|--locked|--timings) ;;
    *) echo "fake cargo: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
[[ -n "$target" ]] || { echo "fake cargo: no --target" >&2; exit 2; }
if ((${#bins[@]} == 0)); then
  if [[ "$manifest" == *rust-agent-screen-detection/Cargo.toml ]]; then
    bins=("cmux-agent-screen-detection")
  elif ((${#pkgs[@]} > 0)); then
    bins=("${pkgs[0]}")
  fi
fi
if ((${#pkgs[@]} > 0)); then
  pkg_label=$(IFS=,; echo "${pkgs[*]}")
else
  pkg_label=$(IFS=,; echo "${bins[*]}")
fi
out="${CARGO_TARGET_DIR:-$PWD/target}/$target/release"
mkdir -p "$out"
echo "$pkg_label $(date +%s.%N) start" >> "$FAKE_CARGO_LOG"
if [[ -n "${FAKE_CARGO_ENV_LOG:-}" ]]; then
  bins_csv=$(IFS=,; echo "${bins[*]}")
  printf 'pkgs=%s bins=%s features=%s heavy=%s lock=%s giants=%s wrapper=%s\n' \
    "$pkg_label" "$bins_csv" "$features" \
    "${CARGO_GROUPS_HEAVY:-}" "${CARGO_GROUPS_LOCK_GIANTS:-}" \
    "${CARGO_GROUPS_GIANTS:-}" "${RUSTC_WRAPPER:-}" \
    >> "$FAKE_CARGO_ENV_LOG"
fi
sleep "$FAKE_CARGO_SLEEP"
for b in "${bins[@]}"; do
  printf '%s features=%s commit=%s\n' "$b" "$features" "${CMUX_TUI_BUILD_COMMIT:-}" > "$out/$b"
  chmod +x "$out/$b"
  if [[ "${CARGO_PROFILE_RELEASE_SPLIT_DEBUGINFO:-}" == packed ]]; then
    mkdir -p "$out/$b.dSYM/Contents/Resources/DWARF"
    echo "$b" > "$out/$b.dSYM/Contents/Resources/DWARF/$b"
  fi
done
echo "$pkg_label $(date +%s.%N) end" >> "$FAKE_CARGO_LOG"
"""

FAKE_FLOCK = r"""#!/usr/bin/env bash
exit 0
"""


def step(name: str) -> dict:
    found = [s for s in workflow_jobs.jobs(WORKFLOW)["build"]["steps"] if s.get("name") == name]
    assert len(found) == 1, f"one step named {name!r}, found {len(found)}"
    return found[0]


def git(repo: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True,
                   env=git_fixture_env.fixture_env(os.environ.copy()))


def make_repo(root: Path) -> None:
    for d in (root, root / "ghostty-next"):
        d.mkdir(parents=True, exist_ok=True)
        git(d, "init", "-q")
        (d / "README").write_text("x\n")
        git(d, "add", "README")
        git(d, "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "x")
    (root / "scripts" / "ci").mkdir(parents=True)
    for script in (
        "cargo-groups.sh",
        "cargo-giant-lock.sh",
        "acpmux-build-features.sh",
        "cmux-tui-mac-cargo-builds.sh",
        "cmux-tui-release-profile.sh",
        "macos-cross.sh",
        "stage-agent-detector.sh",
    ):
        if not (ROOT / "scripts" / "ci" / script).exists():
            continue  # the base before the memory gate has no such script
        shutil.copy2(ROOT / "scripts" / "ci" / script, root / "scripts" / "ci" / script)
    cas_src = ROOT / "scripts" / "cmux-next" / "tui_binary_cas.py"
    if cas_src.exists():
        (root / "scripts" / "cmux-next").mkdir(parents=True)
        shutil.copy2(cas_src, root / "scripts" / "cmux-next" / "tui_binary_cas.py")
    for crate in ("acpmux", "acpmux-standalone"):
        manifest = root / "cmux-tui" / "crates" / crate / "Cargo.toml"
        manifest.parent.mkdir(parents=True)
        shutil.copy2(ROOT / "cmux-tui" / "crates" / crate / "Cargo.toml", manifest)


def expected_features(root: Path, triple: str) -> str:
    out = subprocess.run(
        ["bash", str(root / "scripts" / "ci" / "acpmux-build-features.sh"),
         "crates/acpmux-standalone/Cargo.toml", triple, "acpmux-standalone"],
        cwd=root / "cmux-tui", check=True, capture_output=True, text=True).stdout.strip()
    return out.removeprefix("--features=")


def make_acpmux_cas_hit(tmp: Path, triple: str, *, include_dsym: bool = True) -> tuple[Path, Path]:
    cas_dir = tmp / "tui-binary-cas"
    shim_dir = cas_dir / "shim"
    shim_dir.mkdir(parents=True, exist_ok=True)
    restored_dir = cas_dir / "restored" / "acpmux-standalone"
    bin_path = restored_dir / "bin" / "acpmux-standalone"
    bin_path.parent.mkdir(parents=True, exist_ok=True)
    bin_path.write_text("cas-restored acpmux-standalone\n", encoding="utf-8")
    bin_path.chmod(0o755)
    hit_entry: dict[str, str] = {
        "binary": "acpmux-standalone",
        "key": "cmux-tui-bin-cas-v1-test",
        "restored_bin": str(bin_path),
        "stage_alias": "acpmux",
    }
    if include_dsym:
        dsym_dir = restored_dir / "dsym" / "acpmux-standalone.dSYM"
        dwarf = dsym_dir / "Contents" / "Resources" / "DWARF" / "acpmux-standalone"
        dwarf.parent.mkdir(parents=True, exist_ok=True)
        dwarf.write_text("cas-restored-dsym\n", encoding="utf-8")
        hit_entry["restored_dsym"] = str(dsym_dir)
    state_path = cas_dir / "state.json"
    state_path.write_text(json.dumps({
        "target": triple,
        "hits": {"acpmux-standalone": hit_entry},
        "misses": ["cmux-tui", "cmux-tui-hook", "cmux-tui-host"],
        "keys": {},
    }), encoding="utf-8")
    return state_path, shim_dir


def find_bash4() -> str | None:
    candidates = [shutil.which("bash"), "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/bin/bash"]
    for cand in candidates:
        if not cand or not os.access(cand, os.X_OK):
            continue
        out = subprocess.run([cand, "-c", "echo ${BASH_VERSINFO[0]}"], capture_output=True, text=True)
        if out.returncode == 0 and out.stdout.strip().isdigit() and int(out.stdout.strip()) >= 4:
            return cand
    return None


class MacLegsRunCargoAtOnce(unittest.TestCase):
    def run_step(self, name: str, triple: str, memsize: int | None = 48 * GIB,
                 sleep: float = SLEEP, ncpu: int | None = 12,
                 budget: str | None = None, preread: bool = False,
                 extra_env: dict[str, str] | None = None,
                 install_flock: bool = False,
                 prepare_repo=None) -> tuple[float, Path, str, str, str, str, str]:
        script = str(step(name)["run"]).replace("${{ matrix.build_target }}", triple)
        self.assertNotIn("${{", script, "the step reads an expression this test does not fill")
        tmp = Path(tempfile.mkdtemp(prefix="mac-legs-"))
        self.addCleanup(shutil.rmtree, tmp, True)
        root = tmp / "repo"
        make_repo(root)
        if preread:
            manifest = root / "cmux-tui/crates/cmux-launch-preread/Cargo.toml"
            manifest.parent.mkdir(parents=True)
            manifest.write_text('[package]\nname = "cmux-launch-preread"\n')
        if prepare_repo is not None:
            prepare_repo(root, tmp)
        bindir = tmp / "bin"
        bindir.mkdir()
        (bindir / "cargo").write_text(FAKE_CARGO)
        (bindir / "cargo").chmod(0o755)
        (bindir / "sysctl").write_text(FAKE_SYSCTL)
        (bindir / "sysctl").chmod(0o755)
        if install_flock:
            (bindir / "flock").write_text(FAKE_FLOCK)
            (bindir / "flock").chmod(0o755)
        log = tmp / "cargo.log"
        env_log = tmp / "cargo-env.log"
        env = git_fixture_env.fixture_env({
            **os.environ,
            "PATH": f"{bindir}{os.pathsep}{os.environ['PATH']}",
            "RUNNER_OS": "macOS",
            "RUNNER_TEMP": str(tmp),
            "CMUX_TUI_DISTRIBUTION_VERSION": "0.0.0-test",
            "PACKAGE_NPM": "false",
            "FAKE_CARGO_SLEEP": str(sleep),
            "FAKE_MEMSIZE": "" if memsize is None else str(memsize),
            "FAKE_NCPU": "" if ncpu is None else str(ncpu),
            "FAKE_CARGO_LOG": str(log),
            "FAKE_CARGO_ENV_LOG": str(env_log),
        })
        for key in ("CARGO_TARGET_DIR", "CARGO_BUILD_JOBS", "GITHUB_ACTIONS", "CMUX_CI_CPU_BUDGET",
                    "TUI_BIN_CAS_STATE", "TUI_BIN_CAS_SHIM_DIR", "CARGO_GROUPS_HEAVY",
                    "CARGO_GROUPS_LOCK_GIANTS", "CARGO_GROUPS_GIANTS", "RUSTC_WRAPPER"):
            env.pop(key, None)
        if budget is not None:
            env["CMUX_CI_CPU_BUDGET"] = budget
        if extra_env:
            env.update(extra_env)
        started = time.monotonic()
        done = subprocess.run(["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", script],
                              cwd=root / "cmux-tui", env=env, capture_output=True, text=True)
        took = time.monotonic() - started
        self.assertEqual(done.returncode, 0, f"{name} failed:\n{done.stdout}\n{done.stderr}")
        return (
            took,
            root / "cmux-tui" / "target" / triple / "release",
            log.read_text(),
            expected_features(root, triple),
            env_log.read_text(),
            done.stdout,
            done.stderr,
        )

    def check(self, name: str, triple: str, memsize: int | None = 48 * GIB, ncpu: int | None = 12,
              budget: str | None = None) -> None:
        valid_budget = budget is not None and budget.isdigit() and int(budget) > 0
        cpus = int(budget) if valid_budget else (ncpu or 0)
        concurrent = memsize is not None and memsize >= 40 * GIB and cpus >= 8
        took, release, log, features, _, _, _ = self.run_step(
            name, triple, memsize, SLEEP if concurrent else 0.2, ncpu, budget
        )
        expected_calls = CONCURRENT_CALLS if concurrent else SEQUENTIAL_CALLS
        self.assertEqual(log.count(" start"), expected_calls, log)
        if concurrent:
            self.assertIn("cmux-tui,acpmux-standalone ", log,
                          "concurrent Mac leg did not fold acpmux-standalone into group 1")
            self.assertFalse(any(line.startswith("acpmux-standalone ") for line in log.splitlines()),
                             f"acpmux-standalone ran in its own cargo group instead of group 1:\n{log}")
            # One after another this is CONCURRENT_CALLS * SLEEP (10 s); at once about SLEEP plus setup.
            self.assertLess(took, (CONCURRENT_CALLS - 1) * SLEEP,
                            f"{name} took {took:.1f} s for {CONCURRENT_CALLS} cargo calls of {SLEEP} s each with "
                            f"{memsize / GIB:.0f} GiB: they ran one after another, not at once (scripts/ci/cargo-groups.sh)")
        else:
            events = [(float(t), kind) for _, t, kind in (line.split() for line in log.splitlines())]
            events.sort()
            running = peak = 0
            for _, kind in events:
                running += 1 if kind == "start" else -1
                peak = max(peak, running)
            mem = "no hw.memsize" if memsize is None else f"hw.memsize {memsize}"
            mem += f", {cpus} cores"
            self.assertEqual(peak, 1, f"{name} ran {peak} cargo builds at once with {mem}: a 16 GB mini "
                             "runs out of memory that way, and 3 cores took 2h01m (run 44947539922) "
                             "(scripts/ci/cmux-tui-mac-cargo-builds.sh)\n" + log)
            groups = release.parent.parent / "groups"
            self.assertFalse(groups.exists(), f"{name} built in per-group target dirs ({groups}) one after "
                             "another: the heavy builds then compile cmux-tui-core and acpmux twice")
        for b in BINARIES:
            self.assertTrue((release / b).is_file(), f"{name}: no {b} in {release}")
            self.assertTrue((release / f"{b}.dSYM" / "Contents" / "Resources" / "DWARF" / b).is_file(),
                            f"{name}: no {b}.dSYM in {release} (the dSYM upload reads target/<triple>/release/*.dSYM)")
        acpmux = (release / "acpmux").read_text()
        self.assertTrue(acpmux.startswith("acpmux-standalone "), acpmux)
        self.assertIn(f"features={features}", acpmux)
        self.assertNotIn("commit=\n", acpmux, "CMUX_TUI_BUILD_COMMIT did not reach cargo")

    def test_preread_is_its_own_group_on_native_and_cross_macos_legs(self) -> None:
        for name, triple in (("Build cmux-tui (native)", "aarch64-apple-darwin"),
                             ("Build cmux-tui (macOS cross)", "x86_64-apple-darwin")):
            for mem in (16 * GIB, 48 * GIB):
                with self.subTest(name=name, mem=mem):
                    _, release, log, _, _, _, _ = self.run_step(name, triple, mem, sleep=0, preread=True)
                    base_calls = CONCURRENT_CALLS if mem >= 40 * GIB else SEQUENTIAL_CALLS
                    self.assertEqual(log.count(" start"), base_calls + 1)
                    self.assertIn("cmux-launch-preread ", log)
                    self.assertTrue((release / "cmux-launch-preread").is_file())

    def test_concurrent_mac_leg_folds_acpmux_into_group1_with_giant_lock(self) -> None:
        with tempfile.TemporaryDirectory(prefix="mac-giant-lock-") as td:
            tmp = Path(td)
            meminfo_48 = tmp / "meminfo_48"
            meminfo_48.write_text(f"MemTotal: {48 * 1048576} kB\nMemAvailable: {48 * 1048576} kB\n")
            meminfo_96 = tmp / "meminfo_96"
            meminfo_96.write_text(f"MemTotal: {96 * 1048576} kB\nMemAvailable: {96 * 1048576} kB\n")

            _, _, _, features, env_log_48, _, _ = self.run_step(
                "Build cmux-tui (native)", "aarch64-apple-darwin", 48 * GIB, sleep=0,
                install_flock=True,
                extra_env={
                    "CARGO_GROUPS_PROC_CGROUP": str(tmp / "no-cgroup"),
                    "CARGO_GROUPS_MEMINFO": str(meminfo_48),
                },
            )
            lead_lines = [ln for ln in env_log_48.splitlines() if ln.startswith("pkgs=cmux-tui,acpmux-standalone ")]
            self.assertEqual(len(lead_lines), 1, env_log_48)
            lead = lead_lines[0]
            self.assertIn("bins=cmux-tui,cmux-tui-hook,cmux-tui-host,acpmux-standalone ", lead)
            self.assertIn(f"features={features} ", lead)
            self.assertIn("heavy=1 ", lead)
            self.assertIn("lock=1 ", lead)
            self.assertIn("giants=cmux_tui acpmux_standalone ", lead)
            self.assertTrue(lead.endswith("cargo-giant-lock.sh"), lead)

            _, _, _, _, env_log_96, _, _ = self.run_step(
                "Build cmux-tui (native)", "aarch64-apple-darwin", 48 * GIB, sleep=0,
                install_flock=True,
                extra_env={
                    "CARGO_GROUPS_PROC_CGROUP": str(tmp / "no-cgroup"),
                    "CARGO_GROUPS_MEMINFO": str(meminfo_96),
                },
            )
            lead_96 = [ln for ln in env_log_96.splitlines() if ln.startswith("pkgs=cmux-tui,acpmux-standalone ")][0]
            self.assertIn("wrapper=", lead_96)
            self.assertFalse(lead_96.endswith("cargo-giant-lock.sh"), lead_96)

    def test_mac_leg_cas_hit_omits_acpmux_from_group1_and_restores_binary_and_dsym(self) -> None:
        triple = "aarch64-apple-darwin"
        for mem in (48 * GIB, 16 * GIB):
            for mode in ("state", "shim_dir"):
                with self.subTest(mem=mem, mode=mode), tempfile.TemporaryDirectory(prefix="mac-cas-") as td:
                    state_path, shim_dir = make_acpmux_cas_hit(Path(td), triple, include_dsym=True)
                    extra_env = (
                        {"TUI_BIN_CAS_STATE": str(state_path)}
                        if mode == "state"
                        else {"TUI_BIN_CAS_SHIM_DIR": str(shim_dir)}
                    )
                    _, release, log, _, env_log, stdout, _ = self.run_step(
                        "Build cmux-tui (native)", triple, mem, sleep=0, extra_env=extra_env
                    )
                    self.assertIn("[tui-binary-cas] HIT acpmux-standalone -> omitted", stdout)
                    self.assertEqual(log.count(" start"), CONCURRENT_CALLS, log)
                    self.assertNotIn("acpmux-standalone", log)
                    self.assertIn("pkgs=cmux-tui bins=cmux-tui,cmux-tui-hook,cmux-tui-host ", env_log)
                    self.assertEqual((release / "acpmux-standalone").read_text(), "cas-restored acpmux-standalone\n")
                    self.assertEqual((release / "acpmux").read_text(), "cas-restored acpmux-standalone\n")
                    self.assertEqual(
                        (release / "acpmux-standalone.dSYM/Contents/Resources/DWARF/acpmux-standalone").read_text(),
                        "cas-restored-dsym\n",
                    )

    def test_stale_warm_group_acpmux_dsym_does_not_clobber_group1_fresh_dsym(self) -> None:
        triple = "aarch64-apple-darwin"

        def seed_stale_warm_groups(root: Path, _tmp: Path) -> None:
            stale_dir = root / f"cmux-tui/target/groups/7/{triple}/release/acpmux-standalone.dSYM/Contents/Resources/DWARF"
            stale_dir.mkdir(parents=True)
            (stale_dir / "acpmux-standalone").write_text("STALE_WARM_DSYM\n", encoding="utf-8")
            stale_link_dir = root / f"cmux-tui/target/groups/6/{triple}/release"
            stale_link_dir.mkdir(parents=True)
            (stale_link_dir / "acpmux-standalone.dSYM").symlink_to("deps/nonexistent-stale.dSYM")

        _, release, _, _, _, _, _ = self.run_step(
            "Build cmux-tui (native)", triple, 48 * GIB, sleep=0, prepare_repo=seed_stale_warm_groups
        )
        fresh_dwarf = release / "acpmux-standalone.dSYM/Contents/Resources/DWARF/acpmux-standalone"
        self.assertEqual(fresh_dwarf.read_text(), "acpmux-standalone\n",
                         "stale target/groups/7 acpmux-standalone.dSYM clobbered group 1's fresh dSYM")
        target_root = release.parent.parent
        self.assertFalse((target_root / f"groups/7/{triple}/release/acpmux-standalone.dSYM").exists())
        self.assertFalse((target_root / f"groups/6/{triple}/release/acpmux-standalone.dSYM").is_symlink())
        # Active groups' dSYMs are still gathered normally.
        self.assertEqual((release / "cmux-holder.dSYM/Contents/Resources/DWARF/cmux-holder").read_text(),
                         "cmux-holder\n")

    def test_cas_restore_into_failure_falls_back_to_cargo_build_on_mac_and_cross(self) -> None:
        triple = "aarch64-apple-darwin"
        failing_cas_stub = (
            "#!/usr/bin/env python3\n"
            "import sys\n"
            "if len(sys.argv) > 1 and sys.argv[1] == 'is-hit':\n"
            "    sys.exit(0)\n"
            "if len(sys.argv) > 1 and sys.argv[1] == 'restore-into':\n"
            "    sys.stderr.write('simulated restore-into failure\\n')\n"
            "    sys.exit(1)\n"
            "sys.exit(2)\n"
        )

        # 1. Native Mac script (cmux-tui-mac-cargo-builds.sh)
        with tempfile.TemporaryDirectory(prefix="mac-cas-fallback-") as td:
            state_path, _ = make_acpmux_cas_hit(Path(td), triple, include_dsym=True)

            def install_failing_cas(root: Path, _tmp: Path) -> None:
                cas_py = root / "scripts/cmux-next/tui_binary_cas.py"
                cas_py.write_text(failing_cas_stub, encoding="utf-8")

            _, release, log, features, env_log, stdout, stderr = self.run_step(
                "Build cmux-tui (native)", triple, 48 * GIB, sleep=0,
                extra_env={"TUI_BIN_CAS_STATE": str(state_path)},
                prepare_repo=install_failing_cas,
            )
            self.assertIn("[tui-binary-cas] HIT acpmux-standalone -> omitted", stdout)
            self.assertIn("restore-into failed for acpmux-standalone; falling back to cargo build", stderr)
            self.assertEqual(log.count(" start"), CONCURRENT_CALLS + 1, log)
            self.assertIn("pkgs=cmux-tui bins=cmux-tui,cmux-tui-hook,cmux-tui-host ", env_log)
            self.assertIn(f"pkgs=acpmux-standalone bins=acpmux-standalone features={features} ", env_log)
            acpmux_text = (release / "acpmux").read_text()
            self.assertTrue(acpmux_text.startswith("acpmux-standalone "), acpmux_text)
            self.assertIn(f"features={features}", acpmux_text)
            self.assertEqual(
                (release / "acpmux-standalone.dSYM/Contents/Resources/DWARF/acpmux-standalone").read_text(),
                "acpmux-standalone\n",
            )

        # 2. Darwin-on-Linux cross script (macos-cross.sh all)
        bash_bin = find_bash4()
        with tempfile.TemporaryDirectory(prefix="cross-cas-fallback-") as td:
            tmp = Path(td)
            root = tmp / "repo"
            make_repo(root)
            (root / "scripts/cmux-next/tui_binary_cas.py").write_text(failing_cas_stub, encoding="utf-8")
            (root / "first-party-apps" / "cloud" / "server").mkdir(parents=True)
            xc_root = tmp / "xc"
            tbd = xc_root / "sysroot/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation.tbd"
            tbd.parent.mkdir(parents=True)
            tbd.write_text("--- !tapi-tbd\n")
            bindir = tmp / "bin"
            bindir.mkdir()
            (bindir / "cargo").write_text(FAKE_CARGO)
            (bindir / "cargo").chmod(0o755)
            (bindir / "flock").write_text(FAKE_FLOCK)
            (bindir / "flock").chmod(0o755)
            (bindir / "zig").write_text("#!/usr/bin/env bash\nexit 0\n")
            (bindir / "zig").chmod(0o755)

            mc_script = root / "scripts/ci/macos-cross.sh"
            if bash_bin is None:
                text = mc_script.read_text(encoding="utf-8")
                text = text.replace(
                    "declare -A MIN_OS=([aarch64-apple-darwin]=11.0 [x86_64-apple-darwin]=10.12)",
                    'min_os_of() { case "$1" in aarch64-*) echo 11.0 ;; x86_64-*) echo 10.12 ;; esac; }',
                )
                text = text.replace('"${MIN_OS[$t]}"', '"$(min_os_of "$t")"')
                mc_script.write_text(text, encoding="utf-8")

            state_path, _ = make_acpmux_cas_hit(tmp, triple, include_dsym=False)
            meminfo = tmp / "meminfo"
            meminfo.write_text(f"MemTotal: {48 * 1048576} kB\nMemAvailable: {48 * 1048576} kB\n")
            log = tmp / "cargo.log"
            env_log = tmp / "cargo-env.log"
            env = git_fixture_env.fixture_env({
                **os.environ,
                "PATH": f"{bindir}{os.pathsep}{os.environ['PATH']}",
                "XC_ROOT": str(xc_root),
                "XC_TARGETS": triple,
                "XC_CARGO_TARGET_DIR": str(tmp / "target-all"),
                "TUI_BIN_CAS_STATE": str(state_path),
                "FAKE_CARGO_SLEEP": "0",
                "FAKE_CARGO_LOG": str(log),
                "FAKE_CARGO_ENV_LOG": str(env_log),
                "CARGO_GROUPS_PROC_CGROUP": str(tmp / "no-cgroup"),
                "CARGO_GROUPS_MEMINFO": str(meminfo),
            })
            for key in ("CARGO_TARGET_DIR", "CARGO_BUILD_JOBS", "GITHUB_ACTIONS",
                        "TUI_BIN_CAS_SHIM_DIR", "CARGO_GROUPS_HEAVY",
                        "CARGO_GROUPS_LOCK_GIANTS", "CARGO_GROUPS_GIANTS", "RUSTC_WRAPPER"):
                env.pop(key, None)

            done = subprocess.run(
                [bash_bin or "/bin/bash", str(mc_script), "all", "deadbeef", "cafebabe", "0.0.0-test"],
                cwd=root, env=env, capture_output=True, text=True,
            )
            self.assertEqual(done.returncode, 0, f"macos-cross.sh fallback failed:\n{done.stdout}\n{done.stderr}")
            self.assertIn("[tui-binary-cas] HIT acpmux-standalone -> omitted from Darwin lead cargo group", done.stdout)
            self.assertIn("restore-into failed for acpmux-standalone; falling back to cargo build", done.stderr)
            features = expected_features(root, triple)
            self.assertEqual(log.read_text().count(" start"), 9, log.read_text())
            self.assertIn(f"pkgs=acpmux-standalone bins=acpmux-standalone features={features} ", env_log.read_text())
            staged_acpmux = (xc_root / "linux" / f"cmux-tui-acpmux-{triple}").read_text()
            self.assertTrue(staged_acpmux.startswith("acpmux-standalone "), staged_acpmux)
            self.assertIn(f"features={features}", staged_acpmux)
            self.assertIn("commit=deadbeef", staged_acpmux)

    def test_macos_cross_all_folds_acpmux_into_group1_with_giant_lock_and_cas_hit(self) -> None:
        triple = "aarch64-apple-darwin"
        bash_bin = find_bash4()
        for scenario in ("miss_48g", "miss_96g", "cas_hit"):
            with self.subTest(scenario=scenario), tempfile.TemporaryDirectory(prefix="macos-cross-all-") as td:
                tmp = Path(td)
                root = tmp / "repo"
                make_repo(root)
                (root / "first-party-apps" / "cloud" / "server").mkdir(parents=True)
                xc_root = tmp / "xc"
                tbd = xc_root / "sysroot/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation.tbd"
                tbd.parent.mkdir(parents=True)
                tbd.write_text("--- !tapi-tbd\n")
                bindir = tmp / "bin"
                bindir.mkdir()
                (bindir / "cargo").write_text(FAKE_CARGO)
                (bindir / "cargo").chmod(0o755)
                (bindir / "flock").write_text(FAKE_FLOCK)
                (bindir / "flock").chmod(0o755)
                (bindir / "zig").write_text("#!/usr/bin/env bash\nexit 0\n")
                (bindir / "zig").chmod(0o755)

                mc_script = root / "scripts/ci/macos-cross.sh"
                if bash_bin is None:
                    # Stock macOS /bin/bash is 3.2 (no `declare -A`); shim MIN_OS in the temp copy
                    # so this test still exercises cmd_all end-to-end on macOS dev machines.
                    text = mc_script.read_text(encoding="utf-8")
                    text = text.replace(
                        "declare -A MIN_OS=([aarch64-apple-darwin]=11.0 [x86_64-apple-darwin]=10.12)",
                        'min_os_of() { case "$1" in aarch64-*) echo 11.0 ;; x86_64-*) echo 10.12 ;; esac; }',
                    )
                    text = text.replace('"${MIN_OS[$t]}"', '"$(min_os_of "$t")"')
                    mc_script.write_text(text, encoding="utf-8")

                mem_gib = 96 if scenario == "miss_96g" else 48
                meminfo = tmp / "meminfo"
                meminfo.write_text(f"MemTotal: {mem_gib * 1048576} kB\nMemAvailable: {mem_gib * 1048576} kB\n")
                log = tmp / "cargo.log"
                env_log = tmp / "cargo-env.log"
                env = git_fixture_env.fixture_env({
                    **os.environ,
                    "PATH": f"{bindir}{os.pathsep}{os.environ['PATH']}",
                    "XC_ROOT": str(xc_root),
                    "XC_TARGETS": triple,
                    "XC_CARGO_TARGET_DIR": str(tmp / "target-all"),
                    "FAKE_CARGO_SLEEP": "0",
                    "FAKE_CARGO_LOG": str(log),
                    "FAKE_CARGO_ENV_LOG": str(env_log),
                    "CARGO_GROUPS_PROC_CGROUP": str(tmp / "no-cgroup"),
                    "CARGO_GROUPS_MEMINFO": str(meminfo),
                })
                for key in ("CARGO_TARGET_DIR", "CARGO_BUILD_JOBS", "GITHUB_ACTIONS",
                            "TUI_BIN_CAS_STATE", "TUI_BIN_CAS_SHIM_DIR", "CARGO_GROUPS_HEAVY",
                            "CARGO_GROUPS_LOCK_GIANTS", "CARGO_GROUPS_GIANTS", "RUSTC_WRAPPER"):
                    env.pop(key, None)
                if scenario == "cas_hit":
                    _, shim_dir = make_acpmux_cas_hit(tmp, triple, include_dsym=False)
                    env["TUI_BIN_CAS_SHIM_DIR"] = str(shim_dir)

                done = subprocess.run(
                    [bash_bin or "/bin/bash", str(mc_script), "all", "deadbeef", "cafebabe", "0.0.0-test"],
                    cwd=root, env=env, capture_output=True, text=True,
                )
                self.assertEqual(done.returncode, 0, f"macos-cross.sh all ({scenario}) failed:\n{done.stdout}\n{done.stderr}")

                log_text = log.read_text()
                env_text = env_log.read_text()
                # 8 groups: lead + holder + app-host + browser-host + cloud + detector + cmux-relay + chatmux-relay
                self.assertEqual(log_text.count(" start"), 8, log_text)
                staged_dir = xc_root / "linux"
                for staged in (
                    f"cmux-tui-{triple}",
                    f"cmux-tui-hook-{triple}",
                    f"cmux-tui-host-{triple}",
                    f"cmux-tui-holder-{triple}",
                    f"cmux-tui-app-host-{triple}",
                    f"cmux-tui-browser-host-{triple}",
                    f"cmux-tui-cloud-server-{triple}",
                    f"cmux-tui-agent-screen-detection-{triple}",
                    f"cmux-tui-acpmux-{triple}",
                    f"cmux-relay-{triple}",
                    f"chatmux-relay-{triple}",
                ):
                    self.assertTrue((staged_dir / staged).is_file(), f"missing staged {staged}")

                features = expected_features(root, triple)
                if scenario == "cas_hit":
                    self.assertIn("[tui-binary-cas] HIT acpmux-standalone -> omitted from Darwin lead cargo group", done.stdout)
                    self.assertNotIn("acpmux-standalone", log_text)
                    self.assertEqual((staged_dir / f"cmux-tui-acpmux-{triple}").read_text(),
                                     "cas-restored acpmux-standalone\n")
                else:
                    lead_lines = [ln for ln in env_text.splitlines() if ln.startswith("pkgs=cmux-tui,acpmux-standalone ")]
                    self.assertEqual(len(lead_lines), 1, env_text)
                    lead = lead_lines[0]
                    self.assertIn("bins=cmux-tui,cmux-tui-hook,cmux-tui-host,acpmux-standalone ", lead)
                    self.assertIn(f"features={features} ", lead)
                    self.assertIn("heavy=1 ", lead)
                    self.assertIn("lock=1 ", lead)
                    self.assertIn("giants=cmux_tui acpmux_standalone ", lead)
                    if scenario == "miss_48g":
                        self.assertTrue(lead.endswith("cargo-giant-lock.sh"), lead)
                    else:
                        self.assertFalse(lead.endswith("cargo-giant-lock.sh"), lead)
                    acpmux_text = (staged_dir / f"cmux-tui-acpmux-{triple}").read_text()
                    self.assertTrue(acpmux_text.startswith("acpmux-standalone "), acpmux_text)
                    self.assertIn(f"features={features}", acpmux_text)

    def test_preread_staging_clears_stale_files_and_requires_present_crate_output(self) -> None:
        script = str(step("Stage binary")["run"])
        script = script[script.index('rm -f "dist/cmux-tui-launch-preread-'):
                        script.index("# The bundled agent screen detector")]
        for triple in ("aarch64-apple-darwin", "x86_64-apple-darwin", "x86_64-unknown-linux-musl"):
            for crate, binary in ((False, False), (False, True), (True, False), (True, True)):
                with self.subTest(triple=triple, crate=crate, binary=binary), tempfile.TemporaryDirectory() as temp:
                    root = Path(temp)
                    output = root / f"dist/cmux-tui-launch-preread-{triple}"
                    output.parent.mkdir()
                    output.write_text("stale")
                    if crate:
                        manifest = root / "cmux-tui/crates/cmux-launch-preread/Cargo.toml"
                        manifest.parent.mkdir(parents=True)
                        manifest.touch()
                    if binary:
                        built = root / f"cmux-tui/target/{triple}/release/cmux-launch-preread"
                        built.parent.mkdir(parents=True)
                        built.write_text("new")
                    done = subprocess.run(["bash", "-euc", script.replace("${{ matrix.target }}", triple)],
                                          cwd=root, env={**os.environ, "STAGE_TARGET": triple},
                                          capture_output=True, text=True)
                    wanted = crate and triple.endswith("-apple-darwin")
                    self.assertEqual(done.returncode == 0, not wanted or binary, done.stderr)
                    self.assertEqual(output.exists(), wanted and binary)
                    if output.exists():
                        self.assertEqual(output.read_text(), "new")

    def test_native_leg_runs_its_cargo_builds_at_once(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin")

    def test_mac_cross_leg_runs_its_cargo_builds_at_once(self) -> None:
        self.check("Build cmux-tui (macOS cross)", "x86_64-apple-darwin")

    def test_native_leg_on_16_gib_runs_its_cargo_builds_one_after_another(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", 16 * GIB)

    def test_mac_cross_leg_on_16_gib_runs_its_cargo_builds_one_after_another(self) -> None:
        self.check("Build cmux-tui (macOS cross)", "x86_64-apple-darwin", 16 * GIB)

    def test_native_leg_at_40_gib_runs_its_cargo_builds_at_once(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", 40 * GIB)

    def test_native_leg_just_under_40_gib_runs_its_cargo_builds_one_after_another(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", 40 * GIB - 1)

    def test_native_leg_without_hw_memsize_runs_its_cargo_builds_one_after_another(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", None)

    def test_native_leg_with_a_cpu_budget_of_3_runs_its_cargo_builds_one_after_another(self) -> None:
        # Run 44947539922: 48 GiB, CMUX_CI_CPU_BUDGET=3, at once took 2h01m.
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", 48 * GIB, budget="3")

    def test_mac_cross_leg_with_a_cpu_budget_of_3_runs_its_cargo_builds_one_after_another(self) -> None:
        self.check("Build cmux-tui (macOS cross)", "x86_64-apple-darwin", 48 * GIB, budget="3")

    def test_native_leg_with_a_cpu_budget_of_8_runs_its_cargo_builds_at_once(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", 48 * GIB, ncpu=4, budget="8")

    def test_native_leg_with_a_cpu_budget_of_7_runs_its_cargo_builds_one_after_another(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", 48 * GIB, ncpu=14, budget="7")

    def test_native_leg_without_a_budget_on_4_cores_runs_its_cargo_builds_one_after_another(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", 48 * GIB, ncpu=4)

    def test_native_leg_with_a_bad_budget_falls_back_to_hw_ncpu(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", 48 * GIB, ncpu=12, budget="0")

    def test_native_leg_without_hw_ncpu_runs_its_cargo_builds_one_after_another(self) -> None:
        self.check("Build cmux-tui (native)", "aarch64-apple-darwin", 48 * GIB, ncpu=None)


if __name__ == "__main__":
    unittest.main()
