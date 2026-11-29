import json, glob, sys, statistics as st
rows=[json.loads(l) for f in sorted(glob.glob(sys.argv[1]+'/*.jsonl')) for l in open(f) if l.strip()]
def pct(v,p):
    v=sorted(v); return v[min(len(v)-1,int(round(p*(len(v)-1))))]
g={}
for r in rows: g.setdefault((r['label'],r['arm']),[]).append(r)
print('| tree | link | regen | files | GB | n | working p50/p95 s | full: s (20 s cap) | MB moved | full complete? | full projected p50 s | fullcap stop MB |')
print('|---|---|---|---|---|---|---|---|---|---|---|---|')
for lab in sorted({k[0] for k in g}):
    w=g.get((lab,'working'),[]); f=g.get((lab,'full'),[]); c=g.get((lab,'fullcap'),[])
    a=(w or f or c)[0]
    ws=[x['total_s'] for x in w]
    def fmt(v): return f"{pct(v,.5):.1f}/{pct(v,.95):.1f}" if v else '-'
    print(f"| {a['tree'].split('/')[-1]} | {a['rtt_ms']}ms/{a['mbps']}Mbps | {'excluded' if a['regen_excluded'] else 'kept'} | {a['files']} | {a['tree_bytes']/1e9:.2f} | {len(w)}/{len(f)}/{len(c)} | {fmt(ws)} | {fmt([x['total_s'] for x in f])} | {st.median([x['moved_bytes'] for x in f])/1e6:.0f} | {sum(x['complete'] for x in f)}/{len(f)} | {st.median([x['projected_s'] for x in f]) if f else '-'} | {st.median([x['cache_bytes'] for x in c])/1e6 if c else '-'} |" if f else f"| {lab} | ... | working {fmt(ws)} n={len(w)} | full pending |")
