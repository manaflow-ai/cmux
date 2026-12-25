set -uo pipefail
root=$PWD; cd cmux-tui
export CARGO_TERM_COLOR=never
S=crates/acpmux/src
t() { cargo test --profile fast-test --locked -p acpmux --lib -- $2 > /tmp/t.log 2>&1; echo "$1 exit $?"; grep -aE "^test (result|.*FAILED)|^error|panicked at|the open waited|the start waited|^warning: unused" -A3 /tmp/t.log | cut -c1-200 | head -${3:-14}; }
W="supervision::tests listener_record space::tests durable_gate_tests"
t fixed "$W"; grep -aE "^test .*(supervision::tests|space::tests|power_loss)" /tmp/t.log
for i in 1 2 3 4 5; do t "fixed-$i" "supervision::tests listener_record space::tests" 2; done
t wide "daemon:: store:: config::" 30
cargo build --profile fast-test --locked -p acpmux --bin acpmux > /tmp/b.log 2>&1; echo "build-after exit $?"; tail -3 /tmp/b.log
T=$(cargo metadata --format-version 1 --no-deps --locked | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["target_directory"])')
cp $T/fast-test/acpmux /tmp/after
( cd "$root" && patch -R -p1 --no-backup-if-mismatch < .zoe-ss.patch | tail -3 )
cargo build --profile fast-test --locked -p acpmux --bin acpmux > /tmp/b.log 2>&1; echo "build-before exit $?"; tail -3 /tmp/b.log
cp $T/fast-test/acpmux /tmp/before; cmp -s /tmp/before /tmp/after && echo "SAME BINARY"
( cd "$root" && patch -p1 --no-backup-if-mismatch < .zoe-ss.patch | tail -3 )
# Each old behaviour on its own turns its own test red.
cp $S/daemon/supervision.rs /tmp/s.rs; cp $S/store/journal_store/space.rs /tmp/sp.rs
sed -i 's/claim_current_with(&files.owner, &write_unsynced)/claim_current_with(\&files.owner, \&write)/' $S/daemon/supervision.rs; cmp -s /tmp/s.rs $S/daemon/supervision.rs && echo "NO EDIT 1"
t owner-synced "supervision::tests"; cp /tmp/s.rs $S/daemon/supervision.rs
python3 -I - $S/store/journal_store/space.rs <<'Q'
import sys
p=sys.argv[1]; s=open(p).read(); a="Some(file) => space.sync_reserve(file),"; assert a in s
open(p,"w").write(s.replace(a,"Some(file) => { let _ = sync_file(&file, &space.reserve_path()); }"))
Q
t reserve-synced "space::tests"; cp /tmp/sp.rs $S/store/journal_store/space.rs
( cd "$root"; python3 tests/test_ci_acpmux_test_shards.py 2>&1 | tail -4 )
cc -shared -fPIC -O2 -o /tmp/slow.so "$root/.zoe-slowsync.c" -ldl; echo "lib exit $?"
cat > /tmp/m.py <<'Q'
import os,subprocess,tempfile,time,statistics as st,shutil,glob
def one(b,ms,log=None):
    root=tempfile.mkdtemp(prefix="zs"); home=root+"/h"; os.mkdir(home,0o700)
    e={"PATH":os.environ["PATH"],"HOME":root,"ACPMUX_HOME":home,"LD_PRELOAD":"/tmp/slow.so","DIAG_SYNC_MS":str(ms),"ACPMUX_CATALOG_FETCH":"0"}
    if log: e["DIAG_SYNC_LOG"]=log
    out=[]
    for k in ("first","second"):
        if log: open(log,"a").write("== "+k+"\n")
        t=time.monotonic(); r=subprocess.run(["/tmp/"+b,"ls"],env=e,capture_output=True,text=True,timeout=120); d=time.monotonic()-t
        out.append((d,r.returncode,(r.stderr or r.stdout)[-160:].replace("\n"," ")))
        if log: open(log,"a").write("== answered\n")
        r=subprocess.run(["/tmp/"+b,"daemon","stop"],env=e,capture_output=True,text=True,timeout=120)
        if r.returncode: print("stop",r.returncode,(r.stderr or r.stdout)[-160:])
        time.sleep(1)
    shutil.rmtree(root,ignore_errors=True)
    return out
for ms,n in ((0,15),(100,5),(300,5),(600,5)):
    got={"before":[],"after":[]}
    for i in range(n):
        for b in (("before","after") if i%2 else ("after","before")): got[b].append(one(b,ms))
    for b in ("before","after"):
        for k,name in enumerate(("first","second")):
            r=[x[k] for x in got[b]]; ok=[x[0] for x in r if x[1]==0]
            print(f"START {ms}ms {b} {name}: ok {len(ok)}/{len(r)} median {st.median(ok)*1000:.0f} ms max {max(ok)*1000:.0f} ms" if ok else f"START {ms}ms {b} {name}: ok 0/{len(r)} {r[0][2]}",flush=True)
for b in ("before","after"):
    log="/tmp/log-"+b; one(b,300,log); print("## syncs",b); on=True
    for l in open(log):
        if l.startswith("=="): print(l.strip()); on="answered" not in l; continue
        if on: p=l.split(" ",3); print(" ",p[0][-7:],p[1],p[2],p[3].strip().split("/h",1)[-1] or "/")
Q
timeout 1500 python3 -I /tmp/m.py; echo "measure exit $?"
exit 0
