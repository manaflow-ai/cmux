#!/usr/bin/env bash
# swiftpm-build-cap.sh PACKAGE_DIR CAP_GIB [WARM_CAP_GIB]: bound a SwiftPM .build that a CI job workspace keeps.
#
# Why: the warm checkout is reused across PRs, and the CmuxNext .build only grows there (products, intermediates,
# module cache, artifacts, plus every older generation XCBuildData keeps). Debug info is already off
# (swift-test-debug-info.sh), so the size is the build itself.
#
# Two bounds, either one removes the whole .build (the next build is cold):
# - size: the .build is CAP_GIB or more, so no workspace keeps more than the cap between jobs;
# - disk: the volume has under SWIFTPM_BUILD_MIN_FREE_GIB free (default 30, the fleet's disk.min_free_gib floor).
#   A warm .build under the size cap still filled a 228 GB fleet mini on 2026-12-11: 9.3 GiB free, falling
#   0.5 GiB/min, while disk-pressure.sh keeps a busy runner root whole. A host under its floor drops the
#   finished job's build instead of handing the next job a warm tree it has no room to grow.
# Run it before the build (bounds what a job starts from) and after the tests, from an EXIT trap so a failed or
# timed-out job is bounded too. It touches only this job's own checkout. Always exits 0: a cap never fails a job.
set -u
pkg=${1:?package dir}
cap_gib=${2:-18}
min_free_gib=${SWIFTPM_BUILD_MIN_FREE_GIB:-30}
build="$pkg/.build"
[ -d "$build" ] && [ ! -L "$build" ] || exit 0
kib=$(du -sk "$build" 2>/dev/null | awk '{print $1}')
[ -n "$kib" ] || exit 0
gib=$(( kib / 1048576 ))
free_kib=$(df -Pk "$pkg" 2>/dev/null | awk 'NR==2{print $4}')
free_gib=$(( ${free_kib:-0} / 1048576 ))
# Before building, allow the exit cap only when the disk can also absorb
# the difference above its floor. Unknown free space keeps the lower cap.
warm_cap_gib=${3:-$cap_gib}
if [ -n "$free_kib" ] && (( warm_cap_gib > cap_gib && free_gib >= min_free_gib + warm_cap_gib - cap_gib )); then
  cap_gib=$warm_cap_gib
fi
if (( gib >= cap_gib )); then
  echo "swiftpm-build-cap: $build is $gib GiB, over the $cap_gib GiB cap: removing it (next build is cold)"
  rm -rf "$build" || true
elif [ -n "$free_kib" ] && (( free_gib < min_free_gib )); then
  echo "swiftpm-build-cap: $build is $gib GiB, but the disk has $free_gib GiB free, under the $min_free_gib GiB floor: removing it (next build is cold)"
  rm -rf "$build" || true
else
  echo "swiftpm-build-cap: $build is $gib GiB, under the $cap_gib GiB cap; $free_gib GiB free"
fi
exit 0
