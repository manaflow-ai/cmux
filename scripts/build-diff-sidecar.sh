#!/usr/bin/env bash
set -euo pipefail

SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CRATE_DIR="${ROOT}/Native/DiffSidecar"
BINARY_NAME="cmux-diff-sidecar"
BUILD_OUTPUT_DIR="${TARGET_BUILD_DIR:-${CRATE_DIR}/target/cmux-diff-sidecar}"
BUILD_WORK_DIR="${TARGET_TEMP_DIR:-${CRATE_DIR}/target/cmux-diff-sidecar-build}"
CARGO_RUNNER="${ROOT}/scripts/run-diff-sidecar-cargo.sh"
VERIFY_SCRIPT="${ROOT}/scripts/verify-diff-sidecar-artifact.sh"
TOOLCHAIN="$(awk -F '"' '/^[[:space:]]*channel[[:space:]]*=/{print $2; exit}' "${CRATE_DIR}/rust-toolchain.toml")"

# shellcheck source=scripts/build-phase-caller-path.sh
. "${ROOT}/scripts/build-phase-caller-path.sh"
# Xcode build phases do not inherit a login-shell PATH. Prefer rustup's
# conventional bin directory, then the standard Homebrew prefixes.
export PATH="${CARGO_HOME:-${HOME}/.cargo}/bin:/opt/homebrew/bin:/usr/local/bin:${PATH}"

if ! command -v rustup >/dev/null 2>&1; then
  echo "error: rustup is required to build ${BINARY_NAME}; run ./scripts/setup.sh after installing Rust from https://rustup.rs" >&2
  exit 1
fi

sha256_stdin() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    sha256sum | awk '{print $1}'
  fi
}

sha256_file() {
  if [[ -f "$1" ]]; then
    sha256_stdin < "$1"
  else
    printf 'missing\n'
  fi
}

rust_target_for_arch() {
  case "$1" in
    arm64|arm64e) echo "aarch64-apple-darwin" ;;
    x86_64) echo "x86_64-apple-darwin" ;;
    *)
      echo "error: unsupported Rust macOS arch $1" >&2
      return 1
      ;;
  esac
}

# shellcheck source=scripts/lib/rust-targets.sh
. "${ROOT}/scripts/lib/rust-targets.sh"
ensure_rust_target() {
  ensure_rust_targets --toolchain "$TOOLCHAIN" "$1"
}

requested_archs="${CMUX_DIFF_SIDECAR_ARCHS:-${ARCHS:-}}"
if [[ -z "$requested_archs" ]]; then
  case "$(uname -m)" in
    arm64|aarch64) requested_archs="arm64" ;;
    x86_64) requested_archs="x86_64" ;;
    *)
      echo "error: cannot infer Rust macOS target for host arch $(uname -m)" >&2
      exit 1
      ;;
  esac
fi

targets=()
seen_targets=""
for arch in $requested_archs; do
  target="$(rust_target_for_arch "$arch")"
  case " $seen_targets " in
    *" $target "*) continue ;;
  esac
  seen_targets="$seen_targets $target"
  targets+=("$target")
done

output_binary="${BUILD_OUTPUT_DIR}/${BINARY_NAME}"
destination=""
if [[ -n "${TARGET_BUILD_DIR:-}" ]]; then
  destination_dir="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/bin"
  destination="${destination_dir}/${BINARY_NAME}"
fi
key_file="${BUILD_WORK_DIR}/cmux-diff-sidecar.input-key"

diff_sidecar_input_key() {
  local hash_cmd="sha256sum"
  if command -v shasum >/dev/null 2>&1; then
    hash_cmd="shasum -a 256"
  fi
  {
    printf 'v=1\n'
    printf 'script=%s\n' "$(sha256_file "$SCRIPT_PATH")"
    printf 'cargo_runner=%s\n' "$(sha256_file "$CARGO_RUNNER")"
    printf 'verify=%s\n' "$(sha256_file "$VERIFY_SCRIPT")"
    printf 'toolchain=%s\n' "$TOOLCHAIN"
    printf 'requested_archs=%s\n' "$requested_archs"
    printf 'target=%s\n' "${targets[@]}"
    printf 'min_macos=%s\n' "${CMUX_DIFF_SIDECAR_MIN_MACOS:-14.0}"
    printf 'max_bytes=%s\n' "${CMUX_DIFF_SIDECAR_MAX_BYTES:-5242880}"
    printf 'output_binary=%s\n' "$output_binary"
    printf 'destination=%s\n' "$destination"
    printf 'code_signing_allowed=%s\n' "${CODE_SIGNING_ALLOWED:-YES}"
    printf 'sign_identity=%s\n' "${EXPANDED_CODE_SIGN_IDENTITY:-}"
    printf 'rustflags=%s\n' "${RUSTFLAGS:-}"
    printf 'cargo_build_rustflags=%s\n' "${CARGO_BUILD_RUSTFLAGS:-}"
    printf 'cargo_net_offline=%s\n' "${CARGO_NET_OFFLINE:-}"
    printf 'crate_files:\n'
    (cd "$CRATE_DIR" && find . \( -path ./target -o -path './target/*' \) -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 sh -c 'if [ "$#" -gt 0 ]; then exec '"$hash_cmd"' "$@"; fi' _)
  } | sha256_stdin
}

diff_sidecar_output_sig() {
  {
    printf 'output=%s\n' "$(sha256_file "$output_binary")"
    if [[ -n "$destination" ]]; then
      printf 'dest=%s\n' "$(sha256_file "$destination")"
    else
      printf 'dest=none\n'
    fi
  } | sha256_stdin
}

write_stamp() {
  if [[ -z "${CMUX_DIFF_SIDECAR_STAMP:-}" ]]; then
    return 0
  fi
  mkdir -p "$(dirname "$CMUX_DIFF_SIDECAR_STAMP")"
  local stamp_tmp
  stamp_tmp="$(mktemp "${CMUX_DIFF_SIDECAR_STAMP}.tmp.XXXXXX")"
  cleanup_stamp_tmp() {
    [[ -e "${stamp_tmp:-}" ]] && rm -f "$stamp_tmp"
  }
  trap cleanup_stamp_tmp EXIT
  {
    printf 'requested_archs=%s\n' "$requested_archs"
    printf 'min_macos=%s\n' "${CMUX_DIFF_SIDECAR_MIN_MACOS:-14.0}"
    printf '%s  %s\n' "$(sha256_file "$destination")" "$destination"
  } > "$stamp_tmp"
  mv -f "$stamp_tmp" "$CMUX_DIFF_SIDECAR_STAMP"
  trap - EXIT
}

# Warm builds skip rustup, cargo, lipo, artifact verification (otool/nm/dwarfdump/handshake),
# rsync, and codesign when all crate inputs, scripts, build settings, and outputs are unchanged.
# The key lives in BUILD_WORK_DIR, outside the app bundle.
input_key="$(diff_sidecar_input_key)"
if [[ -f "$key_file" && -x "$output_binary" && ! -L "$output_binary" ]] \
  && { [[ -z "$destination" ]] || [[ -x "$destination" && ! -L "$destination" ]]; }; then
  cached_pair="$(cat "$key_file" 2>/dev/null || true)"
  if [[ "$cached_pair" == "$input_key $(diff_sidecar_output_sig)" ]]; then
    if [[ -n "$destination" ]]; then
      write_stamp
      echo "diff sidecar: unchanged (${destination})"
    else
      echo "diff sidecar: unchanged (${output_binary})"
    fi
    exit 0
  fi
fi
rm -f "$key_file"

mkdir -p "$BUILD_OUTPUT_DIR"
mkdir -p "$BUILD_WORK_DIR"

# Install/verify Rust targets sequentially so rustup never races on RUSTUP_HOME.
for target in "${targets[@]}"; do
  ensure_rust_target "$target"
done

build_one_target() {
  local target="$1"
  local target_dir="${BUILD_WORK_DIR}/${target}"
  CARGO_TARGET_DIR="$target_dir" \
    MACOSX_DEPLOYMENT_TARGET="${CMUX_DIFF_SIDECAR_MIN_MACOS:-14.0}" \
    "$CARGO_RUNNER" build \
      --manifest-path "${CRATE_DIR}/Cargo.toml" \
      --bin "$BINARY_NAME" \
      --release \
      --locked \
      --target "$target" \
      --no-default-features
}

if [[ "${#targets[@]}" -eq 1 ]]; then
  build_one_target "${targets[0]}"
else
  build_pids=()
  for target in "${targets[@]}"; do
    build_one_target "$target" &
    build_pids+=("$!")
  done
  build_status=0
  for pid in "${build_pids[@]}"; do
    wait "$pid" || build_status=1
  done
  (( build_status == 0 )) || exit 1
fi

binaries=()
for target in "${targets[@]}"; do
  source_binary="${BUILD_WORK_DIR}/${target}/${target}/release/${BINARY_NAME}"
  [[ -x "$source_binary" ]] || { echo "error: missing ${source_binary}" >&2; exit 1; }
  binaries+=("$source_binary")
done

rm -f "$output_binary"
if [[ "${#binaries[@]}" -eq 1 ]]; then
  rsync -a "${binaries[0]}" "$output_binary"
else
  lipo -create -output "$output_binary" ${binaries[@]+"${binaries[@]}"}
fi
chmod +x "$output_binary"
"$VERIFY_SCRIPT" "$output_binary" --archs "$requested_archs"

if [[ -z "${TARGET_BUILD_DIR:-}" ]]; then
  tmp_key="$(mktemp "${BUILD_WORK_DIR}/.cmux-diff-sidecar.key.XXXXXX")"
  printf '%s %s\n' "$input_key" "$(diff_sidecar_output_sig)" > "$tmp_key"
  mv -f "$tmp_key" "$key_file"
  echo "built ${output_binary}"
  exit 0
fi

mkdir -p "$destination_dir"
rm -f "$destination"
rsync -a "$output_binary" "$destination"
chmod +x "$destination"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" != "NO" && -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]]; then
  codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$destination" >/dev/null
fi

# Xcode's dependency-analysis output is keyed by the normal architecture and
# deployment-target settings. The Xcode phase pins the script overrides to
# those same build settings before invoking this script. The stamp is
# intentionally optional so direct script callers retain override support.
write_stamp

tmp_key="$(mktemp "${BUILD_WORK_DIR}/.cmux-diff-sidecar.key.XXXXXX")"
printf '%s %s\n' "$input_key" "$(diff_sidecar_output_sig)" > "$tmp_key"
mv -f "$tmp_key" "$key_file"
