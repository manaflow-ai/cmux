#!/usr/bin/env bash
# fast-tier.py: the cmux NEXT PR fast tier runs every registered entry, gates
# on a failure, calls a fail-then-pass FLAKY (a failure, never a silent retry),
# reports a quarantined entry without gating on it, stops an entry at its time
# cap, refuses an entry with no owner, and in --repeat (admission) mode fails
# an entry whose result changes between runs. --dry-run prints one build per
# Swift package and one test command per entry.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/../../.." && pwd)"
RUNNER="$ROOT_DIR/scripts/cmux-next/fast-tier.py"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/cmux-fast-tier.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/root/bin"
cat > "$tmp/root/bin/pass.sh" <<'EOF'
exit 0
EOF
cat > "$tmp/root/bin/fail.sh" <<'EOF'
echo "MATRIX split.close.zoom: pane count 3, expected 2"
exit 1
EOF
# Fails on its first run, passes after: the state file counts runs.
cat > "$tmp/root/bin/flaky.sh" <<'EOF'
n=$(cat "$1" 2>/dev/null || echo 0); echo $((n + 1)) > "$1"
[ "$n" -ge 1 ]
EOF
cat > "$tmp/root/bin/slow.sh" <<'EOF'
sleep 5
EOF
# Like swift test: a child (xctest) that outlives its parent and keeps the
# output pipe open. cmux19, run 39360407187: three entries timed out twice
# each (the run and the classify run) and left six xctest processes behind.
cat > "$tmp/root/bin/hang-child.sh" <<'EOF'
sleep 300 &
echo $! >> "$1"
# SwiftPM starts xctest in a process group of its own: killing the entry's
# group alone misses it.
python3 -c 'import os, time; os.setpgid(0, 0); time.sleep(300)' &
echo $! >> "$1"
wait
EOF

registry() { printf '%s\n' "$1" > "$tmp/registry.json"; }
quarantine() {
  if [ "$#" -gt 0 ]; then
    printf '%s\n' "$1"
  else
    printf '%s\n' '{"entries": []}'
  fi > "$tmp/quarantine.json"
}
entry() { printf '{"name": "%s", "kind": "script", "path": "bin/%s", "args": %s, "owner": "op-test", "bead": "cx-test"}' "$1" "$2" "${3:-[]}"; }
run() {
  set +e
  out="$(python3 -I "$RUNNER" --root "$tmp/root" --registry "$tmp/registry.json" --quarantine "$tmp/quarantine.json" --max-seconds 2 "$@" 2>&1)"
  status=$?
  set -e
}
expect() {
  local what="$1" want_status="$2" pattern="$3"
  if [ "$status" -ne "$want_status" ] || ! grep -Eq -- "$pattern" < <(printf '%s\n' "$out"); then
    echo "FAIL: $what (exit $status, want $want_status, pattern $pattern)" >&2
    printf '%s\n' "$out" >&2
    exit 1
  fi
}

quarantine
registry "{\"entries\": [$(entry ok pass.sh), $(entry ok2 pass.sh)]}"
run
expect "every entry passing passes the tier" 0 "^FAST-TIER PASS ok2 "

registry "{\"entries\": [$(entry ok pass.sh), $(entry broken fail.sh)]}"
run
expect "a failing entry fails the tier" 1 "^FAST-TIER FAIL broken .*owner=op-test bead=cx-test"
expect "a failure keeps the entry's own failure line" 1 "MATRIX split.close.zoom"

rm -f "$tmp/state"
registry "{\"entries\": [$(entry wobbly flaky.sh "[\"$tmp/state\"]")]}"
run
expect "a fail-then-pass entry is FLAKY and fails the tier" 1 "^FAST-TIER FLAKY wobbly .*quarantine"

quarantine '{"entries": [{"name": "broken", "owner": "op-test", "bead": "cx-test", "since": "2026-10-13"}]}'
registry "{\"entries\": [$(entry ok pass.sh), $(entry broken fail.sh)]}"
run
expect "a quarantined failure is reported but does not gate" 0 "^FAST-TIER QUARANTINED-FAIL broken "
quarantine

registry "{\"entries\": [$(entry stuck slow.sh)]}"
run
expect "an entry over its time cap fails" 1 "^FAST-TIER FAIL stuck .*timed out after 2s"

registry "{\"entries\": [$(entry hung hang-child.sh "[\"$tmp/hung.pids\"]")]}"
started=$SECONDS
run
expect "an entry whose child hangs fails at its cap" 1 "^FAST-TIER FAIL hung .*timed out after 2s"
# A runner that waited on the children's pipe would take their 300 s; 120 s leaves a loaded runner room
# (41 s for the two runs on a checks job running 128 checks at once).
if [ $((SECONDS - started)) -ge 120 ]; then
  echo "FAIL: a timed-out entry waited on its child's pipe ($((SECONDS - started)) s for two 2 s runs)" >&2
  exit 1
fi
while read -r pid; do
  if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    echo "FAIL: a timed-out entry left its child $pid running" >&2
    exit 1
  fi
done < "$tmp/hung.pids"

registry '{"entries": [{"name": "orphan", "kind": "script", "path": "bin/pass.sh"}]}'
run
expect "an entry without an owner is refused" 2 "orphan.*owner"

rm -f "$tmp/state"
registry "{\"entries\": [$(entry wobbly flaky.sh "[\"$tmp/state\"]")]}"
run --repeat 3
expect "admission fails an entry whose result changes" 1 "^FAST-TIER NOT-ADMISSIBLE wobbly .*1/3 failed"

registry "{\"entries\": [$(entry ok pass.sh)]}"
run --repeat 3
expect "admission passes a stable entry" 0 "^FAST-TIER ADMISSIBLE ok .*3/3 passed"

registry '{"entries": [
  {"name": "tokens", "kind": "swift", "package": "Packages/Shared/CmuxHomeRender", "filter": "MotionTokenTests", "owner": "op-test"},
  {"name": "intents", "kind": "swift", "package": "Packages/Shared/CmuxHomeRender", "filter": "IntentMappingTests", "owner": "op-test"},
  {"name": "clock", "kind": "cargo", "path": "cmux-tui", "package": "cmux-motion", "owner": "op-test"},
  {"name": "reducer", "kind": "cargo", "path": "cmux-tui", "package": "cmux-layout-reducer", "owner": "op-test"},
  {"name": "core", "kind": "cargo", "path": "cmux-tui", "package": "cmux-tui-core", "filter": "mux::tests::matrix", "lib": true, "owner": "op-test"}]}'
run --dry-run
# fast-tier.py builds and runs every cargo entry with CARGO_FAST_PROFILE (#64972): cmux-tui-core's test library at opt-level 0.
cargo_fast="--config profile\\.dev\\.package\\.cmux-tui-core\\.opt-level=0"
expect "dry run builds a Swift package once" 0 "^BUILD swift build --build-tests --package-path Packages/Shared/CmuxHomeRender$"
if [ "$(grep -c '^BUILD swift build' < <(printf '%s\n' "$out"))" -ne 1 ]; then echo "FAIL: one build per Swift package" >&2; printf '%s\n' "$out" >&2; exit 1; fi
expect "dry run plans each Swift package's tests once, outside the cap" 0 "^BUILD swift test --skip-build --list-tests --package-path Packages/Shared/CmuxHomeRender$"
expect "dry run tests each Swift entry against the built package" 0 "^RUN tokens: swift test --skip-build --package-path Packages/Shared/CmuxHomeRender --filter MotionTokenTests$"
expect "dry run builds cargo test binaries once, outside the cap" 0 "^BUILD cargo test --locked ${cargo_fast} --no-run -p cmux-motion \\(in cmux-tui\\)$"
expect "dry run builds each cargo package alone, with the features its entry runs with" 0 "^BUILD cargo test --locked ${cargo_fast} --no-run -p cmux-layout-reducer \\(in cmux-tui\\)$"
expect "dry run tests a cargo entry" 0 "^RUN clock: cargo test --locked ${cargo_fast} -p cmux-motion \(in cmux-tui\)$"
# A lib entry builds and runs only the library's unit tests, not every integration-test binary.
expect "dry run builds a lib entry's library tests only" 0 "^BUILD cargo test --locked ${cargo_fast} --no-run -p cmux-tui-core --lib \(in cmux-tui\)$"
expect "dry run runs a lib entry against its library tests" 0 "^RUN core: cargo test --locked ${cargo_fast} -p cmux-tui-core --lib -- mux::tests::matrix \(in cmux-tui\)$"

# --kind splits one registry between the Linux cargo job and the Mac Swift job:
# each runs and builds only its kinds, and a kind with no entry is refused.
run --dry-run --kind cargo
expect "--kind cargo runs the cargo entry" 0 "^RUN clock: cargo test --locked ${cargo_fast} -p cmux-motion"
if grep -q "swift" < <(printf '%s\n' "$out"); then echo "FAIL: --kind cargo built or ran a Swift entry" >&2; printf '%s\n' "$out" >&2; exit 1; fi
run --dry-run --kind swift --kind script
expect "--kind swift runs the Swift entries" 0 "^RUN tokens: swift test"
if grep -q "cargo" < <(printf '%s\n' "$out"); then echo "FAIL: --kind swift built or ran a cargo entry" >&2; printf '%s\n' "$out" >&2; exit 1; fi
run --dry-run --kind script
expect "a --kind with no entry is a bad registry, not an empty pass" 2 "no entry of kind script"
registry "{\"entries\": [$(entry ok pass.sh), {\"name\": \"other\", \"kind\": \"cargo\", \"path\": \"crate\", \"package\": \"core\", \"owner\": \"op-test\"}]}"
run --kind script --receipt "$tmp/kind-receipt.json"
expect "--kind script leaves the cargo entry to its own job" 0 "^FAST-TIER PASS ok "
python3 -I - "$tmp/kind-receipt.json" <<'PY'
import json, sys
receipt = json.load(open(sys.argv[1]))
assert receipt["kinds"] == ["script"], receipt
assert [e["name"] for e in receipt["entries"]] == ["ok"], receipt
assert receipt["builds"] == [], receipt
PY

# The receipt names the Swift build's warm start (cache.arm), so restored seeds, an owned Mac's retained slot
# and cold runs can be compared: the owned slot's verdict comes from owned_spm_scratch.py's warm-start file.
mkdir -p "$tmp/runner-temp"
printf '%s\n' '{"schema": "cmux-warm-start/v1", "run_id": "77", "source": "spm_scratch", "state": "warm", "bytes": 5, "reason": "kept"}' \
  > "$tmp/runner-temp/glaeda-warm-start.json"
arm_of() {
  # Empty, not inherited: this test also runs inside a fast-tier job whose own cache variables are set.
  RUNNER_TEMP="$tmp/runner-temp" GITHUB_RUN_ID="$1" CMUX_FAST_SWIFT_CACHE_KEY="$2" CMUX_FAST_CACHE_MATCHED_KEY="$3" \
    CMUX_FAST_SWIFT_CACHE_HIT= CMUX_FAST_CARGO_CACHE_KEY= CMUX_FAST_CARGO_CACHE_HIT= run --kind script --receipt "$tmp/arm-receipt.json"
  python3 -I -c 'import json, sys; c = json.load(open(sys.argv[1]))["cache"]; print(c["arm"], (c.get("warm_start") or {}).get("state", "-"))' "$tmp/arm-receipt.json"
}
for want in "77||:retained warm" "77|k|k-seed:restored warm" "78|k|:cold -" "78||:unknown -"; do
  args="${want%%:*}"; IFS='|' read -r run_id key matched < <(printf '%s\n' "$args")
  got="$(arm_of "$run_id" "$key" "$matched")"
  if [ "$got" != "${want#*:}" ]; then
    echo "FAIL: receipt arm for run=$run_id key=$key matched=$matched: got '$got', want '${want#*:}'" >&2
    exit 1
  fi
done
echo "PASS: the receipt names the warm-start arm (restored, retained, cold) and ignores another run's slot verdict"

# A filter that matches no test is a failure, never a vacuous pass: a renamed
# test must not silently leave the tier. A fake cargo and swift on PATH print
# what the real ones print for an empty match.
mkdir -p "$tmp/fakebin" "$tmp/root/crate"
cat > "$tmp/fakebin/cargo" <<'EOF2'
#!/usr/bin/env bash
case " $* " in *" --no-run "*) exit 0 ;; esac
case " $* " in *" -- matches "*) echo "test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 9 filtered out; finished in 0.01s" ;;
  *) echo "test result: ok. 0 passed; 0 failed; 0 ignored; 0 measured; 11 filtered out; finished in 0.00s" ;; esac
EOF2
cat > "$tmp/fakebin/swift" <<'EOF2'
#!/usr/bin/env bash
[ "$1" = build ] && exit 0
case " $* " in *" --filter Matches "*) echo "Test run with 3 tests in 1 suite passed after 0.010 seconds." ;;
  *) echo "warning: No matching test cases were run"; echo "Test run with 0 tests in 0 suites passed after 0.001 seconds." ;; esac
EOF2
chmod +x "$tmp/fakebin/cargo" "$tmp/fakebin/swift"
registry '{"entries": [
  {"name": "core hit", "kind": "cargo", "path": "crate", "package": "core", "filter": "matches", "owner": "op-test"},
  {"name": "swift hit", "kind": "swift", "package": "Pkg", "filter": "Matches", "owner": "op-test"}]}'
PATH="$tmp/fakebin:$PATH" run
expect "entries that run tests pass" 0 "^FAST-TIER PASS swift hit "
registry '{"entries": [{"name": "core miss", "kind": "cargo", "path": "crate", "package": "core", "filter": "renamed", "owner": "op-test"}]}'
PATH="$tmp/fakebin:$PATH" run
expect "a cargo filter matching no test fails" 1 "^FAST-TIER FAIL core miss .*matched no test"
registry '{"entries": [{"name": "swift miss", "kind": "swift", "package": "Pkg", "filter": "Renamed", "owner": "op-test"}]}'
PATH="$tmp/fakebin:$PATH" run
expect "a swift filter matching no test fails" 1 "^FAST-TIER FAIL swift miss .*matched no test"

# The Swift package builds and the cargo test build share no outputs, so they
# run side by side: the build phase takes the longer of the two, not the sum.
# Each fake build marks its start, takes 3 s, and waits (up to 20 s more) to see the other's start: run one
# after the other, the first never sees the second start. A rendezvous, not a stopwatch: an elapsed-time bound
# failed on a loaded runner (8 s against 6 s) with the builds side by side.
mkdir -p "$tmp/slowbin"
rm -f "$tmp/build-cargo.started" "$tmp/build-swift.started" "$tmp/build-alone"
cat > "$tmp/slowbin/meet" <<EOF2
#!/usr/bin/env bash
: > "$tmp/build-\$1.started"
# Each build lasts at least 3 s (the receipt records its seconds) and waits for the other's start.
/bin/sleep 3
for _ in \$(seq 200); do [ -e "$tmp/build-\$2.started" ] && exit 0; /bin/sleep 0.1; done
echo "\$1" >> "$tmp/build-alone"
EOF2
cat > "$tmp/slowbin/cargo" <<'EOF2'
#!/usr/bin/env bash
case " $* " in *" --no-run "*) echo "cargo build output"; meet cargo swift; [ -z "${FAKE_CARGO_BUILD_FAILS:-}" ]; exit ;; esac
echo "test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 9 filtered out; finished in 0.01s"
EOF2
cat > "$tmp/slowbin/swift" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = build ]; then echo "swift build output"; meet swift cargo; exit 0; fi
echo "Test run with 3 tests in 1 suite passed after 0.010 seconds."
EOF2
chmod +x "$tmp/slowbin/cargo" "$tmp/slowbin/swift" "$tmp/slowbin/meet"
registry '{"entries": [
  {"name": "core hit", "kind": "cargo", "path": "crate", "package": "core", "filter": "matches", "owner": "op-test"},
  {"name": "swift hit", "kind": "swift", "package": "Pkg", "filter": "Matches", "owner": "op-test"}]}'
PATH="$tmp/slowbin:$PATH" run --receipt "$tmp/receipt.json"
expect "concurrent builds still run every entry" 0 "^FAST-TIER PASS swift hit "
expect "a build's output stays in the log, named by its build" 0 "^\[Pkg\] swift build output$"
if [ -e "$tmp/build-alone" ] || [ ! -e "$tmp/build-cargo.started" ] || [ ! -e "$tmp/build-swift.started" ]; then
  echo "FAIL: the Swift and cargo builds ran one after the other (alone: $(cat "$tmp/build-alone" 2>/dev/null))" >&2
  printf '%s\n' "$out" >&2
  exit 1
fi
python3 -I - "$tmp/receipt.json" <<'PY'
import json, sys
builds = json.load(open(sys.argv[1]))["builds"]
assert [b["name"] for b in builds] == ["Pkg", "Pkg test plan", "crate core"], builds
assert all(b["status"] == "pass" for b in builds), builds
assert all(b["seconds"] >= 2.5 for b in builds if b["name"] != "Pkg test plan"), builds
PY
FAKE_CARGO_BUILD_FAILS=1 PATH="$tmp/slowbin:$PATH" run
expect "a cargo build failure fails the tier" 1 "^FAST-TIER FAIL build:crate core: the tests do not build"
if grep -q "^FAST-TIER PASS" < <(printf '%s\n' "$out"); then echo "FAIL: entries ran after a failed build" >&2; printf '%s\n' "$out" >&2; exit 1; fi

# Swift reports a compiler diagnostic before it finishes compiling the remaining
# files. The build process and its children must stop at that first error.
mkdir -p "$tmp/errorbin"
cat > "$tmp/errorbin/swift" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = build ]; then
  echo "Sources/Fail.swift:1:1: error: cannot find 'PaneMoreShotsTests' in scope"
  sleep 30
  exit 1
fi
echo "Test run with 1 test in 1 suite passed after 0.010 seconds."
EOF2
chmod +x "$tmp/errorbin/swift"
registry '{"entries": [{"name": "swift compile", "kind": "swift", "package": "Pkg", "filter": "Matches", "owner": "op-test"}]}'
started=$SECONDS
PATH="$tmp/errorbin:$PATH" run
elapsed=$(( SECONDS - started ))
expect "a Swift compiler error fails the tier" 1 "^FAST-TIER FAIL build:Pkg: the tests do not build"
expect "the first Swift diagnostic remains visible" 1 "cannot find 'PaneMoreShotsTests' in scope"
if [ "$elapsed" -ge 8 ]; then
  echo "FAIL: Swift compile error waited for the build (${elapsed}s, want under 8s)" >&2
  printf '%s\n' "$out" >&2
  exit 1
fi

# Swift Build heads a failed task `error: SwiftCompile ... failed with a nonzero exit code` and prints the
# compiler's own words after it. The head alone must not stop the build: that hid the cause of fast tier job
# 140640571539 (DevicesCategoryLayoutTests.swift, no diagnostic). The next diagnostic head still stops it.
mkdir -p "$tmp/headbin"
cat > "$tmp/headbin/swift" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = build ]; then
  echo "error: SwiftCompile normal arm64 /w/Tests/T/LayoutTests.swift failed with a nonzero exit code. Command line: cd /w"
  echo "/w/Tests/T/LayoutTests.swift:5:41: error: call to main actor-isolated instance method 'categories(rows:)' in a synchronous nonisolated context"
  sleep 30
  exit 1
fi
echo "Test run with 1 test in 1 suite passed after 0.010 seconds."
EOF2
chmod +x "$tmp/headbin/swift"
started=$SECONDS
PATH="$tmp/headbin:$PATH" run
elapsed=$(( SECONDS - started ))
expect "a failed task head fails the tier" 1 "^FAST-TIER FAIL build:Pkg: the tests do not build"
expect "the diagnostic after a failed task head stays visible" 1 "LayoutTests.swift:5:41: error: call to main actor-isolated"
if [ "$elapsed" -ge 8 ]; then
  echo "FAIL: the diagnostic after a task head waited for the build (${elapsed}s, want under 8s)" >&2
  printf '%s\n' "$out" >&2
  exit 1
fi
# Swift Build heads every failed task of a batch before their output: the second head is not the diagnostic
# (seed run 46130036758 stopped there and showed nothing).
cat > "$tmp/headbin/swift" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = build ]; then
  echo "error: SwiftCompile normal arm64 /w/Tests/T/ATests.swift failed with a nonzero exit code. Command line: cd /w"
  echo "    builtin-SwiftPerFileCompile ATests.swift"
  echo "error: SwiftCompile normal arm64 /w/Tests/T/BTests.swift failed with a nonzero exit code. Command line: cd /w"
  echo "/w/Tests/T/Shared.swift:9:3: error: cannot find 'SharedFixture' in scope"
  sleep 30
  exit 1
fi
echo "Test run with 1 test in 1 suite passed after 0.010 seconds."
EOF2
started=$SECONDS
PATH="$tmp/headbin:$PATH" run
elapsed=$(( SECONDS - started ))
expect "two failed task heads fail the tier" 1 "^FAST-TIER FAIL build:Pkg: the tests do not build"
expect "the diagnostic after a second task head stays visible" 1 "Shared.swift:9:3: error: cannot find 'SharedFixture'"
if [ "$elapsed" -ge 8 ]; then
  echo "FAIL: the diagnostic after two task heads waited for the build (${elapsed}s, want under 8s)" >&2
  printf '%s\n' "$out" >&2
  exit 1
fi
# A compiler crash prints no diagnostic head: its stack dump after the task head stays visible.
cat > "$tmp/headbin/swift" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = build ]; then
  echo "error: SwiftCompile normal arm64 /w/Tests/T/LayoutTests.swift failed with a nonzero exit code. Command line: cd /w"
  echo "Stack dump:"
  echo "0.	Program arguments: swift-frontend -frontend -c"
  exit 1
fi
echo "Test run with 1 test in 1 suite passed after 0.010 seconds."
EOF2
PATH="$tmp/headbin:$PATH" run
expect "a crash after a failed task head fails the tier" 1 "^FAST-TIER FAIL build:Pkg: the tests do not build"
expect "a crash's stack dump after a failed task head stays visible" 1 "Program arguments: swift-frontend"

# A warning's source excerpt can hold the word `error:` (` 446 |  func f(_ error: Error)`). Only a
# diagnostic's own head stops the build: that excerpt stopped a clean CmuxNext seed build (run 45854893499).
mkdir -p "$tmp/excerptbin"
cat > "$tmp/excerptbin/swift" <<'EOF2'
#!/usr/bin/env bash
if [ "$1" = build ]; then
  echo "Sources/Repair.swift:446:62: warning: use of protocol 'Error' as a type must be written 'any Error'"
  echo "444 |     }"
  echo "446 |     private func recordFailure(_ key: WorkspaceKey, _ error: Error) {"
  echo "    |                                                              \`- warning: use of protocol 'Error'"
  echo "build finished after the excerpt"
  exit 0
fi
echo "Test run with 1 test in 1 suite passed after 0.010 seconds."
EOF2
chmod +x "$tmp/excerptbin/swift"
PATH="$tmp/excerptbin:$PATH" run
expect "a warning excerpt naming error: does not stop the Swift build" 0 "^\[Pkg\] build finished after the excerpt$"
if grep -q "^FAST-TIER FAIL build:Pkg" < <(printf '%s\n' "$out"); then echo "FAIL: a warning excerpt failed the build" >&2; printf '%s\n' "$out" >&2; exit 1; fi

# --changed-files (a pull request's diff) runs only the entries, and builds only the packages, the change
# reaches; the post-merge batch runs the rest (note-559). These read the repository's own registry and graphs.
scoped() {
  printf '%s\n' "$@" > "$tmp/changed.txt"
  set +e
  out="$(cd "$ROOT_DIR" && env -u GITHUB_EVENT_PATH python3 -I "$RUNNER" --dry-run --kind cargo --kind script --changed-files "$tmp/changed.txt" 2>&1)"
  status=$?
  set -e
}
scoped README.md
expect "a change that reaches no entry skips them all" 0 "^FAST-TIER SKIP matrix core .*post-merge batch runs it"
if grep -q "^BUILD\|^RUN" < <(printf '%s\n' "$out"); then echo "FAIL: a change that reaches no entry built or ran one" >&2; printf '%s\n' "$out" >&2; exit 1; fi
scoped scripts/cmux-next/tests/test_perf_completeness.py
expect "a script change runs its script entry" 0 "^RUN perf completeness: "
if grep -q "^BUILD cargo" < <(printf '%s\n' "$out"); then echo "FAIL: a script-only change built the cargo tests" >&2; printf '%s\n' "$out" >&2; exit 1; fi
scoped cmux-tui/crates/cmux-layout-reducer/src/lib.rs
expect "a crate change runs the entries that compile it" 0 "^RUN sidebar layout reducer: cargo test"
expect "a crate change builds the cargo tests" 0 "^BUILD cargo test --locked ${cargo_fast} --no-run -p cmux-layout-reducer"
scoped scripts/cmux-next/fast-tier.json
expect "a registry change runs every entry" 0 "^RUN matrix core: cargo test"
expect "a registry change runs every script entry" 0 "^RUN perf completeness: "
set +e
out="$(cd "$ROOT_DIR" && python3 -I "$RUNNER" --dry-run --kind cargo --changed-files "$tmp/missing-list" 2>&1)"; status=$?
set -e
expect "an unreadable change list runs every entry" 0 "^RUN matrix core: cargo test"

echo "fast-tier.test: ok"
