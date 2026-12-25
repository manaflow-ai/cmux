command -v cargo >/dev/null || ./scripts/install-rust-ci.sh >/dev/null; export PATH="$HOME/.cargo/bin:$PATH"; cd cmux-tui; t=$(mktemp -d); export t
for p in acpmux-tui cmux-tui-lib cmux-host; do cargo tree --locked -p $p -e normal,build,dev --target x86_64-unknown-linux-gnu -f '{p}|{f}' --prefix none 2>$t/$p.err | sed 's/ (\*)$//' | sort -u > $t/$p.txt; wc -l $t/$p.txt; done
python3 - <<'P'
import os
t=os.environ["t"]+"/"
D={}
for p in ("acpmux-tui","cmux-tui-lib","cmux-host"):
    d={}
    for l in open(t+p+".txt"):
        a,_,f=l.rstrip("\n").partition("|"); d.setdefault(a.split(" (")[0],set()).add(f)
    D[p]=d
for a,b in (("acpmux-tui","cmux-tui-lib"),("acpmux-tui","cmux-host"),("cmux-tui-lib","cmux-host")):
    s=[k for k in D[a] if k in D[b] and D[a][k]!=D[b][k]]
    print(a,b,"shared",len(set(D[a])&set(D[b])),"different features",len(s))
    for k in s: print("   ",k,[",".join(sorted(set(",".join(x).split(","))-set(",".join(y).split(",")))) for x,y in ((D[a][k],D[b][k]),(D[b][k],D[a][k]))])
P
