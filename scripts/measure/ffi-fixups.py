"""Count chained-fixup rebases/binds per section of an arm64 Mach-O dylib, and list the largest symbols' regions.
usage: fixups.py DYLIB"""
import struct, sys, subprocess, collections
p = sys.argv[1]
d = open(p, 'rb').read()
ncmds = struct.unpack_from('<I', d, 16)[0]
off = 32
segs = []; secs = []; cf = None
for _ in range(ncmds):
    cmd, sz = struct.unpack_from('<II', d, off)
    if cmd == 0x19:
        name = d[off+8:off+24].rstrip(b'\0').decode()
        vm, vs, fo, fs = struct.unpack_from('<QQQQ', d, off+24)
        nsec = struct.unpack_from('<I', d, off+64)[0]
        segs.append((name, vm, vs, fo, fs))
        so = off+72
        for i in range(nsec):
            sn = d[so:so+16].rstrip(b'\0').decode(); sg = d[so+16:so+32].rstrip(b'\0').decode()
            a, s = struct.unpack_from('<QQ', d, so+32)
            secs.append((sg, sn, a, s)); so += 80
    if cmd == 0x80000034:
        cf = struct.unpack_from('<II', d, off+8)
    off += sz
dataoff, _ = cf
so = struct.unpack_from('<I', d, dataoff+4)[0]
segcount = struct.unpack_from('<I', d, dataoff+so)[0]
rebases = collections.Counter(); binds = collections.Counter()
for i in range(segcount):
    o = struct.unpack_from('<I', d, dataoff+so+4+4*i)[0]
    if not o: continue
    b = dataoff+so+o
    size, psize, fmt, segoff, maxp, pc = struct.unpack_from('<IHHQIH', d, b)
    segname, vm, vs, fo, fs = segs[i]
    starts = struct.unpack_from('<%dH' % pc, d, b+22)
    for pg, st in enumerate(starts):
        if st == 0xFFFF: continue
        po = fo + pg*psize + st
        while True:
            v = struct.unpack_from('<Q', d, po)[0]
            isbind = v >> 63
            nxt = (v >> 51) & 0xFFF
            addr = vm + (po - fo)
            sec = next((f"{s[0]},{s[1]}" for s in secs if s[2] <= addr < s[2]+s[3]), '?')
            (binds if isbind else rebases)[sec] += 1
            if not nxt: break
            po += nxt*4
print('rebases', sum(rebases.values()), 'binds', sum(binds.values()))
for k, v in rebases.most_common(): print(' rebase', k, v)
for k, v in binds.most_common(): print(' bind', k, v)

# target classification of DATA_CONST,__const rebases
if len(sys.argv) > 2:
    tg = collections.Counter(); ptrs = []
    for i in range(segcount):
        o = struct.unpack_from('<I', d, dataoff+so+4+4*i)[0]
        if not o: continue
        b = dataoff+so+o
        size, psize, fmt, segoff, maxp, pc = struct.unpack_from('<IHHQIH', d, b)
        segname, vm, vs, fo, fs = segs[i]
        starts = struct.unpack_from('<%dH' % pc, d, b+22)
        for pg, st in enumerate(starts):
            if st == 0xFFFF: continue
            po = fo + pg*psize + st
            while True:
                v = struct.unpack_from('<Q', d, po)[0]
                nxt = (v >> 51) & 0xFFF
                if not (v >> 63):
                    t = v & 0xFFFFFFFFF
                    sec = next((f"{s[0]},{s[1]}" for s in secs if s[2] <= t < s[2]+s[3]), '?')
                    tg[sec] += 1; ptrs.append((vm+po-fo, t))
                if not nxt: break
                po += nxt*4
    print('targets', tg.most_common())
    # stride pattern: gaps between consecutive rebased addresses
    gaps = collections.Counter(b[0]-a[0] for a, b in zip(ptrs, ptrs[1:]))
    print('gaps', gaps.most_common(12))
    import bisect
    syms = []
    for line in subprocess.run(['llvm-nm-19', '-n', '--defined-only', sys.argv[2]], capture_output=True, text=True).stdout.splitlines():
        f = line.split(None, 2)
        if len(f) == 3 and f[1] in 'sSdDtT': syms.append((int(f[0], 16), f[2]))
    addrs = [s[0] for s in syms]
    per = collections.Counter()
    for a, t in ptrs:
        i = bisect.bisect_right(addrs, a) - 1
        per[syms[i][1] if i >= 0 else '?'] += 1
    for k, v in per.most_common(40): print(v, k[:150])
    # clusters: runs of rebased addresses with gaps < 4096
    cl = []; s = ptrs[0][0]; last = s; n = 1
    for a, t in ptrs[1:]:
        if a - last > 4096:
            cl.append((s, last, n)); s = a; n = 0
        last = a; n += 1
    cl.append((s, last, n))
    print('clusters (start,end,count):')
    for c in sorted(cl, key=lambda c: -c[2])[:10]:
        i = bisect.bisect_right(addrs, c[0]) - 1
        print(hex(c[0]), hex(c[1]), c[2], syms[i][1][:80])
    # sample strings in the big cluster at several offsets
    big = [x for x in ptrs if 0x1f02210 <= x[0] <= 0x2234838]
    def fileoff(addr):
        for sg in segs:
            if sg[1] <= addr < sg[1]+sg[2]: return sg[3]+addr-sg[1]
    for frac in (0, .1, .2, .3, .4, .5, .6, .7, .8, .9, .99):
        a, t = big[int(len(big)*frac)]
        ln = struct.unpack_from('<Q', d, fileoff(a)+8)[0]
        print(hex(a), ln, d[fileoff(t):fileoff(t)+min(ln, 60)])
    for needle in (b'AccountsActions', b'action.accounts.githubConnect'):
        for a, t in ptrs:
            fo_ = fileoff(t)
            if fo_ and d[fo_:fo_+len(needle)+1] == needle + d[fo_+len(needle):fo_+len(needle)+1] and struct.unpack_from('<Q', d, fileoff(a)+8)[0] == len(needle):
                print('needle', needle, hex(a))
    # rows-by-gap map along the cluster: print (start, end, gap) runs of constant gap >= 2000 entries
    run = []; 
    for (a, _), (b, _) in zip(big, big[1:]):
        run.append(b - a)
