import subprocess,os,re,sys,time
f,name,n=sys.argv[1],sys.argv[2],int(sys.argv[3]); red=0; w=[]; env={k:v for k,v in os.environ.items() if k!="BUN_OPTIONS"}
subprocess.run("which npm node; node --version; nproc; free -m | sed -n 2p",shell=True)
for i in range(n):
    t=time.time(); q=subprocess.run(["bun","test","--timeout=120000","./"+f]+(["-t",name] if name else []),cwd="cloud-ts",env=env,capture_output=True,text=True,errors="replace"); o=q.stdout+q.stderr; w.append(round(time.time()-t))
    bad=[l for l in o.splitlines() if l.startswith("(fail)")]; red+=q.returncode!=0
    if bad: print("RP red",i,sorted(set(bad)),flush=True)
print(f"RP {sys.argv[4]} {f} [{name or 'whole file'}] red {red} of {n}, seconds {min(w)} to {max(w)}",flush=True)
