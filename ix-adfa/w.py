import subprocess,sys,time,os,threading,re,glob
peak={}; tot=[0]; stop=[False]
def loop():
    while not stop[0]:
        s=0
        for d in glob.glob('/proc/[0-9]*'):
            try:
                c=open(d+'/cmdline').read().split('\0')
                if not any(k in c[0]+' '.join(c[:3]) for k in ('rust-analyzer','scip-typescript','scip-go','code_index')): continue
                r=int(re.search(r'VmRSS:\s+(\d+)',open(d+'/status').read())[1])/2**20
            except Exception: continue
            s+=r; k=' '.join(x.split('/')[-1] if 'rust-an' in x else x for x in c[:6])[-90:]; peak[k]=max(peak.get(k,0),r)
        tot[0]=max(tot[0],s); time.sleep(2)
t=threading.Thread(target=loop); t.start(); b=time.time()
p=subprocess.run(['bash','-c',open(sys.argv[1]).read()]); stop[0]=True; t.join()
print('IX exit',p.returncode,'secs',round(time.time()-b),'sum rss peak GiB',round(tot[0],1))
for k,v in sorted(peak.items(),key=lambda x:-x[1])[:14]: print('IX',round(v,2),k)
for f in ('memory.peak','memory.max','memory.events'):
    try: print('IX',f,open('/sys/fs/cgroup'+open('/proc/self/cgroup').read().split('::')[1].strip()+'/'+f).read().replace('\n',' '))
    except Exception as e: print('IX',f,e)
sys.exit(p.returncode)
