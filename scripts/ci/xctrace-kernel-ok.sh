#!/usr/bin/env bash
# xctrace-kernel-ok.sh [MACOS_VERSION]: exit 0 when this host may run a kernel-sampling
# `xctrace record --instrument 'Time Profiler'` (it drives ktrace/kperf for the whole host,
# --attach included), 1 when it may not, with the reason on stderr.
#
# Why (2026-12-11): a macOS 26.5.2 Mac hung twice in one evening, each time about when an
# `energy` step's 15 s Time Profiler recording starts; its log held hundreds of ktrace errors from
# xctrace, and only a reboot brought it back. On macOS 26.7 and 27 the same recordings have run
# many times with no hang tied to one.
#
# MACOS_VERSION defaults to `sw_vers -productVersion`. CMUX_XCTRACE_KERNEL=1 allows any
# version (a dedicated Mac), CMUX_XCTRACE_KERNEL=0 refuses every one.
set -euo pipefail

min_major=26 min_minor=7
case "${CMUX_XCTRACE_KERNEL:-}" in
  1) exit 0 ;;
  0) echo "xctrace-kernel-ok: CMUX_XCTRACE_KERNEL=0" >&2; exit 1 ;;
esac
version="${1:-$(sw_vers -productVersion 2>/dev/null || true)}"
if [[ ! "$version" =~ ^([0-9]+)(\.([0-9]+))? ]]; then
  echo "xctrace-kernel-ok: unreadable macOS version '$version'" >&2
  exit 1
fi
major=${BASH_REMATCH[1]} minor=${BASH_REMATCH[3]:-0}
if (( major > min_major || (major == min_major && minor >= min_minor) )); then
  exit 0
fi
echo "xctrace-kernel-ok: macOS $version hangs under a kernel-sampling Time Profiler recording (2026-12-11); needs $min_major.$min_minor or later" >&2
exit 1
