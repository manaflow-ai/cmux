import subprocess,os,time,resource,threading
def sh(c):
    q=subprocess.run(["bash","-c",c],capture_output=True,text=True,errors="replace"); print("CM",c[:70],"rc",q.returncode,"|",(q.stdout+q.stderr).strip()[-260:].replace("\n"," | "),flush=True); return q.returncode
sh("uname -nr; nproc; free -m | sed -n 2p; echo $RUNNER_NAME")
sh("bash scripts/ci/apt-ensure.sh bubblewrap"); sh("bwrap --unshare-all --ro-bind / / true")
sh("scripts/ci/ensure-bun.sh 1.4.4 /tmp/bunbin-cm"); os.environ["PATH"]="/tmp/bunbin-cm:"+os.environ["PATH"]
def tree(root):
    kids={}; pss={}
    for p in os.listdir("/proc"):
        if p.isdigit():
            try: pp=int(open(f"/proc/{p}/stat").read().rsplit(")",1)[1].split()[1]); kids.setdefault(pp,[]).append(int(p))
            except Exception: pass
    out=[root]
    for x in out: out+=kids.get(x,[])
    return out
def run(name,cores,n):
    red=0; pk=0; cpu=0; w=0
    for _ in range(n):
        t=time.time(); r0=resource.getrusage(resource.RUSAGE_CHILDREN)
        p=subprocess.Popen(["taskset","-c",cores,"python3","tests/test_cmux_code_mode_mcp.py"],stdout=open("/tmp/cm.out","w"),stderr=subprocess.STDOUT)
        while p.poll() is None and time.time()-t<150:
            s=0
            for x in tree(p.pid):
                try: s+=sum(int(l.split()[1]) for l in open(f"/proc/{x}/smaps_rollup") if l.startswith("Pss:"))
                except Exception: pass
            pk=max(pk,s); time.sleep(.05)
        if p.poll() is None: p.kill(); print('CM    stopped after 150 s',flush=True)
        p.wait(); got=[open('/tmp/cm.out').read()]; r1=resource.getrusage(resource.RUSAGE_CHILDREN); w=max(w,time.time()-t); cpu=max(cpu,r1.ru_utime+r1.ru_stime-r0.ru_utime-r0.ru_stime); red+=p.returncode!=0
        if p.returncode: print("CM   ",got[0][-400:].replace("\n"," | "),flush=True)
    print(f"CM {name} red {red} of {n}, memory peak {pk/1024:.0f} MiB, cpu {cpu:.1f} s, wall {w:.1f} s; {got[0].strip().splitlines()[-3:]}",flush=True)
n=os.cpu_count(); run(f"{n} cores",f"0-{n-1}",10)
B=[subprocess.Popen(["python3","-c","while 1: pass"]) for _ in range(2*n)]; run(f"{n} cores + {2*n} busy loops",f"0-{n-1}",10)
for b in B: b.kill()
