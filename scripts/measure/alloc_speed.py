"""Proof only: what people feel, per allocator. alloc_speed.py DIR/ARM ROUNDS arms... ; one JSON line per arm and round."""
import importlib.util,json,os,statistics,sys,time
root,rounds,arms=sys.argv[1],int(sys.argv[2]),sys.argv[3:]
sp=importlib.util.spec_from_file_location("ii","scripts/measure/infinite-items.py"); ii=importlib.util.module_from_spec(sp); sp.loader.exec_module(ii)
WRITER='''import json,os,sys,termios,time
data=open(sys.argv[1],"rb").read(); res=[]
for k in range(int(sys.argv[3])):
    v=memoryview(data); off=0; t=time.perf_counter()
    while off<len(v): off+=os.write(1,v[off:off+65536])
    termios.tcdrain(1); res.append(len(v)/1e6/(time.perf_counter()-t))
open(sys.argv[2]+".tmp","w").write(json.dumps(res)); os.rename(sys.argv[2]+".tmp",sys.argv[2])
'''
W=os.path.join(root,"w.py"); open(W,"w").write(WRITER); BIG=os.path.join(root,"big.txt")
block="".join(f"\x1b[38;5;{i%256}mcompiling crate-{i} v0.{i%90}.{i%7}\x1b[0m warning: unused variable `value_{i}` in src/module_{i%300}/file.rs:{i%4000}:{i%80} {'long line '*(i%23)}\r\n" for i in range(9000))
open(BIG,"w").write(block*(100_000_000//len(block.encode())+1))
def one(args,count):
    run=ii.Run(args,count); out={}
    try:
        t=time.perf_counter(); run.start(); out["start_ms"]=(time.perf_counter()-t)*1e3; time.sleep(3)
        def cpu():
            f=open(f"/proc/{run.top['tui']}/stat").read().rsplit(")",1)[1].split(); return (int(f[11])+int(f[12]))/os.sysconf("SC_CLK_TCK")
        c0=cpu()
        acp=ii.Acp(run.acp_sock,timeout=120); new=[]; warm=[]
        for i in range(count):
            t=time.perf_counter(); sid=run.new_chat(acp,i); new.append((time.perf_counter()-t)*1e3)
            for k in range(5):
                t=time.perf_counter(); acp.call("session/prompt",{"sessionId":sid,"prompt":[{"type":"text","text":run.turn_text(i,k)}]}); warm.append((time.perf_counter()-t)*1e3)
        out["first_reply_ms"]=statistics.median(new); out["warm_reply_ms"]=statistics.median(warm); out["cpu_chats_s"]=cpu()-c0; c0=cpu()
        import subprocess; v=[]
        for _ in range(15):
            t=time.perf_counter(); subprocess.run([args.tui,"--version"],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL); v.append((time.perf_counter()-t)*1e3)
        out["version_ms"]=statistics.median(v)
        tui=ii.Tui(run.tui_sock,timeout=120); made=tui.call("new-workspace",name="t",cols=120,rows=40)
        tree=tui.call("list-workspaces")["workspaces"]; idx=len(tree)-1; tui.call("select-workspace",index=idx)
        surf=tree[idx]["screens"][0]["panes"][0]["tabs"][0]["surface"]; time.sleep(3)
        res=os.path.join(run.root,"res.json"); tui.call("send",surface=surf,text=f"python3 {W} {BIG} {res} 6\n")
        end=time.monotonic()+240
        while not os.path.exists(res) and time.monotonic()<end: time.sleep(.2)
        v=json.load(open(res)); out["mb_s"]=statistics.median(v[1:]); out["cpu_output_s"]=cpu()-c0; out["errors"]=run.errors
    except Exception as e: out["failed"]=repr(e)[:300]
    finally: run.stop()
    print("SPEED "+json.dumps({"arm":ARM,"round":R,**{k:(round(x,3) if isinstance(x,float) else x) for k,x in out.items()}}),flush=True)
    raise SystemExit
ii.run_count=one; rows=[]
for R in range(rounds):
    order=arms if R%2==0 else arms[::-1]
    for ARM in order:
        ARM,D,E=(ARM.split("=",2)+["",""])[:3]
        os.environ.pop("MALLOC_CONF",None); os.environ.pop("MEASURE_MI",None)
        if E: os.environ["MALLOC_CONF" if D=="je" else "MEASURE_MI"]=E
        sys.argv=["ii","--acpmux",f"{root}/fixed/acpmux","--tui",f"{root}/{D}/cmux-tui","--counts","40","--idle-child-secs","120","--evict-idle-secs","600"]
        try: ii.main()
        except SystemExit: pass
