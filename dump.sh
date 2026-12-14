CMUX_SEND_STREAM_DUMP=/tmp/ssm bun test test/send-stream-motion.test.ts -t "send: the spring" ; python3 - <<'PY'
import json,glob
for f in glob.glob('/tmp/ssm-*.json'):
    s=json.load(open(f)); print("DUMPFILE",f,len(s))
    n=0
    for i,x in enumerate(s):
        if i and abs(x['top']-s[i-1]['top'])>20 and x['phase']!='send' and n<4:
            n+=1
            for j in range(i-3,i+3):
                y=s[j]; print("F",j,y['phase'],'top',round(y['top'],1),'st',round(y['scrollTop'],1),'fe',round(y['fromEnd'],1),'lag',round(y['lag'],1),'len',y['length'])
            print("--")
PY
