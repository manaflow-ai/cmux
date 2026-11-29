cd cmux-tui; export ACPMUX_DURESS=1 ACPMUX_DURESS_CAP_SECS=120 ACPMUX_LS_TRACE=/tmp/ls-trace.txt
rm -f /tmp/ls-trace.txt
ACPMUX_DURESS_LEGS=bigchat cargo test -p acpmux --release --test duress_daemon -- --ignored --nocapture duress_bench | grep DURESS-SUMMARY | cut -c1-300
ls -la /tmp/ls-trace.txt; echo "n=$(wc -l < /tmp/ls-trace.txt)"
python3 -I - <<'P'
import re
r=[dict(re.findall(r'(\w+)=(\d+)',l)) for l in open('/tmp/ls-trace.txt')]
r=[{k:int(v) for k,v in x.items()} for x in r]
for k in ('wait_ms','build_ms','sessions','live','bytes'):
    v=sorted(x[k] for x in r); print(k,'p50',v[len(v)//2],'p99',v[int(len(v)*.99)],'max',v[-1])
for i in range(0,len(r),max(1,len(r)//25)): print(r[i])
P
