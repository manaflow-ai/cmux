#!/usr/bin/env bash
# ensure_rust_targets [--toolchain TOOLCHAIN] TARGET...
#
# Installs the Rust targets that are missing, and only those. `rustup target
# add` syncs the channel manifest from static.rust-lang.org on every call, even
# when the target is already installed, so one network blip used to fail a
# build whose toolchain and rust-std were all on disk. This reads
# `rustup target list --installed` (local, no network) first and calls
# `rustup target add` only for the targets it does not list.
#
# Run it in the directory whose rust-toolchain.toml applies, or pass
# --toolchain. The add gets a bounded retry: RUST_TARGETS_ATTEMPTS attempts
# (1-9, default 3), sleeping RUST_TARGETS_BACKOFF seconds times the attempt number
# between them (default 2: 2s, then 4s). It returns the add's status after the
# last attempt.
#
# ensure_rust_toolchain TOOLCHAIN [rustup toolchain install flags...]
#
# The same for the toolchain itself. `rustup toolchain install` also syncs the
# channel manifest on every call, installed or not: the nightly's Chief step
# failed on exactly that (run 43180668014, 2026-11-12: "could not download file
# from 'https://static.rust-lang.org/dist/channel-rust-1.95.0.toml.sha256' ...
# Operation timed out" with 1.95.0 on disk). This reads `rustup toolchain list`
# (local) first and installs only a missing toolchain, with the same bounded
# retry. A listed toolchain is skipped when every component asked for with
# -c/--component is in `rustup component list --installed` (local too); one
# that lacks a component is still installed (rustup adds the component). The
# nightly-next-one failed on 2026-11-30 because
# install-rust-ci.sh called rustup with clippy,rustfmt directly (run
# 46427683224: channel-rust-1.98.1.toml.sha256 "Operation timed out").
#
# Source it; it defines two functions and changes no shell options.

ensure_rust_targets() {
  local toolchain_args=()
  if [[ "${1:-}" == --toolchain ]]; then
    [[ -n "${2:-}" ]] || { echo "error: ensure_rust_targets: --toolchain needs a value" >&2; return 2; }
    toolchain_args=(--toolchain "$2")
    shift 2
  fi
  [[ $# -gt 0 ]] || return 0

  local installed missing=() target
  # A failed listing (an unreadable toolchain, say) counts as nothing installed,
  # so every target goes to the add, which reports the real error.
  installed="$(rustup target list ${toolchain_args[@]+"${toolchain_args[@]}"} --installed 2>/dev/null || true)"
  for target in "$@"; do
    grep -Fxq -- "$target" < <(printf '%s\n' "$installed") || missing+=("$target")
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    echo "Rust targets already installed: $*"
    return 0
  fi

  local attempts="${RUST_TARGETS_ATTEMPTS:-3}" backoff="${RUST_TARGETS_BACKOFF:-2}" attempt status=0
  [[ "$attempts" =~ ^[1-9]$ ]] || attempts=3
  [[ "$backoff" =~ ^[0-9]{1,2}$ ]] || backoff=2
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    status=0
    rustup target add ${toolchain_args[@]+"${toolchain_args[@]}"} "${missing[@]}" || status=$?
    [[ "$status" -eq 0 ]] && return 0
    [[ "$attempt" -lt "$attempts" ]] || break
    echo "warning: rustup target add ${missing[*]} failed (exit $status), attempt $attempt of $attempts; retrying" >&2
    sleep $((backoff * attempt))
  done
  echo "error: rustup target add ${missing[*]} failed $attempts times (exit $status)" >&2
  return "$status"
}

ensure_rust_toolchain() {
  local toolchain="${1:-}"
  [[ -n "$toolchain" ]] || { echo "error: ensure_rust_toolchain: needs a toolchain" >&2; return 2; }
  shift
  # The components asked for (-c X, -c=X, --component X, --component=X; comma lists too).
  local components=() arg next_is_component=0 value
  for arg in "$@"; do
    if [[ "$next_is_component" -eq 1 ]]; then
      value="$arg"; next_is_component=0
    elif [[ "$arg" == -c || "$arg" == --component ]]; then
      next_is_component=1; continue
    elif [[ "$arg" == -c=* || "$arg" == --component=* ]]; then
      value="${arg#*=}"
    else
      continue
    fi
    IFS=',' read -r -a value < <(printf '%s\n' "$value")
    components+=("${value[@]}")
  done
  if rustup toolchain list 2>/dev/null | awk '{print $1}' | grep -Eq -- "^${toolchain//./\\.}(-|$)"; then
    # Listed: skip the install (and its manifest sync) when every component asked for is on disk too.
    # `rustup component list --installed` is local; installed names carry the host triple (clippy-aarch64-...).
    local installed_components="" component missing_component=0
    if [[ ${#components[@]} -gt 0 ]]; then
      installed_components="$(rustup component list --toolchain "$toolchain" --installed 2>/dev/null || true)"
    fi
    for component in ${components[@]+"${components[@]}"}; do
      grep -Eq -- "^${component//./\\.}(-|$)" < <(printf '%s\n' "$installed_components") || { missing_component=1; break; }
    done
    if [[ "$missing_component" -eq 0 ]]; then
      echo "Rust toolchain already installed: $toolchain${components[0]+ (components: ${components[*]})}"
      return 0
    fi
  fi
  local attempts="${RUST_TARGETS_ATTEMPTS:-3}" backoff="${RUST_TARGETS_BACKOFF:-2}" attempt status=0
  [[ "$attempts" =~ ^[1-9]$ ]] || attempts=3
  [[ "$backoff" =~ ^[0-9]{1,2}$ ]] || backoff=2
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    status=0
    rustup toolchain install "$toolchain" "$@" || status=$?
    [[ "$status" -eq 0 ]] && return 0
    [[ "$attempt" -lt "$attempts" ]] || break
    echo "warning: rustup toolchain install $toolchain failed (exit $status), attempt $attempt of $attempts; retrying" >&2
    sleep $((backoff * attempt))
  done
  echo "error: rustup toolchain install $toolchain failed $attempts times (exit $status)" >&2
  return "$status"
}
