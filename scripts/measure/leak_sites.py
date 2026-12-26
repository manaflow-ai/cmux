"""Net growth of live heap by call site: live at day 10 minus live at day 2. leak_sites.py D2.json D10.json W2to10.json [top]"""
import collections,json,re,sys
OURS=re.compile(r"(cmux|acpmux|ghostty)[a-z_]*(::|/)"); SKIP=re.compile(r"(<?alloc|<?core|<?std|<?hashbrown|dhat|<?serde|<?indexmap|tokio)[a-z_]*(::|::<)")
def load(p,depth=4):
    d=json.load(open(p)); b,k=collections.Counter(),collections.Counter()
    for pp in d["pps"]:
        if not pp.get("eb"): continue
        names=[re.sub(r"^\[?0x[0-9a-f]+\]?: ","",d["ftbl"][i]) for i in pp["fs"]]
        own=[n for n in names if OURS.search(n) and not SKIP.match(n)]
        key=" <- ".join(re.sub(r"\(.*?((crates/)?[^/]+/src/|src/)","(\\1",n)[:150] for n in (own[:depth] or names[1:3]))
        b[key]+=pp["eb"]; k[key]+=pp.get("ebk",0)
    return b,k
two,ten,win=(load(p) for p in sys.argv[1:4]); top=int(sys.argv[4]) if len(sys.argv)>4 else 16
s=lambda c:sum(c[0].values())/1e6
print(f"LEAK live day2={s(two):.2f} MB day10={s(ten):.2f} MB net per day={(s(ten)-s(two))/8:.2f} MB | allocated day 2..10 and live={s(win):.2f} MB")
net=collections.Counter({k:ten[0][k]-two[0][k] for k in set(ten[0])|set(two[0])})
for k,v in net.most_common(top): print(f"LEAK {v/1e6:+8.3f} MB {ten[1][k]-two[1][k]:+7} blk (day2 {two[0][k]/1e6:.2f}, day10 {ten[0][k]/1e6:.2f}, window {win[0][k]/1e6:.2f}) {k}")
