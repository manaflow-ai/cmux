"""Wiring checks for scripts/ci/toolchain-r2.sh (run by tests/test_ci_toolchain_r2.sh).

- Every "Restore pinned ..." step is followed directly by the setup-node (or scripts/ci/ensure-setup-node.sh) or setup-bun step it serves, for the
  same version, so the restore can never put one version down and the installer ask for another.
- Every Node or Bun version a restore step names (a literal) has a line in scripts/ci/toolchain-archives.sha256.
- Every exact-version setup step of the Freestyle-heavy workflows has its restore step.
- Every restore step in a Mac job sets TOOLCHAIN_R2_ALL "1" (on the step or the job): without it the restore skips
  a non-Freestyle runner, so on the self-hosted Macs setup-node reads GitHub's version manifest and the
  installation's hourly limit refuses it (Cloud chat proof runs 46236449453, 46245954782 on 2026-11-29).
- The Rust action restores before it installs; the seed workflow seeds every pin.
- In nightly.yml every setup-node step is followed directly by scripts/ci/ensure-setup-node.sh for the same version
  (setup-node can exit 0 with no Node on PATH), and a sparse checkout carries the scripts its restore and check run.
"""
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

import workflow_jobs  # noqa: E402
pins = (ROOT / "scripts/ci/toolchain-archives.sha256").read_text()
errors = []
restored = {}
RUN = re.compile(r"toolchain-r2\.sh\"? restore (node|bun) (\S+) \|\| true")
# The ensure script's path may be quoted (cloud-chat-proof.yml, #67574): `bash "$GITHUB_WORKSPACE/.../ensure-setup-node.sh" 24.22.1`.
ENSURE = re.compile(r"ensure-setup-node\.sh[\"']?\s+[\"']?([^\s\"']+)")
for text in ('bash "$GITHUB_WORKSPACE/scripts/ci/ensure-setup-node.sh" 24.22.1', "scripts/ci/ensure-setup-node.sh 24.22.1"):
    if not (m := ENSURE.search(text)) or m.group(1) != "24.22.1":
        errors.append(f"ENSURE does not read the version from {text!r}")
for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
    data = yaml.safe_load(path.read_text(encoding="utf-8")) or {}
    for job, body in (workflow_jobs.jobs(data).items() if data.get("jobs") else ()):
        steps = body.get("steps") or []
        for index, step in enumerate(steps):
            m = RUN.search(str(step.get("run", "")))
            if not m:
                continue
            kind, version = m.groups()
            nxt = steps[index + 1] if index + 1 < len(steps) else {}
            action = {"node": "actions/setup-node@", "bun": "oven-sh/setup-bun@"}[kind]
            key = {"node": "node-version", "bun": "bun-version"}[kind]
            where = f"{path.name}:{job}:{index}"
            # scripts/ci/ensure-setup-node.sh VERSION reads the same RUNNER_TOOL_CACHE/node/VERSION/ARCH; its path may be
            # quoted (`bash "$GITHUB_WORKSPACE/scripts/ci/ensure-setup-node.sh" 24.22.1`, cloud-chat-proof.yml #67574).
            ensure = ENSURE.search(str(nxt.get("run", ""))) if kind == "node" else None
            if action not in str(nxt.get("uses", "")) and not ensure:
                errors.append(f"{where}: the restore step is not followed by {action} or ensure-setup-node.sh")
                continue
            have = ensure.group(1) if ensure else str((nxt.get("with") or {}).get(key, "")).strip()
            if have != version.strip("'\""):
                errors.append(f"{where}: restores {kind} {version} but the next step sets up {have}")
            if re.fullmatch(r"\d+\.\d+\.\d+", version):
                name = f"node-v{version}-linux-x64.tar.gz" if kind == "node" else f"bun-v{version}-linux-x64.zip"
                if name not in pins:
                    errors.append(f"{where}: no pin for {name} in toolchain-archives.sha256")
            # Every label the job's runs-on can resolve to (matrix cells expanded) and each part nothing resolves
            # (`vars.CI_MAC_RUNNER`): a Mac route named in either needs the self-hosted restore.
            labels, unresolved = workflow_jobs.runs_on_values(body)
            on_mac = any(re.search(r"mac", label, re.I) for label in labels | unresolved)
            if on_mac and str(workflow_jobs.effective_env(data, body, step).get("TOOLCHAIN_R2_ALL", "")) != "1":
                errors.append(f"{where}: a Mac job's restore step without TOOLCHAIN_R2_ALL \"1\" (it skips the self-hosted Macs)")
            restored[(path.name, job)] = restored.get((path.name, job), 0) + 1
for wanted in (("ci-web.yml", None), ("cmux-next-pr-autofix.yml", "repair"), ("cmux-next.yml", None)):
    if not any(w == wanted[0] and (wanted[1] is None or j == wanted[1]) for (w, j) in restored):
        errors.append(f"no restore step in {wanted}")

rust = (ROOT / ".github/actions/setup-cmux-tui-rust/action.yml").read_text()
if not (0 <= rust.find("toolchain-r2.sh") < rust.find("Ensure rustup is available") < rust.find("Install pinned Rust toolchain")):
    errors.append("setup-cmux-tui-rust does not restore the toolchain before it ensures rustup and installs")
if "toolchain-r2.sh seed all" not in (ROOT / ".github/workflows/cmux-next-fast-tier-seed.yml").read_text():
    errors.append("nothing seeds the toolchains")

# The Unix package legs must use exactly the seeded target-aware bundle, not one
# compiler archive per target. Test the actual restore shell with an offline
# transport shim (including old overlays, native requests and unseeded targets).
restore_step = next(
    step for step in yaml.safe_load(rust)["runs"]["steps"]
    if step["name"] == "Restore the pinned Rust toolchain from the CI cache bucket"
)
seed_job = workflow_jobs.jobs(ROOT / ".github/workflows/cmux-next-fast-tier-seed.yml")["toolchains"]
seed_step = next(step for step in seed_job["steps"] if step.get("name") == "Save the complete Unix cross-target Rust bundle")
bundle = restore_step["env"]["UNIX_RUST_BUNDLE_TARGETS"]
assert seed_step["env"]["TOOLCHAIN_R2_RUST_TARGETS"] == bundle
assert set(bundle.split()) == {
    "wasm32-unknown-unknown", "aarch64-apple-darwin", "x86_64-apple-darwin",
    "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl",
}
assert restore_step["env"]["REQUESTED_RUST_TARGETS"] == "${{ inputs.targets }}"
assert "next-cache-writer" in workflow_jobs.environment_values(seed_job)[0]
assert "refs/heads/feat-cmux-next" in seed_job["if"]
assert seed_job["permissions"] == {"contents": "read"}

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    action_path = root / ".github/actions/setup-cmux-tui-rust"
    action_path.mkdir(parents=True)
    helper = root / "scripts/ci/toolchain-r2.sh"
    helper.parent.mkdir(parents=True)
    helper.write_text(
        '#!/bin/bash\n'
        'printf "%s|%s\\n" "$1" "${TOOLCHAIN_R2_RUST_TARGETS:-}" >> "$CALL_LOG"\n'
        'if [[ "$1" == key ]]; then\n'
        '  [[ "$OLD_OVERLAY" != true ]] || exit 2\n'
        '  echo Linux-X64/toolchain-rust-targets-test-v2\n'
        'fi\n'
    )
    bin_dir = root / "bin"
    bin_dir.mkdir()
    uname = bin_dir / "uname"
    uname.write_text('#!/bin/sh\necho "$MOCK_OS"\n')
    uname.chmod(0o755)
    log = root / "calls"
    native = ["restore|"]
    targeted = [f"key|{bundle}", f"restore|{bundle}", "restore|"]
    for request, os_name, old, expected in (
        ("", "Linux", False, native),
        ("wasm32-unknown-unknown x86_64-apple-darwin", "Linux", False, targeted),
        ("aarch64-apple-darwin wasm32-unknown-unknown", "Linux", False, targeted),
        ("wasm32-unknown-unknown x86_64-unknown-linux-musl", "Linux", False, targeted),
        ("aarch64-unknown-linux-musl wasm32-unknown-unknown", "Linux", False, targeted),
        ("x86_64-apple-darwin", "Darwin", False, native),
        ("aarch64-apple-ios", "Linux", False, native),
        ("wasm32-unknown-unknown x86_64-apple-darwin", "Linux", True, [f"key|{bundle}", "restore|"]),
    ):
        log.write_text("")
        result = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", restore_step["run"]],
            env={**os.environ, "PATH": f"{bin_dir}:{os.environ['PATH']}",
                 "GITHUB_ACTION_PATH": str(action_path), "CALL_LOG": str(log),
                 "MOCK_OS": os_name, "OLD_OVERLAY": str(old).lower(),
                 "REQUESTED_RUST_TARGETS": request, "UNIX_RUST_BUNDLE_TARGETS": bundle},
            text=True, capture_output=True, check=True,
        )
        assert log.read_text().splitlines() == expected, (request, os_name, old, result.stdout, log.read_text())

# Run the action's installer against the Intel parity job's split-volume layout without mounting a volume.
WASM = "wasm32-unknown-unknown"
INTEL = "x86_64-apple-darwin"
install_step = next(
    step for step in yaml.safe_load(rust)["runs"]["steps"] if step["name"] == "Install pinned Rust toolchain"
)
installer = install_step["run"].split("<<'PY'\n", 1)[1].split("\nPY\n", 1)[0]


def check_extra_targets(split_volume, warm):
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        shared = root / "shared"
        rustlib = shared / "toolchains" / "1.95.0-aarch64-apple-darwin" / "lib" / "rustlib"
        rustlib.mkdir(parents=True)
        (shared / "tmp").mkdir()
        private = root / "rustup-home"
        tool = root / "rust-tool"
        tool.touch()
        pin = root / "rust-toolchain.toml"
        pin.write_text('[toolchain]\nchannel = "1.95.0"\nprofile = "minimal"\ncomponents = []\n')
        targets = {shared: {INTEL, WASM} if warm else {INTEL}, private: set()}
        installs = []

        def rustup(args, **kwargs):
            home = Path(os.environ["RUSTUP_HOME"])
            if args == [str(tool), "--version"] or args[1] == "run":
                output = "1.95.0"
            elif args[1] == "which":
                output = str(tool)
            elif args[1] == "target":
                output = "\n".join(targets[home])
            elif args[1] == "toolchain" and args[2] == "install":
                installs.append(home)
                assert home == private or not split_volume, args
                targets[home].update(value for flag, value in zip(args, args[1:]) if flag == "--target")
                output = ""
            else:
                assert args[1] in ("component", "default"), args
                output = "1.95.0"
            return subprocess.CompletedProcess(args, 0, output, "")

        stat = Path.stat

        def volume(path, **kwargs):
            result = stat(path, **kwargs)
            if split_volume and path == rustlib:
                return SimpleNamespace(st_mode=result.st_mode, st_dev=result.st_dev + 1)
            return result

        env = {
            "RUSTUP_HOME": str(shared),
            "RUNNER_TEMP": str(root),
            "TOOLCHAIN_FILE": str(pin),
            "CMUX_RUST_TARGETS": f"{WASM} {INTEL}",
            "GITHUB_PATH": str(root / "github-path"),
            "GITHUB_ENV": str(root / "github-env"),
        }
        with patch.dict(os.environ, env), patch.object(subprocess, "run", rustup), patch.object(Path, "stat", volume):
            exec(compile(installer, "setup-cmux-tui-rust/action.yml", "exec"), {})
        expected = private if split_volume and not warm else shared
        assert installs == ([] if warm else [expected]), installs
        assert targets[expected] == {INTEL, WASM}, targets
        assert (f"RUSTUP_HOME={private}\n" in (root / "github-env").read_text()) == (expected == private)


for split, installed in ((True, False), (False, False), (True, True)):
    check_extra_targets(split, installed)

package = yaml.safe_load((ROOT / ".github/workflows/cmux-tui-build-package.yml").read_text())
steps = package["jobs"]["build"]["steps"]
pane_index = next(
    index for index, step in enumerate(steps) if step.get("name") == "Build the production pane into the daemon package"
)
if not any(
    step.get("uses") == "./.github/actions/setup-cmux-tui-rust"
    and step.get("with", {}).get("targets") == f"{WASM} " + "${{ matrix.target }}"
    and step.get("if") == steps[pane_index].get("if")
    for step in steps[:pane_index]
):
    errors.append("the package job must install Wasm and its matrix target before building the pane")
# setup-node can end "succeeded" with Node never added (it awaits GitHub's version manifest; when that request is
# dropped its process runs out of work and exits 0). nightly-next run 49626987645, pack-nightly-dmg-kit: the step
# printed "Attempting to download 22.23.4..." and nothing more, and the pack step then ended the job with a bare
# exit 1 at `command -v node`. So in the nightly every setup-node step is followed directly by
# scripts/ci/ensure-setup-node.sh for the same version, which installs Node itself or fails by name.
NIGHTLY_WORKFLOW = os.environ.get("NIGHTLY_WORKFLOW_FOR_TEST", str(ROOT / ".github/workflows/nightly.yml"))
# What the restore and the check need from a sparse checkout (toolchain-r2.sh sources r2-cache.sh, which runs the
# two Python helpers; run_with_timeout.py imports ci_process_tree.py).
SPARSE_NEEDS = {
    "toolchain-r2.sh": ("scripts/ci/toolchain-r2.sh", "scripts/ci/toolchain-archives.sha256", "scripts/ci/r2-cache.sh",
                        "scripts/ci/lan_cache_fetch.py", "scripts/ci/run_with_timeout.py", "scripts/ci/ci_process_tree.py"),
    "ensure-setup-node.sh": ("scripts/ci/ensure-setup-node.sh",),
}

# Its version may be a quoted expression: `ensure-setup-node.sh "${{ needs.decide.outputs.node_version_22 }}"`.
NIGHTLY_ENSURE = re.compile(r"""ensure-setup-node\.sh["']?\s+(?:"([^"]+)"|([^\s"']+))""")


def nightly_node_problems(text: str) -> list[str]:
    found = []
    for job, body in ((yaml.safe_load(text) or {}).get("jobs") or {}).items():
        steps = body.get("steps") or []
        # The checkouts of this repository into the workspace root; only when every one is sparse can a script be missing.
        roots = [
            step.get("with") or {} for step in steps
            if re.search(r"actions/checkout@|mirror-checkout", str(step.get("uses", "")))
            and not (step.get("with") or {}).get("repository")
            and str((step.get("with") or {}).get("path", ".")).strip("./") == ""
        ]
        lists = [w.get("sparse") or w.get("sparse-checkout") for w in roots]
        sparse = [
            {line.strip().lstrip("/") for line in str(text).splitlines() if line.strip()} for text in lists
        ] if lists and all(lists) else []
        for index, step in enumerate(steps):
            run = str(step.get("run", ""))
            for script, needs in SPARSE_NEEDS.items():
                for listed in sparse if script in run else ():
                    # An entry may be a directory (cone mode: `sparse-checkout: scripts/ci`).
                    missing = [n for n in needs if not any(n == e.rstrip("/") or n.startswith(e.rstrip("/") + "/") for e in listed)]
                    if missing:
                        found.append(f"nightly.yml:{job}:{index}: runs {script} but its sparse checkout lacks {', '.join(missing)}")
            if "actions/setup-node@" not in str(step.get("uses", "")):
                continue
            version = str((step.get("with") or {}).get("node-version", "")).strip()
            nxt = steps[index + 1] if index + 1 < len(steps) else {}
            ensure = NIGHTLY_ENSURE.search(str(nxt.get("run", "")))
            if not ensure:
                found.append(f"nightly.yml:{job}:{index}: setup-node is not followed by ensure-setup-node.sh")
            elif (ensure.group(1) or ensure.group(2)) != version:
                found.append(f"nightly.yml:{job}:{index}: setup-node sets up {version} but the check after it wants {ensure.group(1) or ensure.group(2)}")
            elif nxt.get("if") != step.get("if"):
                found.append(f"nightly.yml:{job}:{index}: the node check runs under {nxt.get('if')!r}, setup-node under {step.get('if')!r}")
    return found


# The check itself goes red on the shape that failed: setup-node with nothing after it, and a sparse job lacking a script.
_bad = """
jobs:
  pack:
    steps:
      - uses: actions/checkout@x
        with:
          sparse-checkout: |
            /scripts/create-dmg-kit.sh
      - uses: actions/setup-node@x
        with:
          node-version: 22.23.4
      - run: bash scripts/create-dmg-kit.sh pack
  pack2:
    steps:
      - uses: actions/checkout@x
        with:
          sparse-checkout: |
            /scripts/create-dmg-kit.sh
      - uses: actions/setup-node@x
        with:
          node-version: 22.23.4
      - run: bash "$GITHUB_WORKSPACE/scripts/ci/ensure-setup-node.sh" 22.23.4
"""
_bad_found = nightly_node_problems(_bad)
if not any("pack:1: setup-node is not followed" in p for p in _bad_found) or not any(
    "pack2:2: runs ensure-setup-node.sh but its sparse checkout lacks scripts/ci/ensure-setup-node.sh" in p for p in _bad_found
):
    errors.append(f"nightly_node_problems misses the failing shape: {_bad_found}")
errors.extend(nightly_node_problems(Path(NIGHTLY_WORKFLOW).read_text(encoding="utf-8")))
if __name__ == "__main__":  # checks run when run, never at import (tests/test_script_module_loads.py)
    if errors:
        print("\n".join(errors), file=sys.stderr)
        sys.exit(1)
    print(f"{sum(restored.values())} restore steps wired")
