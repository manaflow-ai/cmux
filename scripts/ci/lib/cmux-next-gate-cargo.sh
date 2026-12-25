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
cmux_next_gate_cargo() {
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
# cmux_next_report_compiled LOG TARGET WHAT: how many crates cargo compiled, from its own `Compiling NAME VERSION` lines,
# and whether TARGET came from the saved build. A hit that saves nothing reads like any other hit: from 2026-12-21 to 25
# legs restored up to 28 GiB and compiled 541 to 777 crates, and nobody saw it. So the number is printed each time, and a
# hit with more than CMUX_NEXT_COMPILED_AFTER_HIT_MAX (100) crates warns. Never red: a change to a base crate is a reason.
cmux_next_restored_mark=.cmux-restored-build  # in the target: cmux-tui-test-target.sh writes it on a hit
cmux_next_report_compiled() {
  local n max="${CMUX_NEXT_COMPILED_AFTER_HIT_MAX:-100}" name=compiled_cold
  n="$({ grep -oE '^ *Compiling [^ ]+ v[^ ]+' "$1" || true; } | sort -u | wc -l | tr -d ' ')"
  [[ -f "$2/$cmux_next_restored_mark" ]] && name=compiled_after_hit
  echo "cmux-tui-test-target-metric: $name=$n $3"
  if [[ "$name" == compiled_after_hit ]] && ((n > max)); then
    echo "::warning title=cmux-tui saved build hardly used::$3: cargo compiled $n crates after a restored build (over $max). Either a base crate changed, or the restored build does not match this command (profile, features, flags)"
  fi
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "- cmux_next_ tests, $3: compiled $n crates ($([[ "$name" == compiled_after_hit ]] && echo "after a restored build" || echo "no restored build"))" >>"$GITHUB_STEP_SUMMARY" 2>/dev/null || true
  fi
  return 0
}
