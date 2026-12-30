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
# usage: swift-isolation-typecheck.sh [BASE]   (BASE defaults to PR merge base or HEAD^1)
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
base_reason="explicit"
resolve_base() {
  local head_sha p_line p1="" p2="" extra="" subj="" ref ref_sha mb best="" best_dist="" dist
  local gh_merge_re='^Merge ([0-9a-f]{40}) into ([0-9a-f]{40})$'
  head_sha="$(git rev-parse -q --verify HEAD 2>/dev/null || true)"
  [ -n "$head_sha" ] || return 0

  # GitHub's synthetic PR merge commit ("Merge <head> into <base>") has HEAD^1 = exact base tip
  # and HEAD^2 = PR head. Use HEAD^1 directly so a stale origin/feat-cmux-next ref in a reused
  # warm checkout slot never inflates a small PR diff into days of unrelated merged commits.
  p_line="$(git rev-list --parents -n 1 HEAD 2>/dev/null || true)"
  set -f
  # shellcheck disable=SC2086
  set -- $p_line
  set +f
  p1="${2:-}"
  p2="${3:-}"
  extra="${4:-}"
  if [ -n "$p1" ] && [ -n "$p2" ] && [ -z "$extra" ]; then
    subj="$(git log -1 --format=%s HEAD 2>/dev/null || true)"
    if [[ "$subj" =~ $gh_merge_re ]] && [ "${BASH_REMATCH[1]}" = "$p2" ] && [ "${BASH_REMATCH[2]}" = "$p1" ]; then
      base="$p1"
      base_reason="github-pr-merge-parent1"
      return 0
    fi
  fi

  # Non-synthetic commit: pick the descendant-most (closest to HEAD) merge-base across local
  # and remote base branch refs so a stale remote-tracking ref never overrides a fresher ref.
  for ref in origin/feat-cmux-next feat-cmux-next refs/remotes/origin/feat-cmux-next refs/heads/feat-cmux-next; do
    ref_sha="$(git rev-parse -q --verify "${ref}^{commit}" 2>/dev/null || true)"
    [ -n "$ref_sha" ] || continue
    mb="$(git merge-base HEAD "$ref_sha" 2>/dev/null || true)"
    [ -n "$mb" ] && [ "$mb" != "$head_sha" ] || continue
    if [ -z "$best" ]; then
      best="$mb"
      best_dist="$(git rev-list --count "$mb..HEAD" 2>/dev/null || echo 999999)"
      base_reason="merge-base:$ref"
    elif [ "$mb" != "$best" ]; then
      if git merge-base --is-ancestor "$best" "$mb" 2>/dev/null; then
        best="$mb"
        best_dist="$(git rev-list --count "$mb..HEAD" 2>/dev/null || echo 999999)"
        base_reason="merge-base:$ref"
      elif ! git merge-base --is-ancestor "$mb" "$best" 2>/dev/null; then
        dist="$(git rev-list --count "$mb..HEAD" 2>/dev/null || echo 999999)"
        if [ "$dist" -lt "$best_dist" ]; then
          best="$mb"
          best_dist="$dist"
          base_reason="merge-base:$ref"
        fi
      fi
    fi
  done

  if [ -n "$best" ]; then
    base="$best"
    return 0
  fi

  if [ -n "$p1" ]; then
    base="$p1"
    base_reason="HEAD^1"
  fi
}

if [ -z "$base" ] && [ -z "${TYPECHECK_TARGETS:-}" ]; then
  resolve_base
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
#    `swift build` invocation ONLY when a non-test covering target (or package build) does not massively
#    bloat the transitive build closure compared to the changed targets' union closure.
plan_builds() {
  if [ -n "${TYPECHECK_TARGETS:-}" ]; then
    cat
    return
  fi
  python3 -c '
import json, os, sys

NONTEST_KINDS = ("regular", "library", "executable")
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
            union_cov = set()
            for t in reduced:
                union_cov.add(t)
                union_cov.update(closures.get(t, ()))
            max_umbrella = len(union_cov) + max(8, len(union_cov) // 4)
            best = None
            best_size = None
            for name, meta in targets_meta.items():
                if not isinstance(meta, dict):
                    continue
                if meta.get("kind") not in NONTEST_KINDS:
                    continue
                cov = closures.get(name, frozenset()) | {name}
                if req.issubset(cov):
                    sz = len(cov)
                    if best_size is None or sz < best_size or (sz == best_size and name < best):
                        best = name
                        best_size = sz
            if best is not None and best_size <= max_umbrella:
                print(f"{pkg}:{best}")
                continue
            nontest_total = sum(
                1 for meta in targets_meta.values()
                if isinstance(meta, dict) and meta.get("kind") in NONTEST_KINDS
            )
            max_pkg = len(union_cov) + max(16, len(union_cov) // 2)
            if nontest_total <= max_pkg:
                print(f"{pkg}:*")
                continue
            for t in reduced:
                print(f"{pkg}:{t}")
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
if [ -n "$base" ] && [ -z "${TYPECHECK_TARGETS:-}" ]; then
  echo "swift-isolation-typecheck: base ${base:0:12} ($base_reason)"
fi

raw_count="$(printf '%s\n' "$raw_targets" | wc -l | tr -d ' ')"
if ! targets="$(printf '%s\n' "$raw_targets" | plan_builds)"; then
  echo "swift-isolation-typecheck: failed to plan target builds" >&2
  exit 2
fi

# Align DEVELOPER_DIR and SDKROOT with package-test-lane.sh / warm-swiftpm.sh so shared warm
# .build slots do not invalidate Swift Build's module caches between suite and typecheck steps.
select_xcode_env() {
  [ "$(uname -s)" = Darwin ] || return 0
  [ "${CMUX_SWIFT_TYPECHECK_SKIP_XCODE_SELECT:-0}" != 1 ] || return 0
  [ -f "$root/scripts/select-ci-xcode.sh" ] || return 0
  if [ -z "${DEVELOPER_DIR:-}" ]; then
    local xcode_env status
    xcode_env="$(mktemp)" || return $?
    if GITHUB_ENV="$xcode_env" CMUX_CI_SKIP_XCODE_SELECT=1 \
        bash "$root/scripts/select-ci-xcode.sh"; then
      DEVELOPER_DIR="$(sed -n 's/^DEVELOPER_DIR=//p' "$xcode_env" | tail -n 1)"
      rm -f "$xcode_env"
      [ -n "$DEVELOPER_DIR" ] || return 2
      export DEVELOPER_DIR
    else
      status=$?
      rm -f "$xcode_env"
      return "$status"
    fi
  fi
  local sdk
  sdk="$(env -u SDKROOT DEVELOPER_DIR="$DEVELOPER_DIR" xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  if [ -n "$sdk" ] && [ -d "$sdk" ]; then
    SDKROOT="$sdk"
    export SDKROOT
  fi
  echo "swift-isolation-typecheck: Xcode=${DEVELOPER_DIR:-unset} SDK=${SDKROOT:-unset}"
}
select_xcode_env || exit $?

warm_guard_ready=0
if [ -f "$root/scripts/ci/swiftpm-binary-module-guard.sh" ]; then
  # shellcheck source=scripts/ci/swiftpm-binary-module-guard.sh
  source "$root/scripts/ci/swiftpm-binary-module-guard.sh" || exit $?
  warm_guard_ready=1
  if [ -z "${CMUX_SWIFTPM__SWIFT_VERSION_B64:-}" ] && declare -F swiftpm_capture_swift_version_b64 >/dev/null 2>&1; then
    CMUX_SWIFTPM__SWIFT_VERSION_B64="$(swiftpm_capture_swift_version_b64)"
    [ -z "$CMUX_SWIFTPM__SWIFT_VERSION_B64" ] || export CMUX_SWIFTPM__SWIFT_VERSION_B64
  fi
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
has_prior_unverified_build() {
  local scratch="$1" entry
  [ -d "$scratch" ] || return 1
  if declare -F swiftpm_unverified_build >/dev/null 2>&1 && swiftpm_unverified_build "$scratch"; then
    return 0
  fi
  if [ ! -s "$scratch/.cmux-ci-built-ref" ]; then
    for entry in "$scratch"/out "$scratch"/*-apple-* "$scratch"/debug "$scratch"/release; do
      [ ! -e "$entry" ] || return 0
    done
  fi
  return 1
}
record_built_ref() {
  local pkg="$1"
  [ -d "$pkg/.build" ] || return 0
  git -C "$pkg" rev-parse HEAD > "$pkg/.build/.cmux-ci-built-ref" 2>/dev/null || true
  rm -f "$pkg/.build/.cmux-ci-unverified" 2>/dev/null || true
}
invoke_swift_build() {
  local pkg="$1" log="$2"
  shift 2
  local extra_args=()
  if [ "$warm_guard_ready" -eq 1 ] && { [ -f "$pkg/.build/workspace-state.json" ] || [ -f "$pkg/Package.resolved" ]; }; then
    extra_args+=(--skip-update)
  fi
  swift build --package-path "$pkg" "$@" ${extra_args[@]+"${extra_args[@]}"} ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} </dev/null >"$log" 2>&1
}
run_swift_build() {
  local pkg="$1" log="$2" status=0 prior_unverified=0
  shift 2
  guard_package "$pkg"
  if [ "$warm_guard_ready" -eq 1 ] && has_prior_unverified_build "$pkg/.build"; then
    prior_unverified=1
  fi
  invoke_swift_build "$pkg" "$log" "$@" || status=$?
  if [ "$status" -ne 0 ] && [ "$warm_guard_ready" -eq 1 ]; then
    if [ "$prior_unverified" -eq 1 ]; then
      if declare -F swiftpm_manifest_missing_dep_failure >/dev/null 2>&1 \
          && swiftpm_manifest_missing_dep_failure "$log" \
          && ! swiftpm_stale_module_failure "$log"; then
        echo "::error title=Missing Package.swift dependency::$pkg: SwiftBuild reported an undeclared target dependency; skipping clean rebuild because purging .build cannot fix Package.swift"
      else
        echo "::warning title=Unfinished warm build::$pkg: build failed on an unverified .build; retrying from clean outputs"
        swiftpm_purge_build_outputs "$pkg/.build"
        swiftpm_binary_module_guard "$pkg" "$pkg/.build" || exit $?
        status=0
        invoke_swift_build "$pkg" "$log" "$@" || status=$?
      fi
    elif swiftpm_stale_module_failure "$log"; then
      echo "::warning title=Stale precompiled module::$pkg: build hit a stale explicit module; retrying from clean outputs"
      swiftpm_purge_build_outputs "$pkg/.build"
      swiftpm_binary_module_guard "$pkg" "$pkg/.build" || exit $?
      status=0
      invoke_swift_build "$pkg" "$log" "$@" || status=$?
    fi
  fi
  if [ "$status" -eq 0 ]; then
    record_built_ref "$pkg"
  fi
  return "$status"
}

find_warm_umbrella() {
  local pkg="$1"
  shift
  [ -z "${TYPECHECK_TARGETS:-}" ] || return 1
  [ -f "$pkg/ci-target-graph.json" ] || return 1
  [ -s "$pkg/.build/.cmux-ci-built-ref" ] || return 1
  ! has_prior_unverified_build "$pkg/.build" || return 1
  python3 -c '
import glob, json, os, subprocess, sys

NONTEST_KINDS = ("regular", "library", "executable")
pkg = sys.argv[1]
req = set(sys.argv[2:])
if len(req) < 2:
    sys.exit(1)
try:
    data = json.load(open(os.path.join(pkg, "ci-target-graph.json")))
except Exception:
    sys.exit(1)
targets_meta = data.get("targets")
if not isinstance(targets_meta, dict):
    sys.exit(1)

memo = {}
def closure(name, stack=()):
    if name in memo:
        return memo[name]
    if name in stack:
        return frozenset()
    entry = targets_meta.get(name)
    if not isinstance(entry, dict):
        return frozenset()
    deps = set()
    for dep in entry.get("targets") or ():
        deps.add(dep)
        deps.update(closure(dep, stack + (name,)))
    res = frozenset(deps)
    memo[name] = res
    return res

def has_warm_module(target_name):
    build_dir = os.path.join(pkg, ".build")
    patterns = (
        os.path.join(build_dir, "out", "Products", "Debug", f"{target_name}.swiftmodule"),
        os.path.join(build_dir, "out", "Products", "Debug", "Modules", f"{target_name}.swiftmodule"),
        os.path.join(build_dir, "*-apple-*", "debug", "Modules", f"{target_name}.swiftmodule"),
        os.path.join(build_dir, "*-apple-*", "debug", f"{target_name}.swiftmodule"),
        os.path.join(build_dir, "debug", "Modules", f"{target_name}.swiftmodule"),
        os.path.join(build_dir, "debug", f"{target_name}.swiftmodule"),
    )
    for pat in patterns:
        if glob.glob(pat):
            return True
    return False

union_cov = set()
for t in req:
    union_cov.add(t)
    union_cov.update(closure(t))

try:
    max_extra_dirty = int(os.environ.get("TYPECHECK_WARM_UMBRELLA_MAX_EXTRA_DIRTY", "8"))
except ValueError:
    max_extra_dirty = 8

staleness_checked = False
manifest_changed = False
dirty_all = set()

def load_staleness():
    global staleness_checked, manifest_changed, dirty_all
    if staleness_checked:
        return
    staleness_checked = True
    try:
        built_ref = open(os.path.join(pkg, ".build", ".cmux-ci-built-ref")).read().strip().splitlines()[0].strip()
    except Exception:
        return
    if not built_ref:
        return
    verify = subprocess.run(
        ["git", "rev-parse", "-q", "--verify", f"{built_ref}^{{commit}}"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    if verify.returncode != 0:
        return
    diff = subprocess.run(
        ["git", "diff", "--name-only", built_ref, "--",
         os.path.join(pkg, "Package.swift"),
         os.path.join(pkg, "Package.resolved"),
         os.path.join(pkg, "Sources")],
        capture_output=True, text=True,
    )
    if diff.returncode != 0:
        return
    pkg_norm = pkg.rstrip("/")
    pkg_prefix = pkg_norm + "/"
    sources_prefix = pkg_prefix + "Sources/"
    direct_dirty = set()
    for raw in diff.stdout.splitlines():
        path = raw.strip()
        if not path:
            continue
        if path in (pkg_prefix + "Package.swift", pkg_prefix + "Package.resolved"):
            manifest_changed = True
            return
        if path.startswith(sources_prefix):
            rest = path[len(sources_prefix):]
            tgt = rest.split("/", 1)[0]
            if tgt in targets_meta:
                direct_dirty.add(tgt)
    if not direct_dirty:
        return
    dirty_all = set(direct_dirty)
    for name in targets_meta:
        if closure(name) & direct_dirty:
            dirty_all.add(name)

best = None
best_size = None
giant_threshold = len(union_cov) + max(8, len(union_cov) // 4)
for name, meta in targets_meta.items():
    if not isinstance(meta, dict) or meta.get("kind") not in NONTEST_KINDS:
        continue
    cov = closure(name) | {name}
    if not req.issubset(cov):
        continue
    if not has_warm_module(name):
        continue
    if len(cov) > giant_threshold:
        load_staleness()
        if manifest_changed:
            continue
        extra_dirty = len((dirty_all & cov) - union_cov)
        if extra_dirty > max_extra_dirty:
            continue
    sz = len(cov)
    if best_size is None or sz < best_size or (sz == best_size and name < best):
        best = name
        best_size = sz

if best is None:
    sys.exit(1)
print(best)
' "$pkg" "$@"
}

extract_failing_targets() {
  local pkg="$1" log="$2"
  [ -f "$pkg/ci-target-graph.json" ] && [ -s "$log" ] || return 0
  python3 -c '
import json, os, re, sys

pkg, log_path = sys.argv[1], sys.argv[2]
try:
    targets_meta = json.load(open(os.path.join(pkg, "ci-target-graph.json"))).get("targets")
except Exception:
    sys.exit(0)
if not isinstance(targets_meta, dict):
    sys.exit(0)
known = set(targets_meta.keys())
err_re = re.compile(r"(?:^|[\s/])Sources/([A-Za-z0-9_.-]+)/[^:\s]+:\d+(?::\d+)?:\s*error:")
found = set()
try:
    with open(log_path, "r", encoding="utf-8", errors="replace") as fh:
        for line in fh:
            m = err_re.search(line)
            if m and m.group(1) in known:
                found.add(m.group(1))
except OSError:
    sys.exit(0)
for name in sorted(found):
    print(name)
' "$pkg" "$log"
}

target_blocked_by() {
  local pkg="$1" tgt="$2"
  shift 2
  [ "$#" -gt 0 ] && [ -f "$pkg/ci-target-graph.json" ] || return 1
  python3 -c '
import json, os, sys

pkg, tgt = sys.argv[1], sys.argv[2]
failed = set(sys.argv[3:])
try:
    targets_meta = json.load(open(os.path.join(pkg, "ci-target-graph.json"))).get("targets")
except Exception:
    sys.exit(1)
if not isinstance(targets_meta, dict):
    sys.exit(1)
memo = {}
def closure(name, stack=()):
    if name in memo:
        return memo[name]
    if name in stack:
        return frozenset()
    entry = targets_meta.get(name)
    if not isinstance(entry, dict):
        return frozenset()
    deps = set()
    for dep in entry.get("targets") or ():
        deps.add(dep)
        deps.update(closure(dep, stack + (name,)))
    res = frozenset(deps)
    memo[name] = res
    return res

cov = closure(tgt) | {tgt}
for f in sys.argv[3:]:
    if f in cov:
        print(f)
        sys.exit(0)
sys.exit(1)
' "$pkg" "$tgt" "$@"
}

prism_cache_helper=""
if [ -f "$root/scripts/cmux-next/swift_typecheck_prism_cache.py" ]; then
  prism_cache_helper="$root/scripts/cmux-next/swift_typecheck_prism_cache.py"
elif [ -f "$script_dir/swift_typecheck_prism_cache.py" ]; then
  prism_cache_helper="$script_dir/swift_typecheck_prism_cache.py"
fi
prism_state=""
prism_hits=""
prism_hit_count=0
cleanup_prism_tmp() {
  [ -z "${prism_state:-}" ] || rm -f "$prism_state"
  [ -z "${prism_hits:-}" ] || rm -f "$prism_hits"
}
trap cleanup_prism_tmp EXIT

prism_record_pairs() {
  [ -n "$prism_cache_helper" ] && [ -n "$prism_state" ] && [ -s "$prism_state" ] || return 0
  [ "$#" -gt 0 ] || return 0
  python3 -I "$prism_cache_helper" record --state "$prism_state" -- "$@" >/dev/null 2>&1 || true
}

last_failed_log=""
run_single_target() {
  local pkg="$1" tgt="$2" t0 log
  last_failed_log=""
  count=$((count + 1))
  t0=$SECONDS
  if [ "$tgt" = "*" ]; then
    echo "::group::swift build ($pkg)"
    log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/swift-isolation-typecheck-all-${count}.log"
    if run_swift_build "$pkg" "$log"; then
      echo "typecheck ok: $pkg (all targets) in $((SECONDS - t0)) s"
      prism_record_pairs "${pkg}:${tgt}"
    else
      fail=1
      last_failed_log="$log"
      echo "::error title=Swift typecheck::$pkg does not compile (actor isolation, a missing await or any other Swift 6 error); fix it before the app compile has a verdict"
      grep -E 'error:' "$log" | head -20
    fi
  else
    echo "::group::swift build --target $tgt ($pkg)"
    log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/swift-isolation-typecheck-$tgt.log"
    if run_swift_build "$pkg" "$log" --target "$tgt"; then
      echo "typecheck ok: $tgt in $((SECONDS - t0)) s"
      prism_record_pairs "${pkg}:${tgt}"
    else
      fail=1
      last_failed_log="$log"
      echo "::error title=Swift typecheck::$tgt does not compile (actor isolation, a missing await or any other Swift 6 error); fix it before the app compile has a verdict"
      grep -E 'error:' "$log" | head -20
    fi
  fi
  echo "::endgroup::"
}

run_package_targets() {
  local pkg="$1"
  shift
  local pkg_targets=("$@")
  local t warm_min="${TYPECHECK_WARM_COLLAPSE_MIN_TARGETS:-2}" umbrella="" t0 log has_wildcard=0
  local pkg_failed_targets=() ft blocker pair bt bb found_any
  if [ ! -f "$pkg/Package.swift" ]; then
    for t in "${pkg_targets[@]}"; do
      count=$((count + 1))
      echo "skip ${pkg}:${t}: no $pkg/Package.swift"
    done
    return 0
  fi
  for t in "${pkg_targets[@]}"; do
    [ "$t" = "*" ] && has_wildcard=1
  done
  if [ "$has_wildcard" -eq 0 ]       && [[ "$warm_min" =~ ^[1-9][0-9]*$ ]]       && [ "${#pkg_targets[@]}" -ge "$warm_min" ]; then
    guard_package "$pkg"
    if umbrella="$(find_warm_umbrella "$pkg" "${pkg_targets[@]}" 2>/dev/null)" && [ -n "$umbrella" ]; then
      echo "swift-isolation-typecheck: warm .build has $umbrella for $pkg: collapsing ${#pkg_targets[@]} targets into one swift build --target $umbrella"
      count=$((count + 1))
      t0=$SECONDS
      echo "::group::swift build --target $umbrella ($pkg)"
      log="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/swift-isolation-typecheck-warm-${umbrella}.log"
      if run_swift_build "$pkg" "$log" --target "$umbrella"; then
        echo "typecheck ok: $umbrella (warm collapse of ${#pkg_targets[@]} targets) in $((SECONDS - t0)) s"
        local rec_pairs=()
        for t in "${pkg_targets[@]}"; do
          rec_pairs+=("${pkg}:${t}")
        done
        prism_record_pairs "${rec_pairs[@]}"
        echo "::endgroup::"
        return 0
      fi
      local umbrella_failed=() remaining_targets=() blocked_targets=()
      while IFS= read -r ft; do
        [ -n "$ft" ] && umbrella_failed+=("$ft")
      done < <(extract_failing_targets "$pkg" "$log")
      if [ "${#umbrella_failed[@]}" -gt 0 ]; then
        for t in "${pkg_targets[@]}"; do
          if blocker="$(target_blocked_by "$pkg" "$t" "${umbrella_failed[@]}" 2>/dev/null)" && [ -n "$blocker" ]; then
            blocked_targets+=("${t}:${blocker}")
          else
            remaining_targets+=("$t")
          fi
        done
      fi
      if [ "${#blocked_targets[@]}" -gt 0 ]; then
        fail=1
        for ft in "${umbrella_failed[@]}"; do
          pkg_failed_targets+=("$ft")
        done
        echo "::error title=Swift typecheck::$umbrella failed in required target(s) (${umbrella_failed[*]}); fix it before the app compile has a verdict"
        grep -E 'error:' "$log" | head -20
        for pair in "${blocked_targets[@]}"; do
          bt="${pair%%:*}"
          bb="${pair#*:}"
          if [ "$bt" = "$bb" ]; then
            echo "typecheck failed: $bt (failed to compile in $umbrella)"
          else
            echo "typecheck skipped: $bt (dependency $bb already failed to compile in $umbrella)"
          fi
        done
        if [ "${#remaining_targets[@]}" -eq 0 ]; then
          echo "::endgroup::"
          return 0
        fi
        echo "::warning title=Warm umbrella fallback::$pkg: single-pass --target $umbrella failed; falling back to ${#remaining_targets[@]} unblocked target(s)"
        echo "::endgroup::"
        pkg_targets=("${remaining_targets[@]}")
      else
        echo "::warning title=Warm umbrella fallback::$pkg: single-pass --target $umbrella failed; falling back to ${#pkg_targets[@]} targeted build(s)"
        echo "::endgroup::"
      fi
    fi
  fi
  for t in "${pkg_targets[@]}"; do
    if [ "$t" != "*" ] && [ "${#pkg_failed_targets[@]}" -gt 0 ]; then
      if blocker="$(target_blocked_by "$pkg" "$t" "${pkg_failed_targets[@]}" 2>/dev/null)" && [ -n "$blocker" ]; then
        echo "typecheck skipped: $t (dependency $blocker already failed to compile)"
        continue
      fi
    fi
    run_single_target "$pkg" "$t"
    if [ -n "$last_failed_log" ] && [ "$t" != "*" ]; then
      found_any=0
      while IFS= read -r ft; do
        if [ -n "$ft" ]; then
          pkg_failed_targets+=("$ft")
          found_any=1
        fi
      done < <(extract_failing_targets "$pkg" "$last_failed_log")
      if [ "$found_any" -eq 0 ]; then
        pkg_failed_targets+=("$t")
      fi
    fi
  done
}

fail=0
count=0
start=$SECONDS
if [ -n "$prism_cache_helper" ]; then
  prism_state="$(mktemp -t swift-typecheck-prism-state.XXXXXX)"
  prism_hits="$(mktemp -t swift-typecheck-prism-hits.XXXXXX)"
  prism_all_pairs=()
  while IFS= read -r pair; do
    [ -n "$pair" ] || continue
    prism_all_pairs+=("$pair")
  done < <(printf '%s\n' "$targets")
  if [ "${#prism_all_pairs[@]}" -gt 0 ]; then
    prism_flags_json="$(python3 -c 'import json, sys; print(json.dumps(sys.argv[1:]))' ${swift_test_debug_info_args[@]+"${swift_test_debug_info_args[@]}"} 2>/dev/null || echo '[]')"
    python3 -I "$prism_cache_helper" check       --repo "$root" --state "$prism_state" --hits-out "$prism_hits"       --flags-json "$prism_flags_json" -- "${prism_all_pairs[@]}" >/dev/null 2>&1 || : > "$prism_hits"
    if [ -s "$prism_hits" ]; then
      prism_remaining=""
      for pair in "${prism_all_pairs[@]}"; do
        if grep -qxF -- "$pair" "$prism_hits"; then
          prism_hit_count=$((prism_hit_count + 1))
          echo "typecheck ok: ${pair#*:} (cached via prismd)"
        else
          prism_remaining="${prism_remaining}${pair}"$'\n'
        fi
      done
      if [ -z "$prism_remaining" ] && [ "$prism_hit_count" -gt 0 ]; then
        echo "swift-isolation-typecheck: 0 invocation(s) for $raw_count target(s) ($prism_hit_count cached via prismd), $((SECONDS - start)) s, pass"
        exit 0
      fi
      targets="${prism_remaining%$'\n'}"
    fi
  fi
fi
cur_pkg=""
cur_targets=()
while IFS= read -r pair; do
  [ -n "$pair" ] || continue
  pkg="${pair%%:*}"
  tgt="${pair#*:}"
  if [ -n "$cur_pkg" ] && [ "$pkg" != "$cur_pkg" ]; then
    run_package_targets "$cur_pkg" "${cur_targets[@]}"
    cur_targets=()
  fi
  cur_pkg="$pkg"
  cur_targets+=("$tgt")
done < <(printf '%s\n' "$targets")
if [ -n "$cur_pkg" ] && [ "${#cur_targets[@]}" -gt 0 ]; then
  run_package_targets "$cur_pkg" "${cur_targets[@]}"
fi
if [ "$prism_hit_count" -gt 0 ]; then
  echo "swift-isolation-typecheck: $count invocation(s) for $raw_count target(s) ($prism_hit_count cached via prismd), $((SECONDS - start)) s, $([ $fail -eq 0 ] && echo pass || echo FAIL)"
else
  echo "swift-isolation-typecheck: $count invocation(s) for $raw_count target(s), $((SECONDS - start)) s, $([ $fail -eq 0 ] && echo pass || echo FAIL)"
fi
exit $fail
