import re,sys
f=open(sys.argv[1]).read().split('## Hot Functions (Self Time)')[1].split('\n## ')[0]
g={}
for l in f.splitlines():
    c=[x.strip() for x in l.split('|')]
    if len(c)<8 or not c[2] or c[2][0] not in '0123456789': continue
    v=c[2]; ms=float(v[:-2])/1000 if v.endswith('us') or v.endswith('µs') else float(v[:-2]) if v.endswith('ms') else float(v[:-1])*1000
    loc=c[6]
    k='sim' if '/sim/' in loc else 'product' if '/webviews/src/' in loc else 'native/other'
    g[k]=g.get(k,0)+ms
print({k:round(v) for k,v in g.items()})
