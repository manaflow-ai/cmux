#!/usr/bin/env python3
"""Fast (<5 s), strictly read-only Pre-Compile Toolchain Presence Check for macOS releases.

Verifies BEFORE compilation starts that the selected runner already has the pinned release
toolchains resident and version-matched:
  - create-dmg (CREATE_DMG_VERSION from env / .github/workflows/release.yml)
  - Rust (rustc + cargo + pinned channel from cmux-tui/rust-toolchain.toml + Darwin targets)
  - Go (exact go version from daemon/remote/go.mod)
  - Node (pinned version from .node-version-22)
  - Zig (compatible with ghostty/build.zig.zon minimum_zig_version, plus optional CMUX_VT_ZIG)
  - Selected-Xcode notarytool + stapler (via xcode-select -p & xcrun --find / --version),
    plus packaging/Gatekeeper tools (hdiutil, spctl, codesign)

Fails fast and loud with exact expected vs actual versions and actionable fix commands
rather than discovering a missing or mismatched tool 20-40 minutes into a release build.
"""
from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import asdict, dataclass, field
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time
from typing import Any, Callable, Mapping, Sequence


SCHEMA_VERSION = "cmux-release-toolchain-preflight/v1"
DEFAULT_BUDGET_SECONDS = 15.0
REQUIRED_RUST_TARGETS: tuple[str, ...] = ("aarch64-apple-darwin", "x86_64-apple-darwin")

_CREATE_DMG_VER_RE = re.compile(r"^\s*CREATE_DMG_VERSION:\s*([0-9]+\.[0-9]+\.[0-9]+)\s*$", re.M)
_RUST_CHANNEL_RE = re.compile(r'^\s*channel\s*=\s*"([^"]+)"', re.M)
_GO_TOOLCHAIN_RE = re.compile(r"^\s*toolchain\s+go([0-9]+\.[0-9]+(?:\.[0-9]+)?)\s*$", re.M)
_GO_MOD_VER_RE = re.compile(r"^\s*go\s+([0-9]+\.[0-9]+(?:\.[0-9]+)?)\s*$", re.M)
_MIN_ZIG_VER_RE = re.compile(r'\.minimum_zig_version\s*=\s*"([0-9]+\.[0-9]+\.[0-9]+)"')
_ACPMUX_ALIAS_RE = re.compile(r"^mode=alias-to-cmux\r?$", re.M)
_SEMVER_RE = re.compile(r"(\d+)\.(\d+)(?:\.(\d+))?")
_GO_VERSION_OUT_RE = re.compile(r"go(\d+\.\d+(?:\.\d+)?)")


@dataclass
class CmdOutput:
    returncode: int
    stdout: str = ""
    stderr: str = ""


@dataclass
class ToolCheckResult:
    name: str
    status: str  # PASS | WARN | FAIL
    expected: str
    actual: str
    path: str = ""
    summary: str = ""
    fix_command: str = ""


@dataclass
class ToolchainPreflightReport:
    schema: str
    status: str  # PASS | WARN | FAIL
    within_budget: bool
    elapsed_ms: int
    budget_ms: int
    checks: list[ToolCheckResult] = field(default_factory=list)
    exit_code: int = 0

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema": self.schema,
            "status": self.status,
            "within_budget": self.within_budget,
            "elapsed_ms": self.elapsed_ms,
            "budget_ms": self.budget_ms,
            "exit_code": self.exit_code,
            "checks": [asdict(c) for c in self.checks],
        }


def default_run_cmd(argv: Sequence[str], timeout: float) -> CmdOutput:
    try:
        proc = subprocess.run(
            list(argv),
            capture_output=True,
            text=True,
            timeout=max(0.5, timeout),
        )
        return CmdOutput(returncode=proc.returncode, stdout=proc.stdout, stderr=proc.stderr)
    except FileNotFoundError as exc:
        return CmdOutput(returncode=127, stderr=str(exc))
    except subprocess.TimeoutExpired as exc:
        return CmdOutput(returncode=124, stderr=f"timed out after {exc.timeout}s")


def _read_text_optional(path: Path) -> str | None:
    try:
        return path.read_text(encoding="utf-8")
    except OSError:
        return None


def read_pinned_versions(repo_root: Path, env: Mapping[str, str]) -> dict[str, str]:
    """Read pinned release tool versions from repo source-of-truth files (with env overrides)."""
    pins: dict[str, str] = {}

    # 1. create-dmg
    dmg_ver = (env.get("CREATE_DMG_VERSION") or "").strip()
    if not dmg_ver:
        text = _read_text_optional(repo_root / ".github/workflows/release.yml")
        if text is not None:
            m = _CREATE_DMG_VER_RE.search(text)
            if m:
                dmg_ver = m.group(1)
    pins["create_dmg"] = dmg_ver

    # 2. Rust channel
    rust_ver = (env.get("CMUX_TUI_RUST_TOOLCHAIN") or "").strip()
    if not rust_ver:
        text = _read_text_optional(repo_root / "cmux-tui/rust-toolchain.toml")
        if text is not None:
            m = _RUST_CHANNEL_RE.search(text)
            if m:
                rust_ver = m.group(1).strip()
    pins["rust"] = rust_ver

    # 3. Go version
    go_ver = (env.get("CMUX_PINNED_GO_VERSION") or "").strip()
    if not go_ver:
        text = _read_text_optional(repo_root / "daemon/remote/go.mod")
        if text is not None:
            m = _GO_TOOLCHAIN_RE.search(text) or _GO_MOD_VER_RE.search(text)
            if m:
                go_ver = m.group(1).strip()
    pins["go"] = go_ver

    # 4. Node version
    node_ver = (env.get("CMUX_PINNED_NODE_VERSION") or "").strip()
    if not node_ver:
        text = _read_text_optional(repo_root / ".node-version-22")
        if text is not None:
            node_ver = text.strip().lstrip("v")
    pins["node"] = node_ver

    # 5. Zig minimum version (ghostty + optional ghostty-next)
    zig_ver = (env.get("CMUX_PINNED_ZIG_VERSION") or "").strip()
    if not zig_ver:
        text = _read_text_optional(repo_root / "ghostty/build.zig.zon")
        if text is not None:
            m = _MIN_ZIG_VER_RE.search(text)
            if m:
                zig_ver = m.group(1)
    pins["zig"] = zig_ver

    vt_zig_ver = (env.get("CMUX_PINNED_VT_ZIG_VERSION") or "").strip()
    if not vt_zig_ver:
        text = _read_text_optional(repo_root / "ghostty-next/build.zig.zon")
        if text is not None:
            m = _MIN_ZIG_VER_RE.search(text)
            if m:
                vt_zig_ver = m.group(1)
    pins["vt_zig"] = vt_zig_ver

    # Detect whether release.yml skips Zig install via mode=alias-to-cmux
    acpmux_text = _read_text_optional(repo_root / "scripts/cmux-next/bundle-acpmux.sh")
    alias_mode = acpmux_text is not None and _ACPMUX_ALIAS_RE.search(acpmux_text) is not None
    pins["acpmux_alias_mode"] = "1" if alias_mode else "0"

    return pins


def _semver_tuple(raw: str) -> tuple[int, int, int] | None:
    m = _SEMVER_RE.search(raw)
    if not m:
        return None
    return (int(m.group(1)), int(m.group(2)), int(m.group(3) or 0))


def zig_version_compatible(actual: str, required: str) -> bool:
    a = _semver_tuple(actual)
    r = _semver_tuple(required)
    if a is None or r is None:
        return False
    return a[0] == r[0] and a[1] == r[1] and a[2] >= r[2]


def _check_create_dmg(
    expected: str,
    run_cmd: Callable[[Sequence[str], float], CmdOutput],
    which: Callable[[str], str | None],
    remaining_fn: Callable[[], float],
) -> ToolCheckResult:
    path = which("create-dmg") or ""
    if not path:
        return ToolCheckResult(
            name="create-dmg",
            status="FAIL",
            expected=expected or "present",
            actual="missing",
            summary="create-dmg is not on PATH",
            fix_command=f"npm install --global create-dmg@{expected or '8.0.0'}",
        )
    out = run_cmd([path, "--version"], remaining_fn())
    ver_text = (out.stdout.strip() or out.stderr.strip()).splitlines()[0] if (out.stdout.strip() or out.stderr.strip()) else ""
    actual = _semver_tuple(ver_text)
    if out.returncode != 0 or actual is None:
        return ToolCheckResult(
            name="create-dmg",
            status="FAIL",
            expected=expected or "runnable",
            actual=ver_text or f"exit {out.returncode}",
            path=path,
            summary=f"create-dmg --version failed ({ver_text or out.returncode})",
            fix_command=f"Reinstall create-dmg@{expected or '8.0.0'} and ensure wrapper points to pinned Node.",
        )
    actual_str = f"{actual[0]}.{actual[1]}.{actual[2]}"
    if expected and actual_str != expected:
        return ToolCheckResult(
            name="create-dmg",
            status="FAIL",
            expected=expected,
            actual=actual_str,
            path=path,
            summary=f"create-dmg version mismatch: found {actual_str}, pinned {expected}",
            fix_command=f"npm install --global create-dmg@{expected}",
        )
    return ToolCheckResult(
        name="create-dmg",
        status="PASS",
        expected=expected or "present",
        actual=actual_str,
        path=path,
        summary=f"create-dmg {actual_str} resident at {path}",
    )


def _check_rust(
    expected_channel: str,
    run_cmd: Callable[[Sequence[str], float], CmdOutput],
    which: Callable[[str], str | None],
    remaining_fn: Callable[[], float],
) -> ToolCheckResult:
    rustc_path = which("rustc") or ""
    cargo_path = which("cargo") or ""
    rustup_path = which("rustup") or ""
    if not rustc_path or not cargo_path:
        return ToolCheckResult(
            name="rust",
            status="FAIL",
            expected=expected_channel or "present",
            actual="missing",
            summary="rustc or cargo not found on PATH",
            fix_command="./scripts/install-rust-ci.sh",
        )

    rustc_argv = [rustc_path, f"+{expected_channel}", "--version"] if expected_channel else [rustc_path, "--version"]
    t_out: CmdOutput | None = None
    if rustup_path and run_cmd is default_run_cmd:
        target_argv = [rustup_path, "target", "list", "--installed"]
        if expected_channel:
            target_argv.extend(["--toolchain", expected_channel])
        with ThreadPoolExecutor(max_workers=2) as pool:
            rustc_fut = pool.submit(run_cmd, rustc_argv, remaining_fn())
            rustup_fut = pool.submit(run_cmd, target_argv, remaining_fn())
            out = rustc_fut.result()
            t_out = rustup_fut.result()
    else:
        out = run_cmd(rustc_argv, remaining_fn())
    ver_line = (out.stdout.strip() or out.stderr.strip()).splitlines()[0] if (out.stdout.strip() or out.stderr.strip()) else ""
    actual = _semver_tuple(ver_line)
    if out.returncode != 0 or actual is None:
        return ToolCheckResult(
            name="rust",
            status="FAIL",
            expected=expected_channel or "runnable",
            actual=ver_line or f"exit {out.returncode}",
            path=rustc_path,
            summary=f"pinned Rust toolchain {expected_channel or 'default'} not runnable ({ver_line or out.returncode})",
            fix_command=f"rustup toolchain install {expected_channel or 'stable'} --profile minimal --component clippy,rustfmt",
        )
    actual_str = f"{actual[0]}.{actual[1]}.{actual[2]}"
    exp_tuple = _semver_tuple(expected_channel) if expected_channel else None
    if exp_tuple is not None and actual != exp_tuple:
        return ToolCheckResult(
            name="rust",
            status="FAIL",
            expected=expected_channel,
            actual=actual_str,
            path=rustc_path,
            summary=f"rustc version mismatch: found {actual_str}, pinned {expected_channel}",
            fix_command=f"rustup toolchain install {expected_channel} --profile minimal",
        )

    missing_targets: list[str] = []
    if rustup_path:
        if t_out is None:
            target_argv = [rustup_path, "target", "list", "--installed"]
            if expected_channel:
                target_argv.extend(["--toolchain", expected_channel])
            t_out = run_cmd(target_argv, remaining_fn())
        if t_out.returncode != 0:
            return ToolCheckResult(
                name="rust",
                status="FAIL",
                expected=f"{expected_channel or actual_str} + {', '.join(REQUIRED_RUST_TARGETS)}",
                actual=f"{actual_str} (rustup target list failed)",
                path=rustc_path,
                summary=f"rustup target list failed: {t_out.stderr.strip() or t_out.returncode}",
                fix_command=f"rustup target add --toolchain {expected_channel or 'stable'} {' '.join(REQUIRED_RUST_TARGETS)}",
            )
        installed = {line.strip() for line in t_out.stdout.splitlines() if line.strip()}
        missing_targets = [t for t in REQUIRED_RUST_TARGETS if t not in installed]
        if missing_targets:
            return ToolCheckResult(
                name="rust",
                status="FAIL",
                expected=f"{expected_channel or actual_str} + {', '.join(REQUIRED_RUST_TARGETS)}",
                actual=f"{actual_str} (missing targets: {', '.join(missing_targets)})",
                path=rustc_path,
                summary=f"missing Rust Darwin target(s): {', '.join(missing_targets)}",
                fix_command=f"rustup target add --toolchain {expected_channel or 'stable'} {' '.join(missing_targets)}",
            )

    return ToolCheckResult(
        name="rust",
        status="PASS",
        expected=f"{expected_channel or actual_str} ({', '.join(REQUIRED_RUST_TARGETS)})",
        actual=actual_str,
        path=rustc_path,
        summary=f"rustc {actual_str} + cargo + Darwin targets resident",
    )


def _check_go(
    expected: str,
    run_cmd: Callable[[Sequence[str], float], CmdOutput],
    which: Callable[[str], str | None],
    remaining_fn: Callable[[], float],
) -> ToolCheckResult:
    path = which("go") or ""
    if not path:
        return ToolCheckResult(
            name="go",
            status="FAIL",
            expected=expected or "present",
            actual="missing",
            summary="go binary is not on PATH",
            fix_command=f"Install Go {expected or 'from daemon/remote/go.mod'} via actions/setup-go",
        )
    out = run_cmd([path, "version"], remaining_fn())
    ver_line = (out.stdout.strip() or out.stderr.strip()).splitlines()[0] if (out.stdout.strip() or out.stderr.strip()) else ""
    m = _GO_VERSION_OUT_RE.search(ver_line)
    if out.returncode != 0 or not m:
        return ToolCheckResult(
            name="go",
            status="FAIL",
            expected=expected or "runnable",
            actual=ver_line or f"exit {out.returncode}",
            path=path,
            summary=f"go version failed ({ver_line or out.returncode})",
            fix_command=f"Install exact Go {expected or 'from daemon/remote/go.mod'}",
        )
    actual_str = m.group(1)
    if expected and actual_str != expected:
        return ToolCheckResult(
            name="go",
            status="FAIL",
            expected=expected,
            actual=actual_str,
            path=path,
            summary=f"Go version mismatch: found go{actual_str}, daemon/remote/go.mod pins exact go{expected}",
            fix_command=f"Install exact Go {expected} (build_remote_daemon_release_assets.sh refuses any other Go).",
        )
    return ToolCheckResult(
        name="go",
        status="PASS",
        expected=expected or "present",
        actual=actual_str,
        path=path,
        summary=f"go{actual_str} resident at {path}",
    )


def _check_node(
    expected: str,
    run_cmd: Callable[[Sequence[str], float], CmdOutput],
    which: Callable[[str], str | None],
    remaining_fn: Callable[[], float],
) -> ToolCheckResult:
    path = which("node") or ""
    if not path:
        return ToolCheckResult(
            name="node",
            status="FAIL",
            expected=expected or "present",
            actual="missing",
            summary="node is not on PATH",
            fix_command=f"Install pinned Node {expected or 'from .node-version-22'}",
        )
    out = run_cmd([path, "--version"], remaining_fn())
    ver_line = (out.stdout.strip() or out.stderr.strip()).splitlines()[0] if (out.stdout.strip() or out.stderr.strip()) else ""
    actual = _semver_tuple(ver_line)
    if out.returncode != 0 or actual is None:
        return ToolCheckResult(
            name="node",
            status="FAIL",
            expected=expected or "runnable",
            actual=ver_line or f"exit {out.returncode}",
            path=path,
            summary=f"node --version failed ({ver_line or out.returncode})",
            fix_command=f"Restore Node {expected or 'from .node-version-22'}",
        )
    actual_str = f"{actual[0]}.{actual[1]}.{actual[2]}"
    if expected and actual_str != expected:
        return ToolCheckResult(
            name="node",
            status="FAIL",
            expected=expected,
            actual=actual_str,
            path=path,
            summary=f"Node version mismatch: found v{actual_str}, .node-version-22 pins v{expected}",
            fix_command=f"Switch to Node v{expected} via actions/setup-node (node-version-file: .node-version-22).",
        )
    return ToolCheckResult(
        name="node",
        status="PASS",
        expected=expected or "present",
        actual=actual_str,
        path=path,
        summary=f"node v{actual_str} resident at {path}",
    )


def _check_zig(
    expected: str,
    zig_policy: str,
    acpmux_alias_mode: bool,
    env: Mapping[str, str],
    run_cmd: Callable[[Sequence[str], float], CmdOutput],
    which: Callable[[str], str | None],
    remaining_fn: Callable[[], float],
) -> ToolCheckResult:
    required = zig_policy == "require" or (zig_policy == "auto" and not acpmux_alias_mode)
    zig_path = (env.get("CMUX_ZIG") or "").strip() or (which("zig") or "")
    if not zig_path:
        if not required:
            return ToolCheckResult(
                name="zig",
                status="PASS",
                expected=f"optional (acpmux alias mode; pin {expected or 'none'})",
                actual="not installed (skipped by alias mode)",
                summary="zig skipped because bundle-acpmux.sh uses mode=alias-to-cmux",
            )
        return ToolCheckResult(
            name="zig",
            status="FAIL",
            expected=expected or "present",
            actual="missing",
            summary="zig is not on PATH",
            fix_command="./scripts/install-zig-ci.sh",
        )
    out = run_cmd([zig_path, "version"], remaining_fn())
    ver_line = (out.stdout.strip() or out.stderr.strip()).splitlines()[0] if (out.stdout.strip() or out.stderr.strip()) else ""
    if out.returncode != 0 or not ver_line:
        return ToolCheckResult(
            name="zig",
            status="FAIL" if required else "WARN",
            expected=expected or "runnable",
            actual=ver_line or f"exit {out.returncode}",
            path=zig_path,
            summary=f"zig version failed ({ver_line or out.returncode})",
            fix_command="./scripts/install-zig-ci.sh",
        )
    if expected and not zig_version_compatible(ver_line, expected):
        return ToolCheckResult(
            name="zig",
            status="FAIL" if required else "WARN",
            expected=f">={expected} (same major.minor)",
            actual=ver_line,
            path=zig_path,
            summary=f"zig version mismatch: found {ver_line}, Ghostty requires {expected} series",
            fix_command="./scripts/install-zig-ci.sh",
        )
    return ToolCheckResult(
        name="zig",
        status="PASS",
        expected=expected or "present",
        actual=ver_line,
        path=zig_path,
        summary=f"zig {ver_line} resident at {zig_path}",
    )


def _check_xcode_notary_stapler(
    run_cmd: Callable[[Sequence[str], float], CmdOutput],
    which: Callable[[str], str | None],
    remaining_fn: Callable[[], float],
) -> ToolCheckResult:
    xcode_select = which("xcode-select") or "/usr/bin/xcode-select"
    xcrun = which("xcrun") or "/usr/bin/xcrun"
    sel = run_cmd([xcode_select, "-p"], remaining_fn())
    dev_dir = sel.stdout.strip()
    if sel.returncode != 0 or not dev_dir:
        return ToolCheckResult(
            name="xcode_notary_stapler",
            status="FAIL",
            expected="selected Xcode with notarytool + stapler",
            actual=sel.stderr.strip() or f"xcode-select exit {sel.returncode}",
            summary="no active Xcode developer directory selected",
            fix_command="export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer",
        )

    missing_tools: list[str] = []
    versions: list[str] = []
    if run_cmd is default_run_cmd:
        with ThreadPoolExecutor(max_workers=4) as pool:
            find_notary_fut = pool.submit(run_cmd, [xcrun, "--find", "notarytool"], remaining_fn())
            ver_notary_fut = pool.submit(run_cmd, [xcrun, "notarytool", "--version"], remaining_fn())
            find_stapler_fut = pool.submit(run_cmd, [xcrun, "--find", "stapler"], remaining_fn())
            ver_stapler_fut = pool.submit(run_cmd, [xcrun, "stapler"], remaining_fn())
            xcrun_results = {
                "notarytool": (find_notary_fut.result(), ver_notary_fut.result()),
                "stapler": (find_stapler_fut.result(), ver_stapler_fut.result()),
            }
    else:
        xcrun_results = None

    for tool in ("notarytool", "stapler"):
        if xcrun_results is not None:
            found, pre_ver = xcrun_results[tool]
        else:
            found = run_cmd([xcrun, "--find", tool], remaining_fn())
            pre_ver = None
        tool_path = found.stdout.strip()
        if found.returncode != 0 or not tool_path:
            missing_tools.append(tool)
            continue
        if tool == "stapler":
            # Apple stapler has no --version flag: invoking it without args prints
            # "Usage: stapler staple ..." and exits 64 (EX_USAGE) without calling Apple.
            ver = pre_ver if pre_ver is not None else run_cmd([xcrun, "stapler"], remaining_fn())
            combined = f"{ver.stdout}\n{ver.stderr}".strip()
            ver_line = combined.splitlines()[0] if combined else ""
            if ver.returncode == 0 or (ver.returncode == 64 and "usage: stapler" in combined.lower()):
                versions.append("stapler=ok")
            else:
                missing_tools.append(f"{tool} (unrunnable: {ver_line or ver.returncode})")
        else:
            ver = pre_ver if pre_ver is not None else run_cmd([xcrun, tool, "--version"], remaining_fn())
            ver_line = (ver.stdout.strip() or ver.stderr.strip()).splitlines()[0] if (ver.stdout.strip() or ver.stderr.strip()) else ""
            if ver.returncode != 0:
                missing_tools.append(f"{tool} (unrunnable: {ver_line or ver.returncode})")
            else:
                versions.append(f"{tool}={ver_line or 'ok'}")

    for sys_tool in ("hdiutil", "spctl", "codesign"):
        if not which(sys_tool):
            missing_tools.append(sys_tool)

    if missing_tools:
        return ToolCheckResult(
            name="xcode_notary_stapler",
            status="FAIL",
            expected="notarytool, stapler, hdiutil, spctl, codesign",
            actual=f"developer_dir={dev_dir}; missing: {', '.join(missing_tools)}",
            path=dev_dir,
            summary=f"selected Xcode ({dev_dir}) is missing/broken release signing/notary tools: {', '.join(missing_tools)}",
            fix_command="Select a complete Xcode installation (xcode-select -s ...) containing notarytool and stapler before compiling.",
        )

    return ToolCheckResult(
        name="xcode_notary_stapler",
        status="PASS",
        expected="notarytool + stapler + hdiutil + spctl + codesign",
        actual=f"{dev_dir} ({', '.join(versions)})",
        path=dev_dir,
        summary=f"selected Xcode ({dev_dir}) has runnable notarytool + stapler + packaging tools",
    )


def run_preflight(
    *,
    repo_root: Path,
    env: Mapping[str, str] | None = None,
    zig_policy: str = "auto",
    budget_seconds: float = DEFAULT_BUDGET_SECONDS,
    strict_warnings: bool = False,
    run_cmd: Callable[[Sequence[str], float], CmdOutput] = default_run_cmd,
    which: Callable[[str], str | None] = shutil.which,
    clock: Callable[[], float] = time.monotonic,
    pin_overrides: Mapping[str, str] | None = None,
) -> ToolchainPreflightReport:
    started = clock()
    deadline = started + budget_seconds
    env_map = dict(os.environ) if env is None else dict(env)
    pins = read_pinned_versions(repo_root, env_map)
    if pin_overrides:
        pins.update(pin_overrides)

    def remaining() -> float:
        return max(0.5, deadline - clock())

    checks: list[ToolCheckResult] = []
    runners: list[tuple[str, Callable[[], ToolCheckResult]]] = [
        ("create-dmg", lambda: _check_create_dmg(pins.get("create_dmg", ""), run_cmd, which, remaining)),
        ("rust", lambda: _check_rust(pins.get("rust", ""), run_cmd, which, remaining)),
        ("go", lambda: _check_go(pins.get("go", ""), run_cmd, which, remaining)),
        ("node", lambda: _check_node(pins.get("node", ""), run_cmd, which, remaining)),
        (
            "zig",
            lambda: _check_zig(
                pins.get("zig", ""),
                zig_policy,
                pins.get("acpmux_alias_mode") == "1",
                env_map,
                run_cmd,
                which,
                remaining,
            ),
        ),
        ("xcode_notary_stapler", lambda: _check_xcode_notary_stapler(run_cmd, which, remaining)),
    ]

    if run_cmd is default_run_cmd and clock is time.monotonic and which is shutil.which:
        if clock() > deadline:
            for tool_name, _fn in runners:
                checks.append(
                    ToolCheckResult(
                        name=tool_name,
                        status="FAIL",
                        expected=pins.get(tool_name, "resident"),
                        actual="budget exceeded",
                        summary=f"preflight exceeded {budget_seconds:.2f}s budget before checking {tool_name}",
                        fix_command="Investigate slow tool invocation or hung PATH shims on this runner.",
                    )
                )
        else:
            with ThreadPoolExecutor(max_workers=len(runners)) as pool:
                futures = [pool.submit(fn) for _tool_name, fn in runners]
                checks.extend(fut.result() for fut in futures)
    else:
        for tool_name, fn in runners:
            if clock() > deadline:
                checks.append(
                    ToolCheckResult(
                        name=tool_name,
                        status="FAIL",
                        expected=pins.get(tool_name, "resident"),
                        actual="budget exceeded",
                        summary=f"preflight exceeded {budget_seconds:.2f}s budget before checking {tool_name}",
                        fix_command="Investigate slow tool invocation or hung PATH shims on this runner.",
                    )
                )
                continue
            checks.append(fn())

    elapsed_s = max(0.0, clock() - started)
    within_budget = elapsed_s <= budget_seconds
    statuses = {c.status for c in checks}
    if "FAIL" in statuses or not within_budget:
        overall = "FAIL"
        exit_code = 2
    elif "WARN" in statuses:
        overall = "WARN"
        exit_code = 3 if strict_warnings else 0
    else:
        overall = "PASS"
        exit_code = 0

    return ToolchainPreflightReport(
        schema=SCHEMA_VERSION,
        status=overall,
        within_budget=within_budget,
        elapsed_ms=int(round(elapsed_s * 1000)),
        budget_ms=int(round(budget_seconds * 1000)),
        checks=checks,
        exit_code=exit_code,
    )


def format_report(report: ToolchainPreflightReport) -> str:
    lines = [
        f"TOOLCHAIN PREFLIGHT [{report.status}] elapsed={report.elapsed_ms}ms/{report.budget_ms}ms"
    ]
    for c in report.checks:
        line = f"  [{c.status}] {c.name}: expected={c.expected} actual={c.actual} — {c.summary}"
        if c.fix_command:
            line += f" | fix: {c.fix_command}"
        lines.append(line)
    return "\n".join(lines)


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-root", default=str(Path(__file__).resolve().parents[1]))
    parser.add_argument("--zig-policy", choices=("auto", "require", "skip"), default="auto")
    parser.add_argument("--budget-seconds", type=float, default=DEFAULT_BUDGET_SECONDS)
    parser.add_argument("--strict-warnings", action="store_true")
    parser.add_argument("--json", action="store_true", dest="as_json")
    args = parser.parse_args(argv)

    report = run_preflight(
        repo_root=Path(args.repo_root),
        zig_policy=args.zig_policy,
        budget_seconds=args.budget_seconds,
        strict_warnings=args.strict_warnings,
    )

    if args.as_json:
        print(json.dumps(report.to_dict(), indent=2, sort_keys=True))
    else:
        print(format_report(report))

    for c in report.checks:
        if c.status == "FAIL":
            print(f"::error title=Pre-compile toolchain check failed ({c.name})::{c.summary}", file=sys.stderr)
        elif c.status == "WARN":
            print(f"::warning title=Pre-compile toolchain check warning ({c.name})::{c.summary}", file=sys.stderr)

    gh_summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if gh_summary:
        with open(gh_summary, "a", encoding="utf-8") as fh:
            fh.write("### Pre-Compile Release Toolchain Preflight\n\n")
            fh.write(f"- **Status:** `{report.status}` (`{report.elapsed_ms} ms`)\n\n")
            fh.write("| Tool | Status | Expected | Actual |\n| --- | --- | --- | --- |\n")
            for c in report.checks:
                fh.write(f"| `{c.name}` | `{c.status}` | `{c.expected}` | `{c.actual}` |\n")
            fh.write("\n")

    return report.exit_code


if __name__ == "__main__":
    sys.exit(main())
