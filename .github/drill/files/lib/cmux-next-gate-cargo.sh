#!/usr/bin/env bash
cmux_next_gate_profile=fast-test  # also target/<this>, the folder cmux-tui-test-target.sh looks for
cmux_next_gate_cargo() {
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
