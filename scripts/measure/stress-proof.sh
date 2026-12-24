#!/usr/bin/env bash
# throwaway proof: old test / new test / new test with a quadratic planner, on one core shared with 4 spinners
set -uo pipefail
command -v cargo >/dev/null || ./scripts/install-rust-ci.sh; export PATH="$HOME/.cargo/bin:$PATH"
cd "$(git rev-parse --show-toplevel)/cmux-tui"
D=crates/cmux-layout-reducer/src; T=$D/sidebar_section_customization_stress_tests.rs; S=$D/sidebar_section_customization.rs
O=$(mktemp -d); cp $T $O/new.rs; cp $S $O/src.rs
build() { cargo test -p cmux-layout-reducer --lib --no-run --locked --message-format=json 2>$O/b.log | python3 -c 'import json,sys
for l in sys.stdin:
    if l[:1]!="{": continue
    d=json.loads(l)
    if d.get("executable") and d["target"]["name"].replace("-","_")=="cmux_layout_reducer": e=d["executable"]
print(e)' > $O/e || { tail -30 $O/b.log; exit 3; }; cp "$(cat $O/e)" $O/$1; echo "built $1"; }
build new
cp $STRESS_OLD $T; build old; cp $O/new.rs $T
python3 - "$S" <<'P'
import re,sys
p=sys.argv[1]; s=open(p).read(); m=re.search(r'fn respond\(\s*(\w+)\s*:[^)]*\)[^{]*\{\n',s); assert m,'respond not found'
s=s[:m.end()]+f'    let n: usize = {m.group(1)}.input.iter().map(|s| s.nodes.len()).sum();\n    for i in 0..n {{ for j in 0..n {{ std::hint::black_box(i ^ j); }} }}\n'+s[m.end():]
open(p,'w').write(s)
P
build quad; cp $O/src.rs $S
C=$(python3 -c 'import os;print(max(os.sched_getaffinity(0)))'); echo "core $C, $(nproc) cores, load $(cut -d' ' -f1-3 /proc/loadavg)"
F=sidebar_customization_stress
one() { local b=$1 l=$2 i; for i in 1 2 3; do taskset -c $C timeout 240 $O/$b $F --test-threads=1 --nocapture > $O/r.log 2>&1; echo "RESULT $l $b try $i exit $? | $(grep -E 'attempt|test result' $O/r.log | tr '\n' ';' | cut -c1-420)"; done; }
one old idle; one new idle
P=(); for i in 1 2 3 4; do taskset -c $C bash -c 'while :; do :; done' & P+=($!); done
one old loaded; one new loaded; one quad loaded
kill "${P[@]}"; one quad idle; echo PROOF-DONE
