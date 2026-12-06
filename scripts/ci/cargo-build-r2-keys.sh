#!/usr/bin/env bash
# Print GitHub Actions outputs for the R2 Cargo cache. Run from the repository root.
set -euo pipefail

workspace="$1"
name="$2"
portable="${3:-false}"
cargo_home="${CARGO_HOME:-$HOME/.cargo}"

inputs="$( { git ls-files -z -- "$workspace/Cargo.lock" "$workspace/**/Cargo.lock" "$workspace/rust-toolchain.toml" '.cargo/config.toml' \
  | xargs -0 sha256sum; rustc -Vv; cargo -V; } | sha256sum | cut -c1-16)"
checkout="$(printf '%s' "$GITHUB_WORKSPACE" | sha256sum | cut -c1-8)"
prefix="$name-cargo-v1-$checkout-"

# Cargo fingerprints the source location for registry and Git dependencies. Native build outputs also
# depend on the runner's userspace and toolchain. Keep a checkout-keyed fallback for existing archives.
if [[ "$portable" == true && "${RUNNER_OS:-}" == Linux && "$cargo_home" == /* ]] && scope="$(
  {
    printf '%s\0' "$cargo_home" "${CC:-}" "${CXX:-}" "${AR:-}" "${RUSTFLAGS:-}" "${CARGO_ENCODED_RUSTFLAGS:-}" \
      "${CFLAGS:-}" "${CXXFLAGS:-}" "${CPPFLAGS:-}" "${LDFLAGS:-}" &&
    git ls-files -z -- .cargo/config .cargo/config.toml rust-toolchain rust-toolchain.toml \
      "$workspace/.cargo/config" "$workspace/.cargo/config.toml" "$workspace/rust-toolchain" "$workspace/rust-toolchain.toml" \
      | xargs -0 -r sha256sum &&
    cat /etc/os-release &&
    getconf GNU_LIBC_VERSION &&
    cc --version &&
    c++ --version &&
    ld --version &&
    (cd "$workspace" && rustc -Vv && cargo -V)
  } | sha256sum | cut -c1-16
)"; then
  printf 'legacy-prefix=%s\nlegacy-key=%s\n' "$prefix" "$prefix$inputs"
  prefix="$name-cargo-v2-$scope-"
  echo 'portable-target=true'
fi

printf 'target-prefix=%s\ntarget-key=%s\n' "$prefix" "$prefix$inputs"
printf 'registry-prefix=cargo-registry-v1-\nregistry-key=cargo-registry-v1-%s\nregistry=%s/registry\n' "$inputs" "$cargo_home"
