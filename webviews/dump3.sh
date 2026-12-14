CMUX_SEND_STREAM_DUMP=/tmp/ssm bun test test/send-stream-motion.test.ts -t "send: the steady" > /dev/null 2>&1
python3 - <<'PY'
import json,glob,math
for f in sorted(glob.glob('/tmp/ssm-*send.json')):
    s=json.load(open(f)); print("DUMPFILE",f,len(s))
    gaps=[(x['liveGap'],i) for i,x in enumerate(s) if isinstance(x['liveGap'],(int,float)) and x['phase'] not in('send',)]
    print("MAXGAP",max(gaps) if gaps else None, "n",len(gaps))
    big=[i for g,i in gaps if g>24.5][:6]
    from collections import Counter
    print('PH',Counter(s[i]['phase'] for g,i in gaps if g>24.5))
    for i in big:
        for j in range(max(0,i-3),i+3):
            y=s[j]; print("F",j,y.get("liveRows",""),y['phase'],'top',round(y['top'],1),'st',round(y['scrollTop'],1),'fe',round(y['fromEnd'],1),'gap',y['liveGap'],'len',y['length'])
        print("--")
PY
