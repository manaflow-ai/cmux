#!/usr/bin/env bash
# Source from cmux-tui with the musl target. The artifact build and its parallel
# check must select the same packages, binaries and features in one Cargo invocation.
lead_features="$(bash ../scripts/ci/acpmux-build-features.sh \
  crates/acpmux-standalone/Cargo.toml "$1" acpmux-standalone)" || return
CMUX_TUI_LINUX_LEAD_ARGV=(
  -p cmux-tui --bin cmux-tui --bin cmux-tui-hook --bin cmux-tui-host
  -p acpmux-standalone --bin acpmux-standalone
)
if [[ -n "$lead_features" ]]; then
  CMUX_TUI_LINUX_LEAD_ARGV+=("$lead_features")
fi
unset lead_features
