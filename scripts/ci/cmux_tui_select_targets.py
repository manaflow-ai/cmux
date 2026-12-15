#!/usr/bin/env python3
"""The cmux-tui build's binary targets: cmux-tui-build-package.yml's plan-build outputs, in one place.

plan-build ("select binary targets") ran this as an inline heredoc. It moved here so a caller that already holds a
runner can compute the same plan and pass it as the reusable workflow's `targets_matrix` input, which skips
plan-build: on the Cloud machine channel (cmux-machine-channel.yml) plan-build's 6-second step waited 0 to 10.7 min
(p50 3.2) for a cmux-linux pool runner on each leg (runs 46312438440, 46312907742, 2026-11-29), on every merge's path
to the channel.

Reads the plan-build env (TARGET_SET, PACKAGE_NPM, ..., ARTIFACT_PREFIX) and the run's context (REPO_OWNER,
EVENT_NAME, FORK_PR, GIT_REF, NIGHTLY_RUNNER), and prints `matrix=`, `unix_targets=` and `linux_package_matrix=`
lines for $GITHUB_OUTPUT. plan-build passes LINUX_RUNNER and LINUX_FAT_RUNNER; without them linux_runners() picks
the same labels (tests/test_cmux_tui_select_targets.py holds it to plan-build's expressions). An unset input reads as
the workflow input's default (DEFAULTS; tests/test_cmux_tui_select_targets.py holds them to the workflow's).
"""

from __future__ import annotations

import json
import os
import sys
from collections.abc import Mapping

# cmux-tui-build-package.yml's workflow_call input defaults, by the env name plan-build gives each.
DEFAULTS = {
    "TARGET_SET": "all",
    "PACKAGE_NPM": "true",
    "PACKAGE_PYPI": "true",
    "BUILD_AGENT_PLUGIN": "false",
    "DARWIN_BUILDER": "mac",
    "VERIFY_LINUX_ARM64": "true",
    "LTO": "fat",
    "ARTIFACT_PREFIX": "",
    "NIGHTLY_RUNNER": "false",
    "MACOS_RUNNER": "",
    "LINUX_ARM64_RUNNER": "",
    "LINUX_FAT_RUNNER_LABEL": "",
}

# The thin and nightly fat musl legs' label: a 24G+ slot on our own boxes (cmuxterm-hq pool.sh); see plan-build's comment.
FAT_RUNNER = "cmux-need-build-l"
DEAD_FAT_RUNNERS = frozenset({"cmux-need-build-highmem", "cmux-owned-build-x64"})


def linux_runners(env: Mapping[str, str]) -> tuple[str, str]:
    """(LINUX_RUNNER, LINUX_FAT_RUNNER), as plan-build's env expressions chose them before this file."""
    owner = env.get("REPO_OWNER", "")
    fork_pr = env.get("EVENT_NAME") == "pull_request" and env.get("FORK_PR") == "true"
    # The overflow switch (CI_OVERFLOW_LINUX on) sends both owned build labels to its 16 vCPU label, as plan-build does.
    spill = (env.get("CI_OVERFLOW_LINUX_L", "")
             if env.get("CI_OVERFLOW_LINUX") and env.get("GIT_REF") != "refs/heads/nightly-next" else "")
    linux = "ubuntu-24.04" if owner != "manaflow-ai" or fork_pr else (spill or "cmux-linux")
    lto = env["LTO"]
    nightly = env["NIGHTLY_RUNNER"] == "true"
    thin_push = lto == "thin" and env.get("EVENT_NAME") == "push" and env.get("GIT_REF") == "refs/heads/feat-cmux-next"
    requested = env.get("LINUX_FAT_RUNNER_LABEL") or spill or FAT_RUNNER
    fat = (requested if requested not in DEAD_FAT_RUNNERS else FAT_RUNNER) if owner == "manaflow-ai" and (nightly and lto != "thin" or thin_push) else ""
    return linux, fat


def plan(environ: Mapping[str, str]) -> list[str]:
    """The `key=value` output lines plan-build wrote."""
    env = {k: (environ.get(k) if environ.get(k) is not None else v) for k, v in DEFAULTS.items()}
    # plan-build passes its own LINUX_RUNNER and LINUX_FAT_RUNNER expressions; a caller without them gets linux_runners().
    if "LINUX_RUNNER" in environ:
        env["LINUX_RUNNER"], env["LINUX_FAT_RUNNER"] = environ["LINUX_RUNNER"], environ.get("LINUX_FAT_RUNNER", "")
    else:
        env["LINUX_RUNNER"], env["LINUX_FAT_RUNNER"] = linux_runners({**environ, **env})
    out: list[str] = []

    targets = [
        {
            "target": "aarch64-apple-darwin",
            "build_target": "aarch64-apple-darwin",
            "runner": env["MACOS_RUNNER"],
            "cross": False,
            "ext": "",
            "compatibility_target": "",
        },
        {
            "target": "x86_64-apple-darwin",
            "build_target": "x86_64-apple-darwin",
            "runner": env["MACOS_RUNNER"],
            "cross": True,
            "ext": "",
            "compatibility_target": "",
        },
        {
            "target": "x86_64-unknown-linux-musl",
            "build_target": "x86_64-unknown-linux-musl",
            "runner": env["LINUX_FAT_RUNNER"] or env["LINUX_RUNNER"],
            "cross": True,
            "ext": "",
            "compatibility_target": "x86_64-unknown-linux-gnu",
        },
        {
            "target": "aarch64-unknown-linux-musl",
            "build_target": "aarch64-unknown-linux-musl",
            "runner": env["LINUX_FAT_RUNNER"] or env["LINUX_RUNNER"],
            "cross": True,
            "ext": "",
            "compatibility_target": "aarch64-unknown-linux-gnu",
        },
    ]
    darwin_builder = env["DARWIN_BUILDER"] or "mac"
    if darwin_builder not in ("mac", "linux", "mac-arm64"):
        raise SystemExit(f"unsupported darwin_builder: {darwin_builder!r}")
    if darwin_builder == "linux":
        # The Linux path builds the raw binaries only: no npm/PyPI
        # bootstrap stamp and no separate agent plugin artifact
        # (build_agent_plugin). The bundled detector still rides the
        # cmux-tui artifact: scripts/ci/macos-cross.sh hosts builds it.
        if env["PACKAGE_NPM"] == "true" or env["PACKAGE_PYPI"] == "true":
            raise SystemExit("darwin_builder=linux does not build npm or PyPI packages")
        if env["BUILD_AGENT_PLUGIN"] == "true":
            raise SystemExit("darwin_builder=linux does not build the agent plugin")
    # mac-arm64: the full hosted gate (cmux-tui.yml) keeps a real-SDK Mac build and its npm/PyPI
    # packaging on aarch64-apple-darwin, and cross-compiles only x86_64-apple-darwin on Linux. The
    # Intel leg was a cold ~37 min compile on a hosted Mac on every full run (13 runs, 13 distinct
    # cmux-tui trees on 2026-11-28, so no cache would hit): ~184 of 200 Intel-Mac min/day. The
    # Linux leg stamps CMUX_TUI_NPM_BOOTSTRAP_VERSION and builds the detector itself
    # (the cross script's one-command build). The release workflow keeps darwin_builder mac.
    for target in targets:
        target["darwin_on_linux"] = target["target"].endswith("-apple-darwin") and (
            darwin_builder == "linux"
            or (darwin_builder == "mac-arm64" and target["target"] == "x86_64-apple-darwin")
        )
        if target["darwin_on_linux"]:
            # The darwin cross leg compiles the same fat-LTO acpmux lib as the musl legs, so on the nightly
            # path it takes LINUX_FAT_RUNNER on attempt 1 too: on a cmux-linux slot (memory.max 14 GiB) the
            # kernel SIGKILLed that rustc every hour, so no cmux-tui tree published from 11-27 23:02Z on and
            # nightly-next could not promote (cmux-tui-artifacts run 46173475162, job 141071546232, groups 2
            # and 10). Leo: "YOU CANNOT HAVE A SINGLE LANE THAT IS UNRELIABLE FOR NIGHTLIES."
            target["runner"] = env["LINUX_FAT_RUNNER"] or env["LINUX_RUNNER"]
            target["cross"] = True

    target_set = env["TARGET_SET"]
    if target_set == "all":
        selected = targets
    elif target_set == "linux":
        # cmux-tui-artifacts.yml builds Linux in its own call so the Cloud
        # machine channel moves without waiting for the macOS legs.
        selected = [target for target in targets if target["target"].endswith("-unknown-linux-musl")]
    elif target_set in ("linux-x86_64", "linux-aarch64"):
        # cmux-tui-artifacts.yml builds each Linux target in its own call so the
        # Cloud machine channel points from x86_64 without waiting for aarch64.
        arch = target_set.removeprefix("linux-")
        selected = [target for target in targets if target["target"] == f"{arch}-unknown-linux-musl"]
    elif target_set == "macos":
        selected = [target for target in targets if target["target"].endswith("-apple-darwin")]
    elif target_set == "macos-arm64":
        selected = [
            target for target in targets
            if target["target"] == "aarch64-apple-darwin"
        ]
    elif target_set == "linux-macos-arm64":
        # cmux-tui-artifacts.yml's fat build off main and rc/**: every shipped
        # Linux target and the arm64 Mac, no Intel (CMUX_TUI_DARWIN_X86_64).
        selected = [
            target for target in targets
            if target["target"].endswith("-unknown-linux-musl") or target["target"] == "aarch64-apple-darwin"
        ]
    elif target_set == "macos-x86_64":
        selected = [
            target for target in targets
            if target["target"] == "x86_64-apple-darwin"
        ]
    elif target_set == "windows":
        # cmux-tui-artifacts.yml builds Windows in its own call so the
        # macOS and Linux tree never waits for the Windows leg.
        selected = []
    else:
        raise SystemExit(f"unsupported target_set: {target_set!r}")

    packages_requested = (
        env["PACKAGE_NPM"] == "true"
        or env["PACKAGE_PYPI"] == "true"
    )
    if packages_requested and target_set != "all":
        raise SystemExit("npm and PyPI packaging require target_set=all")
    lto = env["LTO"]
    if lto not in ("fat", "thin"):
        raise SystemExit(f"unsupported lto: {lto!r}")
    if lto == "thin" and (target_set not in ("linux", "linux-x86_64", "linux-aarch64") or packages_requested or not env["ARTIFACT_PREFIX"]):
        # Thin is only for the Cloud machine channel's own copy of the Linux binaries.
        raise SystemExit("lto=thin needs a Linux target_set (linux, linux-x86_64, linux-aarch64), no packages and an artifact_prefix")

    # A leg on LINUX_FAT_RUNNER (an on-demand VM of its own, never a one-shot) keeps it on a retry:
    # linux_retry_runner (the nightly's one-shot JIT label) hands a queued job to a one-shot beside busy pool
    # slots, where the darwin cross leg built cold for 90-103 min against 13-23 min on a bj VM (jobs
    # 141527503601 and 141527532506, attempt 2, 2026-11-29). linux_retry_runner exists to leave a failing
    # pool slot; a fat-runner leg is on none. Detector: tests/test_ci_tui_rerun_leg_rereads_pool.py.
    for target in selected:
        target["own_vm"] = bool(env["LINUX_FAT_RUNNER"]) and target["runner"] == env["LINUX_FAT_RUNNER"]
    out.append("matrix=" + json.dumps({"include": selected}, separators=(",", ":")))
    out.append("unix_targets=" + ("true" if selected else "false"))

    linux_package_targets = [
        {
            "architecture": "x64",
            "runner": env["LINUX_RUNNER"],
        }
    ]
    if env["VERIFY_LINUX_ARM64"] == "true":
        linux_package_targets.append(
            {
                "architecture": "arm64",
                "runner": env["LINUX_ARM64_RUNNER"],
            }
        )
    out.append(
        "linux_package_matrix="
        + json.dumps({"include": linux_package_targets}, separators=(",", ":"))
    )
    return out


def main() -> int:
    try:
        lines = plan(os.environ)
    except SystemExit as stop:
        print(stop, file=sys.stderr)
        return 1
    print("\n".join(lines))
    return 0


if __name__ == "__main__":
    sys.exit(main())
