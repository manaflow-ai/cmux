#!/usr/bin/env bash
# swiftpm-build-cap.sh PACKAGE_DIR CAP_GIB: bound a SwiftPM .build that a CI job workspace keeps.
#
# Why: the warm checkout is reused across PRs, and the CmuxNext .build only grows there (products, intermediates,
# module cache, artifacts, plus every older generation XCBuildData keeps). Debug info is already off
# (swift-test-debug-info.sh), so the size is the build itself.
#
# Over CAP_GIB the whole .build is removed (the next build is cold), so no workspace keeps more than the cap
# between jobs. Run it before the build (bounds what a job starts from) and after the tests (bounds what the idle
# workspace keeps). It touches only this job's own checkout. Always exits 0: a cap never fails a job.
set -u
pkg=${1:?package dir}
cap_gib=${2:-18}
build="$pkg/.build"
[ -d "$build" ] && [ ! -L "$build" ] || exit 0
kib=$(du -sk "$build" 2>/dev/null | awk '{print $1}')
[ -n "$kib" ] || exit 0
gib=$(( kib / 1048576 ))
if (( gib >= cap_gib )); then
  echo "swiftpm-build-cap: $build is $gib GiB, over the $cap_gib GiB cap: removing it (next build is cold)"
  rm -rf "$build" || true
else
  echo "swiftpm-build-cap: $build is $gib GiB, under the $cap_gib GiB cap"
fi
exit 0
