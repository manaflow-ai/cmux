#!/usr/bin/env bash
# check-cmux-scheme-compile.sh must not build into a DerivedData that another
# run left on the host. Its old default, /tmp/cmux-scheme-compile, was shared by
# every fleet step on a host and kept explicit precompiled modules from older
# xcframework headers (the same failure as check-release-compile.sh on
# cmuxs-Mac-mini-4, 2026-10-06). With no path argument a run gets a new empty
# DerivedData in $TMPDIR and removes it. The stale-PCM retry stays only for a
# caller's kept path (the glaeda job's per-runner cache), where it still has a
# purpose; a fresh directory has no earlier modules to clear. A stub xcodebuild
# records the -derivedDataPath it gets.
set -euo pipefail
# shellcheck source=scripts/cmux-next/tests/lib/git-fixture.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/git-fixture.sh"  # turns off git's background maintenance in temp repos
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
# Under /tmp: clear-stale-scheme-build-state.sh accepts only /tmp paths and the
# glaeda cache, so the kept-path retry case needs one.
TMP=$(mktemp -d /tmp/cmux-scheme-dd-test.XXXXXX); git_fixture_trap_exit 'rm -rf "$TMP"'
mkdir -p "$TMP/bin" "$TMP/steptmp" "$TMP/dev"
cat > "$TMP/bin/xcodebuild" <<EOF
#!/bin/bash
if [[ "\$1" == "-version" ]]; then echo "Xcode 26.6"; exit 0; fi
# The kept path's binary-module guard resolves packages first; not a build.
for arg in "\$@"; do [[ "\$arg" == -resolvePackageDependencies ]] && exit 0; done
printf '%s\n' "\$*" >> "$TMP/args"
while [[ \$# -gt 0 ]]; do
  if [[ "\$1" == "-derivedDataPath" ]]; then
    printf '%s\n' "\$2" >> "$TMP/paths"
    [[ -n "\$(ls -A "\$2" 2>/dev/null)" ]] && echo nonempty >> "$TMP/existed"
    mkdir -p "\$2/Build/Intermediates.noindex/SwiftExplicitPrecompiledModules"
  fi
  shift
done
if [[ -n "\${STUB_CAS_FAIL_ONCE:-}" && ! -e "$TMP/cas-done" ]]; then
  touch "$TMP/cas-done"
  echo "error: failed to open the CAS database: UnifiedOnDiskCache: corrupt"
  exit 65
fi
if [[ -n "\${STUB_STALE_ONCE:-}" && ! -e "$TMP/stale-done" ]]; then
  touch "$TMP/stale-done"
  echo "error: file '/x/include/CCmuxRdFFI/cmux_rd_ffi.h' has been modified since the module file '/x/CCmuxRdFFI-1.pcm' was built"
  exit 65
fi
exit "\${STUB_XCODEBUILD_STATUS:-0}"
EOF
chmod +x "$TMP/bin/xcodebuild"

run() {
  env -i PATH="$TMP/bin:/usr/bin:/bin" HOME="$TMP" TMPDIR="$TMP/steptmp" \
    CMUX_CI_STEP_KEY=test-step DEVELOPER_DIR="$TMP/dev" \
    CMUX_XCODEBUILD_HEARTBEAT_SECONDS=1 "$@" \
    /bin/bash "$ROOT/scripts/cmux-next/check-cmux-scheme-compile.sh" ${SC_ARG:+"$SC_ARG"} >"$TMP/out" 2>&1
}
fail() { printf 'FAIL: %s\n' "$1"; cat "$TMP/out"; exit 1; }
reset() { rm -f "$TMP/paths" "$TMP/existed" "$TMP/stale-done" "$TMP/cas-done" "$TMP/args"; }

# 1. With no argument, two runs get two fresh DerivedData paths in the step
#    TMPDIR (not the old shared /tmp/cmux-scheme-compile) and remove them.
reset
run || fail "run 1 exited $?"
run || fail "run 2 exited $?"
[[ $(wc -l < "$TMP/paths") -eq 2 ]] || fail "want 2 xcodebuild builds, got $(wc -l < "$TMP/paths")"
first=$(sed -n 1p "$TMP/paths"); second=$(sed -n 2p "$TMP/paths")
[[ "$first" != /tmp/cmux-scheme-compile && "$first" != /private/tmp/cmux-scheme-compile ]] \
  || fail "default DerivedData is the host-shared $first"
[[ "$first" != "$second" ]] || fail "two runs shared the DerivedData $first"
[[ "$first" == "$TMP/steptmp/"* ]] || fail "default DerivedData $first is not in the step TMPDIR"
[[ ! -e "$TMP/existed" ]] || fail "a run started on a DerivedData that held earlier build state"
[[ ! -e "$first" && ! -e "$second" ]] || fail "a run left its DerivedData behind"

# 1b. In a fleet step (CI_JOB_DIR set) the fresh DerivedData goes in the step's job directory on the work
#     volume, not in its TMPDIR, a small disk image per step (lib/build-scratch.sh; four Release compile steps
#     ran out of space there on 2026-12-02), and is still removed.
reset; mkdir -p "$TMP/work/jobs/j1"
run CMUX_CI_WORK_ROOT="$TMP/work" CI_JOB_DIR="$TMP/work/jobs/j1" || fail "fleet run exited $?"
fleet=$(sed -n 1p "$TMP/paths")
[[ "$fleet" == "$TMP/work/jobs/j1/cmux-scheme-compile."* ]] || fail "fleet DerivedData $fleet is not in the job directory"
[[ ! -e "$fleet" ]] || fail "a fleet run left its DerivedData behind"

# 2. A failed fresh build keeps its status, removes its DerivedData and does
#    not retry: a fresh directory has no stale modules to clear.
reset
status=0; run STUB_STALE_ONCE=1 || status=$?
[[ $status -eq 65 ]] || fail "fresh stale-looking failure exited $status (want 65)"
[[ $(wc -l < "$TMP/paths") -eq 1 ]] || fail "a fresh DerivedData was built $(wc -l < "$TMP/paths") times (want 1, no retry)"
[[ ! -e "$(sed -n 1p "$TMP/paths")" ]] || fail "a failed run left its DerivedData behind"

# 3. A caller's kept path is used as given, kept, and still retried once after
#    a stale-PCM failure.
reset
SC_ARG="$TMP/kept-dd" run STUB_STALE_ONCE=1 || fail "kept-path retry run exited $?"
[[ $(wc -l < "$TMP/paths") -eq 2 ]] || fail "kept path built $(wc -l < "$TMP/paths") times (want 2: build + retry)"
[[ $(sort -u "$TMP/paths") == "$TMP/kept-dd" ]] || fail "kept DerivedData not used"
[[ -d "$TMP/kept-dd" ]] || fail "kept DerivedData was removed"

# 4. A new kept path outside /tmp and the glaeda cache (a runner's RUNNER_TEMP
#    on Blacksmith or hosted macOS) builds: it has no outputs to clear, so the
#    binary-module guard never asks clear-stale-scheme-build-state.sh. (That
#    script accepts only $RUNNER_TEMP's cmux-next-* and cmux-scheme-compile
#    outside /tmp and the glaeda cache.)
reset
outside="$ROOT/.scheme-dd-test.$$"
git_fixture_trap_exit 'rm -rf "$TMP" "$outside"'
SC_ARG="$outside" run || fail "a new kept path outside /tmp exited $?"
[[ $(sort -u "$TMP/paths") == "$outside" ]] || fail "the new kept DerivedData was not used"
[[ -s "$outside/.cmux-binary-module-inputs" ]] || fail "the guard wrote no header digest"

# 5. A Package.resolved that xcodebuild rewrote is restored on exit, so the
#    glaeda job-start hook finds a clean workspace and keeps it (a reset
#    workspace rewrites every file and the kept DerivedData rebuilds every
#    module). A clean file, a missing file and a non-repository are no-ops,
#    and none of them fails the build.
# shellcheck source=scripts/cmux-next/lib/workspace-resolved.sh
source "$ROOT/scripts/cmux-next/lib/workspace-resolved.sh"
# shellcheck source=scripts/cmux-next/lib/compilation-cache.sh
source "$ROOT/scripts/cmux-next/lib/compilation-cache.sh"
repo="$TMP/repo"; rel=cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
mkdir -p "$repo/$(dirname "$rel")"
git -C "$repo" init -q
printf '{ "pins" : [] }\n' > "$repo/$rel"
git -C "$repo" add "$rel"
git -C "$repo" -c user.name=t -c user.email=t@t commit -qm init
cmux_next_restore_workspace_resolved "$repo" >"$TMP/out" 2>&1 || fail "clean restore failed"
[[ ! -s "$TMP/out" ]] || fail "a clean Package.resolved printed output"
printf '{ "pins" : [ "swift-atomics" ] }\n' > "$repo/$rel"
cmux_next_restore_workspace_resolved "$repo" >"$TMP/out" 2>&1 || fail "dirty restore failed"
git -C "$repo" diff --quiet -- "$rel" || fail "the rewritten Package.resolved was not restored"
grep -q '^::warning file=cmux.xcodeproj/.*Package.resolved::' "$TMP/out" || fail "no warning for a stale Package.resolved"
cmux_next_restore_workspace_resolved "$TMP/steptmp" >"$TMP/out" 2>&1 || fail "a non-repository failed"
git -C "$repo" rm -q "$rel"
cmux_next_restore_workspace_resolved "$repo" >"$TMP/out" 2>&1 || fail "a repository without the file failed"

# 6. CMUX_NEXT_COMPILATION_CACHE=1 on a kept path: the build starts from a tree
#    that keeps only the compilation cache and the package checkouts (no kept
#    build products, manaflow-ai/cmux#21761), passes the cache settings and
#    the build-mode overrides, and a cache failure drops the cache and builds
#    once more without it. Off, or on a fresh directory, nothing changes.
reset
cas_dd="$TMP/cas-dd"
mkdir -p "$cas_dd/Build/Products" "$cas_dd/CompilationCache.noindex/v1.1" "$cas_dd/SourcePackages/checkouts" "$cas_dd/ModuleCache.noindex"
touch "$cas_dd/Build/Products/stale.o" "$cas_dd/CompilationCache.noindex/v1.1/data" "$cas_dd/SourcePackages/checkouts/pkg" "$cas_dd/info.plist"
SC_ARG="$cas_dd" run CMUX_NEXT_COMPILATION_CACHE=1 CMUX_NEXT_SWIFT_COMPILATION_MODE=singlefile || fail "cache run exited $?"
[[ ! -e "$cas_dd/Build/Products/stale.o" && ! -e "$cas_dd/ModuleCache.noindex" && ! -e "$cas_dd/info.plist" ]] \
  || fail "kept build products survived into a cache build"
[[ -e "$cas_dd/CompilationCache.noindex/v1.1/data" && -e "$cas_dd/SourcePackages/checkouts/pkg" ]] \
  || fail "the cache or the package checkouts were removed"
grep -Eq 'COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_LIMIT_SIZE=(3221225472|10737418240)' "$TMP/args" || fail "no cache settings: $(cat "$TMP/args")"
for want in SWIFT_ENABLE_PREFIX_MAPPING=YES CLANG_ENABLE_PREFIX_MAPPING=YES \
  SWIFT_ENABLE_PROJECT_PREFIX_MAPPING=YES CLANG_ENABLE_PROJECT_PREFIX_MAPPING=YES \
  COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS=YES CMUX_CI_SWIFT_BATCH_WHEN_CACHE_YES=NO \
  "SWIFT_OTHER_PREFIX_MAPPINGS=" "CLANG_OTHER_PREFIX_MAPPINGS="; do
  grep -Fq -- "$want" "$TMP/args" || fail "scheme cache missing $want: $(cat "$TMP/args")"
done
# Disk-aware CAS limit sizing: >= 60 GiB free uses 10 GiB (20 GiB bound); < 60 GiB uses 3 GiB (6 GiB bound).
mkdir -p "$TMP/df-low" "$TMP/df-high"
cat > "$TMP/df-low/df" <<'EOF'
#!/bin/sh
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/disk 100000000 90000000 10485760 90% /"
EOF
cat > "$TMP/df-high/df" <<'EOF'
#!/bin/sh
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/disk 200000000 100000000 104857600 50% /"
EOF
chmod +x "$TMP/df-low/df" "$TMP/df-high/df"
[[ "$(CMUX_NEXT_CAS_LIMIT_BYTES='' PATH="$TMP/df-low:$PATH" cmux_next_cas_limit_bytes "$cas_dd")" == "3221225472" ]] || fail "low-disk CAS limit was not 3 GiB"
[[ "$(CMUX_NEXT_CAS_LIMIT_BYTES='' CMUX_NEXT_CAS_MAX_KIB='' PATH="$TMP/df-low:$PATH" cmux_next_cas_max_kib "$cas_dd")" == "$((6 * 1024 * 1024))" ]] || fail "low-disk CAS max KiB was not 6 GiB"
[[ "$(CMUX_NEXT_CAS_LIMIT_BYTES='' PATH="$TMP/df-high:$PATH" cmux_next_cas_limit_bytes "$cas_dd")" == "10737418240" ]] || fail "high-disk CAS limit was not 10 GiB"
[[ "$(CMUX_NEXT_CAS_LIMIT_BYTES='' CMUX_NEXT_CAS_MAX_KIB='' PATH="$TMP/df-high:$PATH" cmux_next_cas_max_kib "$cas_dd")" == "$((20 * 1024 * 1024))" ]] || fail "high-disk CAS max KiB was not 20 GiB"
[[ "$(CMUX_NEXT_CAS_LIMIT_BYTES=4294967296 cmux_next_cas_limit_bytes "$cas_dd")" == "4294967296" ]] || fail "explicit CMUX_NEXT_CAS_LIMIT_BYTES override ignored"
grep -q 'SWIFT_COMPILATION_MODE=singlefile' "$TMP/args" || fail "no SWIFT_COMPILATION_MODE"
reset
SC_ARG="$cas_dd" run CMUX_NEXT_COMPILATION_CACHE=1 STUB_CAS_FAIL_ONCE=1 || fail "a cache failure failed the build"
[[ $(wc -l < "$TMP/args") -eq 2 ]] || fail "want a build and one retry after a cache failure, got $(wc -l < "$TMP/args")"
sed -n 2p "$TMP/args" | grep -q COMPILATION_CACHE_ENABLE_CACHING && fail "the retry still used the cache"
[[ ! -e "$cas_dd/CompilationCache.noindex/v1.1/data" ]] || fail "the failing cache was kept"
# Swift's own CAS diagnostics count as cache failures; a code error does not.
for line in "error: CAS error encountered during compilation" "error: CAS error: No such file or directory" "error: cannot create CAS filesystem: x" \
    "error: failed to load input '/x/a.swift' from CAS" "/x/a.swift:1:2: error: CAS error encountered during x" \
    "error: failed to replay cached diagnostics: x" "error: cannot create cache key for compilation x: y"; do
  printf '%s\n' "$line" > "$TMP/caslog"
  cmux_next_cas_failed "$TMP/caslog" || fail "not a cache failure: $line"
done
printf '%s\n' "error: cannot find 'CASE' in scope" "error: use of unresolved identifier 'cas'" "  348 1 99.4 error CAS process dump" > "$TMP/caslog"
cmux_next_cas_failed "$TMP/caslog" && fail "a code error read as a cache failure"
# The nightly fleet fallback uses the stricter runtime predicate: source
# diagnostics that happen to mention CAS/cache must not trigger a second build.
for line in "error: CAS error encountered during compilation" "error: CAS error: No such file or directory" "error: cannot create CAS filesystem: x" \
    "error: failed to load input '/x/a.swift' from CAS" "error: failed to replay cached diagnostics: x" \
    "error: remote service unavailable" "error: cache plugin failed" \
    "<unknown>:0: error: module file '/dd/ModuleCache.noindex/ColorSync-5KVU.pcm' not found: unloadable casid 0~m-Qb==: corrupt object '009BE41B'" \
    "<unknown>:0: error: module file '/dd/ModuleCache.noindex/MetricKit-7JQ8.pcm' not found: missing module cache key 0~YZCh==: module file is not available in the CAS" \
    "error: corrupt object '008CE5D8'"; do
  printf '%s\n' "$line" > "$TMP/caslog"
  cmux_next_runtime_cas_failed "$TMP/caslog" || fail "runtime CAS failure was not recognized: $line"
done
for line in "error: cannot find 'CAS' in scope" "error: use of unresolved identifier 'cache'"; do
  printf '%s\n' "$line" > "$TMP/caslog"
  cmux_next_runtime_cas_failed "$TMP/caslog" && fail "source error triggered runtime cache retry: $line"
done
# An explicit module precompile names the CAS failure on the line after its error (run 42527779911).
printf '%s\n' "error: There was an error precompiling module Path(_str: \"/dd/ExplicitPrecompiledModules/_DarwinFoundation1-MQEA.scan\")." "" \
  "CAS operation failed: corrupt object '00BBEBED9869AD6D'" > "$TMP/caslog"
cmux_next_runtime_cas_failed "$TMP/caslog" || fail "a precompile's CAS operation failure was not recognized"
printf '%s\n' "error: There was an error precompiling module Path(_str: \"/dd/x.scan\")." "/x/a.swift:1:2: note: CAS operation failed: corrupt object '00BB'" > "$TMP/caslog"
cmux_next_runtime_cas_failed "$TMP/caslog" && fail "a CAS phrase inside a source note triggered the retry"
# A compiler crash inside the CAS file system names the cache only in its stack (run 42535989825).
printf '%s\n' "<unknown>:0: error: fatal error encountered during compilation; please submit a bug report (https://swift.org/contributing/#reporting-bugs)" \
  "<unknown>:0: note: Inconvertible error value. An error has occurred that could not be converted to a known std::error_code. Please file a bug." \
  "7  swift-frontend           0x000000010b7091a0 llvm::report_fatal_error(llvm::Twine const&, bool) + 292" \
  "9  swift-frontend           0x0000000108cd11d0 llvm::cas::CASBackedFileSystem::openFileForRead(llvm::Twine const&) + 60" > "$TMP/caslog"
cmux_next_runtime_cas_failed "$TMP/caslog" || fail "a compiler crash in the CAS file system was not recognized"
printf '%s\n' "<unknown>:0: error: fatal error encountered during compilation; please submit a bug report (https://swift.org/contributing/#reporting-bugs)" \
  "7  swift-frontend           0x000000010b7091a0 llvm::report_fatal_error(llvm::Twine const&, bool) + 292" \
  "9  swift-frontend           0x0000000108cd11d0 swift::TypeChecker::typeCheckDecl(swift::Decl*) + 60" > "$TMP/caslog"
cmux_next_runtime_cas_failed "$TMP/caslog" && fail "a compiler crash outside the CAS triggered the retry"
# A build service crash early in a long log, under this file's pipefail: nightly-next runs 46051203184 and
# 46060011808 had ~110k lines after it, and the old `awk | grep -q` read that as no crash.
{ echo "error: unexpected service error: The Xcode build system has crashed. Build again to continue."
  seq 1 200000 | sed 's/^/note: filler /'; echo "xcodebuild exit status: 65"; } > "$TMP/caslog"
cmux_next_build_service_crashed "$TMP/caslog" || fail "a build service crash before a long log tail was not recognized"
{ seq 1 200000 | sed 's/^/note: filler /'; echo "xcodebuild exit status: 65"
  echo "error: unexpected service error: The Xcode build system has crashed. Build again to continue."; } > "$TMP/caslog"
cmux_next_build_service_crashed "$TMP/caslog" && fail "a crash line after xcodebuild's exit status counted"
printf '%s\n' "/x/a.swift:1:2: error: cannot find 'x' in scope" "xcodebuild exit status: 65" > "$TMP/caslog"
cmux_next_build_service_crashed "$TMP/caslog" && fail "a compile error counted as a build service crash"
reset
status=0; SC_ARG="$cas_dd" run CMUX_NEXT_COMPILATION_CACHE=1 STUB_XCODEBUILD_STATUS=65 || status=$?
[[ $status -eq 65 && $(wc -l < "$TMP/args") -eq 1 ]] || fail "a code failure exited $status after $(wc -l < "$TMP/args") builds (want 65 after 1)"
# A leftover product that cannot be removed: never build on it.
reset
mkdir -p "$cas_dd/Build/locked" && touch "$cas_dd/Build/locked/stale.o" && chmod 500 "$cas_dd/Build/locked"
status=0; SC_ARG="$cas_dd" run CMUX_NEXT_COMPILATION_CACHE=1 || status=$?
chmod 700 "$cas_dd/Build/locked"
[[ $status -eq 1 && ! -s "$TMP/args" ]] || fail "a tree that could not be emptied exited $status after $(wc -l < "$TMP/args" 2>/dev/null || echo 0) builds (want 1 after none)"
reset
run CMUX_NEXT_COMPILATION_CACHE=1 || fail "cache on a fresh directory exited $?"
grep -q COMPILATION_CACHE_ENABLE_CACHING "$TMP/args" && fail "a fresh directory used the cache"
reset
SC_ARG="$TMP/kept-dd" run || fail "default kept run exited $?"
grep -Eq 'COMPILATION_CACHE|SWIFT_COMPILATION_MODE' "$TMP/args" && fail "defaults changed the build: $(cat "$TMP/args")"
status=0; run CMUX_NEXT_SWIFT_COMPILATION_MODE=fast || status=$?
[[ $status -eq 2 ]] || fail "an unknown compilation mode exited $status (want 2)"

printf 'scheme compile DerivedData tests: ok\n'

# 7. A runner's CMUX_DERIVED_DATA_SLOT (glaeda disk registry) is the DerivedData
#    when no path argument is given: used as is and kept. An explicit path wins.
reset
mkdir -p "$TMP/slot"
run CMUX_DERIVED_DATA_SLOT="$TMP/slot" || fail "slot run exited $?"
[[ $(sort -u "$TMP/paths") == "$TMP/slot" ]] || fail "the slot was not the DerivedData: $(cat "$TMP/paths")"
[[ -d "$TMP/slot" ]] || fail "the slot was removed"
reset
SC_ARG="$TMP/kept-dd" run CMUX_DERIVED_DATA_SLOT="$TMP/slot" || fail "slot with an argument exited $?"
[[ $(sort -u "$TMP/paths") == "$TMP/kept-dd" ]] || fail "an explicit path did not win over the slot"
