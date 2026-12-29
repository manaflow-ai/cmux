#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Build in-tree acpmux for the compilation cache". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail

# When bundle-acpmux.sh aliases bin/acpmux -> bin/cmux and no explicit CMUX_NEXT_ACPMUX_BIN
# companion override is supplied, skip building the separate standalone acpmux binary.
acpmux_aliased_to_cmux() {
  [[ -z "${CMUX_NEXT_ACPMUX_BIN:-}" ]] && grep -Fxq 'mode=alias-to-cmux' scripts/cmux-next/bundle-acpmux.sh 2>/dev/null
}

state="$RUNNER_TEMP/nightly-helper-builds"
# A resolved Nightly tree already has an obligatory fetch running. Its alias
# input is deliberately not executable. Do not start a second Cargo build.
if [[ "${GITHUB_JOB:-}" == nightly-next-build && -n "${NIGHTLY_ACPMUX_FETCH:-}" &&
      ( "${1:-}" == start || "${1:-}" == join ) ]]; then
  [[ -f "$state/tree-acpmux.pid" ]] || { echo "::error::missing resolved acpmux fetch"; exit 1; }
  exit 0
fi
case "${1:-build}" in
  start)
    if acpmux_aliased_to_cmux; then
      echo "Skipping in-tree acpmux background build (bundle-acpmux.sh aliases bin/acpmux to bin/cmux)"
      exit 0
    fi
    # Cargo can overlap Chief, mobile-host, package setup and web bundles. The
    # join below keeps the completed binary handoff before xcodebuild starts.
    exec python3 scripts/ci/background_build.py start --state "$state" acpmux -- \
      bash "$0" build
    ;;
  join)
    if acpmux_aliased_to_cmux; then
      if [[ -n "${GITHUB_ENV:-}" ]]; then
        printf 'CMUX_NEXT_ACPMUX_BIN=\n' >> "$GITHUB_ENV"
      fi
      exit 0
    fi
    python3 scripts/ci/background_build.py join --state "$state" acpmux
    acpmux_bin="${CMUX_NEXT_ACPMUX_BIN:-$RUNNER_TEMP/cmux-next-acpmux/acpmux}"
    echo "CMUX_NEXT_ACPMUX_BIN=$acpmux_bin" >> "$GITHUB_ENV"
    exit 0
    ;;
  build)
    ;;
  *)
    echo "usage: $0 [start|join|build]" >&2
    exit 2
    ;;
esac

if acpmux_aliased_to_cmux; then
  echo "Skipping in-tree acpmux build (bundle-acpmux.sh aliases bin/acpmux to bin/cmux)"
  if [[ -n "${GITHUB_ENV:-}" ]]; then
    printf 'CMUX_NEXT_ACPMUX_BIN=\n' >> "$GITHUB_ENV"
  fi
  exit 0
fi

acpmux_bin="$RUNNER_TEMP/cmux-next-acpmux/acpmux"
if [[ -n "${CMUX_NEXT_ACPMUX_BIN:-}" && -x "$CMUX_NEXT_ACPMUX_BIN" ]]; then
  acpmux_bin="$CMUX_NEXT_ACPMUX_BIN"
  echo "Reusing the attested same-tree acpmux companion: $acpmux_bin"
else
  # As refresh-build-in-tree-acpmux.sh: libghostty-vt (ghostty-vt-sys) builds ghostty-next, whose Zig (0.17.0) is not the
  # host's default Zig (0.16.0 on the minis and ultras). ghostty-vt-sys runs ZIG first, so the vt Zig that "Install
  # compilation dependencies" published as CMUX_VT_ZIG goes there (an explicit ZIG stays).
  if [[ -z "${ZIG:-}" && -n "${CMUX_VT_ZIG:-}" ]]; then
    export ZIG="$CMUX_VT_ZIG"
  fi
  vt_zig="${ZIG:-${CMUX_ZIG:-zig}}"
  echo "libghostty-vt zig: $vt_zig ($("$vt_zig" version 2>/dev/null || echo unknown))"
  scripts/cmux-next/build-acpmux.sh --output "$acpmux_bin"
fi
echo "CMUX_NEXT_ACPMUX_BIN=$acpmux_bin" >> "$GITHUB_ENV"
