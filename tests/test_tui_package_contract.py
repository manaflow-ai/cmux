from __future__ import annotations

import hashlib
import concurrent.futures
import json
import os
import platform
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from unittest import mock



ROOT = Path(__file__).resolve().parents[1]
VALIDATOR = ROOT / "cmux-tui/dist/scripts/validate_package_contract.py"
PYPI_BUILDER = ROOT / "cmux-tui/dist/scripts/package_pypi.py"

VERSION = "1.2.3"
AUTOCLOUD_HELP = "An agent chat on any machine\nCommands:\n  login"
NPM_TARGETS = {
    "cmux-tui-darwin-arm64": ("darwin", "arm64"),
    "cmux-tui-darwin-x64": ("darwin", "x64"),
    "cmux-tui-linux-x64": ("linux", "x64"),
    "cmux-tui-linux-arm64": ("linux", "arm64"),
}
RELAY_TARGETS = {
    name.replace("cmux-tui", "cmux-relay"): value
    for name, value in NPM_TARGETS.items()
}

RELAY_LAUNCHER = ROOT / "cmux-tui/dist/npm/cmux-relay/bin/cmux-relay.js"
NPM_BUILDER = ROOT / "cmux-tui/dist/scripts/package_npm.py"
SSH_MANIFEST = "bin/cmux-tui-ssh/manifest.json"
BUILD_COMMIT = "0123456789abcdef0123456789abcdef01234567"
NOTICE = "THIRD_PARTY_LICENSES.md"
RUST_TARGETS = {
    "darwin-arm64": "aarch64-apple-darwin",
    "darwin-x64": "x86_64-apple-darwin",
    "linux-x64": "x86_64-unknown-linux-musl",
    "linux-arm64": "aarch64-unknown-linux-musl",
}
SSH_ARTIFACTS = {
    "cmux-tui-aarch64-unknown-linux-musl": "cmux-tui-linux-arm64",
    "cmux-tui-x86_64-unknown-linux-musl": "cmux-tui-linux-x64",
    "cmux-tui-aarch64-apple-darwin": "cmux-tui-darwin-arm64",
    "cmux-tui-x86_64-apple-darwin": "cmux-tui-darwin-x64",
}


def host_npm_target() -> str:
    system = platform.system().lower()
    machine = platform.machine().lower()
    if system == "linux":
        if machine in {"aarch64", "arm64"}:
            return "cmux-tui-linux-arm64"
        if machine in {"x86_64", "amd64"}:
            return "cmux-tui-linux-x64"
        raise RuntimeError(f"unsupported test host: {system}-{machine}")
    if system == "darwin":
        if machine in {"x86_64", "amd64"}:
            return "cmux-tui-darwin-x64"
        if machine in {"aarch64", "arm64"}:
            return "cmux-tui-darwin-arm64"
        raise RuntimeError(f"unsupported test host: {system}-{machine}")
    raise RuntimeError(f"unsupported test host: {system}-{machine}")


def write_executable(
    path: Path, output: str = "cmux-tui 1.2.3", *, autocloud_help: str = AUTOCLOUD_HELP
) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    # The installed launcher checks both the release and AutoCloud help (#55901).
    # Keep the responses separate so a missing command cannot pass as a version line.
    path.write_text(
        "#!/bin/sh\n"
        'if [ "$#" -eq 2 ] && [ "$1" = autocloud ] && [ "$2" = --help ]; then\n'
        f"  printf '%s\\n' {shlex.quote(autocloud_help)}\n"
        "  exit 0\n"
        "fi\n"
        f"printf '%s\\n' {shlex.quote(output)}\n"
    )
    path.chmod(0o755)


def write_cmux_binary(
    path: Path, version_output: str, *, autocloud_help: str = AUTOCLOUD_HELP
) -> None:
    """The platform `cmux-tui` binary: its `--version` line, and `autocloud --help` as the real binary prints it.

    The validator checks both (`_require_autocloud`, RFD 0139, #55901), so a fixture that only prints its version
    fails every npm install contract test. `autocloud_help` lets a test drop the help text to see the validator refuse.
    """
    write_executable(path, version_output, autocloud_help=autocloud_help)


def write_relay_launcher_fixture(path: Path) -> None:
    """Write a launcher fixture that resolves and forwards to its platform binary."""

    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        r'''#!/usr/bin/env node
"use strict";

const { spawnSync } = require("child_process");

function isEphemeralNpxPath(value) {
  return value
    .split(/[\\/]+/)
    .some((component) => component.toLowerCase() === "_npx");
}

const packages = {
  "darwin-arm64": "cmux-relay-darwin-arm64",
  "darwin-x64": "cmux-relay-darwin-x64",
  "linux-x64": "cmux-relay-linux-x64",
  "linux-arm64": "cmux-relay-linux-arm64",
};
const key = `${process.platform}-${process.arch}`;
if (process.platform === "win32") {
  console.error("cmux-relay: unsupported_platform (the Rust machine relay requires a Unix PTY backend).");
  process.exit(1);
}
const pkg = packages[key];
const executable = process.env.CMUX_RELAY_FIXTURE_EXECUTABLE || __filename;
if (process.argv.slice(2).includes("--autostart") && isEphemeralNpxPath(executable)) {
  console.error(
    "Install cmux-relay globally (npm install --global cmux-relay) before --autostart.",
  );
  process.exit(2);
}
const binary = require.resolve(`${pkg}/bin/chatmux-relay`);
const runtime = require.resolve(`${pkg}/bin/cmux-tui`);
const result = spawnSync(binary, process.argv.slice(2), {
  stdio: "inherit",
  env: { ...process.env, CHATMUX_RELAY_CMUX_TUI: runtime },
});
if (result.signal) process.kill(process.pid, result.signal);
process.exit(result.status === null ? 1 : result.status);
''',
        encoding="utf-8",
    )
    path.chmod(0o755)


def write_relay_binary_fixture(path: Path) -> None:
    """Write a deterministic stand-in for the generated Rust relay binary."""

    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(
        r'''#!/usr/bin/env node
"use strict";

const fs = require("fs");
const path = require("path");
const args = process.argv.slice(2);

if (args.includes("--version")) {
  process.stdout.write("0.1.0\n");
  process.exit(0);
}

if (args.includes("--status")) {
  const configFlag = args.indexOf("--config");
  const configPath = configFlag >= 0 ? args[configFlag + 1] : path.join(
    process.env.XDG_CONFIG_HOME || path.join(process.env.HOME || ".", ".config"),
    "chatmux-relay",
    "config.json",
  );
  try {
    const config = JSON.parse(fs.readFileSync(configPath, "utf8"));
    if (!config.deviceId || !config.token) throw new Error("incomplete");
    process.stdout.write(`Paired as ${config.name || ""} (${config.deviceId})\n`);
    process.exit(0);
  } catch {
    process.stdout.write("Not paired\n");
    process.exit(1);
  }
}

process.exit(0);
''',
        encoding="utf-8",
    )
    path.chmod(0o755)


def notice_text(kind: str, rust_target: str) -> str:
    return f"# Third-party notices: {kind} {rust_target}\n"


def write_notices(directory: Path) -> Path:
    """The generated notices (package_notices.py output) the packages must carry."""

    directory.mkdir(parents=True, exist_ok=True)
    for rust_target in RUST_TARGETS.values():
        for kind in ("cmux-tui", "relay"):
            (directory / f"{kind}-{rust_target}.md").write_text(notice_text(kind, rust_target))
    return directory


def package_rust_target(name: str) -> str:
    return RUST_TARGETS[name.split("-", 2)[2]]


def write_ssh_manifests(root: Path) -> None:
    """Pin every platform's packaged cmux-tui in every platform package."""

    manifest = {
        "commit": BUILD_COMMIT,
        "binaries": {
            artifact: hashlib.sha256((root / package / "bin/cmux-tui").read_bytes()).hexdigest()
            for artifact, package in SSH_ARTIFACTS.items()
        },
    }
    for name in NPM_TARGETS:
        path = root / name / SSH_MANIFEST
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(manifest) + "\n")


def make_npm_packages(
    root: Path,
    tui_version_output: str | None = None,
    *,
    autocloud_help: str = AUTOCLOUD_HELP,
) -> None:
    root.mkdir()
    for name, (os_name, cpu) in NPM_TARGETS.items():
        package = root / name
        package.mkdir()
        (package / "package.json").write_text(
            json.dumps(
                {
                    "name": name,
                    "version": VERSION,
                    "os": [os_name],
                    "cpu": [cpu],
                    "files": [
                        "bin/cmux-tui",
                        "bin/cmux-tui-hook",
                        "bin/cmux-agent-screen-detection",
                        *(["bin/cmux-tui-host"] if os_name == "linux" else []),
                        SSH_MANIFEST,
                        NOTICE,
                    ],
                }
            )
            + "\n"
        )
        (package / NOTICE).write_text(notice_text("cmux-tui", package_rust_target(name)))
        # What the real binary prints for `--version`: the distribution release.
        write_cmux_binary(
            package / "bin/cmux-tui",
            tui_version_output or f"cmux {VERSION} ({BUILD_COMMIT}; {name})",
            autocloud_help=autocloud_help,
        )
        write_executable(package / "bin/cmux-tui-hook", "cmux-tui-hook 1.2.3")
        write_executable(package / "bin/cmux-agent-screen-detection", "detector")
        if os_name == "linux":
            write_executable(package / "bin/cmux-tui-host", "cmux-tui-host")
    write_ssh_manifests(root)

    for name, (os_name, cpu) in RELAY_TARGETS.items():
        package = root / name
        package.mkdir()
        (package / "package.json").write_text(
            json.dumps(
                {
                    "name": name,
                    "version": VERSION,
                    "os": [os_name],
                    "cpu": [cpu],
                    "files": ["bin/chatmux-relay", "bin/cmux-tui", NOTICE],
                }
            )
            + "\n"
        )
        (package / NOTICE).write_text(notice_text("relay", package_rust_target(name)))
        write_relay_binary_fixture(package / "bin/chatmux-relay")
        write_executable(package / "bin/cmux-tui")

    launcher = root / "cmux"
    launcher.mkdir()
    (launcher / "package.json").write_text(
        json.dumps(
            {
                "name": "cmux",
                "version": VERSION,
                "bin": {"cmux": "bin/cmux.js"},
                "files": ["bin/cmux.js"],
                "optionalDependencies": {
                    name: VERSION for name in NPM_TARGETS
                },
            }
        )
        + "\n"
    )
    # The shipped launcher: it forwards `--version` to the platform binary, whose release line
    # the contract checks.
    (launcher / "bin").mkdir()
    shutil.copy2(ROOT / "cmux-tui/dist/npm/cmux/bin/cmux.js", launcher / "bin/cmux.js")

    relay_launcher = root / "cmux-relay"
    relay_launcher.mkdir()
    (relay_launcher / "package.json").write_text(
        json.dumps(
            {
                "name": "cmux-relay",
                "version": VERSION,
                "bin": {"cmux-relay": "bin/cmux-relay.js"},
                "files": ["bin/cmux-relay.js"],
                "optionalDependencies": {
                    name: VERSION for name in RELAY_TARGETS
                },
            }
        )
        + "\n"
    )
    write_relay_launcher_fixture(relay_launcher / "bin/cmux-relay.js")
    write_license_files(root)
    write_notices(root.parent / "notices")
    # The fixture stands for package_npm.py output, which publishes these
    # modes on any umask; a runner with umask 027 wrote 0640 here.
    for path in (root, *root.rglob("*")):
        if path.is_dir():
            path.chmod(0o755)
        elif path.is_file():
            path.chmod(0o755 if path.stat().st_mode & stat.S_IXUSR else 0o644)


def write_license_files(packages: Path) -> None:
    """Every generated npm package ships the GPL text as LICENSE."""

    for package in packages.iterdir():
        if package.is_dir():
            (package / "LICENSE").write_text("GPL-3.0-or-later\n")


def make_pypi_wheels(tmp_path: Path) -> Path:
    binaries = tmp_path / "binaries"
    binaries.mkdir()
    for target in (
        "aarch64-apple-darwin",
        "x86_64-apple-darwin",
        "x86_64-unknown-linux-musl",
        "aarch64-unknown-linux-musl",
    ):
        write_executable(binaries / f"cmux-tui-{target}")
        write_executable(binaries / f"cmux-tui-hook-{target}", "hook")
        write_executable(binaries / f"cmux-tui-agent-screen-detection-{target}", "detector")
        write_executable(binaries / f"cmux-tui-host-{target}", f"cmux-tui-host {target}")

    wheels = tmp_path / "wheels"
    result = subprocess.run(
        [
            sys.executable,
            str(PYPI_BUILDER),
            "--binaries-dir",
            str(binaries),
            "--version",
            VERSION,
            "--out",
            str(wheels),
            "--notices-dir",
            str(write_notices(tmp_path / "notices")),
        ],
        cwd=ROOT,
        check=False,
        capture_output=True,
        text=True,
    )
    assert result.returncode == 0, result.stderr
    return wheels


def run_validator(*args: str) -> subprocess.CompletedProcess[str]:
    """Run the validator with the generated notices next to the packages."""

    for flag in ("--npm-packages", "--pypi-wheels"):
        if flag in args:
            notices = Path(args[args.index(flag) + 1]).parent / "notices"
            args = (*args, "--notices-dir", str(notices))
            break
    return subprocess.run(
        [sys.executable, str(VALIDATOR), *args],
        cwd=ROOT,
        check=False,
        capture_output=True,
        text=True,
    )


def test_npm_contract_packs_and_installs_matching_platform(tmp_path: Path) -> None:
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)

    result = run_validator(
        "--npm-packages",
        str(packages),
        "--version",
        VERSION,
        "--install-npm-package",
        host_npm_target(),
    )

    assert result.returncode == 0, result.stderr


def test_npm_contract_rejects_missing_autocloud_help(tmp_path: Path) -> None:
    """A valid release must still fail if its installed command lacks either help marker."""
    for index, (help_output, missing) in enumerate(
        (
            (f"cmux {VERSION}", "An agent chat on any machine"),
            ("An agent chat on any machine", "login"),
            ("Commands:\n  login", "An agent chat on any machine"),
        )
    ):
        packages = tmp_path / f"npm-packages-{index}"
        make_npm_packages(packages, autocloud_help=help_output)

        result = run_validator(
            "--npm-packages",
            str(packages),
            "--version",
            VERSION,
            "--install-npm-package",
            host_npm_target(),
        )

        assert result.returncode != 0, result.stdout
        assert "cmux autocloud --help" in result.stderr, result.stderr
        assert f"'{missing}'" in result.stderr, result.stderr


def test_npm_relay_contract_installs_and_runs_isolated_smoke(tmp_path: Path) -> None:
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)

    result = run_validator(
        "--npm-packages",
        str(packages),
        "--version",
        VERSION,
        "--install-npm-relay-package",
        host_npm_target().replace("cmux-tui", "cmux-relay"),
    )

    assert result.returncode == 0, result.stderr


def test_host_npm_target_rejects_unknown_architecture() -> None:
    for system in ("Linux", "Darwin"):
        with mock.patch.object(platform, "system", return_value=system), mock.patch.object(
            platform, "machine", return_value="riscv64"
        ):
            try:
                host_npm_target()
            except RuntimeError as error:
                assert str(error) == f"unsupported test host: {system.lower()}-riscv64"
            else:
                raise AssertionError("unknown host architecture must raise RuntimeError")


def test_npm_contract_rejects_a_binary_that_reports_another_release(tmp_path: Path) -> None:
    """Tester rollout: the published 0.13.4 binary printed `cmux 0.1.0 (...)`.

    A tester's bug report must name the release they installed, so the
    contract refuses a package whose binary reports a different version.
    """
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages, tui_version_output=f"cmux 0.1.0 ({BUILD_COMMIT})")

    result = run_validator(
        "--npm-packages",
        str(packages),
        "--version",
        VERSION,
        "--install-npm-package",
        host_npm_target(),
    )

    assert result.returncode != 0, result.stdout
    assert "--version" in result.stderr and VERSION in result.stderr, result.stderr
    # The installed launcher forwards to the binary, so the refusal quotes the binary's line.
    assert f"found 'cmux 0.1.0 ({BUILD_COMMIT})'" in result.stderr, result.stderr


def test_npm_contract_rejects_missing_hook(tmp_path: Path) -> None:
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)
    (packages / "cmux-tui-linux-x64/bin/cmux-tui-hook").unlink()

    result = run_validator(
        "--npm-packages",
        str(packages),
        "--version",
        VERSION,
    )

    assert result.returncode != 0
    assert "cmux-tui-hook" in result.stderr


def test_npm_contract_rejects_a_unix_package_without_the_screen_detector(tmp_path: Path) -> None:
    # The daemon runs bin/cmux-agent-screen-detection from beside its own executable.
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)
    (packages / "cmux-tui-darwin-arm64/bin/cmux-agent-screen-detection").unlink()

    result = run_validator("--npm-packages", str(packages), "--version", VERSION)

    assert result.returncode != 0
    assert "cmux-agent-screen-detection" in result.stderr, result.stderr


def test_npm_builder_ships_the_screen_detector_beside_cmux_tui(tmp_path: Path) -> None:
    binaries = tmp_path / "binaries"
    for target in RUST_TARGETS.values():
        write_executable(binaries / f"cmux-tui-{target}", f"cmux-tui {target}")
        write_executable(binaries / f"cmux-tui-hook-{target}", "hook")
        write_executable(binaries / f"cmux-tui-agent-screen-detection-{target}", f"detector {target}")
        write_executable(binaries / f"cmux-tui-host-{target}", f"cmux-tui-host {target}")
        write_relay_binary_fixture(binaries / f"chatmux-relay-{target}")
    command = [
        sys.executable, str(NPM_BUILDER), "--binaries-dir", str(binaries), "--version", VERSION,
        "--build-commit", BUILD_COMMIT, "--out", str(tmp_path / "npm-packages"),
        "--notices-dir", str(write_notices(tmp_path / "notices")),
    ]
    built = subprocess.run(command, cwd=ROOT, check=False, capture_output=True, text=True)
    assert built.returncode == 0, built.stderr
    for name, target in (("cmux-tui-linux-arm64", "aarch64-unknown-linux-musl"), ("cmux-tui-darwin-x64", "x86_64-apple-darwin")):
        package = tmp_path / "npm-packages" / name
        shipped = package / "bin/cmux-agent-screen-detection"
        assert shipped.read_bytes() == (binaries / f"cmux-tui-agent-screen-detection-{target}").read_bytes()
        assert shipped.stat().st_mode & stat.S_IXUSR
        assert "bin/cmux-agent-screen-detection" in json.loads((package / "package.json").read_text())["files"]

    (binaries / "cmux-tui-agent-screen-detection-x86_64-unknown-linux-musl").unlink()
    missing = subprocess.run(command, cwd=ROOT, check=False, capture_output=True, text=True)
    assert missing.returncode != 0
    assert "cmux-tui-agent-screen-detection-x86_64-unknown-linux-musl" in missing.stderr, missing.stderr


def test_npm_builder_packages_publish_readable_modes_under_a_strict_umask(tmp_path: Path) -> None:
    # A CI runner with umask 027 wrote package.json as 0640 and npm pack kept
    # that mode, so the contract refused the package (packed mode 640 != 644).
    # The builder must give every packed path the published mode itself.
    binaries = tmp_path / "binaries"
    for target in RUST_TARGETS.values():
        write_executable(binaries / f"cmux-tui-{target}", f"cmux-tui {target}")
        write_executable(binaries / f"cmux-tui-hook-{target}", "hook")
        write_executable(binaries / f"cmux-tui-agent-screen-detection-{target}", "detector")
        write_executable(binaries / f"cmux-tui-host-{target}", f"cmux-tui-host {target}")
        write_relay_binary_fixture(binaries / f"chatmux-relay-{target}")
    packages = tmp_path / "npm-packages"
    command = [
        sys.executable, str(NPM_BUILDER), "--binaries-dir", str(binaries), "--version", VERSION,
        "--build-commit", BUILD_COMMIT, "--out", str(packages),
        "--notices-dir", str(write_notices(tmp_path / "notices")),
    ]
    built = subprocess.run(
        command, cwd=ROOT, check=False, capture_output=True, text=True,
        umask=0o027,
    )
    assert built.returncode == 0, built.stderr
    for path in sorted(packages.rglob("*")):
        # A setgid temp parent may add 02000 to directories; npm packs files only.
        mode = stat.S_IMODE(path.lstat().st_mode) & 0o777
        if path.is_dir():
            assert mode == 0o755, f"{path}: {mode:o}"
        else:
            assert mode in (0o644, 0o755), f"{path}: {mode:o}"
    for name in ("cmux/package.json", "cmux-tui-linux-x64/package.json", "cmux-relay/package.json"):
        assert stat.S_IMODE((packages / name).stat().st_mode) == 0o644, name
    assert stat.S_IMODE((packages / "cmux/bin/cmux.js").stat().st_mode) == 0o755
    result = run_validator("--npm-packages", str(packages), "--version", VERSION)
    assert result.returncode == 0, result.stderr


def test_npm_contract_rejects_a_linux_package_without_the_terminal_host(tmp_path: Path) -> None:
    # A Linux daemon runs every terminal host from bin/cmux-tui-host beside its own
    # executable (host_exe/linux.rs, CMUX-571); without it each host maps all of cmux-tui.
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)
    (packages / "cmux-tui-linux-arm64/bin/cmux-tui-host").unlink()

    result = run_validator("--npm-packages", str(packages), "--version", VERSION)

    assert result.returncode != 0
    assert "cmux-tui-host" in result.stderr, result.stderr


def test_npm_contract_rejects_a_macos_package_with_the_terminal_host(tmp_path: Path) -> None:
    # macOS packages keep their contract: no bin/cmux-tui-host.
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)
    write_executable(packages / "cmux-tui-darwin-arm64/bin/cmux-tui-host", "cmux-tui-host")

    result = run_validator("--npm-packages", str(packages), "--version", VERSION)

    assert result.returncode != 0
    assert "cmux-tui-host" in result.stderr, result.stderr


def test_npm_builder_ships_the_terminal_host_beside_cmux_tui_on_linux(tmp_path: Path) -> None:
    binaries = tmp_path / "binaries"
    for target in RUST_TARGETS.values():
        write_executable(binaries / f"cmux-tui-{target}", f"cmux-tui {target}")
        write_executable(binaries / f"cmux-tui-hook-{target}", "hook")
        write_executable(binaries / f"cmux-tui-agent-screen-detection-{target}", "detector")
        write_executable(binaries / f"cmux-tui-host-{target}", f"cmux-tui-host {target}")
        write_relay_binary_fixture(binaries / f"chatmux-relay-{target}")
    command = [
        sys.executable, str(NPM_BUILDER), "--binaries-dir", str(binaries), "--version", VERSION,
        "--build-commit", BUILD_COMMIT, "--out", str(tmp_path / "npm-packages"),
        "--notices-dir", str(write_notices(tmp_path / "notices")),
    ]
    built = subprocess.run(command, cwd=ROOT, check=False, capture_output=True, text=True)
    assert built.returncode == 0, built.stderr
    for name, target in (("cmux-tui-linux-x64", "x86_64-unknown-linux-musl"), ("cmux-tui-linux-arm64", "aarch64-unknown-linux-musl")):
        package = tmp_path / "npm-packages" / name
        # The exact name host_exe/linux.rs looks for beside the daemon.
        shipped = package / "bin/cmux-tui-host"
        assert shipped.read_bytes() == (binaries / f"cmux-tui-host-{target}").read_bytes()
        assert shipped.stat().st_mode & stat.S_IXUSR
        assert "bin/cmux-tui-host" in json.loads((package / "package.json").read_text())["files"]
    for name in ("cmux-tui-darwin-arm64", "cmux-tui-darwin-x64", "cmux-relay-linux-x64"):
        assert not (tmp_path / "npm-packages" / name / "bin/cmux-tui-host").exists(), name
    result = run_validator("--npm-packages", str(tmp_path / "npm-packages"), "--version", VERSION)
    assert result.returncode == 0, result.stderr

    (binaries / "cmux-tui-host-aarch64-unknown-linux-musl").unlink()
    missing = subprocess.run(command, cwd=ROOT, check=False, capture_output=True, text=True)
    assert missing.returncode != 0
    assert "cmux-tui-host-aarch64-unknown-linux-musl" in missing.stderr, missing.stderr


def test_npm_contract_rejects_extra_file(tmp_path: Path) -> None:
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)
    extra = packages / "cmux-tui-linux-x64/bin/extra"
    write_executable(extra)

    result = run_validator(
        "--npm-packages",
        str(packages),
        "--version",
        VERSION,
    )

    assert result.returncode != 0
    assert "mismatch" in result.stderr


def test_npm_contract_rejects_ssh_digest_that_differs_from_the_packaged_binary(
    tmp_path: Path,
) -> None:
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)
    write_executable(packages / "cmux-tui-linux-arm64/bin/cmux-tui", "rebuilt after pinning")

    result = run_validator("--npm-packages", str(packages), "--version", VERSION)

    assert result.returncode != 0
    assert "cmux-tui-aarch64-unknown-linux-musl" in result.stderr, result.stderr


def test_npm_builder_pins_every_remote_binary_for_ssh_bootstrap(tmp_path: Path) -> None:
    binaries = tmp_path / "binaries"
    for target in (
        "aarch64-apple-darwin",
        "x86_64-apple-darwin",
        "x86_64-unknown-linux-musl",
        "aarch64-unknown-linux-musl",
    ):
        write_executable(binaries / f"cmux-tui-{target}", f"cmux-tui {target}")
        write_executable(binaries / f"cmux-tui-hook-{target}", "hook")
        write_executable(binaries / f"cmux-tui-agent-screen-detection-{target}", "detector")
        write_executable(binaries / f"cmux-tui-host-{target}", f"cmux-tui-host {target}")
        write_relay_binary_fixture(binaries / f"chatmux-relay-{target}")
    packages = tmp_path / "npm-packages"
    built = subprocess.run(
        [
            sys.executable,
            str(NPM_BUILDER),
            "--binaries-dir",
            str(binaries),
            "--version",
            VERSION,
            "--build-commit",
            BUILD_COMMIT,
            "--out",
            str(packages),
            "--notices-dir",
            str(write_notices(tmp_path / "notices")),
        ],
        cwd=ROOT,
        check=False,
        capture_output=True,
        text=True,
    )
    assert built.returncode == 0, built.stderr

    manifest = json.loads((packages / "cmux-tui-darwin-arm64" / SSH_MANIFEST).read_text())
    assert manifest == {
        "commit": BUILD_COMMIT,
        "binaries": {
            f"cmux-tui-{target}": hashlib.sha256(
                (binaries / f"cmux-tui-{target}").read_bytes()
            ).hexdigest()
            for target in (
                "aarch64-unknown-linux-musl",
                "x86_64-unknown-linux-musl",
                "aarch64-apple-darwin",
                "x86_64-apple-darwin",
            )
        },
    }
    result = run_validator("--npm-packages", str(packages), "--version", VERSION)
    assert result.returncode == 0, result.stderr


def test_npm_contract_rejects_a_package_without_its_notice(tmp_path: Path) -> None:
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)
    (packages / "cmux-tui-linux-x64" / NOTICE).unlink()

    result = run_validator("--npm-packages", str(packages), "--version", VERSION)

    assert result.returncode != 0
    assert NOTICE in result.stderr, result.stderr


def test_npm_contract_rejects_a_notice_that_differs_from_the_generated_one(tmp_path: Path) -> None:
    packages = tmp_path / "npm-packages"
    make_npm_packages(packages)
    (packages / "cmux-relay-linux-arm64" / NOTICE).write_text("edited\n")

    result = run_validator("--npm-packages", str(packages), "--version", VERSION)

    assert result.returncode != 0
    assert "cmux-relay-linux-arm64" in result.stderr and "relay-aarch64-unknown-linux-musl.md" in result.stderr, result.stderr


def test_npm_builder_ships_the_notice_of_each_target(tmp_path: Path) -> None:
    binaries = tmp_path / "binaries"
    for target in RUST_TARGETS.values():
        write_executable(binaries / f"cmux-tui-{target}", f"cmux-tui {target}")
        write_executable(binaries / f"cmux-tui-hook-{target}", "hook")
        write_executable(binaries / f"cmux-tui-agent-screen-detection-{target}", "detector")
        write_executable(binaries / f"cmux-tui-host-{target}", f"cmux-tui-host {target}")
        write_relay_binary_fixture(binaries / f"chatmux-relay-{target}")
    notices = write_notices(tmp_path / "notices")
    (notices / "cmux-tui-x86_64-unknown-linux-musl.md").unlink()
    command = [
        sys.executable, str(NPM_BUILDER), "--binaries-dir", str(binaries), "--version", VERSION,
        "--build-commit", BUILD_COMMIT, "--out", str(tmp_path / "npm-packages"), "--notices-dir", str(notices),
    ]
    missing = subprocess.run(command, cwd=ROOT, check=False, capture_output=True, text=True)
    assert missing.returncode != 0
    assert "cmux-tui-x86_64-unknown-linux-musl.md" in missing.stderr, missing.stderr

    write_notices(notices)
    built = subprocess.run(command, cwd=ROOT, check=False, capture_output=True, text=True)
    assert built.returncode == 0, built.stderr
    package = tmp_path / "npm-packages" / "cmux-tui-linux-x64"
    assert (package / NOTICE).read_text() == notice_text("cmux-tui", "x86_64-unknown-linux-musl")
    assert NOTICE in json.loads((package / "package.json").read_text())["files"]
    relay = tmp_path / "npm-packages" / "cmux-relay-darwin-arm64"
    assert (relay / NOTICE).read_text() == notice_text("relay", "aarch64-apple-darwin")


def test_pypi_wheels_ship_the_notice_as_a_license_file(tmp_path: Path) -> None:
    import zipfile

    wheels = make_pypi_wheels(tmp_path)
    dist_info = f"cmux-{VERSION}.dist-info"
    for tag, target in (
        ("musllinux_1_2_x86_64", "x86_64-unknown-linux-musl"),
        ("manylinux_2_17_aarch64.manylinux2014_aarch64", "aarch64-unknown-linux-musl"),
        ("macosx_11_0_arm64", "aarch64-apple-darwin"),
    ):
        with zipfile.ZipFile(wheels / f"cmux-{VERSION}-py3-none-{tag}.whl") as archive:
            assert archive.read(f"{dist_info}/licenses/{NOTICE}").decode() == notice_text("cmux-tui", target)
            metadata = archive.read(f"{dist_info}/METADATA").decode()
        assert f"License-File: {NOTICE}\n" in metadata


def test_pypi_contract_rejects_a_wheel_whose_notice_differs(tmp_path: Path) -> None:
    wheels = make_pypi_wheels(tmp_path)
    (tmp_path / "notices" / "cmux-tui-x86_64-apple-darwin.md").write_text("regenerated\n")

    result = run_validator("--pypi-wheels", str(wheels), "--version", VERSION)

    assert result.returncode != 0
    assert "macosx_10_12_x86_64" in result.stderr and NOTICE in result.stderr, result.stderr


def test_relay_launcher_preserves_native_signal_exit_status(tmp_path: Path) -> None:
    """The npm shim must die by the same signal as the native relay."""

    if os.name == "nt":
        return

    launcher_root = tmp_path / "launcher"
    launcher = launcher_root / "cmux-relay.js"
    launcher_root.mkdir()
    shutil.copy2(RELAY_LAUNCHER, launcher)
    launcher.chmod(0o755)

    relay_package = launcher_root / "node_modules" / host_npm_target().replace(
        "cmux-tui", "cmux-relay"
    )
    relay_binary = relay_package / "bin" / "chatmux-relay"
    relay_binary.parent.mkdir(parents=True)
    relay_binary.write_text(
        "#!/usr/bin/env node\nprocess.kill(process.pid, 'SIGTERM');\n",
        encoding="utf-8",
    )
    relay_binary.chmod(0o755)
    runtime_binary = relay_package / "bin" / "cmux-tui"
    write_executable(runtime_binary, "cmux-tui 1.2.3")

    result = subprocess.run(
        ["node", str(launcher)],
        check=False,
        capture_output=True,
        text=True,
    )

    assert result.returncode == -signal.SIGTERM, result.stderr


def test_pypi_contract_requires_all_six_wheels_and_metadata(tmp_path: Path) -> None:
    wheels = make_pypi_wheels(tmp_path)

    result = run_validator(
        "--pypi-wheels",
        str(wheels),
        "--version",
        VERSION,
    )

    assert result.returncode == 0, result.stderr

    import zipfile

    wheel = next(wheels.glob("*.whl"))
    dist_info = f"cmux-{VERSION}.dist-info"
    with zipfile.ZipFile(wheel) as archive:
        metadata = archive.read(f"{dist_info}/METADATA").decode("utf-8")
    assert "Description-Content-Type: text/markdown\n" in metadata
    description = metadata.split("\n\n", 1)[1].strip()
    assert description.startswith("# cmux\n")
    assert "python -m pip install cmux" in description

    wheel = next(wheels.glob("*macosx_11_0_arm64.whl"))
    wheel.unlink()
    result = run_validator(
        "--pypi-wheels",
        str(wheels),
        "--version",
        VERSION,
    )
    assert result.returncode != 0
    assert "expected" in result.stderr.lower()


def test_pypi_linux_wheels_ship_the_terminal_host(tmp_path: Path) -> None:
    import zipfile

    wheels = make_pypi_wheels(tmp_path)
    binaries = tmp_path / "binaries"
    for tag, target in (
        ("musllinux_1_2_x86_64", "x86_64-unknown-linux-musl"),
        ("manylinux_2_17_x86_64.manylinux2014_x86_64", "x86_64-unknown-linux-musl"),
        ("musllinux_1_2_aarch64", "aarch64-unknown-linux-musl"),
        ("manylinux_2_17_aarch64.manylinux2014_aarch64", "aarch64-unknown-linux-musl"),
    ):
        with zipfile.ZipFile(wheels / f"cmux-{VERSION}-py3-none-{tag}.whl") as archive:
            info = archive.getinfo("cmux_tui/bin/cmux-tui-host")
            assert archive.read(info) == (binaries / f"cmux-tui-host-{target}").read_bytes()
            assert (info.external_attr >> 16) & 0o777 == 0o755
    for tag in ("macosx_11_0_arm64", "macosx_10_12_x86_64"):
        with zipfile.ZipFile(wheels / f"cmux-{VERSION}-py3-none-{tag}.whl") as archive:
            assert "cmux_tui/bin/cmux-tui-host" not in archive.namelist()

    # A Linux wheel without it fails the contract.
    wheel = wheels / f"cmux-{VERSION}-py3-none-musllinux_1_2_aarch64.whl"
    rewritten = tmp_path / "rewritten.whl"
    with zipfile.ZipFile(wheel) as source, zipfile.ZipFile(rewritten, "w") as target:
        for info in source.infolist():
            if info.filename != "cmux_tui/bin/cmux-tui-host":
                target.writestr(info, source.read(info.filename))
    wheel.unlink()
    rewritten.rename(wheel)
    result = run_validator("--pypi-wheels", str(wheels), "--version", VERSION)
    assert result.returncode != 0
    assert "cmux-tui-host" in result.stderr, result.stderr

    # And the builder refuses a Linux target without its terminal host.
    (binaries / "cmux-tui-host-x86_64-unknown-linux-musl").unlink()
    missing = subprocess.run(
        [
            sys.executable, str(PYPI_BUILDER), "--binaries-dir", str(binaries), "--version", VERSION,
            "--out", str(tmp_path / "wheels-again"), "--notices-dir", str(tmp_path / "notices"),
        ],
        cwd=ROOT, check=False, capture_output=True, text=True,
    )
    assert missing.returncode != 0
    assert "cmux-tui-host-x86_64-unknown-linux-musl" in missing.stderr, missing.stderr


def test_pypi_contract_rejects_non_executable_hook(tmp_path: Path) -> None:
    wheels = make_pypi_wheels(tmp_path)
    wheel = next(wheels.glob("*.whl"))

    import zipfile

    rewritten = tmp_path / "rewritten.whl"
    with zipfile.ZipFile(wheel) as source, zipfile.ZipFile(rewritten, "w") as target:
        for info in source.infolist():
            data = source.read(info.filename)
            if info.filename == "cmux_tui/bin/cmux-tui-hook":
                info.external_attr = (stat.S_IFREG | 0o644) << 16
            target.writestr(info, data)
    wheel.unlink()
    rewritten.rename(wheel)

    result = run_validator(
        "--pypi-wheels",
        str(wheels),
        "--version",
        VERSION,
    )
    assert result.returncode != 0
    assert "mode" in result.stderr.lower()


def main() -> None:
    tests = (
        test_npm_contract_packs_and_installs_matching_platform,
        test_npm_contract_rejects_missing_autocloud_help,
        test_npm_relay_contract_installs_and_runs_isolated_smoke,
        test_npm_contract_rejects_a_binary_that_reports_another_release,
        test_npm_contract_rejects_missing_hook,
        test_npm_contract_rejects_extra_file,
        test_npm_contract_rejects_ssh_digest_that_differs_from_the_packaged_binary,
        test_npm_builder_pins_every_remote_binary_for_ssh_bootstrap,
        test_relay_launcher_preserves_native_signal_exit_status,
        test_pypi_contract_requires_all_six_wheels_and_metadata,
        test_pypi_contract_rejects_non_executable_hook,
        test_npm_contract_rejects_a_package_without_its_notice,
        test_npm_contract_rejects_a_notice_that_differs_from_the_generated_one,
        test_npm_builder_ships_the_notice_of_each_target,
        test_pypi_wheels_ship_the_notice_as_a_license_file,
        test_pypi_contract_rejects_a_wheel_whose_notice_differs,
        test_npm_contract_rejects_a_linux_package_without_the_terminal_host,
        test_npm_contract_rejects_a_macos_package_with_the_terminal_host,
        test_npm_builder_ships_the_terminal_host_beside_cmux_tui_on_linux,
        test_npm_builder_packages_publish_readable_modes_under_a_strict_umask,
        test_pypi_linux_wheels_ship_the_terminal_host,
    )
    # Run under the strict umask some CI runners use (027), so a package that
    # leans on a permissive umask fails here on any host, not only there.
    os.umask(0o027)
    # Monkeypatches process-global platform.system/machine; run serially before worker threads.
    test_host_npm_target_rejects_unknown_architecture()

    def _run_one(test_fn) -> BaseException | None:
        try:
            with tempfile.TemporaryDirectory(prefix="cmux-tui-contract-test-") as directory:
                test_fn(Path(directory))
            return None
        except BaseException as exc:
            return exc

    workers = min(len(tests), os.cpu_count() or 4)
    if workers > 1:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as pool:
            errors = list(pool.map(_run_one, tests))
    else:
        errors = [_run_one(test_fn) for test_fn in tests]
    for exc in errors:
        if exc is not None:
            raise exc


if __name__ == "__main__":
    main()
