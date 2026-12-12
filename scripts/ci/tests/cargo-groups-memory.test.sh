#!/usr/bin/env bash
# cargo-groups.sh sizes CARGO_BUILD_JOBS from the cores its cgroup's memory can hold: a pool slot that sees all 96
# host threads under MemoryMax 24G gave group 1 96 jobs and nine more groups 20 each, and the kernel SIGKILLed the
# fat-LTO cmux-tui rustc (cmux-tui job 140826310692, 2026-11-28). It also holds to the host's MemAvailable: an
# uncapped 16-thread GCE pool slot sharing its VM ran 46 tokens and lost the fat-LTO acpmux and cmux-tui-core rustc
# to SIGKILL (cmux-tui-artifacts job 140972969989, 2026-11-28), and a SIGKILLed group says it ran out of memory.
# A fake cgroup tree, /proc/meminfo, /proc/vmstat and getconf stand in.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../cargo-groups.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

mkdir -p "$tmp/bin" "$tmp/cg/ci.slice/r2.service"
printf '#!/bin/sh\necho "${FAKE_NPROC:-96}"\n' > "$tmp/bin/getconf"; chmod +x "$tmp/bin/getconf"
printf '#!/bin/sh\necho "${FAKE_AFFINITY:-${FAKE_NPROC:-96}}"\n' > "$tmp/bin/nproc"; chmod +x "$tmp/bin/nproc"
echo "0::/ci.slice/r2.service" > "$tmp/proc-cgroup"
echo max > "$tmp/cg/memory.max" 2>/dev/null || true
echo $((112 * 1073741824)) > "$tmp/cg/ci.slice/memory.max"
meminfo() { printf 'MemTotal: %d kB\nMemFree: 1 kB\nMemAvailable: %d kB\n' $(($1 * 1048576)) $(($2 * 1048576)) > "$tmp/meminfo"; }
meminfo 512 500 # memory to spare unless a case says otherwise
echo "oom_kill 3" > "$tmp/vmstat"
export PATH="$tmp/bin:$PATH" CARGO_GROUPS_CGROUP_ROOT="$tmp/cg" CARGO_GROUPS_PROC_CGROUP="$tmp/proc-cgroup" \
  CARGO_GROUPS_MEMINFO="$tmp/meminfo" CARGO_GROUPS_VMSTAT="$tmp/vmstat"
unset CARGO_BUILD_JOBS GITHUB_ACTIONS || true

run() { bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo a" "" "echo b" "" "echo c" "" "echo d" 2>&1; }

# 1. A 24 GiB slot under a 112 GiB slice on a 96-thread host: 8 cores, not 96.
echo $((24 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
out=$(run)
grep -q 'memory.max 24 GiB holds 8 of 96 cores' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no memory cap line"; exit 1; }
grep -q 'CARGO_BUILD_JOBS=6 for group 1, 2 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: jobs not capped"; exit 1; }

# 2. Memory to spare (16 cores, 64 GiB): every core, no cap line.
echo $((64 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
out=$(FAKE_NPROC=16 run)
! grep -q 'holds' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: capped a runner with memory to spare"; exit 1; }
grep -q 'CARGO_BUILD_JOBS=16 for group 1, 8 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: cores changed"; exit 1; }

# 3. No cgroup limit anywhere (a Mac, an uncapped VM): unchanged.
echo max > "$tmp/cg/ci.slice/r2.service/memory.max"; echo max > "$tmp/cg/ci.slice/memory.max"
out=$(run)
grep -q 'CARGO_BUILD_JOBS=96 for group 1, 48 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: uncapped runner changed"; exit 1; }
CARGO_GROUPS_PROC_CGROUP="$tmp/none" out=$(run)
grep -q 'CARGO_BUILD_JOBS=96 for group 1' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no /proc cgroup changed"; exit 1; }
# (Both words above are assignments, so the override stayed in the shell: put the real path back.)
CARGO_GROUPS_PROC_CGROUP="$tmp/proc-cgroup"

# 3b. SLOT_AFFINITY: a slot pinned to 16 of a 96-thread host's CPUs, memory to spare (cmux job
# 148557810599: 96 + 9 x 20 tokens on 16 CPUs) sizes by its 16.
out=$(FAKE_AFFINITY=16 run)
grep -q 'may run on 16 of 96 online cores' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no affinity line"; exit 1; }
grep -q 'CARGO_BUILD_JOBS=16 for group 1, 8 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: affinity not used"; exit 1; }
# An nproc that fails or says more keeps getconf's count.
out=$(CARGO_GROUPS_NPROC=false run)
grep -q 'CARGO_BUILD_JOBS=96 for group 1, 48 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: failed nproc changed the count"; exit 1; }

# 4. A caller's CARGO_BUILD_JOBS still wins.
echo $((24 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
out=$(CARGO_BUILD_JOBS=5 run)
grep -q 'CARGO_BUILD_JOBS=5 each' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: caller's jobs overridden"; exit 1; }

# 5. No memory.max, but the VM's sibling slot holds most of its RAM (64 GiB, 20 available): 6 of 16 cores.
echo max > "$tmp/cg/ci.slice/r2.service/memory.max"; echo max > "$tmp/cg/ci.slice/memory.max"
meminfo 62 20
out=$(CARGO_GROUPS_NO_GIANT_LOCK=1 FAKE_NPROC=16 run)
grep -q 'memory: memory.max none GiB, MemTotal 62 GiB, MemAvailable 20 GiB, 16 cores' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no memory line"; exit 1; }
grep -q 'MemAvailable 20 GiB holds 6 of 16 cores' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: MemAvailable not used"; exit 1; }
grep -q 'CARGO_BUILD_JOBS=4 for group 1, 2 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: jobs not capped by MemAvailable"; exit 1; }

# 5b. GIANT_RESERVE: the uncapped 31 GiB nightly VM whose darwin cross leg (8 cores, 10 groups, sized by cores alone:
# 8 + 9 x 2 = 26 tokens) took the runner down (cmux-tui-artifacts run 46173391786 attempt 2, 2026-11-28): one
# giant's 16 GiB kept aside, the other 13 GiB sized as a cap, and the giants one at a time.
meminfo 31 29
out=$(FAKE_NPROC=8 bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo a" "" "echo b" "" "echo c" "" "echo d" "" "echo e" "" "echo f" "" "echo g" "" "echo h" "" "echo i" "" "echo j" 2>&1)
grep -q 'MemAvailable 29 GiB holds fewer than two giants at 16 GiB: 13 GiB for everything else' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no giant reserve"; exit 1; }
grep -q 'giants (acpmux cmux_tui_core cmux_tui acpmux_standalone) compile one at a time' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: giants not one at a time uncapped"; exit 1; }
! grep -q 'CARGO_BUILD_JOBS=8 for group 1' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: still sized by cores"; exit 1; }
grep -q 'CARGO_BUILD_JOBS=5 for group 1, 1 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: giant reserve: group 1 not given the tokens"; exit 1; }
# 5c. GIANT_RESERVE_TO_GROUP_1: the Cloud machine channel's thin x86_64 leg (cmux-oneshot VM, 8 cores, MemTotal 31,
# MemAvailable 28, 5 groups; run 46201590577) gave group 1 2 tokens, 2 each for the others, and group 1 took 1220 s.
# Now 12 GiB holds 6 tokens across 3 groups: 1 each for two others, 4 + the giant's own for group 1.
meminfo 31 28
out=$(FAKE_NPROC=8 bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo a" "" "echo b" "" "echo c" "" "echo d" "" "echo e" 2>&1)
grep -q 'MemAvailable 12 GiB holds 6 tokens across 3 of 5 groups at once' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: channel leg budget changed"; exit 1; }
grep -q 'CARGO_BUILD_JOBS=5 for group 1, 1 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: channel leg group 1 not the critical path"; exit 1; }
# A fat-LTO musl leg (CARGO_GROUPS_HEAVY) keeps its own rule; a memory.max budget keeps the cap (case 6).
out=$(CARGO_GROUPS_HEAVY="1 5" FAKE_NPROC=8 run)
! grep -q 'fewer than two giants' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: reserve on a heavy leg"; exit 1; }
meminfo 512 500

# 6. memory.max under MemAvailable still wins.
echo $((24 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"; meminfo 512 300
out=$(run)
grep -q 'memory.max 24 GiB holds 8 of 96 cores' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: memory.max not the lesser budget"; exit 1; }

# 6b. GIANTS_UNDER_A_CAP: the pool slot whose darwin cross leg lost acpmux twice (8 cores, memory.max 25 GiB,
# MemAvailable 29, 10 groups; run 46194335494): not capped by cores, but the giants compile one at a time.
echo $((25 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"; meminfo 31 29
out=$(FAKE_NPROC=8 bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo a" "" "echo b" "" "echo c" "" "echo d" "" "echo e" "" "echo f" "" "echo g" "" "echo h" "" "echo i" "" "echo j" 2>&1)
grep -q 'memory.max 25 GiB: giants (acpmux cmux_tui_core cmux_tui acpmux_standalone) compile one at a time' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: giants together under memory.max 25 GiB"; exit 1; }
grep -q 'CARGO_BUILD_JOBS=8 for group 1, 2 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: cores capped under memory.max 25 GiB"; exit 1; }
out=$(CARGO_GROUPS_HEAVY="1 5" FAKE_NPROC=8 bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo a" "" "echo b" 2>&1)
! grep -q 'giants (' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: giant lock on a heavy leg under memory.max 25 GiB"; exit 1; }
echo $((24 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"; meminfo 512 300

# 8. The pool slot that OOM-killed the Cloud machine channel's x86_64 build (8 threads, memory.max 14 GiB, 5
# groups; cmux-machine-channel run 46144424122, 2026-11-28): 7 tokens in all, not 4 + 4 x 2 = 12, and (run 46151055767, where seven one-token groups
# still lost the acpmux rustc) only 14 / 4 = 3 groups at once: 3 + 2 x 2 tokens.
echo $((14 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"; meminfo 512 500
out=$(FAKE_NPROC=8 bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo a" "" "echo b" "" "echo c" "" "echo d" "" "echo e" 2>&1)
grep -q 'memory.max 14 GiB holds 7 tokens across 3 of 5 groups at once, 2 GiB a token, 4 GiB a group' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no token budget line"; exit 1; }
grep -q 'CARGO_BUILD_JOBS=3 for group 1, 2 each for the others' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: token sum over the budget"; exit 1; }
conc="$tmp/conc"; : > "$conc"
g='echo start >> '"$conc"'; sleep 0.4; echo end >> '"$conc"
FAKE_NPROC=8 bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "$g" "" "$g" "" "$g" "" "$g" "" "$g" >/dev/null 2>&1 || { echo "FAIL: capped groups failed"; exit 1; }
peak=$(awk '/start/{n++; if(n>m)m=n} /end/{n--} END{print m}' "$conc")
((peak == 3)) || { echo "FAIL: $peak groups at once under a 14 GiB cap, want 3"; exit 1; }

# 7. The OOM detector: a SIGKILLed group while oom_kill rises is named out of memory; a compile error is not.
kill9='echo "process did not exit successfully: rustc (signal: 9, SIGKILL: kill)"; echo "oom_kill 5" > '"$tmp/vmstat"'; exit 101'
echo "oom_kill 3" > "$tmp/vmstat"
out=$(bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo a" "" "$kill9" 2>&1) && { echo "$out"; echo "FAIL: a killed group passed"; exit 1; }
grep -q '::error title=cargo groups out of memory::cargo group(s) 2 lost a process to SIGKILL; the kernel OOM-killed 2 process(es)' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no OOM error"; exit 1; }
out=$(bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo a" "" "echo 'error[E0308]: mismatched types'; exit 101" 2>&1) && { echo "$out"; echo "FAIL: a failed group passed"; exit 1; }
! grep -q 'out of memory' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: a compile error called OOM"; exit 1; }
grep -q 'error: cargo group(s) 2 failed' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no failure line"; exit 1; }

# 9. OOM_RERUN_ALONE: a group the kernel OOM-killed reruns once alone and passes when the rerun fits (the survivor
# twin finished, so only the killed crate builds again); a group killed twice still fails (case 7).
mark="$tmp/killed-once"; rm -f "$mark"
once='if [ ! -e '"$mark"' ]; then : > '"$mark"'; echo "process did not exit successfully: rustc (signal: 9, SIGKILL: kill)"; echo "oom_kill 9" > '"$tmp/vmstat"'; exit 101; fi; echo "built on the rerun with $CARGO_BUILD_JOBS jobs"'
echo "oom_kill 3" > "$tmp/vmstat"
out=$(bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "$once" "" "echo b" 2>&1) || { echo "$out"; echo "FAIL: an OOM-killed group did not pass on its rerun"; exit 1; }
grep -q 'cargo group 1 (): the kernel OOM-killed a process (exit 101); rerunning it once alone' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no rerun line"; exit 1; }
grep -q 'built on the rerun' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: the rerun did not run"; exit 1; }
# Alone at 3 jobs, the cmux-tui group's rerun still lost cmux_tui and acpmux together (run 46161772976): one job.
grep -q 'built on the rerun with 1 jobs' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: the OOM rerun did not run with one job"; exit 1; }
grep -q 'cargo group 1 () rerun: [0-9]* s' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no rerun time"; exit 1; }
! grep -q 'out of memory' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: a passing rerun still reported OOM"; exit 1; }
out=$(bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo a" "" "echo 'error[E0308]: mismatched types'; exit 101" 2>&1) || true
! grep -q 'rerunning' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: a compile error was rerun"; exit 1; }

# 10. HEAVY_GROUPS_ONE_AT_A_TIME: the shipped musl legs' fat-LTO groups (CARGO_GROUPS_HEAVY, group 1 and the
# acpmux group) never run together unless the budget holds 16 GiB each; the light groups still run beside them.
# Under memory.max 14 GiB groups 1 and 5 lost acpmux to the kernel even with #64863's three-group cap (runs
# 46161165035 and 46161772976, 2026-11-28).
echo $((14 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"; meminfo 512 500
conc="$tmp/heavy"; : > "$conc"
h='echo "start $N" >> '"$conc"'; sleep 0.4; echo "end $N" >> '"$conc"
l='echo light >> '"$conc"
out=$(FAKE_NPROC=8 CARGO_GROUPS_HEAVY="1 3" bash "$script" "$tmp/target" x86_64-unknown-linux-gnu \
  "" "N=1; $h" "" "$l" "" "N=3; $h" "" "$l" 2>&1) || { echo "$out"; echo "FAIL: heavy groups failed"; exit 1; }
grep -q 'memory.max 14 GiB holds fewer than 2 heavy groups (1 3) at 16 GiB each: one at a time' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no heavy line"; exit 1; }
peak=$(awk '/^start/{n++; if(n>m)m=n} /^end/{n--} END{print m}' "$conc")
((peak == 1)) || { cat "$conc"; echo "FAIL: $peak heavy groups at once under a 14 GiB cap, want 1"; exit 1; }
# The light group after the deferred heavy one did not wait for it: it ran before group 3 started.
awk '/^start 3/{exit !seen} /light/{l++; if (l == 2) seen = 1}' "$conc" || { cat "$conc"; echo "FAIL: a light group waited behind a heavy one"; exit 1; }
# With room for both (64 GiB, no cap), they still run together.
echo $((64 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"; : > "$conc"
out=$(FAKE_NPROC=16 CARGO_GROUPS_HEAVY="1 3" bash "$script" "$tmp/target" x86_64-unknown-linux-gnu \
  "" "N=1; $h" "" "$l" "" "N=3; $h" 2>&1) || { echo "$out"; echo "FAIL: roomy heavy groups failed"; exit 1; }
! grep -q 'heavy groups' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: serialized heavy groups with room for both"; exit 1; }
peak=$(awk '/^start/{n++; if(n>m)m=n} /^end/{n--} END{print m}' "$conc")
((peak == 2)) || { cat "$conc"; echo "FAIL: $peak heavy groups at once with room for both, want 2"; exit 1; }

# 11. GIANTS_ONE_AT_A_TIME: capped by memory (and no CARGO_GROUPS_HEAVY), the acpmux and cmux_tui_core rustc never
# compile at once, while another crate still compiles beside them; any caller's RUSTC_WRAPPER still runs. Together
# they lost acpmux to the kernel under memory.max 14 GiB on the thin Cloud machine channel leg (run 46168566003).
conc="$tmp/giants"; : > "$conc"
cat > "$tmp/bin/fake-rustc" <<EOF
#!/usr/bin/env bash
c=""; p=""; for a in "\$@"; do [[ "\$p" == --crate-name ]] && c=\$a; p=\$a; done
echo "start \$c" >> "$conc"; sleep 0.4; echo "end \$c" >> "$conc"
EOF
printf '#!/bin/sh\necho inner >> %s\nexec "$@"\n' "$conc" > "$tmp/bin/inner-wrapper"
chmod +x "$tmp/bin/fake-rustc" "$tmp/bin/inner-wrapper"
r() { echo "\"\$RUSTC_WRAPPER\" fake-rustc --edition 2021 --crate-name $1"; }
echo $((14 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"; meminfo 512 500
out=$(FAKE_NPROC=8 RUSTC_WRAPPER=inner-wrapper bash "$script" "$tmp/target" x86_64-unknown-linux-gnu \
  "" "$(r acpmux) & $(r serde) & $(r cmux_tui_core) & wait" 2>&1) || { echo "$out"; echo "FAIL: giant groups failed"; exit 1; }
grep -q 'giants (acpmux cmux_tui_core cmux_tui acpmux_standalone) compile one at a time' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no giants line"; exit 1; }
peak=$(awk '/^start (acpmux|cmux_tui_core)$/{n++; if(n>m)m=n} /^end (acpmux|cmux_tui_core)$/{n--} END{print m}' "$conc")
((peak == 1)) || { cat "$conc"; echo "FAIL: $peak giants at once under a 14 GiB cap, want 1"; exit 1; }
peak=$(awk '/^start/{n++; if(n>m)m=n} /^end/{n--} END{print m}' "$conc")
((peak == 2)) || { cat "$conc"; echo "FAIL: $peak crates at once, want a giant and serde together"; exit 1; }
(($(grep -c '^inner$' "$conc") == 3)) || { cat "$conc"; echo "FAIL: the caller's RUSTC_WRAPPER did not run for every crate"; exit 1; }
# Each giant prints its rustc's peak RSS; other crates print nothing.
grep -qE '^cargo groups: acpmux rustc peak RSS [0-9]+ MiB, [0-9]+ s \(exit 0\)$' < <(printf '%s\n' "$out") &&
  grep -qE '^cargo groups: cmux_tui_core rustc peak RSS [0-9]+ MiB' < <(printf '%s\n' "$out") && ! grep -q 'serde rustc peak' < <(printf '%s\n' "$out") ||
  { echo "$out"; echo "FAIL: no peak RSS line per giant"; exit 1; }
# 11b. GIANT_BINS_TOO: the cmux-tui and acpmux-standalone bins (ThinLTO over a giant's one module) take the lock as
# well: the acpmux-standalone bin beside cmux_tui_core lost the 31 GiB cmux-oneshot runner (run 46217841801).
: > "$conc"
out=$(FAKE_NPROC=8 bash "$script" "$tmp/target" x86_64-unknown-linux-gnu \
  "" "$(r cmux_tui_core) & $(r acpmux_standalone) & $(r cmux_tui) & $(r serde) & wait" 2>&1) || { echo "$out"; echo "FAIL: giant bin groups failed"; exit 1; }
peak=$(awk '/^start (cmux_tui_core|acpmux_standalone|cmux_tui)$/{n++; if(n>m)m=n} /^end (cmux_tui_core|acpmux_standalone|cmux_tui)$/{n--} END{print m}' "$conc")
((peak == 1)) || { cat "$conc"; echo "FAIL: $peak giants or giant bins at once under a 14 GiB cap, want 1"; exit 1; }
# A giant the kernel SIGKILLs still dies by SIGKILL through the wrapper (cargo's "signal: 9" is what OOM_RERUN_ALONE
# matches), and a failing one keeps its exit code.
printf '#!/bin/sh\nkill -9 $$\n' > "$tmp/bin/killed-rustc"; printf '#!/bin/sh\nexit 3\n' > "$tmp/bin/failed-rustc"
chmod +x "$tmp/bin/killed-rustc" "$tmp/bin/failed-rustc"
lockenv=(env CARGO_GROUPS_GIANTS=acpmux CARGO_GROUPS_GIANT_LOCK="$tmp/lock" CARGO_GROUPS_INNER_WRAPPER=)
sig=$("${lockenv[@]}" python3 -c 'import subprocess, sys; print(subprocess.call(sys.argv[1:], stderr=subprocess.DEVNULL))' \
  bash "$(dirname "$script")/cargo-giant-lock.sh" killed-rustc --crate-name acpmux)
[[ "$sig" == -9 ]] || { echo "FAIL: a SIGKILLed giant ended $sig through the wrapper, want -9 (killed by signal 9)"; exit 1; }
"${lockenv[@]}" bash "$(dirname "$script")/cargo-giant-lock.sh" failed-rustc --crate-name acpmux 2>/dev/null && rc=0 || rc=$?
((rc == 3)) || { echo "FAIL: a failing giant exited $rc through the wrapper, want 3"; exit 1; }
# Memory to spare, or a fat-LTO leg (CARGO_GROUPS_HEAVY): no lock.
echo $((64 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
out=$(FAKE_NPROC=16 bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo \"w=\${RUSTC_WRAPPER:-}\"" 2>&1)
grep -q '^w=$' < <(printf '%s\n' "$out") && ! grep -q giants < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: giant lock with memory to spare"; exit 1; }
echo $((14 * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
out=$(FAKE_NPROC=8 CARGO_GROUPS_HEAVY="1" bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo \"w=\${RUSTC_WRAPPER:-}\"" 2>&1)
grep -q '^w=$' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: giant lock on a fat-LTO leg"; exit 1; }
# 11c. GIANT_LOCK_ON_REQUEST: the shipped fat-LTO musl legs build acpmux-standalone in group 1 and ask for the lock
# over their two bins only (CARGO_GROUPS_LOCK_GIANTS, CARGO_GROUPS_GIANTS) while the budget is under 64 GiB.
for mm in 14 51; do
  echo $((mm * 1073741824)) > "$tmp/cg/ci.slice/r2.service/memory.max"
  out=$(FAKE_NPROC=8 CARGO_GROUPS_HEAVY="1" CARGO_GROUPS_LOCK_GIANTS=1 CARGO_GROUPS_GIANTS="cmux_tui acpmux_standalone" \
    bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo \"w=\${RUSTC_WRAPPER:-} g=\${CARGO_GROUPS_GIANTS:-}\"" 2>&1)
  grep -q '^w=.*cargo-giant-lock.sh g=cmux_tui acpmux_standalone$' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no giant lock on request (memory.max ${mm} GiB)"; exit 1; }
done
# 11d. GIANT_LOCK_ROOM: at 64 GiB or more, by memory.max or by MemAvailable alone (103 GiB, no memory.max), the
# requested lock is skipped and the wrapper stays the caller's.
for case in "64 500" "max 103"; do
  read -r mm avail < <(printf '%s\n' "$case")
  if [[ $mm == max ]]; then echo max; else echo $((mm * 1073741824)); fi > "$tmp/cg/ci.slice/r2.service/memory.max"
  echo max > "$tmp/cg/ci.slice/memory.max"
  meminfo 124 "$avail"
  out=$(FAKE_NPROC=32 CARGO_GROUPS_HEAVY="1" CARGO_GROUPS_LOCK_GIANTS=1 CARGO_GROUPS_GIANTS="cmux_tui acpmux_standalone" \
    bash "$script" "$tmp/target" x86_64-unknown-linux-gnu "" "echo \"w=\${RUSTC_WRAPPER:-}\"" 2>&1)
  grep -q '^w=$' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: giant lock with room to spare ($case)"; exit 1; }
  grep -q 'no giant lock$' < <(printf '%s\n' "$out") || { echo "$out"; echo "FAIL: no line for the skipped lock ($case)"; exit 1; }
done
echo $((112 * 1073741824)) > "$tmp/cg/ci.slice/memory.max"
meminfo 512 500

echo PASS
