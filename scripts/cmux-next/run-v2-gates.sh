#!/usr/bin/env bash
set -o pipefail
set -u

: "${V2_GATE_OUT:?V2_GATE_OUT must name the shared nightly measures file}"

# One list owns the nightly gate run. Cargo reuses the first test build for each
# crate while the filters below launch every gate that writes a registry row.
failed=0

run_group() {
  local name=$1
  shift
  local started=$SECONDS
  "$@"
  printf 'v2 gate group %s: %d seconds\n' "$name" "$((SECONDS - started))"
}

# A filter that fails after writing its rows: every line its run appended gets
# "gate_failed":true, and the v2 home reads those rows red with their numbers.
# A filter that fails having written none is named here: the home can only say
# its rows "did not report a measure", and this line says which command it was.
run() {
  # A group's build step runs its runner with a filter no test matches: the build alone.
  if [[ -n $build_only ]]; then
    "$@"
    return
  fi
  local before=0 after=0
  [[ -f $V2_GATE_OUT ]] && before=$(wc -l <"$V2_GATE_OUT")
  if ! "$@"; then
    failed=1
    [[ -f $V2_GATE_OUT ]] && after=$(wc -l <"$V2_GATE_OUT")
    if ((after == before)); then
      printf 'v2 gates: failed before writing a measure: %s\n' "$*" >&2
    fi
    mark_failed "$before"
  fi
}

mark_failed() {
  local marked
  [[ -f $V2_GATE_OUT ]] && marked=$(mktemp) || return 0
  sed "$(($1 + 1)),\$ s/}[[:space:]]*\$/,\"gate_failed\":true}/" "$V2_GATE_OUT" >"$marked" \
    && cat "$marked" >"$V2_GATE_OUT"
  rm -f "$marked"
}

run_book() {
  run cargo test --release -p acpmux-book --lib "$1" -- --ignored --nocapture --test-threads=1
}

run_client() {
  run cargo test --release -p acpmux-client --lib "$1" -- --ignored --nocapture --test-threads=1
}

run_core() {
  run cargo test --release -p acpmux-core --lib "$1" -- --ignored --nocapture --test-threads=1
}

run_acpmux_lib() {
  run cargo test --profile gate -p acpmux --lib "$1" -- --ignored --nocapture --test-threads=1
}

run_tui_core_lib() {
  run cargo test --profile gate -p cmux-tui-core --lib "$1" -- --ignored --nocapture --test-threads=1
}

run_acpmux_test() {
  run cargo test --profile gate -p acpmux --test v2_connection "$1" -- --ignored --nocapture --test-threads=1
}

# The gate lines are in v2-gates.d, one file per row of the design doc's PR table:
# `pr03d.gates` holds the lines whose tests write `v2.pr03d.*` rows, so a PR that adds
# a gate edits only its own row's file. A line is `GROUP FILTER` (a `#` starts a
# comment): GROUP is a word of gate_runner below, FILTER the names of the gate tests the
# group's runner starts. Inside a group the lines run in file name order, then in
# line order. An unknown group or a line of another shape fails the script by name.
# The script keeps to bash 3.2, a Mac's stock bash: no associative arrays.
gates_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/v2-gates.d"
# Groups run in this order. tui-core-lib goes last: from a cold target its build alone took 31 to
# 35 minutes on a 4-CPU pool runner (runs 45275598234, 45363239143) for one row (7c), so when the
# step's limit cuts the run it costs that row, not acpmux-v2-connection's five 4.x rows (Nov 24,
# goal v2-gate-home-reports). acpmux-v2-connection follows acpmux-lib on the same gate profile.
gate_groups="book client core acpmux-lib acpmux-v2-connection tui-core-lib"

# Each group word and the runner it starts. A group's timing line is named by its word.
gate_runner() {
  case $1 in
    book) echo run_book ;;
    client) echo run_client ;;
    core) echo run_core ;;
    acpmux-lib) echo run_acpmux_lib ;;
    tui-core-lib) echo run_tui_core_lib ;;
    acpmux-v2-connection) echo run_acpmux_test ;;
    *) return 1 ;;
  esac
}

gate_lines=()
read_gates() {
  local LC_ALL=C file line number group filter rest
  for file in "$gates_dir"/*.gates; do
    [[ -e $file ]] || continue
    number=0
    while IFS= read -r line || [[ -n $line ]]; do
      number=$((number + 1))
      read -r group filter rest < <(printf '%s\n' "${line%%#*}")
      [[ -n $group ]] || continue
      if [[ -z $filter || -n $rest || ! $filter =~ ^[A-Za-z0-9_]+$ ]]; then
        printf '%s:%d: a gate line is GROUP FILTER: %s\n' "$file" "$number" "$line" >&2
        return 1
      fi
      if ! gate_runner "$group" >/dev/null; then
        printf '%s:%d: %s is not a gate group\n' "$file" "$number" "$group" >&2
        return 1
      fi
      gate_lines+=("$group $filter")
    done <"$file"
  done
}
read_gates || exit 2

# A group builds its test target once, then each of its filters runs against that build.
# A group that does not build runs none of its gates and says so in one line: before, each
# filter rebuilt it and failed again, so one acpmux compile error spent the nightly's whole
# gate budget (run 45413199195, 75 minutes) and the v2 home step never wrote its rows.
build_only=
run_gates() {
  local runner line filters="" built=0
  runner=$(gate_runner "$1")
  for line in ${gate_lines[@]+"${gate_lines[@]}"}; do
    if [[ ${line%% *} == "$1" ]]; then filters="$filters ${line#* }"; fi
  done
  [[ -n $filters ]] || return 0
  build_only=1
  "$runner" v2_gates_build_only_no_test_matches && built=1
  build_only=
  if ((!built)); then
    failed=1
    printf 'v2 gates: group %s does not build; its gates did not run:%s\n' "$1" "$filters" >&2
    return
  fi
  for line in $filters; do "$runner" "$line"; done
}

# cmux-tui-core links libghostty-vt (ghostty-vt-sys): its build needs the ghostty-next
# submodule's source and zig, which neither the nightly's Rust setup nor a plain `cmux-ci test`
# checkout holds (`cmux-ci test --setup rust` does). Under CI the group gets both itself, the way
# fast-checks.yml's "Initialize Rust native dependencies" step does (decision 282); off CI, or where
# an input cannot be had, the group fails with a line naming it, never a build panic. Run from cmux-tui/.
tui_core_native_ready() {
  local root
  root=$(git rev-parse --show-toplevel) || return 1
  if [[ -z "${CMUX_GHOSTTY_SRC:-}" && ! -f "$root/ghostty-next/build.zig" ]]; then
    if [[ -z "${CI:-}" ]]; then
      echo "v2 gates: the ghostty-next submodule is empty; cmux-tui-core's gates need it (cmux-ci test --setup rust)" >&2
      return 1
    fi
    echo "v2 gates: the ghostty-next submodule is empty; initializing it for cmux-tui-core"
    (cd "$root" && bash scripts/ci/init-submodule.sh ghostty-next) || {
      echo "v2 gates: cannot initialize ghostty-next; cmux-tui-core's gates need it (cmux-ci test --setup rust)" >&2
      return 1
    }
  fi
  if ! command -v zig >/dev/null 2>&1 && [[ -z "${CMUX_ZIG:-}" ]]; then
    if [[ -z "${CI:-}" ]]; then
      echo "v2 gates: no zig on PATH; cmux-tui-core's gates need it (cmux-ci test --setup rust)" >&2
      return 1
    fi
    echo "v2 gates: no zig on PATH; installing the pinned zig for cmux-tui-core"
    # The installer exports CMUX_ZIG only to a GitHub job's later steps; this shell reads it back.
    local zig_env
    zig_env=$(mktemp)
    # ghostty-next names the Zig cmux-tui needs; the installer reads the classic tree's otherwise.
    (cd "$root" && GHOSTTY_ZIG_SOURCE=ghostty-next GITHUB_ENV="$zig_env" \
      GITHUB_PATH="$zig_env.path" ./scripts/install-zig-ci.sh > "$zig_env.log" 2>&1) || {
      tail -n 5 "$zig_env.log" >&2
      rm -f "$zig_env" "$zig_env.path" "$zig_env.log"
      echo "v2 gates: cannot install zig; cmux-tui-core's gates need it (cmux-ci test --setup rust)" >&2
      return 1
    }
    local zig_dir
    zig_dir=$(head -n 1 "$zig_env.path" 2>/dev/null || true)
    if [[ -n "$zig_dir" ]]; then
      export PATH="$zig_dir:$PATH"
    fi
    local cmux_zig
    cmux_zig=$(sed -n 's/^CMUX_ZIG=//p' "$zig_env" | tail -n 1)
    if [[ -n "$cmux_zig" ]]; then
      export CMUX_ZIG="$cmux_zig"
    fi
    rm -f "$zig_env" "$zig_env.path" "$zig_env.log"
  fi
  # bindgen loads libclang; fast-checks installs it with apt (sudo), which this script never does.
  if [[ -z "${LIBCLANG_PATH:-}" ]] && ! ldconfig -p 2>/dev/null | grep -q 'libclang'; then
    echo "v2 gates: no libclang for ghostty-vt-sys's bindgen; cmux-tui-core's gates need it (cmux-ci test --setup rust)" >&2
    return 1
  fi
}

# acpmux-lib builds one test shard at a time (crates/acpmux/build.rs `test_shards`). The lib test
# rustc with every shard's test modules peaks past 19 GiB, and a 16 GiB runner killed it with
# signal 9 before any gate ran, so its 27 marked gates reported no measure and the nightly went red
# (run 46511824193, Nov 30). scripts/ci/acpmux-test-shards.py places each filter; a shard with a gate
# builds with ACPMUX_TEST_SHARD set to it, then runs its filters. A filter that names no test is
# said by name and runs nothing. A caller's ACPMUX_TEST_SHARD wins: one build, every filter.
acpmux_lib_gates() {
  if [[ -n ${ACPMUX_TEST_SHARD:-} ]]; then
    run_gates acpmux-lib
    return
  fi
  local line filters="" placed shard filter shards
  for line in ${gate_lines[@]+"${gate_lines[@]}"}; do
    if [[ ${line%% *} == acpmux-lib ]]; then filters="$filters ${line#* }"; fi
  done
  [[ -n $filters ]] || return 0
  # shellcheck disable=SC2086 # the filters are words of [A-Za-z0-9_]
  if ! placed=$(python3 -I "$gates_dir/../../ci/acpmux-test-shards.py" --each $filters); then
    echo "v2 gates: acpmux-test-shards.py could not place the acpmux-lib gates; building every shard" >&2
    run_gates acpmux-lib
    return
  fi
  local saved=("${gate_lines[@]}") kept=()
  for shard in hub server cli rest; do
    kept=()
    while IFS=$'\t' read -r filter shards; do
      [[ ,$shards, == *",$shard,"* ]] && kept+=("acpmux-lib $filter")
    done < <(printf '%s\n' "$placed")
    ((${#kept[@]})) || continue
    gate_lines=("${kept[@]}")
    echo "v2 gates: acpmux-lib shard $shard:$(printf ' %s' "${kept[@]#acpmux-lib }")"
    export ACPMUX_TEST_SHARD=$shard
    run_gates acpmux-lib
    unset ACPMUX_TEST_SHARD
  done
  gate_lines=("${saved[@]}")
  while IFS=$'\t' read -r filter shards; do
    [[ $shards == none ]] && printf 'v2 gates: acpmux-lib filter %s names no test; it did not run\n' "$filter" >&2
  done < <(printf '%s\n' "$placed")
  return 0
}

# A group's gates; tui-core-lib first gets or checks its native build inputs, once per run.
group_gates() {
  if [[ $1 == tui-core-lib ]] && ! tui_core_native_ready; then
    failed=1
    return
  fi
  if [[ $1 == acpmux-lib ]]; then
    acpmux_lib_gates
    return
  fi
  run_gates "$1"
}

# book, client and core run the release test build; acpmux-lib, tui-core-lib (row 7c's
# list callers, against an agent service in the test's process) and acpmux-v2-connection
# (one v2_connection test binary) use the gate profile, which avoids it.
for group in $gate_groups; do
  run_group "$group" group_gates "$group"
done

exit "$failed"
