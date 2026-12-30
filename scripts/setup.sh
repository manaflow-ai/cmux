#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

cd "$PROJECT_DIR"

# Install the clone-local hooks before any toolchain or submodule checks. A setup
# failure should not leave this checkout able to commit unformatted webview or
# Rust changes; the hook path is shared by every worktree in this clone.
"$SCRIPT_DIR/install-git-hooks.sh"

# Check full Xcode before anything else. On a Command Line Tools-only machine,
# or before the Xcode license is accepted, `xcodebuild -version` fails, and the
# later steps would fail with less direct errors.
echo "==> Checking for Xcode..."
if ! xcodebuild -version >/dev/null 2>&1; then
    echo "Error: full Xcode is required, but xcodebuild could not run."
    echo "Active developer directory: $(xcode-select -p 2>/dev/null || echo 'unset')"
    echo "Install Xcode from the App Store and select it:"
    echo "    sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer"
    echo "If Xcode is already selected, open it once to finish setup, or accept the license:"
    echo "    sudo xcodebuild -license accept"
    echo "Run 'xcodebuild -version' for details."
    exit 1
fi

# Xcode 26 ships the Metal compiler as a separately downloaded component rather
# than inside Xcode.app. Without it the app target fails partway through the
# build ("cannot execute tool 'metal' due to missing Metal Toolchain"), after
# the Swift modules have already compiled. Fail here instead, where the fix is
# one command. Older Xcode bundles metal, so this check simply passes there.
# The Command Line Tools do not ship metal at all, so the message names both
# causes rather than assuming the component is merely missing.
echo "==> Checking for the Metal toolchain..."
if ! xcrun metal --version &> /dev/null; then
    echo "Error: the Metal compiler is not available."
    echo "Active developer directory: $(xcode-select -p 2>/dev/null || echo 'unset')"
    echo "For Xcode 26 or later, install the toolchain component:"
    echo "    xcodebuild -downloadComponent MetalToolchain"
    echo "If it is the Command Line Tools, select Xcode first:"
    echo "    sudo xcode-select --switch /Applications/Xcode.app/Contents/Developer"
    echo "If DEVELOPER_DIR is exported, unset it or point it to the intended Xcode;"
    echo "it overrides the system selection."
    exit 1
fi

echo "==> Initializing submodules..."
git submodule update --init --recursive

echo "==> Checking Zig version..."
# shellcheck source=/dev/null
source "$SCRIPT_DIR/ghostty-zig-version.sh"
ghostty_require_compatible_zig "$PROJECT_DIR"

echo "==> Checking for Rust..."
# Xcode uses a non-login shell, so verify the same PATH used by the sidecar
# build phase rather than relying on the caller's interactive shell setup.
export PATH="${CARGO_HOME:-${HOME}/.cargo}/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"
if ! command -v rustup &> /dev/null; then
    echo "Error: Rust is not installed."
    echo "Install via: https://rustup.rs"
    exit 1
fi
DIFF_RUST_TOOLCHAIN="$(awk -F '"' '/^[[:space:]]*channel[[:space:]]*=/{print $2; exit}' Native/DiffSidecar/rust-toolchain.toml)"
rustup toolchain install "$DIFF_RUST_TOOLCHAIN" --profile minimal --component clippy,rustfmt
# shellcheck source=scripts/lib/rust-targets.sh
source "$PROJECT_DIR/scripts/lib/rust-targets.sh"
ensure_rust_targets --toolchain "$DIFF_RUST_TOOLCHAIN" aarch64-apple-darwin x86_64-apple-darwin
rustup run "$DIFF_RUST_TOOLCHAIN" cargo --version
rustup run "$DIFF_RUST_TOOLCHAIN" rustc --version

# A tagged reload compiles the bundled Rust helpers (acpmux and the cmux-tui
# client, which carries cmux Computer Use) with Cargo. Verify a working cargo is
# on PATH so the first tagged reload does not fail mid-build.
echo "==> Checking for cargo (bundled Rust helpers)..."
if ! command -v cargo &> /dev/null || ! cargo --version &> /dev/null; then
    echo "Error: a working Rust toolchain (cargo) is required to build the bundled Rust helpers."
    echo "Install via rustup: https://rustup.rs"
    echo "(Homebrew's rustup is keg-only and ships no rustup-init: add"
    echo " \"\$(brew --prefix rustup)/bin\" to PATH, then run \`rustup default stable\`.)"
    exit 1
fi

if [[ "${CMUX_SETUP_NO_PRISM_HYDRATE:-0}" != "1" && "${CMUX_PRISM_HYDRATE_DISABLE:-0}" != "1" && -x "$SCRIPT_DIR/dev/prism-hydrate-artifacts.sh" ]]; then
    echo "==> Hydrating warm build artifacts from local Prism CAS (fail-open)..."
    "$SCRIPT_DIR/dev/prism-hydrate-artifacts.sh" hydrate --artifact all --repo "$PROJECT_DIR" || true
fi

"$SCRIPT_DIR/ensure-ghosttykit.sh"

echo "==> Setup complete!"
echo ""
echo "You can now build and run the app:"
echo "  ./scripts/reload.sh --tag first-run"
