#!/usr/bin/env python3
"""Release helper staging, bundling, and binary architecture/SDK verification.

Extracts the release helper staging (`Install universal Ghostty CLI helper`),
helper bundling (`Bundle verified release helpers`), and binary/SDK
verification (`Verify binary architectures` in both `build-universal` and
`build-sign-notarize`) out of inline bash in `.github/workflows/release.yml`
into a typed, unit-tested module.

Subcommands:
  stage-helpers   Stage Ghostty CLI helper and resolved cmux-tui client into
                  $RUNNER_TEMP and emit RELEASE_HELPERS (and optional
                  CMUX_TUI_ARM64_ONLY=1 on dry-run fallback) to $GITHUB_ENV.
  bundle-helpers  Copy staged helpers into cmux.app/Contents/Resources/bin and
                  verify/strip when resuming with PRESIGN_NEEDS_METADATA=true.
  verify-archs    Verify Mach-O architectures, CLI symlinks, diff sidecar, and
                  selected macOS SDK major (>= 26) for build-universal or
                  variant release bundles.
"""
from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import platform
import re
import subprocess
import sys
import tempfile
from typing import Any, Callable, Mapping, Sequence

SHA40_RE = re.compile(r"^[0-9a-f]{40}$")
ALLOWED_TUI_MANIFESTS: frozenset[str] = frozenset({
    "manifest.json",
    "manifest-universal.json",
})
TUI_MANIFEST_BASE_URL = "https://files.cmux.com/cmux-tui"
X86_TUI_BINARY_KEY = "cmux-tui-x86_64-apple-darwin"
CLI_SYMLINK_ALIASES: tuple[str, ...] = ("cmux-tui", "acpmux")
BUNDLED_BIN_HELPERS: tuple[str, ...] = ("optchat-chief", "cmux-mobile-host")
MIN_MACOS_SDK_MAJOR = 26
DEFAULT_APP_PATH = Path("build-universal/Build/Products/Release/cmux.app")
DEFAULT_GHOSTTY_HELPER_PATH = Path("ghostty-cli-helper/ghostty")


class ReleaseHelperError(RuntimeError):
    """Fail-closed validation or command error during release helper processing."""


@dataclass(frozen=True)
class TuiManifestPlan:
    commit: str
    manifest_name: str
    manifest_url: str
    tui_arch: str
    arm64_only: bool
    used_universal_supplement: bool
    warning: str | None = None


def check_expected_archs(got: str, expected: str) -> None:
    """Verify every expected architecture token is present in `lipo -archs` output."""
    expected_tokens = expected.split()
    if not expected_tokens:
        raise ReleaseHelperError("expected architecture list is empty")
    got_tokens = set(got.split())
    for want in expected_tokens:
        if want not in got_tokens:
            raise ReleaseHelperError(
                f"Expected arch {want} in '{got}' (want '{expected}')"
            )


def parse_lc_build_version_sdk(otool_output: str) -> str:
    """Extract the first `sdk <version>` inside an `LC_BUILD_VERSION` load command."""
    in_version = False
    for line in otool_output.splitlines():
        if "LC_BUILD_VERSION" in line:
            in_version = True
            continue
        if in_version and "sdk " in line:
            parts = line.split()
            if len(parts) >= 2:
                return parts[1]
    raise ReleaseHelperError("failed to parse LC_BUILD_VERSION sdk from otool output")


def validate_sdk_version(
    app_sdk_version: str,
    selected_sdk_version: str,
    *,
    min_major: int = MIN_MACOS_SDK_MAJOR,
) -> int:
    """Verify selected Xcode SDK major is >= min_major and matches app's LC_BUILD_VERSION SDK."""
    raw_selected = selected_sdk_version.strip()
    major_str = raw_selected.split(".", 1)[0]
    if not major_str.isdigit():
        raise ReleaseHelperError(
            f"invalid selected Xcode SDK version: {selected_sdk_version!r}"
        )
    selected_major = int(major_str)
    if selected_major < min_major:
        raise ReleaseHelperError(
            f"Selected Xcode SDK major {selected_major} is below required minimum {min_major}"
        )
    app_sdk = app_sdk_version.strip()
    if not app_sdk.startswith(f"{selected_major}."):
        raise ReleaseHelperError(
            f"App SDK version '{app_sdk}' does not match selected Xcode SDK major {selected_major}"
        )
    return selected_major


def validate_tui_manifest_inputs(commit: str, manifest: str) -> tuple[str, str]:
    """Validate 40-hex cmux-tui commit SHA and manifest filename allowlist."""
    clean_commit = commit.strip()
    if not SHA40_RE.fullmatch(clean_commit):
        raise ReleaseHelperError("resolve-release-cmux-tui-client produced no commit")
    clean_manifest = manifest.strip() or "manifest.json"
    if clean_manifest not in ALLOWED_TUI_MANIFESTS:
        raise ReleaseHelperError(
            f"resolve-release-cmux-tui-client produced invalid manifest: {clean_manifest}"
        )
    return clean_commit, clean_manifest


def manifest_has_x86_darwin(payload: Mapping[str, Any] | None) -> bool:
    """Return True if a parsed cmux-tui manifest JSON contains the x86_64 macOS binary."""
    if not isinstance(payload, Mapping):
        return False
    binaries = payload.get("binaries")
    if not isinstance(binaries, Mapping):
        return False
    return bool(binaries.get(X86_TUI_BINARY_KEY))


def resolve_tui_manifest_plan(
    *,
    commit: str,
    manifest: str,
    variant: str,
    event_name: str,
    prepare_tag: str,
    key: str,
    fetch_manifest: Callable[[str], Mapping[str, Any] | None],
) -> TuiManifestPlan:
    """Resolve the cmux-tui manifest URL and target arch for a release variant."""
    clean_commit, clean_manifest = validate_tui_manifest_inputs(commit, manifest)
    manifest_url = f"{TUI_MANIFEST_BASE_URL}/{clean_commit}/{clean_manifest}"

    if variant == "arm64":
        return TuiManifestPlan(
            commit=clean_commit,
            manifest_name=clean_manifest,
            manifest_url=manifest_url,
            tui_arch="arm64",
            arm64_only=False,
            used_universal_supplement=False,
        )

    if manifest_has_x86_darwin(fetch_manifest(manifest_url)):
        return TuiManifestPlan(
            commit=clean_commit,
            manifest_name=clean_manifest,
            manifest_url=manifest_url,
            tui_arch=variant,
            arm64_only=False,
            used_universal_supplement=False,
        )

    if clean_manifest == "manifest.json":
        univ_url = f"{TUI_MANIFEST_BASE_URL}/{clean_commit}/manifest-universal.json"
        if manifest_has_x86_darwin(fetch_manifest(univ_url)):
            return TuiManifestPlan(
                commit=clean_commit,
                manifest_name="manifest-universal.json",
                manifest_url=univ_url,
                tui_arch=variant,
                arm64_only=False,
                used_universal_supplement=True,
            )

    if event_name != "workflow_dispatch" or bool(prepare_tag):
        raise ReleaseHelperError(
            f"::error title=No Intel CLI::cmux-tui tree {key} has no "
            "x86_64-apple-darwin build; tag a commit an rc/** push built "
            "(cmux-tui-artifacts.yml), so this release ships Intel."
        )
    if variant == "x86_64":
        raise ReleaseHelperError(
            f"::error title=No Intel CLI::cmux-tui tree {key} has no "
            "x86_64-apple-darwin build for x86_64 variant."
        )

    return TuiManifestPlan(
        commit=clean_commit,
        manifest_name=clean_manifest,
        manifest_url=manifest_url,
        tui_arch="arm64",
        arm64_only=True,
        used_universal_supplement=False,
        warning=(
            f"::warning title=arm64-only CLI::cmux-tui tree {key} has no "
            "x86_64-apple-darwin build; this dry run bundles an arm64-only "
            "bin/cmux and its appcast item requires arm64."
        ),
    )


def verify_cli_symlinks(bin_dir: Path) -> None:
    """Verify `cmux-tui` and `acpmux` in `bin_dir` are symlinks pointing to `cmux`."""
    for alias in CLI_SYMLINK_ALIASES:
        alias_path = bin_dir / alias
        if not alias_path.is_symlink() or os.readlink(alias_path) != "cmux":
            raise ReleaseHelperError(f"bin/{alias} is not a symlink to cmux")


def find_screen_sharing_helper(app_path: Path) -> Path:
    """Locate the executable Screen Sharing helper inside `app_path/Contents/Library`."""
    lib_dir = app_path / "Contents" / "Library"
    candidates = sorted(
        lib_dir.glob("* Helper.app/Contents/MacOS/cmux-screen-sharing")
    )
    if not candidates or not (
        candidates[0].is_file() and os.access(candidates[0], os.X_OK)
    ):
        raise ReleaseHelperError("no Screen Sharing helper in the app")
    return candidates[0]


def should_use_static_sidecar_check(
    *,
    mode: str,
    force_static_only: bool,
    variant: str,
    host_machine: str,
) -> bool:
    """Return True when diff-sidecar verification must avoid executing the binary."""
    if force_static_only or mode == "universal":
        return True
    return variant == "x86_64" and host_machine == "arm64"


def _append_github_env(github_env: Path, key: str, value: str) -> None:
    with github_env.open("a", encoding="utf-8") as fh:
        fh.write(f"{key}={value}\n")


def _run_checked(cmd: Sequence[str], *, capture_stdout: bool = False) -> str:
    proc = subprocess.run(
        list(cmd),
        stdout=subprocess.PIPE if capture_stdout else None,
        stderr=None,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        raise ReleaseHelperError(
            f"command failed (exit {proc.returncode}): {' '.join(cmd)}"
        )
    return (proc.stdout or "").strip() if capture_stdout else ""


def _fetch_manifest_via_curl(url: str) -> Mapping[str, Any] | None:
    proc = subprocess.run(
        ["curl", "-fsSL", "--retry", "3", url],
        capture_output=True,
        text=True,
        check=False,
    )
    if proc.returncode != 0:
        return None
    try:
        parsed = json.loads(proc.stdout)
    except json.JSONDecodeError:
        return None
    return parsed if isinstance(parsed, Mapping) else None


def _lipo_bin(env: Mapping[str, str]) -> str:
    return env.get("CMUX_LIPO_BIN") or "/usr/bin/lipo"


def _lipo_archs(binary: Path, env: Mapping[str, str]) -> str:
    return _run_checked([_lipo_bin(env), "-archs", str(binary)], capture_stdout=True)


def run_stage_helpers(
    *,
    env: Mapping[str, str],
    ghostty_helper: Path = DEFAULT_GHOSTTY_HELPER_PATH,
    fetch_manifest: Callable[[str], Mapping[str, Any] | None] = _fetch_manifest_via_curl,
) -> Path:
    """Execute the `Install universal Ghostty CLI helper` workflow step."""
    runner_temp = env.get("RUNNER_TEMP") or ""
    if not runner_temp:
        raise ReleaseHelperError("RUNNER_TEMP must be set")
    github_env_raw = env.get("GITHUB_ENV") or ""
    if not github_env_raw:
        raise ReleaseHelperError("GITHUB_ENV must be set")
    github_env = Path(github_env_raw)

    variant = env.get("RELEASE_VARIANT") or ""
    if not variant:
        raise ReleaseHelperError("RELEASE_VARIANT must be set")
    presign_needs_metadata = env.get("PRESIGN_NEEDS_METADATA") == "true"

    stage = Path(tempfile.mkdtemp(prefix="release-helpers.", dir=runner_temp))
    (stage / "Contents").mkdir(parents=True, exist_ok=True)

    if not presign_needs_metadata:
        print("::group::Verify universal Ghostty CLI helper", flush=True)
        _run_checked([
            "./scripts/install-prebuilt-ghostty-cli-helper.sh",
            str(ghostty_helper),
            str(stage),
        ])
        print("::endgroup::", flush=True)

    print(f"::group::Verify cmux-tui manifest and {variant} producers", flush=True)
    plan = resolve_tui_manifest_plan(
        commit=env.get("CMUX_TUI_CLIENT_COMMIT") or "",
        manifest=env.get("CMUX_TUI_CLIENT_MANIFEST") or "",
        variant=variant,
        event_name=env.get("GITHUB_EVENT_NAME") or "",
        prepare_tag=env.get("PREPARE_TAG") or "",
        key=env.get("CMUX_TUI_CLIENT_KEY") or "",
        fetch_manifest=fetch_manifest,
    )
    if plan.used_universal_supplement:
        print(f"Using universal supplement manifest: {plan.manifest_url}", flush=True)
    if plan.warning:
        print(plan.warning, flush=True)
    if plan.arm64_only:
        _append_github_env(github_env, "CMUX_TUI_ARM64_ONLY", "1")

    _run_checked([
        "./scripts/install-cmux-tui-client.sh",
        str(stage),
        "--arch",
        plan.tui_arch,
        "--manifest-url",
        plan.manifest_url,
        "--expected-commit",
        plan.commit,
        "--release-tree-key",
        env.get("CMUX_TUI_CLIENT_KEY") or "",
        "--require-capability",
        "wireguard-hub",
        "--require-acpmux",
    ])
    _run_checked([
        "./scripts/cmux-next/check-daemon-capabilities.sh",
        "--static-only",
        "--binary",
        str(stage / "Contents" / "Resources" / "bin" / "cmux-tui"),
    ])
    print("::endgroup::", flush=True)

    helpers_bin = stage / "Contents" / "Resources" / "bin"
    _append_github_env(github_env, "RELEASE_HELPERS", str(helpers_bin))
    return helpers_bin


def run_bundle_helpers(
    *,
    env: Mapping[str, str],
    app_path: Path = DEFAULT_APP_PATH,
) -> None:
    """Execute the `Bundle verified release helpers` workflow step."""
    helpers_raw = env.get("RELEASE_HELPERS") or ""
    if not helpers_raw:
        raise ReleaseHelperError("RELEASE_HELPERS must be set")
    helpers_dir = Path(helpers_raw)
    version_file = helpers_dir / "cmux-tui.version"
    if not version_file.is_file() or version_file.stat().st_size == 0:
        raise ReleaseHelperError(
            f"missing or empty staged cmux-tui.version at {version_file}"
        )

    bin_dir = app_path / "Contents" / "Resources" / "bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    _run_checked(["rsync", "-aI", f"{helpers_dir}/", f"{bin_dir}/"])

    if env.get("PRESIGN_NEEDS_METADATA") == "true":
        cli_archs = _lipo_archs(bin_dir / "cmux", env)
        expected_cli = (
            "arm64"
            if env.get("CMUX_TUI_ARM64_ONLY")
            else (env.get("NIGHTLY_COMPILE_ARCHS") or "")
        )
        check_expected_archs(cli_archs, expected_cli)
        verify_cli_symlinks(bin_dir)
        _run_checked(["./scripts/strip-release-bundle.sh", str(app_path)])


def run_verify_archs(
    *,
    mode: str,
    env: Mapping[str, str],
    app_path: Path = DEFAULT_APP_PATH,
    force_static_only: bool = False,
    host_machine: str | None = None,
) -> None:
    """Execute the `Verify binary architectures` workflow step."""
    if mode not in ("universal", "variant"):
        raise ReleaseHelperError(f"unsupported verify-archs mode: {mode!r}")

    compile_archs = env.get("NIGHTLY_COMPILE_ARCHS") or ""
    if not compile_archs.strip():
        raise ReleaseHelperError("NIGHTLY_COMPILE_ARCHS must be set")

    bin_dir = app_path / "Contents" / "Resources" / "bin"
    app_binary = app_path / "Contents" / "MacOS" / "cmux"
    cli_binary = bin_dir / "cmux"
    helper_binary = bin_dir / "ghostty"
    diff_sidecar = bin_dir / "cmux-diff-sidecar"

    app_archs = _lipo_archs(app_binary, env)
    helper_archs = _lipo_archs(helper_binary, env)
    otool_out = _run_checked(["otool", "-l", str(app_binary)], capture_stdout=True)
    sdk_version = parse_lc_build_version_sdk(otool_out)

    if mode == "variant":
        cli_archs = _lipo_archs(cli_binary, env)
        print(f"App binary architectures: {app_archs}", flush=True)
        print(f"CLI binary architectures: {cli_archs}", flush=True)
        print(f"Ghostty helper architectures: {helper_archs}", flush=True)
        print(f"App SDK version: {sdk_version}", flush=True)
    else:
        cli_archs = ""

    check_expected_archs(app_archs, compile_archs)
    if mode == "variant":
        expected_cli = "arm64" if env.get("CMUX_TUI_ARM64_ONLY") else compile_archs
        check_expected_archs(cli_archs, expected_cli)
    check_expected_archs(helper_archs, compile_archs)

    for helper in BUNDLED_BIN_HELPERS:
        h_archs = _lipo_archs(bin_dir / helper, env)
        if mode == "variant":
            print(f"bin/{helper} architectures: {h_archs}", flush=True)
        check_expected_archs(h_archs, compile_archs)

    screen_helper = find_screen_sharing_helper(app_path)
    screen_archs = _lipo_archs(screen_helper, env)
    if mode == "variant":
        print(f"Screen Sharing helper architectures: {screen_archs}", flush=True)
    check_expected_archs(screen_archs, compile_archs)

    if mode == "variant":
        verify_cli_symlinks(bin_dir)

    machine = host_machine or platform.machine()
    sidecar_cmd = [
        "./scripts/verify-diff-sidecar-artifact.sh",
        str(diff_sidecar),
        "--archs",
        compile_archs,
    ]
    if should_use_static_sidecar_check(
        mode=mode,
        force_static_only=force_static_only,
        variant=env.get("RELEASE_VARIANT") or "",
        host_machine=machine,
    ):
        sidecar_cmd.append("--static-only")
    _run_checked(sidecar_cmd)

    selected_sdk = _run_checked(
        ["xcrun", "--sdk", "macosx", "--show-sdk-version"],
        capture_stdout=True,
    )
    selected_major = validate_sdk_version(sdk_version, selected_sdk)
    if mode == "variant":
        print(f"Selected Xcode SDK major: {selected_major}", flush=True)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Public macOS release helper staging, bundling, and architecture/SDK verification."
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_stage = sub.add_parser("stage-helpers", help="Stage Ghostty and cmux-tui helpers.")
    p_stage.add_argument(
        "--ghostty-helper",
        type=Path,
        default=DEFAULT_GHOSTTY_HELPER_PATH,
        help="Path to the prebuilt universal Ghostty CLI helper binary.",
    )

    p_bundle = sub.add_parser("bundle-helpers", help="Copy staged helpers into the .app bundle.")
    p_bundle.add_argument(
        "--app",
        type=Path,
        default=DEFAULT_APP_PATH,
        help="Path to the Release cmux.app bundle.",
    )

    p_verify = sub.add_parser("verify-archs", help="Verify bundle binary architectures and macOS SDK.")
    p_verify.add_argument(
        "--mode",
        choices=("universal", "variant"),
        required=True,
        help="Verification mode: universal (pre-CLI build-universal) or variant (build-sign-notarize).",
    )
    p_verify.add_argument(
        "--app",
        type=Path,
        default=DEFAULT_APP_PATH,
        help="Path to the Release cmux.app bundle.",
    )
    p_verify.add_argument(
        "--static-only",
        action="store_true",
        help="Always pass --static-only to verify-diff-sidecar-artifact.sh.",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        if args.command == "stage-helpers":
            run_stage_helpers(env=os.environ, ghostty_helper=args.ghostty_helper)
        elif args.command == "bundle-helpers":
            run_bundle_helpers(env=os.environ, app_path=args.app)
        elif args.command == "verify-archs":
            run_verify_archs(
                mode=args.mode,
                env=os.environ,
                app_path=args.app,
                force_static_only=args.static_only,
            )
        else:
            parser.error(f"unknown command: {args.command}")
    except ReleaseHelperError as exc:
        msg = str(exc)
        if msg.startswith("::error"):
            print(msg, flush=True)
        else:
            print(msg, file=sys.stderr, flush=True)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
