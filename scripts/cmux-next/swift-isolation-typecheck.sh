#!/usr/bin/env bash
# The pre-land Swift isolation typecheck: every SwiftPM target a change reaches is built (Debug, Swift 6 language
# mode from its Package.swift, so actor-isolation errors and a missing `await` are errors) on a warm incremental
# .build, and a target that does not compile fails the step in minutes, before the 25-35 min app compile has a verdict.
#
# Why: cmux#79975 (2026-12-11 01:05Z) merged main-actor-isolated stat helpers called from detached tasks and a missing
# `await` in WorkingURL.swift with its compile still queued (land-judge never waits on a queued compile, by Leo's
# 2026-11-19 trade); the base was red 37 min until #80006. Leo, 2026-12-11: "these need to be guarded and caught super
# fast".
#
# usage: swift-isolation-typecheck.sh [BASE]   (BASE defaults to HEAD^1: the merge commit's base)
# env:   TYPECHECK_TARGETS="PackageDir:Target ..."  skip the diff and build exactly these (a timing sample)
#        TYPECHECK_PACKAGE_COLLAPSE_THRESHOLD=4     collapse >=N independent targets in one package into one swift build
set -uo pipefail
# cmux-ci-warm-contract: swiftpm-v1
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
repo_root="$(cd "$script_dir/../.." && pwd -P)"
root="${CMUX_MAC_ROOT:-$PWD}"
cd "$root" || exit 2

# Skip DWARF/dSYM + IDE index-store emission and honor CMUX_CI_CPU_BUDGET for this pure Swift 6 typecheck.
swift_test_debug_info_args=()
if [ -f "$root/scripts/ci/swift-test-debug-info.sh" ]; then
  # shellcheck source=scripts/ci/swift-test-debug-info.sh
  source "$root/scripts/ci/swift-test-debug-info.sh" || exit $?
elif [ -f "$repo_root/scripts/ci/swift-test-debug-info.sh" ]; then
  # shellcheck source=scripts/ci/swift-test-debug-info.sh
  source "$repo_root/scripts/ci/swift-test-debug-info.sh" || exit $?
fi
has_index_store_flag=0
for arg in ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"}; do
  case "$arg" in
    --disable-index-store|--enable-index-store) has_index_store_flag=1 ;;
  esac
done
if [ "$has_index_store_flag" -eq 0 ]; then
  case "${CMUX_SWIFT_TEST_INDEX_STORE:-off}" in
    off) swift_test_debug_info_args+=(--disable-index-store) ;;
    on) swift_test_debug_info_args+=(--enable-index-store) ;;
    auto) ;;
    *)
      echo "CMUX_SWIFT_TEST_INDEX_STORE must be off, on, or auto (got '${CMUX_SWIFT_TEST_INDEX_STORE}')" >&2
      exit 2
      ;;
  esac
fi
base="${1:-}"
if [ -z "$base" ] && [ -z "${TYPECHECK_TARGETS:-}" ]; then
  # the pull request's own change: its merge base with the base branch when the checkout has it, else the head's parent
  base="$(git merge-base HEAD origin/feat-cmux-next 2>/dev/null || true)"
  [ -n "$base" ] || base="$(git rev-parse -q --verify 'HEAD^1' 2>/dev/null || true)"
fi

target_pairs() {
  if [ -n "${TYPECHECK_TARGETS:-}" ]; then
    printf '%s\n' "$TYPECHECK_TARGETS" | tr '[:space:]' '\n'
    return
  fi
  [ -n "$base" ] || { echo "swift-isolation-typecheck: no base commit to diff against" >&2; return 2; }
  git diff --no-renames --diff-filter=AM --name-only -z "$base" HEAD -- Packages/ |
    while IFS=/ read -r -d '' tree platform package sources target file; do
      [[ "$tree" == Packages && "$sources" == Sources && "$file" == *.swift ]] || continue
      case "$platform/$package/$target" in
        *:*|*$'\n'*) echo 'swift-isolation-typecheck: invalid package or target name' >&2; exit 2 ;;
      esac
      printf '%s/%s/%s:%s\n' "$tree" "$platform" "$package" "$target"
    done
}

# Reduce per-package target invocations without dropping any changed target from compilation:
# 1. When a package has ci-target-graph.json, drop any changed target A that is already a transitive
#    dependency of another changed target B in the same package (building B compiles and typechecks A).
# 2. When >= THRESHOLD independent changed targets remain in one package, collapse them into a single
#    `swift build` invocation (either the smallest non-test target in ci-target-graph.json that covers
#    all of them, or package-wide `swift build --package-path <pkg>`), avoiding N repeated 12-20 s
#    SwiftPM planning passes that can exceed the 900 s step budget on multi-module refactors.
plan_builds() {
  if [ -n "${TYPECHECK_TARGETS:-}" ]; then
    cat
    return
  fi
  python3 -c '
import json, os, sys

threshold = max(2, int(sys.argv[1]))
by_pkg = {}
pkg_order = []
for raw in sys.stdin:
    line = raw.strip()
    if not line or ":" not in line:
        continue
    pkg, tgt = line.split(":", 1)
    if pkg not in by_pkg:
        by_pkg[pkg] = []
        pkg_order.append(pkg)
    if tgt not in by_pkg[pkg]:
        by_pkg[pkg].append(tgt)

def load_graph(pkg):
    path = os.path.join(pkg, "ci-target-graph.json")
    if not os.path.isfile(path):
        return None
    try:
        data = json.load(open(path))
    except Exception:
        return None
    targets = data.get("targets")
    if not isinstance(targets, dict):
        return None
    memo = {}
    def closure(name, stack=()):
        if name in memo:
            return memo[name]
        if name in stack:
            return frozenset()
        entry = targets.get(name)
        if not isinstance(entry, dict):
            return frozenset()
        deps = set()
        for dep in entry.get("targets") or ():
            deps.add(dep)
            deps.update(closure(dep, stack + (name,)))
        res = frozenset(deps)
        memo[name] = res
        return res
    for name in targets:
        closure(name)
    return targets, memo

for pkg in pkg_order:
    tgts = by_pkg[pkg]
    if len(tgts) == 1:
        print(f"{pkg}:{tgts[0]}")
        continue

    graph = load_graph(pkg)
    reduced = tgts
    if graph is not None:
        targets_meta, closures = graph
        covered = set()
        for t in tgts:
            covered.update(closures.get(t, ()))
        reduced = [t for t in tgts if t not in covered] or tgts[:1]

    if len(reduced) >= threshold:
        if graph is not None:
            targets_meta, closures = graph
            req = set(reduced)
            best = None
            best_size = None
            for name, meta in targets_meta.items():
                if not isinstance(meta, dict):
                    continue
                if meta.get("kind") not in ("library", "executable"):
                    continue
                cov = closures.get(name, frozenset()) | {name}
                if req.issubset(cov):
                    sz = len(cov)
                    if best_size is None or sz < best_size or (sz == best_size and name < best):
                        best = name
                        best_size = sz
            if best is not None:
                print(f"{pkg}:{best}")
                continue
        print(f"{pkg}:*")
    else:
        for t in reduced:
            print(f"{pkg}:{t}")
' "${TYPECHECK_PACKAGE_COLLAPSE_THRESHOLD:-4}"
}

if ! raw_targets="$(target_pairs | awk 'NF && !seen[$0]++')"; then
  echo "swift-isolation-typecheck: failed to discover changed targets" >&2
  exit 2
fi
if [ -z "$raw_targets" ]; then
  echo "the change reaches no SwiftPM source target: nothing to typecheck"
  exit 0
fi

raw_count="$(printf '%s\n' "$raw_targets" | wc -l | tr -d ' ')"
if ! targets="$(printf '%s\n' "$raw_targets" | plan_builds)"; then
  echo "swift-isolation-typecheck: failed to plan target builds" >&2
  exit 2
fi

warm_guard_ready=0
if [ -f "$root/scripts/ci/swiftpm-binary-module-guard.sh" ]; then
  # shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
  source "$root/scripts/ci/swiftpm-binary-module-guard.sh" || exit $?
  warm_guard_ready=1
fi
guarded_pkgs=" "
guard_package() {
  local pkg="$1"
  [ "$warm_guard_ready" -eq 1 ] || return 0
  case "$guarded_pkgs" in
    *" $pkg "*) return 0 ;;
  esac
  swiftpm_binary_module_guard "$pkg" "$pkg/.build" || exit $?
  guarded_pkgs="${guarded_pkgs}${pkg} "
}
record_built_ref() {
  local pkg="$1"
  [ -d "$pkg/.build" ] || return 0
  git -C "$pkg" rev-parse HEAD > "$pkg/.build/.cmux-ci-built-ref" 2>/dev/null || true
}
run_swift_build() {
  local pkg="$1" log="$2" status=0
  shift 2
  guard_package "$pkg"
  swift build --package-path "$pkg" "$@" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} </dev/null >"$log" 2>&1 || status=$?
  if [ "$status" -ne 0 ] && [ "$warm_guard_ready" -eq 1 ]; then
    if [ -d "$pkg/.build" ] && [ ! -s "$pkg/.build/.cmux-ci-built-ref" ]; then
      echo "::warning title=Unfinished warm build::$pkg: build failed on an unverified .build; retrying from clean outputs"
      swiftpm_purge_build_outputs "$pkg/.build"
      swiftpm_binary_module_guard "$pkg" "$pkg/.build" || exit $?
      status=0
      swift build --package-path "$pkg" "$@" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} </dev/null >"$log" 2>&1 || status=$?
    elif swiftpm_stale_module_failure "$log"; then
      echo "::warning title=Stale precompiled module::$pkg: build hit a stale explicit module; retrying from clean outputs"
      swiftpm_purge_build_outputs "$pkg/.build"
      swiftpm_binary_module_guard "$pkg" "$pkg/.build" || exit $?
      status=0
      swift build --package-path "$pkg" "$@" ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} </dev/null >"$log" 2>&1 || status=$?
    fi
  fi
  if [ "$status" -eq 0 ]; then
    record_built_ref "$pkg"
  fi
  return "$status"
}

fail=0
count=0
start=$SECONDS
while IFS= read -r pair; do
  count=$((count + 1))
  pkg="${pair%%:*}"
  tgt="${pair#*:}"
  [ -f "$pkg/Package.swift" ] || { echo "skip $pair: no $pkg/Package.swift"; continue; }
  t0=$SECONDS
  if [ "$tgt" = "*" ]; then
    echo "::group::swift build ($pkg)"
    log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/swift-isolation-typecheck-all-${count}.log"
    if run_swift_build "$pkg" "$log"; then
      echo "typecheck ok: $pkg (all targets) in $((SECONDS - t0)) s"
    else
      fail=1
      echo "::error title=Swift typecheck::$pkg does not compile (actor isolation, a missing await or any other Swift 6 error); fix it before the app compile has a verdict"
      grep -E 'error:' "$log" | head -20
    fi
  else
    echo "::group::swift build --target $tgt ($pkg)"
    log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/swift-isolation-typecheck-$tgt.log"
    if run_swift_build "$pkg" "$log" --target "$tgt"; then
      echo "typecheck ok: $tgt in $((SECONDS - t0)) s"
    else
      fail=1
      echo "::error title=Swift typecheck::$tgt does not compile (actor isolation, a missing await or any other Swift 6 error); fix it before the app compile has a verdict"
      grep -E 'error:' "$log" | head -20
    fi
  fi
  echo "::endgroup::"
done < <(printf '%s\n' "$targets")
echo "swift-isolation-typecheck: $count invocation(s) for $raw_count target(s), $((SECONDS - start)) s, $([ $fail -eq 0 ] && echo pass || echo FAIL)"
exit $fail
