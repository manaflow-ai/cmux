#!/usr/bin/env python3
"""Measure complete Cargo target reuse for the two shipped Linux build legs."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import sys
import shutil
import subprocess
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

LEGS = {
    "build-linux": ("x86_64-unknown-linux-musl", "Build cmux-tui (Linux cross)", "cmux-tui"),
    "build": ("aarch64-apple-darwin", "Build the macOS binaries on Linux (no Apple SDK)", "."),
}
WORKFLOW = ".github/workflows/cmux-tui-build-package.yml"


def workflow_step(workflow, name, target):
    step = re.search(
        rf"^      - name: {re.escape(name)}\n(.*?)(?=^      - |^  \S|\Z)",
        workflow, re.M | re.S,
    )
    if not step:
        raise ValueError(f"workflow step missing: {name}")
    body = re.search(r"^        run: \|\n((?:^          [^\n]*\n|^\n)+)", step[1], re.M)
    if not body:
        raise ValueError(f"workflow step has no literal run block: {name}")
    values = {
        "matrix.target": target, "matrix.build_target": target, "matrix.ext": "",
        "matrix.compatibility_target": target.replace("-linux-musl", "-linux-gnu"),
        "runner.os": "Linux",
    }
    return gh_expressions.STRIPPED.sub(lambda match: values[match[1]], body[1])


def git(repo, *args):
    return subprocess.check_output(["git", "-C", repo, *args], text=True).strip()


def quote(path):
    return shlex.quote(str(path))


def sha256(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def benchmark(args, output, work, receipt, save):
    target, build_step, build_dir = LEGS[args.leg]
    repo = work / "src"
    cargo_home = work / "cargo"
    runner_temp = work / "runner-temp"
    runner_temp.mkdir()
    target_dir = repo / "cmux-tui" / "target"
    archive = work / "deps.tar.zst"
    delta = work / "delta"
    stamp = work / "stamp"
    warm = work / "complete"
    metadata = work / "metadata.json"
    manifest = target_dir / ".cmux-testbox-source-mtimes.tsv"
    no_mount = work / "absent-warm-mount"
    env = {
        key: value for key, value in os.environ.items()
        if key not in ("BASH_ENV", "ENV", "RUSTFLAGS", "CARGO_ENCODED_RUSTFLAGS",
                       "CMUX_GHOSTTY_SRC", "ACPMUX_BUNDLED_APP_ASSETS_DIR")
        and not key.startswith(("RUSTC_WRAPPER", "RUSTC_WORKSPACE_WRAPPER", "SCCACHE_",
                                "CMUX_TESTBOX_"))
    }
    env.update(
        CARGO_HOME=str(cargo_home), CARGO_TARGET_DIR=str(target_dir),
        RUSTUP_HOME=str(runner_temp / "rustup"),
        PATH=f"{cargo_home}/bin:{Path.home()}/.cargo/bin:{env['PATH']}",
        RUNNER_TEMP=str(runner_temp), GITHUB_WORKSPACE=str(repo),
        GITHUB_ENV=str(work / "job.env"), GITHUB_PATH=str(work / "job.path"),
        GITHUB_OUTPUT=str(work / "job.output"), GHOSTTY_ZIG_SOURCE="ghostty-next",
        LTO="fat", RELEASE_PROFILE="nightly", DEV_PROFILE="false", PACKAGE_NPM="false",
        BUILD_CMUX_RD="true", BUILD_AGENT_PLUGIN="true", STAGE_TARGET=target,
        AGENT_PLUGIN_CROSS="true", AGENT_PLUGIN_TARGET=target, RUNNER_OS="Linux",
        XC_TARGETS=target, XC_CARGO_TARGET_DIR=str(target_dir), XC_SDK_VERSION="26.5",
        WARM_TARGET=target, WARM_DISK=str(no_mount), POOL_DISK=str(no_mount),
        MACOS_STUBS_REF="", ZIG_LOCAL_CACHE_DIR=str(work / "zig-local"),
        ZIG_GLOBAL_CACHE_DIR=str(work / "zig-global"),
        ZIG_FORCE_LOCAL_INSTALL="1", ZIG_INSTALL_ROOT=str(work / "zig"),
    )
    cpuinfo = runner_temp / "benchmark-target-cpu"
    cpuinfo.write_text(f"model name\t: zig -Dtarget={target}\nflags\t: {target}\n")
    env["CMUX_TESTBOX_CPUINFO"] = str(cpuinfo)
    receipt.update(
        target=target,
        cargo_home=str(cargo_home),
        target_dir=str(target_dir),
        runner_class=os.environ.get("RUNNER_LABELS") or os.environ.get("RUNNER_GROUP") or "unknown",
        runner_name=os.environ.get("RUNNER_NAME") or platform.node(),
    )

    def run(name, command, cwd=repo):
        log = output / f"{name}.log"
        entry = {"command": command, "cwd": str(cwd), "log": log.name,
                 "load_start": os.getloadavg()[0]}
        receipt["stages"][name] = entry
        save()
        print(f"{name}: started", flush=True)
        start = time.monotonic()
        with log.open("w") as stream:
            result = subprocess.run(
                ["bash", "--noprofile", "--norc", "-eo", "pipefail", "-c", command],
                cwd=cwd, env=env, stdout=stream, stderr=subprocess.STDOUT,
            )
        elapsed = time.monotonic() - start
        entry.update(seconds=round(elapsed, 3), exit=result.returncode,
                     load_end=os.getloadavg()[0])
        save()
        print(f"{name}: {elapsed:.2f}s exit={result.returncode}", flush=True)
        if result.returncode:
            tail = subprocess.check_output(["tail", "-n", "18", log], text=True, errors="replace")
            entry["rerun"] = f"cd {cwd} && {command}"
            receipt["failure"] = {
                "stage": name, "command": command, "cwd": str(cwd),
                "log": log.name, "returncode": result.returncode,
                "rerun": entry["rerun"],
            }
            save()
            raise RuntimeError(f"{name} exited {result.returncode}\n{tail}")
        return elapsed

    run("source-fetch", f"""
        git init -q {quote(repo)}
        git -C {quote(repo)} remote add origin https://github.com/manaflow-ai/cmux.git
        git -C {quote(repo)} fetch --no-tags --depth=1 --filter=blob:none origin \
            {args.parent_ref} {args.source_ref}
    """, work)
    parents = git(repo, "cat-file", "commit", args.source_ref).split("\n\n", 1)[0].splitlines()
    if f"parent {args.parent_ref}" not in parents:
        raise ValueError("source must directly follow parent")
    changed = git(repo, "diff", "--name-only", args.parent_ref, args.source_ref).splitlines()
    receipt["source_changed_paths"] = changed
    receipt["changed_rust_files"] = sum(
        path.startswith("cmux-tui/") and path.endswith(".rs") for path in changed
    )
    if not receipt["changed_rust_files"]:
        raise ValueError("pair changes no cmux-tui Rust source")
    for path in ("cmux-tui/Cargo.lock", "cmux-tui/rust-toolchain.toml", ".cargo/config.toml",
                 "ghostty-next", "webviews", ".node-version", WORKFLOW, "scripts/ci/macos-cross.sh",
                 "cmux-tui/crates/cmux-tailnet/go-version"):
        if git(repo, "rev-parse", f"{args.parent_ref}:{path}") != git(repo, "rev-parse", f"{args.source_ref}:{path}"):
            raise ValueError(f"pair changes benchmark setup input {path}")

    workflow = git(repo, "show", f"{args.source_ref}:{WORKFLOW}") + "\n"
    build = workflow_step(workflow, build_step, target)
    if args.leg == "build-linux":
        # Both trials use only the seeds made in this job.
        mount = "disk=/home/runner/cmux-tui-fat-warm"
        if build.count(mount) != 1:
            raise ValueError("Linux warm mount assignment changed")
        build = build.replace(mount, 'disk="$WARM_DISK"')
        plugin = workflow_step(workflow, "Build agent screen-detection plugin", target)
    stage = workflow_step(workflow, "Stage binary", target)
    run("checkout-parent", f"""
        git checkout -q --detach {args.parent_ref}
        bash scripts/ci/init-submodule.sh ghostty-next
    """)
    run("toolchain-setup", """
        bash scripts/ci/apt-ensure.sh binutils clang libclang-dev musl-tools pkg-config zstd
        ./scripts/install-zig-ci.sh
        cd cmux-tui
        rust_pin="$(python3 -c 'import tomllib; print(tomllib.load(open("rust-toolchain.toml", "rb"))["toolchain"]["channel"])')"
        if ! rustup target list --installed --toolchain "$rust_pin" | grep -Fx "$STAGE_TARGET"; then
            RUSTUP_HOME="$RUNNER_TEMP/rustup" rustup toolchain install "$rust_pin" --profile minimal --target "$STAGE_TARGET"
            echo "RUSTUP_HOME=$RUNNER_TEMP/rustup" >> "$GITHUB_ENV"
        fi
    """)
    paths = Path(env["GITHUB_PATH"])
    env["PATH"] = ":".join(paths.read_text().splitlines() + [env["PATH"]])
    for line in Path(env["GITHUB_ENV"]).read_text().splitlines():
        key, sep, value = line.partition("=")
        if sep and key in ("CMUX_ZIG", "RUSTUP_HOME"):
            env[key] = value
    if args.leg == "build-linux":
        run("setup-zigbuild", workflow_step(workflow, "Install cargo-zigbuild", target), repo / build_dir)
    else:
        run("setup-go", """
            pin="$(cat cmux-tui/crates/cmux-tailnet/go-version)"
            if [[ "$(GOTOOLCHAIN=local go version 2>/dev/null || true)" != "go version go$pin linux/amd64" ]]; then
                curl -fSsL --retry 3 --max-time 120 'https://go.dev/dl/?mode=json&include=all' -o "$RUNNER_TEMP/go-releases.json"
                archive="go$pin.linux-amd64.tar.gz"
                digest="$(python3 -c 'import json,sys; print(next(f["sha256"] for r in json.load(open(sys.argv[1])) for f in r["files"] if f["filename"] == sys.argv[2]))' "$RUNNER_TEMP/go-releases.json" "$archive")"
                cd "$RUNNER_TEMP"
                curl -fSsL --retry 3 --max-time 180 "https://go.dev/dl/$archive" -o "$archive"
                printf '%s  %s\\n' "$digest" "$archive" | sha256sum -c -
                tar -xzf "$archive"
                echo "$RUNNER_TEMP/go/bin" >> "$GITHUB_PATH"
            fi
        """)
        env["PATH"] = ":".join(list(reversed(paths.read_text().splitlines())) + [env["PATH"]])
        env["GOTOOLCHAIN"] = "local"
        run("setup-darwin", workflow_step(workflow, "Install the macOS cross toolchain", target))
    run("setup-pane", """
        node_pin="$(cat .node-version)"
        if [[ "$(node --version 2>/dev/null || true)" != "v$node_pin" ]]; then
            cd "$RUNNER_TEMP"
            base="node-v$node_pin-linux-x64"
            addr="https://nodejs.org/dist/v$node_pin"
            curl -fSsL --retry 3 --max-time 120 -o "$base.tar.xz" "$addr/$base.tar.xz"
            curl -fSsL --retry 3 --max-time 60 -o SHASUMS256.txt "$addr/SHASUMS256.txt"
            awk -v f="$base.tar.xz" '$2 == f' SHASUMS256.txt | sha256sum -c -
            tar -xf "$base.tar.xz"
            export PATH="$RUNNER_TEMP/$base/bin:$PATH"
            cd "$GITHUB_WORKSPACE"
        fi
        scripts/cmux-next/private-bun.sh
        export PATH="$(paste -sd: "$GITHUB_PATH"):$PATH"
    """ + workflow_step(workflow, "Build the production pane into the daemon package", target))
    for line in Path(env["GITHUB_ENV"]).read_text().splitlines():
        key, sep, value = line.partition("=")
        if sep and key in ("ACPMUX_BUNDLED_APP_ASSETS_DIR", "CMUX_ZIG", "BUN_TMPDIR"):
            env[key] = value
    run("toolchain-identity", """
        rustc -Vv
        cargo --version
        zig version
        if [[ "$STAGE_TARGET" == *-apple-darwin ]]; then go version; fi
        df -h .
        grep -E 'MemTotal|MemAvailable' /proc/meminfo
    """, repo / "cmux-tui")

    def build_tree(revision, stage_name):
        if git(repo, "rev-parse", "HEAD") != revision:
            raise RuntimeError(f"{stage_name}: checkout moved")
        env["CMUX_TUI_DISTRIBUTION_VERSION"] = f"0.0.0-r2.sha-{revision}"
        seconds = run(stage_name, build, repo / build_dir)
        if args.leg == "build-linux":
            seconds += run(f"{stage_name}-plugin", plugin, repo / build_dir)
        return seconds

    # Prime P using the production seed sequence. The cold dependency build is
    # stripped into the dependency archive, then the stamp bounds the parent
    # workspace delta. Both measured seeds are materialized before either S
    # build below.
    build_tree(args.parent_ref, "prime-dependencies")
    run("prepare-dependency-archive", f"""
        cargo metadata --locked --no-deps --format-version=1 \
            --manifest-path Cargo.toml > {quote(metadata)}
        python3 -I ../scripts/ci/cargo_target_strip.py {quote(target_dir)} \
            --cargo-metadata {quote(metadata)}
        tar -C {quote(target_dir)} -I 'zstd -T2 -3' -cf {quote(archive)} .
        touch {quote(stamp)}
    """, repo / "cmux-tui")
    build_tree(args.parent_ref, "prime-parent-workspace")
    run("prepare-parent-seeds", f"""
        scripts/ci/cargo-target-delta.sh pack {quote(target_dir)} {quote(stamp)} {quote(delta)} {target}
        python3 -I scripts/blacksmith-testbox-source-mtimes.py record {quote(repo)} {quote(manifest)}
        mv {quote(target_dir)} {quote(warm)}
        # pack and apply use hard links. Give the measured baseline its own files.
        cp -a --reflink=auto {quote(delta)} {quote(work / "independent-delta")}
        git checkout -q --detach {args.source_ref}
    """)

    def measure(side, setup):
        build_seconds = build_tree(args.source_ref, f"{side}-build")
        stage_seconds = run(f"{side}-stage", stage)
        artifacts = {path.name: sha256(path) for path in sorted((repo / "dist").iterdir())
                     if path.is_file()}
        required = {
            f"cmux-tui-{target}", f"cmux-tui-hook-{target}",
            f"cmux-tui-host-{target}", f"cmux-tui-acpmux-{target}",
            f"cmux-tui-app-host-{target}", f"cmux-relay-{target}",
            f"chatmux-relay-{target}", f"cmux-tui-agent-screen-detection-{target}",
            f"cmux-agent-screen-detection-{target}",
        }
        if args.leg == "build-linux":
            required.update(("cmux-tui-rd-x86_64-unknown-linux-gnu",
                             "cmux-tui-rd-notices-x86_64-unknown-linux-gnu.md"))
        else:
            required.update((f"cmux-tui-cloud-server-{target}",
                             f"cmux-tui-browser-host-{target}",
                             f"cmux-tui-holder-{target}"))
        if required - artifacts.keys():
            raise RuntimeError(f"{side} missing staged files: {sorted(required - artifacts.keys())}")
        receipt["results"][side] = {
            "build_seconds": round(build_seconds, 3), "restore_seconds": round(setup, 3),
            "stage_seconds": round(stage_seconds, 3),
            "runner_minutes": round((setup + build_seconds + stage_seconds) / 60, 3),
            "artifact_sha256": artifacts,
        }
        save()
        shutil.rmtree(repo / "dist")

    measure("before", run("before-restore", f"""
        rm -rf {quote(target_dir)}
        mkdir {quote(target_dir)}
        tar --zstd -C {quote(target_dir)} -xf {quote(archive)}
        scripts/ci/cargo-target-delta.sh apply {quote(target_dir)} {quote(work / "independent-delta")} {quote(stamp)} {target}
    """))
    shutil.rmtree(target_dir)
    measure("after", run("after-restore", f"""
        ln -s {quote(warm)} {quote(target_dir)}
        python3 -I scripts/blacksmith-testbox-source-mtimes.py restore {quote(repo)} {quote(manifest)}
    """))
    before, after = (receipt["results"][side] for side in ("before", "after"))
    receipt["artifact_hashes_match"] = before["artifact_sha256"] == after["artifact_sha256"]
    receipt["saved_runner_minutes"] = round(before["runner_minutes"] - after["runner_minutes"], 3)
    save()
    if not receipt["artifact_hashes_match"]:
        raise RuntimeError("before/after artifact hash maps differ")
    receipt["duress_load"] = {
        "max_1m_load_sample": round(max(
            entry[key]
            for entry in receipt["stages"].values()
            for key in ("load_start", "load_end")
        ), 3),
        "cpu_affinity": len(os.sched_getaffinity(0)),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--parent-ref", required=True)
    parser.add_argument("--source-ref", required=True)
    parser.add_argument("--leg", choices=LEGS, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    if any(not re.fullmatch(r"[a-f0-9]{40}", sha) for sha in (args.parent_ref, args.source_ref)):
        parser.error("both revisions must be full commit SHAs")
    output = args.output.resolve()
    output.mkdir(parents=True, exist_ok=True)
    receipt = {
        "parent_sha": args.parent_ref, "source_sha": args.source_ref,
        "leg": args.leg, "runner": platform.node(), "kernel": platform.release(),
        "cpu_affinity": len(os.sched_getaffinity(0)), "profile": "nightly", "lto": "fat",
        "status": "running", "stages": {}, "results": {},
        "before_seed": "local compressed stripped dependencies plus the parent workspace delta",
        "after_seed": "complete parent target plus recorded source mtimes",
    }

    def save():
        pending = output / "receipt.json.tmp"
        pending.write_text(json.dumps(receipt, indent=2, sort_keys=True) + "\n")
        pending.replace(output / "receipt.json")

    try:
        with tempfile.TemporaryDirectory(prefix="tui-tree-minutes-", dir=Path.cwd()) as temp:
            benchmark(args, output, Path(temp), receipt, save)
        receipt["status"] = "completed"
    except (OSError, RuntimeError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        receipt.update(status="failed", error=str(error))
    save()
    print(json.dumps(receipt, sort_keys=True), flush=True)
    return int(receipt["status"] != "completed")


if __name__ == "__main__":
    raise SystemExit(main())
