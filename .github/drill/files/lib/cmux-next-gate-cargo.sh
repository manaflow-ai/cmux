#!/usr/bin/env bash
# The cargo profile, linker flags and profile arguments of the cmux_next_ daemon gate, in one place. The gate
# (cmux-next-daemon-tests.sh) and the member tests (cmux-next-member-tests.sh) both call cmux_next_gate_cargo and pass
# "${cmux_next_gate_args[@]}" to cargo test, because the member tests start from the gate's saved target
# (cmux-tui-test-target.sh): another profile or other RUSTFLAGS is another set of files, and nothing saved is reused.
#
# Why one place: from 2026-12-21 13:30Z (#10252) the gate alone built with fast-test. Each `linux` leg then unpacked
# 14.4 GiB of fast-test output, read none of its 7,721 files, and compiled the same tests again under target/debug
# (10 GiB more): cmux-next-tui-core compiled 541 crates after a cache hit, hit its 45-minute bound and ran no test
# (base linux (1/4), job 159838732349).
# Test: scripts/ci/tests/cmux-next-gate-cargo.test.sh.
cmux_next_gate_profile=fast-test  # also target/<this>, the folder cmux-tui-test-target.sh looks for
# Where the gate's cargo keeps its crates: WORK/.cargo-home, WORK being the runner's work folder (this checkout is
# WORK/cmux/cmux). cargo's fingerprint of a registry crate hashes the absolute path of its source, under $CARGO_HOME, so
# a saved build made with one CARGO_HOME is stale from the first third-party crate on under another. The gate got this
# path from .github/actions/runner-cargo-home; a `linux` leg kept its container's own, hit the cache and compiled 758
# to 763 crates again (jobs 159911995859 and 159900230467, 2026-12-25). tests/test_r2_cargo_key_cargo_home.py has the
# same fault for the other R2 keys.
cmux_next_gate_cargo_home() { (cd "$(dirname "${BASH_SOURCE[0]}")/../../../../.." && printf '%s/.cargo-home\n' "$PWD"); }
cmux_next_gate_cargo() {
  if [[ "${GITHUB_ACTIONS:-}" == true && "$(uname -s)" == Linux ]]; then
    local home name; home="$(cmux_next_gate_cargo_home)"
    if [[ "${CARGO_HOME:-}" != "$home" ]] && mkdir -p "$home/bin"; then
      # The host's cargo configuration goes along, read through a link; its caches do not.
      for name in config.toml config; do
        [[ ! -f "${CARGO_HOME:-$HOME/.cargo}/$name" || -e "$home/$name" ]] || ln -s "${CARGO_HOME:-$HOME/.cargo}/$name" "$home/$name"
      done
      export CARGO_HOME="$home"
    fi
  fi
  # Use lld on Linux when available and no linker override is already configured.
  if [[ "$(uname -s)" == Linux ]] && command -v ld.lld >/dev/null 2>&1 \
    && [[ -z "${CARGO_ENCODED_RUSTFLAGS:-}" && "${RUSTFLAGS:-}" != *-fuse-ld* && "${RUSTFLAGS:-}" != *linker=* ]]; then
    local has_linker_override=0 var
    while IFS= read -r var; do
      [[ -n "$var" ]] || continue
      if [[ "$var" == *_LINKER && -n "${!var:-}" ]]; then has_linker_override=1; break; fi
      if [[ "$var" == *_RUSTFLAGS && ( "${!var:-}" == *-fuse-ld* || "${!var:-}" == *linker=* ) ]]; then has_linker_override=1; break; fi
    done < <(compgen -v CARGO_TARGET_ || true)
    if (( has_linker_override == 0 )); then
      export RUSTFLAGS="${RUSTFLAGS:+${RUSTFLAGS} }-C link-arg=-fuse-ld=lld"
    fi
  fi
  export CARGO_PROFILE_DEV_DEBUG="${CARGO_PROFILE_DEV_DEBUG:-0}"
  export CARGO_PROFILE_FAST_TEST_DEBUG="${CARGO_PROFILE_FAST_TEST_DEBUG:-${CARGO_PROFILE_DEV_DEBUG}}"
  cmux_next_gate_args=(
    --profile "$cmux_next_gate_profile"
    --config "profile.fast-test.package.acpmux.debug=${CARGO_PROFILE_DEV_PACKAGE_ACPMUX_DEBUG:-0}"
    --config "profile.fast-test.package.acpmux.codegen-units=${CARGO_PROFILE_DEV_PACKAGE_ACPMUX_CODEGEN_UNITS:-16}"
  )
}
