# with the features the picker passes, does every package get its workspace features? builds nothing
import json,os,subprocess,sys,importlib.util,concurrent.futures as cf
from pathlib import Path
s=importlib.util.spec_from_file_location("pick","../scripts/measure/cmux-tui-test-packages.py"); P=importlib.util.module_from_spec(s); s.loader.exec_module(P)
env={**os.environ,"RUSTC_BOOTSTRAP":"1"}
def plan(sel):
    p=subprocess.run(["cargo","test",*sel,"--locked","--no-run","--unit-graph","-Z","unstable-options"],capture_output=True,text=True,env=env)
    return p.stderr.strip()[-250:] if p.returncode else json.loads(p.stdout)
def own(g,i): return {tuple(sorted(u["features"])) for u in g["units"] if u["pkg_id"]==i and u["target"]["kind"]!=["custom-build"]}
m=P.metadata(Path.cwd(),"--no-deps"); ids={p["name"]:p["id"] for p in m["packages"]}; W=plan(["--workspace"]); less=[];more=[];bad=[]
def one(n):
    f=P.features(Path.cwd(),[n]); return n,plan(["-p",n,*(["--features",",".join(f)] if f else [])])
with cf.ThreadPoolExecutor(8) as p:
    for n,g in p.map(one,ids):
        if isinstance(g,str): bad.append((n,g)); continue
        a={x for t in own(g,ids[n]) for x in t}; b={x for t in own(W,ids[n]) for x in t}
        if b-a: less.append((n,sorted(b-a)))
        if a-b: more.append((n,sorted(a-b)))
print("FEAT2",len(ids),"packages; fewer features than in the workspace:",len(less),less[:9],"; more:",len(more),more[:9],"; failed:",len(bad),bad[:3])
