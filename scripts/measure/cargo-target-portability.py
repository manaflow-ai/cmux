#!/usr/bin/env python3
"""Measure fresh Cargo units after restoring a dependency-only target on Linux.

Run at an open PR head with:
  cmux-ci test --setup rust --timeout 300 -- python3 scripts/measure/cargo-target-portability.py
"""

from __future__ import annotations

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import tomllib

ROOT = Path(__file__).resolve().parents[2]
TOOLCHAIN = ROOT / "cmux-tui/rust-toolchain.toml"
PACKAGE = """[package]
name = "cache-probe"
version = "0.1.0"
edition = "2021"

[workspace]
exclude = ["vendor/local-dep"]

[dependencies]
itoa = "=1.0.18"
libsqlite3-sys = { version = "=0.37.0", features = ["bundled"] }
local-dep = { path = "vendor/local-dep" }
"""
SOURCE = """fn main() {
    let version = unsafe { libsqlite3_sys::sqlite3_libversion_number() };
    assert!(version >= 3040000);
    println!("{} {}", itoa::Buffer::new().format(version), local_dep::value());
}
"""
LOCAL_PACKAGE = """[package]
name = "local-dep"
version = "0.1.0"
edition = "2021"
"""


def populate(project: Path, value: int) -> None:
    (project / "src").mkdir(parents=True)
    (project / "Cargo.toml").write_text(PACKAGE, encoding="utf-8")
    (project / "src/main.rs").write_text(SOURCE, encoding="utf-8")
    local = project / "vendor/local-dep"
    (local / "src").mkdir(parents=True)
    (local / "Cargo.toml").write_text(LOCAL_PACKAGE, encoding="utf-8")
    source = local / "src/lib.rs"
    source.write_text(f"pub fn value() -> u8 {{ {value} }}\n", encoding="utf-8")
    # An older source mtime must still rebuild the local dependency.
    os.utime(source, (1, 1))


def keys(checkout: Path, cargo_home: Path, portable: bool) -> dict[str, str]:
    cmd = ["bash", "scripts/ci/cargo-build-r2-keys.sh", "cmux-tui", "cache-probe", str(portable).lower()]
    result = subprocess.check_output(
        cmd, cwd=ROOT, text=True, timeout=15,
        env={**os.environ, "RUNNER_OS": "Linux", "GITHUB_WORKSPACE": str(checkout), "CARGO_HOME": str(cargo_home)},
    )
    return dict(line.split("=", 1) for line in result.splitlines())


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--offline-registry", type=Path, help="seed registry index and archives from a local cache")
    args = parser.parse_args()
    channel = tomllib.loads(TOOLCHAIN.read_text(encoding="utf-8"))["toolchain"]["channel"]
    cargo = ["rustup", "run", channel, "cargo"]
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CARGO_", "RUSTFLAGS", "RUSTC_"))}
    env.update(RUSTC_WRAPPER="", RUSTC_WORKSPACE_WRAPPER="", CARGO_INCREMENTAL="0",
               LIBSQLITE3_FLAGS="-USQLITE_ENABLE_MEMORY_MANAGEMENT",
               CARGO_LOG="cargo::core::compiler::fingerprint=info")

    def run(command: list[str], project: Path, cargo_home: Path) -> subprocess.CompletedProcess[str]:
        result = subprocess.run(cargo + command, cwd=project, env={**env, "CARGO_HOME": str(cargo_home)},
                                capture_output=True, text=True, timeout=120)
        if result.returncode:
            raise RuntimeError(f"cargo {' '.join(command)}: {result.stderr}")
        return result

    def build(case: str, project: Path, cargo_home: Path) -> tuple[dict, int]:
        start = time.monotonic()
        run_result = run(["build", "--offline", "--locked", "--message-format=json"], project, cargo_home)
        elapsed = round(time.monotonic() - start, 3)
        artifacts = [row for line in run_result.stdout.splitlines() if
                     (row := json.loads(line)).get("reason") == "compiler-artifact"]
        dependencies = [row for row in artifacts if row["target"]["name"] not in {"cache-probe", "local_dep"}]
        output = subprocess.check_output([project / "target/debug/cache-probe"], text=True, timeout=10)
        sqlite, local = map(int, output.split())
        return {
            "case": case,
            "seconds": elapsed,
            "fresh_dep_units": sum(row["fresh"] for row in dependencies),
            "compiled_dep_units": sum(not row["fresh"] for row in dependencies),
            "path_to_source_changed": run_result.stderr.count("dirty: PathToSourceChanged"),
            "sqlite_version": sqlite,
        }, local

    with tempfile.TemporaryDirectory(prefix="cargo-target-portability.") as tmp:
        root = Path(tmp)
        original, moved = root / "seed/checkout", root / "moved/checkout"
        seed_home, moved_home = root / "seed/cargo", root / "moved/cargo"
        old = keys(original, seed_home, portable=False)
        assert old["target-key"] != keys(moved, seed_home, portable=False)["target-key"]
        portable = keys(original, seed_home, portable=True)
        assert portable["legacy-key"] == old["target-key"]
        assert portable["target-key"] == keys(moved, seed_home, portable=True)["target-key"]
        assert portable["target-key"] != keys(original, moved_home, portable=True)["target-key"]

        populate(original, 0)
        if args.offline_registry:
            for kind in ("index", "cache"):
                shutil.copytree(args.offline_registry / kind, seed_home / "registry" / kind, copy_function=os.link)
            run(["generate-lockfile", "--offline"], original, seed_home)
        else:
            run(["fetch"], original, seed_home)
        cold, local = build("cold", original, seed_home)
        assert local == 0 and cold["compiled_dep_units"] > 0 and cold["fresh_dep_units"] == 0, cold
        lock = (original / "Cargo.lock").read_bytes()
        metadata = root / "metadata.json"
        metadata.write_text(run(["metadata", "--no-deps", "--format-version", "1", "--locked", "--offline"],
                                original, seed_home).stdout, encoding="utf-8")
        subprocess.run(
            [sys.executable, "-I", str(ROOT / "scripts/ci/cargo_target_strip.py"), str(original / "target"),
             "--cargo-metadata", str(metadata), "--cargo-lock", str(original / "Cargo.lock")],
            check=True,
        )
        target_archive = root / "target.tar"
        with tarfile.open(target_archive, "w") as archive:
            archive.add(original / "target", arcname="target")
        registry = root / "registry"
        seed_home.joinpath("registry").rename(registry)
        shutil.rmtree(original)
        shutil.rmtree(seed_home)

        results = [cold]
        for case, project, cargo_home in (
            ("same-checkout", original, seed_home),
            ("moved-checkout", moved, seed_home),
            ("moved-cargo-home", original, moved_home),
            ("both-moved", moved, moved_home),
        ):
            populate(project, 1)
            (project / "Cargo.lock").write_bytes(lock)
            for kind in ("index", "cache"):
                shutil.copytree(registry / kind, cargo_home / "registry" / kind, copy_function=os.link)
            with tarfile.open(target_archive) as archive:
                archive.extractall(project, filter="data")
            row, local = build(case, project, cargo_home)
            assert row["sqlite_version"] == cold["sqlite_version"] and local == 1, row
            expected = cold["compiled_dep_units"] if cargo_home == seed_home else 0
            assert row["fresh_dep_units"] == expected, row
            results.append(row)
            shutil.rmtree(project)
            shutil.rmtree(cargo_home)
        print("CARGO-TARGET-PORTABILITY " + json.dumps(results), flush=True)


if __name__ == "__main__":
    main()
