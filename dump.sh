cd webviews && CMUX_SEND_STREAM_DUMP=/tmp/ssm bun test test/send-stream-motion.test.ts -t "send: the spring" ; python3 - <<'PY'
import json,glob
for f in glob.glob('/tmp/ssm-*.json'):
    s=json.load(open(f)); print("DUMPFILE",f,len(s)); prev=None
    for i,x in enumerate(s):
        if prev is not None and abs(x['top']-prev['top'])>20:
            print("JUMP",i,x['phase'],round(prev['top'],1),'->',round(x['top'],1),'lag',round(prev['lag'],1),round(x['lag'],1),'t',round(x['t'],1))
        prev=x
    print("keys",list(s[0].keys()))
PY
