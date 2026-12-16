#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
action="$repo_root/.github/actions/setup-cmux-tui-rust/action.yml"
helper="$repo_root/.github/actions/runner-cargo-home/runner-cargo-home.sh"
steps="$repo_root/ci/steps.toml"

# The action must use the Rustup selected by PATH. The owned Linux image puts it
# in /opt/cargo/bin, so a fixed $HOME/.cargo/bin path would skip the image Rustup
# and fail before the pinned toolchain can be checked.
grep -Fq 'rustup_bin="$(command -v rustup)"' "$action"
! grep -Fq '"$HOME/.cargo/bin/rustup" --version' "$action"
private_line="$(grep -n 'source "$GITHUB_ACTION_PATH/../runner-cargo-home/runner-cargo-home.sh"' "$action" | cut -d: -f1)"
ensure_line="$(grep -n -- '- name: Ensure rustup is available' "$action" | cut -d: -f1)"
[[ "$private_line" -lt "$ensure_line" ]]
! grep -Fq '"$cargo_bin/rustup"' "$steps"
grep -Fq '"$rustup_bin"' "$steps"

tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-rustup-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin" "$tmp/home" "$tmp/runners/a/_work/_temp" "$tmp/runners/b"
touch "$tmp/runners/a/.runner" "$tmp/runners/b/.runner"
cat > "$tmp/bin/uname" <<'EOF'
#!/bin/sh
printf '%s\n' Darwin
EOF
chmod +x "$tmp/bin/uname"

export PATH="$tmp/bin:$PATH"
export HOME="$tmp/home"
export RUNNER_OS=macOS
export RUNNER_TEMP="$tmp/runners/a/_work/_temp"
export GITHUB_ENV="$tmp/github-env"
export GITHUB_PATH="$tmp/github-path"
: > "$GITHUB_ENV"
: > "$GITHUB_PATH"

# Source exactly as setup-cmux-tui-rust does. This proves the shared-runner
# branch exports both homes before any Rustup command can run.
source "$helper"
expected_work="$(cd "$tmp/runners/a/_work" && pwd -P)"
[[ "$RUSTUP_HOME" == "$expected_work/.rustup-home" ]]
[[ "$CARGO_HOME" == "$expected_work/.cargo-home" ]]
grep -Fxq "RUSTUP_HOME=$expected_work/.rustup-home" "$GITHUB_ENV"
grep -Fxq "CARGO_HOME=$expected_work/.cargo-home" "$GITHUB_ENV"

printf '%s\n' "runner Rustup isolation and PATH resolution checks passed"
