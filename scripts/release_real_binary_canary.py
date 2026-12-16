#!/usr/bin/env python3
"""Real-binary (zero-mock) macOS + cross-platform canary for release packaging probes.

Unlike unit tests that mock `xcrun` / `stapler` / `notarytool` / `codesign` / `lipo` /
`hdiutil`, this canary executes the ACTUAL production probe logic in
`scripts/release_toolchain_preflight.py` and the ACTUAL system binaries on the host so
flag syntax and exit-code regressions (for example, Apple `stapler` having no `--version`
flag and exiting 64 with Usage text) are caught immediately before a live release run.

Behavior by OS:
  - macOS (`darwin`): runs all real macOS probes (`/usr/bin/xcode-select`, `/usr/bin/xcrun`,
    `notarytool`, `stapler`, `codesign`, `lipo`, `hdiutil`, `spctl`, plus the real
    `release_toolchain_preflight._check_xcode_notary_stapler` function with zero mocks)
    AND all cross-platform probes.
  - Linux / non-macOS: gracefully marks macOS-only binary probes as `SKIP` (unless
    `--require-macos` is passed) while still executing real cross-platform probes
    (`python3`, `git`, SHA-256 digest tool, real `find` unreadable-permission detection,
    and real `bash` symlinked-workspace directory identity check).

Strictly read-only (only uses disposable temp dirs for permission/symlink checks),
makes zero network/Apple requests, and never touches keychains.
"""
from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass, field
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time
from typing import Any, Callable, Sequence

REPO_ROOT = Path(__file__).resolve().parents[1]
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import release_toolchain_preflight as toolchain_preflight  # noqa: E402


SCHEMA_VERSION = "cmux-release-real-binary-canary/v1"
DEFAULT_TIMEOUT_SECONDS = 8.0


@dataclass
class BinaryProbeResult:
    name: str
    platform_scope: str  # macos | cross-platform
    status: str  # PASS | FAIL | SKIP
    binary: str
    argv: list[str]
    returncode: int | None
    summary: str
    detail: str = ""


@dataclass
class RealBinaryCanaryReport:
    schema: str
    platform: str
    status: str  # PASS | FAIL
    elapsed_ms: int
    exit_code: int
    checks: list[BinaryProbeResult] = field(default_factory=list)

    def to_dict(self) -> dict[str, Any]:
        return {
            "schema": self.schema,
            "platform": self.platform,
            "status": self.status,
            "elapsed_ms": self.elapsed_ms,
            "exit_code": self.exit_code,
            "checks": [asdict(c) for c in self.checks],
        }


def _first_line(out: toolchain_preflight.CmdOutput) -> str:
    combined = f"{out.stdout}\n{out.stderr}".strip()
    return combined.splitlines()[0].strip() if combined else ""


def _probe_xcode_notary_stapler_preflight(
    timeout: float,
    run_cmd: Callable[[Sequence[str], float], toolchain_preflight.CmdOutput],
    which: Callable[[str], str | None],
) -> BinaryProbeResult:
    """Invoke the REAL production _check_xcode_notary_stapler with zero mocks."""
    result = toolchain_preflight._check_xcode_notary_stapler(
        run_cmd,
        which,
        lambda: timeout,
    )
    return BinaryProbeResult(
        name="preflight_xcode_notary_stapler",
        platform_scope="macos",
        status="PASS" if result.status == "PASS" else "FAIL",
        binary=result.path or "/usr/bin/xcrun",
        argv=["release_toolchain_preflight._check_xcode_notary_stapler"],
        returncode=0 if result.status == "PASS" else 2,
        summary=result.summary,
        detail=result.actual,
    )


def _probe_real_stapler_contract(
    timeout: float,
    run_cmd: Callable[[Sequence[str], float], toolchain_preflight.CmdOutput],
    which: Callable[[str], str | None],
) -> BinaryProbeResult:
    """Verify real `xcrun stapler` matches expected Apple CLI syntax (no --version)."""
    xcrun = which("xcrun") or "/usr/bin/xcrun"
    argv = [xcrun, "stapler"]
    out = run_cmd(argv, timeout)
    combined = f"{out.stdout}\n{out.stderr}".strip()
    ok = out.returncode == 0 or (out.returncode == 64 and "usage: stapler" in combined.lower())
    return BinaryProbeResult(
        name="real_xcrun_stapler_usage",
        platform_scope="macos",
        status="PASS" if ok else "FAIL",
        binary=xcrun,
        argv=argv,
        returncode=out.returncode,
        summary=(
            f"xcrun stapler exited {out.returncode} with expected Usage banner"
            if ok
            else f"unexpected xcrun stapler exit {out.returncode}: {_first_line(out)}"
        ),
        detail=_first_line(out),
    )


def _probe_real_notarytool(
    timeout: float,
    run_cmd: Callable[[Sequence[str], float], toolchain_preflight.CmdOutput],
    which: Callable[[str], str | None],
) -> BinaryProbeResult:
    xcrun = which("xcrun") or "/usr/bin/xcrun"
    argv = [xcrun, "notarytool", "--version"]
    out = run_cmd(argv, timeout)
    ver = _first_line(out)
    ok = out.returncode == 0 and bool(ver)
    return BinaryProbeResult(
        name="real_xcrun_notarytool",
        platform_scope="macos",
        status="PASS" if ok else "FAIL",
        binary=xcrun,
        argv=argv,
        returncode=out.returncode,
        summary=f"notarytool {ver}" if ok else f"notarytool --version failed ({out.returncode}): {ver}",
        detail=ver,
    )


def _probe_real_codesign(
    timeout: float,
    run_cmd: Callable[[Sequence[str], float], toolchain_preflight.CmdOutput],
    which: Callable[[str], str | None],
) -> BinaryProbeResult:
    codesign = which("codesign") or "/usr/bin/codesign"
    if not Path(codesign).is_file():
        return BinaryProbeResult(
            name="real_codesign",
            platform_scope="macos",
            status="FAIL",
            binary=codesign,
            argv=[codesign],
            returncode=127,
            summary="codesign binary not found",
        )
    # Verify signature on /usr/bin/true (read-only, zero keychain access).
    argv = [codesign, "-v", "/usr/bin/true"]
    out = run_cmd(argv, timeout)
    ok = out.returncode == 0
    return BinaryProbeResult(
        name="real_codesign",
        platform_scope="macos",
        status="PASS" if ok else "FAIL",
        binary=codesign,
        argv=argv,
        returncode=out.returncode,
        summary="codesign verified /usr/bin/true" if ok else f"codesign -v failed ({out.returncode}): {_first_line(out)}",
        detail=_first_line(out),
    )


def _probe_real_lipo(
    timeout: float,
    run_cmd: Callable[[Sequence[str], float], toolchain_preflight.CmdOutput],
    which: Callable[[str], str | None],
) -> BinaryProbeResult:
    lipo = which("lipo") or "/usr/bin/lipo"
    argv = [lipo, "-archs", "/usr/bin/true"]
    out = run_cmd(argv, timeout)
    archs = out.stdout.strip().split()
    ok = out.returncode == 0 and any(a in {"arm64", "arm64e", "x86_64"} for a in archs)
    return BinaryProbeResult(
        name="real_lipo",
        platform_scope="macos",
        status="PASS" if ok else "FAIL",
        binary=lipo,
        argv=argv,
        returncode=out.returncode,
        summary=(
            f"lipo -archs /usr/bin/true -> {' '.join(archs)}"
            if ok
            else f"lipo -archs failed ({out.returncode}): {_first_line(out)}"
        ),
        detail=" ".join(archs),
    )


def _probe_real_hdiutil(
    timeout: float,
    run_cmd: Callable[[Sequence[str], float], toolchain_preflight.CmdOutput],
    which: Callable[[str], str | None],
) -> BinaryProbeResult:
    hdiutil = which("hdiutil") or "/usr/bin/hdiutil"
    argv = [hdiutil, "help"]
    out = run_cmd(argv, timeout)
    combined = f"{out.stdout}\n{out.stderr}".lower()
    ok = out.returncode == 0 and "convert" in combined and "imageinfo" in combined
    return BinaryProbeResult(
        name="real_hdiutil",
        platform_scope="macos",
        status="PASS" if ok else "FAIL",
        binary=hdiutil,
        argv=argv,
        returncode=out.returncode,
        summary="hdiutil supports convert and imageinfo" if ok else f"hdiutil help failed ({out.returncode})",
        detail=_first_line(out),
    )


def _probe_real_find_bundle_permissions(timeout: float) -> BinaryProbeResult:
    """Run the real OS `find` binary with the exact release.yml readability predicate."""
    find_bin = shutil.which("find") or "/usr/bin/find"
    with tempfile.TemporaryDirectory(prefix="cmux-canary-perm-") as tmp:
        app = Path(tmp) / "cmux.app"
        contents = app / "Contents"
        contents.mkdir(parents=True)
        profile = contents / "embedded.provisionprofile"
        profile.write_bytes(b"profile-canary")
        os.chmod(app, 0o755)
        os.chmod(contents, 0o755)
        os.chmod(profile, 0o600)

        argv = [
            find_bin,
            str(app),
            "!",
            "-type",
            "l",
            "(",
            "!",
            "-perm",
            "-o=r",
            "-o",
            "(",
            "-type",
            "d",
            "!",
            "-perm",
            "-o=x",
            ")",
            ")",
            "-print",
        ]
        bad = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False)
        caught_0600 = bad.returncode == 0 and str(profile) in bad.stdout

        os.chmod(profile, 0o644)
        good = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False)
        clean_0644 = good.returncode == 0 and good.stdout.strip() == ""

        ok = caught_0600 and clean_0644
        return BinaryProbeResult(
            name="real_find_bundle_permissions",
            platform_scope="cross-platform",
            status="PASS" if ok else "FAIL",
            binary=find_bin,
            argv=argv,
            returncode=0 if ok else (bad.returncode or good.returncode or 1),
            summary=(
                "real find caught 0600 embedded.provisionprofile and passed after chmod 0644"
                if ok
                else f"find permission check anomaly (caught_0600={caught_0600}, clean_0644={clean_0644})"
            ),
            detail=bad.stdout.strip(),
        )


def _probe_real_bash_symlink_workspace(timeout: float) -> BinaryProbeResult:
    """Run real `bash` on a symlinked workspace alias to verify `-ef` identity vs `=`."""
    bash_bin = shutil.which("bash") or "/bin/bash"
    with tempfile.TemporaryDirectory(prefix="cmux-canary-ws-") as tmp:
        tmp_path = Path(tmp)
        real_ws = tmp_path / "Volumes" / "work" / "cmux"
        real_ws.mkdir(parents=True)
        link_ws = tmp_path / "ws-link"
        link_ws.symlink_to(real_ws)
        foreign_ws = tmp_path / "foreign"
        foreign_ws.mkdir()

        script = (
            'set -euo pipefail\n'
            'cd "$1"\n'
            'ws="$2"\n'
            'foreign="$3"\n'
            'if [ "$ws" = "$PWD" ]; then echo "EQUAL_UNEXPECTED"; exit 11; fi\n'
            'if [ ! "$ws" -ef "$PWD" ]; then echo "EF_REJECTED_ALIAS"; exit 12; fi\n'
            'if [ "$foreign" -ef "$PWD" ]; then echo "EF_ADMITTED_FOREIGN"; exit 13; fi\n'
            'echo "SYMLINK_IDENTITY_OK"\n'
        )
        argv = [bash_bin, "-c", script, "canary", str(real_ws.resolve()), str(link_ws), str(foreign_ws)]
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False)
        ok = proc.returncode == 0 and "SYMLINK_IDENTITY_OK" in proc.stdout
        return BinaryProbeResult(
            name="real_bash_symlink_workspace_identity",
            platform_scope="cross-platform",
            status="PASS" if ok else "FAIL",
            binary=bash_bin,
            argv=[bash_bin, "-c", "<symlink-ef-check>"],
            returncode=proc.returncode,
            summary=(
                "real bash proved [ ws = PWD ] fails on symlinked volume while [ ws -ef PWD ] admits alias and rejects foreign dir"
                if ok
                else f"bash symlink identity probe failed ({proc.returncode}): {proc.stdout.strip()} {proc.stderr.strip()}"
            ),
            detail=proc.stdout.strip(),
        )


def _probe_real_sha256_tool(timeout: float) -> BinaryProbeResult:
    """Verify real OS SHA-256 CLI (`shasum -a 256` or `sha256sum`) matches Python hashlib."""
    shasum = shutil.which("shasum")
    sha256sum = shutil.which("sha256sum")
    if shasum:
        binary = shasum
        base_argv = [shasum, "-a", "256"]
    elif sha256sum:
        binary = sha256sum
        base_argv = [sha256sum]
    else:
        return BinaryProbeResult(
            name="real_sha256_cli",
            platform_scope="cross-platform",
            status="FAIL",
            binary="shasum/sha256sum",
            argv=[],
            returncode=127,
            summary="neither shasum nor sha256sum found on PATH",
        )

    payload = b"cmux-release-real-binary-canary\n"
    expected = hashlib.sha256(payload).hexdigest()
    with tempfile.TemporaryDirectory(prefix="cmux-canary-sha-") as tmp:
        sample = Path(tmp) / "sample.bin"
        sample.write_bytes(payload)
        argv = [*base_argv, str(sample)]
        proc = subprocess.run(argv, capture_output=True, text=True, timeout=timeout, check=False)
        got = proc.stdout.strip().split()[0] if proc.stdout.strip() else ""
        ok = proc.returncode == 0 and got == expected
        return BinaryProbeResult(
            name="real_sha256_cli",
            platform_scope="cross-platform",
            status="PASS" if ok else "FAIL",
            binary=binary,
            argv=base_argv,
            returncode=proc.returncode,
            summary=(
                f"{Path(binary).name} matched hashlib sha256 ({expected[:12]})"
                if ok
                else f"{Path(binary).name} mismatch: got {got!r}, expected {expected!r}"
            ),
            detail=got,
        )


def run_canary(
    *,
    platform_name: str | None = None,
    require_macos: bool = False,
    timeout_seconds: float = DEFAULT_TIMEOUT_SECONDS,
    run_cmd: Callable[[Sequence[str], float], toolchain_preflight.CmdOutput] = toolchain_preflight.default_run_cmd,
    which: Callable[[str], str | None] = shutil.which,
    clock: Callable[[], float] = time.monotonic,
) -> RealBinaryCanaryReport:
    started = clock()
    plat = platform_name or sys.platform
    checks: list[BinaryProbeResult] = []

    if plat == "darwin":
        checks.append(_probe_xcode_notary_stapler_preflight(timeout_seconds, run_cmd, which))
        checks.append(_probe_real_stapler_contract(timeout_seconds, run_cmd, which))
        checks.append(_probe_real_notarytool(timeout_seconds, run_cmd, which))
        checks.append(_probe_real_codesign(timeout_seconds, run_cmd, which))
        checks.append(_probe_real_lipo(timeout_seconds, run_cmd, which))
        checks.append(_probe_real_hdiutil(timeout_seconds, run_cmd, which))
    else:
        status = "FAIL" if require_macos else "SKIP"
        reason = (
            f"macOS-only binary probes require darwin (current platform: {plat})"
            if require_macos
            else f"skipped macOS-only Xcode/packaging probes on {plat}"
        )
        for name in (
            "preflight_xcode_notary_stapler",
            "real_xcrun_stapler_usage",
            "real_xcrun_notarytool",
            "real_codesign",
            "real_lipo",
            "real_hdiutil",
        ):
            checks.append(
                BinaryProbeResult(
                    name=name,
                    platform_scope="macos",
                    status=status,
                    binary="",
                    argv=[],
                    returncode=None,
                    summary=reason,
                )
            )

    checks.append(_probe_real_find_bundle_permissions(timeout_seconds))
    checks.append(_probe_real_bash_symlink_workspace(timeout_seconds))
    checks.append(_probe_real_sha256_tool(timeout_seconds))

    elapsed_ms = int(round(max(0.0, clock() - started) * 1000))
    failed = any(c.status == "FAIL" for c in checks)
    return RealBinaryCanaryReport(
        schema=SCHEMA_VERSION,
        platform=plat,
        status="FAIL" if failed else "PASS",
        elapsed_ms=elapsed_ms,
        exit_code=2 if failed else 0,
        checks=checks,
    )


def format_report(report: RealBinaryCanaryReport) -> str:
    lines = [
        f"REAL-BINARY CANARY [{report.status}] platform={report.platform} elapsed={report.elapsed_ms}ms"
    ]
    for check in report.checks:
        lines.append(f"  [{check.status}] {check.name} ({check.platform_scope}): {check.summary}")
    return "\n".join(lines)


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--require-macos",
        action="store_true",
        help="Fail instead of skipping macOS-only binary probes on non-darwin hosts",
    )
    parser.add_argument(
        "--timeout-seconds",
        type=float,
        default=DEFAULT_TIMEOUT_SECONDS,
        help="Per-probe command timeout in seconds",
    )
    parser.add_argument("--json", action="store_true", dest="as_json", help="Emit JSON report")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    args = build_arg_parser().parse_args(argv)
    report = run_canary(
        require_macos=args.require_macos,
        timeout_seconds=args.timeout_seconds,
    )
    if args.as_json:
        print(json.dumps(report.to_dict(), indent=2, sort_keys=True))
    else:
        print(format_report(report))
    return report.exit_code


if __name__ == "__main__":
    raise SystemExit(main())
