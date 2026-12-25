# which packages get other cargo features when they are tested alone than in the whole workspace; reads cargo's plan, builds nothing
import json,os,subprocess,sys,concurrent.futures as cf
env={**os.environ,"RUSTC_BOOTSTRAP":"1"}
def plan(sel):
    p=subprocess.run(["cargo","test",*sel,"--locked","--no-run","--unit-graph","-Z","unstable-options"],capture_output=True,text=True,env=env)
    if p.returncode: return p.stderr.strip()[-300:]
    return json.loads(p.stdout)
def feats(g):
    m={}
    for u in g["units"]: m.setdefault((u["pkg_id"],bool(u["platform"])),set()).add(tuple(sorted(u["features"])))
    return m
meta=json.loads(subprocess.run(["cargo","metadata","--no-deps","--format-version","1","--locked"],capture_output=True,text=True,check=True).stdout)
ids={p["id"]:p["name"] for p in meta["packages"]}; W=plan(["--workspace"])
if isinstance(W,str): sys.exit(W)
w=feats(W); own=[];deps={};bad=[]
def one(i):
    g=plan(["-p",ids[i]])
    if isinstance(g,str): return i,None,g
    f=feats(g); d=[k for k,v in f.items() if not v<=w.get(k,set())]
    return i,d,None
with cf.ThreadPoolExecutor(8) as p:
    for i,d,e in p.map(one,ids):
        if e: bad.append((ids[i],e)); continue
        if any(k[0]==i for k in d): own.append(ids[i])
        o=[k for k in d if k[0]!=i]
        if o: deps[ids[i]]=o
short=lambda x:x.split("#")[-1].split("/")[-1]
print("FEAT packages",len(ids),"own features differ",len(own),own); print("FEAT a dependency differs in",len(deps)); 
import collections; c=collections.Counter(short(k[0]) for v in deps.values() for k in v); print("FEAT by dependency",c.most_common(25))
ws={k for v in deps.values() for k in v if k[0] in ids}; print("FEAT workspace crates among them",sorted({ids[k[0]] for k in ws})); print("FEAT bad",len(bad),bad[:3])
for i in own[:12]:
    k=[x for x in ids if ids[x]==i][0]; g=feats(plan(["-p",i])); print("FEAT",i,"alone",[v for q,v in g.items() if q[0]==k],"workspace",[v for q,v in w.items() if q[0]==k])
json.dump({"own":own,"deps":{a:[short(k[0]) for k in v] for a,v in deps.items()}},open("/tmp/feat.json","w")); print("FEATJSON",json.dumps({a:len(v) for a,v in deps.items()}))
