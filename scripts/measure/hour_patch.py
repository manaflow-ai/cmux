"""Proof only: hour_patch.py harness | counter"""
import sys
def sub(path,*pairs):
    s=open(path).read()
    for a,b in pairs:
        assert s.count(a)==1,(path,s.count(a),a[:90]); s=s.replace(a,b)
    open(path,"w").write(s)
if sys.argv[1]=="harness":
    sub("scripts/measure/infinite-items.py",
('''        a, rnd = self.args, random.Random(self.count * 1000 + number)
''','''        a, rnd = self.args, random.Random(self.count * 1000 + number + 1000003 * int(os.environ.get("RUN_SEED", "0")))
'''),
('''            if step < a.switches and self.workspaces:
                try:
                    tui.call("select-workspace"''','''            if step % 8 == 0:
                self.hour(number, f"step {step}" + (" switch" if step < a.switches else "") + (" tabs" if step < a.tab_cycles else "") + (" revisit" if step < a.revisits else ""))
            if step < a.switches and self.workspaces:
                try:
                    tui.call("select-workspace"'''),
('''        for sid in self.archived[:3]:
            try:
                acp.call("_acpmux/archive", {"sessionId": sid, "archived": False})''','''        self.hour(number, "steps over")
        for sid in self.archived[:3]:
            try:
                acp.call("_acpmux/archive", {"sessionId": sid, "archived": False})'''),
('''        self.park_idle()
        if a.sleep > 0:''','''        self.park_idle()
        self.hour(number, "work over, before sleep")
        if a.sleep > 0:'''),
('''        self.advance_day_clock()
        return self.turns
''','''        self.hour(number, "after sleep")
        self.advance_day_clock()
        for k in range(4):
            self.hour(number, f"clock a day on +{3 * k} s")
            time.sleep(3)
        return self.turns

    def hour(self, day, what):
        pid = self.top["tui"]; row = {}
        for line in open(f"/proc/{pid}/smaps_rollup", "rb"):
            if line.startswith((b"Anonymous:", b"LazyFree:")): row[line.split(b":")[0].decode().lower()] = int(line.split()[1]) // 1024
        row["thr"] = len(os.listdir(f"/proc/{pid}/task"))
        try:
            d = json.load(open(os.environ["MI_LIVE"] + f".{pid}")); mi = d["mi"]
            cur = lambda k: round((mi.get(k) or {}).get("current", 0) / 1048576, 1)
            row.update(live=round(sum(d["bytes"]) / 1048576, 1), blocks=sum(d["blocks"]), committed=cur("committed"), reserved=cur("reserved"),
                       purged=round((mi.get("purged") or {}).get("total", 0) / 1048576), pages=(mi.get("pages") or {}).get("current"),
                       abandoned=(mi.get("pages_abandoned") or {}).get("current"), theaps=(mi.get("theaps") or mi.get("threads") or {}).get("current"))
            self.last_mi = d
        except (KeyError, OSError, ValueError) as e:
            row["mi"] = repr(e)[:80]
        prev = getattr(self, "prev_anon", row["anonymous"]); self.prev_anon = row["anonymous"]
        print(f"HOUR {self.count} day={day} {what} jump={row['anonymous'] - prev:+d} {json.dumps(row)}", flush=True)
        if abs(row["anonymous"] - prev) >= 15 or what == "after sleep":
            print(f"HOURBINS {self.count} day={day} {what} {json.dumps(getattr(self, 'last_mi', {}))}", flush=True)
            regions, name, size = {}, "", 0
            for line in open(f"/proc/{pid}/smaps"):
                f = line.split()
                if "-" in f[0] and not f[0].endswith(":"):
                    lo, hi = (int(x, 16) for x in f[0].split("-")); size = (hi - lo) >> 10; name = f[5] if len(f) > 5 else ""
                    name = "file" if name.startswith("/") else name or ("bare " + next(t for lim, t in ((16, "to16K"), (132, "to132K"), (1024, "to1M"), (8192, "to8M"), (65535, "to64M"), (1 << 40, "64M+")) if size <= lim))
                elif f[0] == "Anonymous:" and int(f[1]):
                    r = regions.setdefault(name[:40], [0, 0, 0]); r[0] += 1; r[1] += size; r[2] += int(f[1])
            print(f"HOURMAP {self.count} day={day} {what} " + json.dumps({k: {"n": v[0], "size_mb": v[1] >> 10, "anon_mb": round(v[2] / 1024, 1)} for k, v in sorted(regions.items(), key=lambda kv: -kv[1][2])[:10]}), flush=True)
'''))
else:
    p="cmux-tui/crates/cmux-tui/src/bin/cmux-tui.rs"
    sub(p,("static ALLOC: mimalloc::MiMalloc = mimalloc::MiMalloc;",'''static ALLOC: Counted = Counted;
use std::alloc::GlobalAlloc as _;
struct Counted;
static LIVE_BYTES: [std::sync::atomic::AtomicI64; 40] = [const { std::sync::atomic::AtomicI64::new(0) }; 40];
static LIVE_BLOCKS: [std::sync::atomic::AtomicI64; 40] = [const { std::sync::atomic::AtomicI64::new(0) }; 40];
fn count(size: usize, sign: i64) {
    let bin = (usize::BITS - size.max(1).leading_zeros()).min(39) as usize;
    LIVE_BYTES[bin].fetch_add(sign * size as i64, std::sync::atomic::Ordering::Relaxed);
    LIVE_BLOCKS[bin].fetch_add(sign, std::sync::atomic::Ordering::Relaxed);
}
// SAFETY: every call goes to mimalloc unchanged; the counters allocate nothing.
unsafe impl std::alloc::GlobalAlloc for Counted {
    unsafe fn alloc(&self, l: std::alloc::Layout) -> *mut u8 { count(l.size(), 1); unsafe { mimalloc::MiMalloc.alloc(l) } }
    unsafe fn alloc_zeroed(&self, l: std::alloc::Layout) -> *mut u8 { count(l.size(), 1); unsafe { mimalloc::MiMalloc.alloc_zeroed(l) } }
    unsafe fn dealloc(&self, p: *mut u8, l: std::alloc::Layout) { count(l.size(), -1); unsafe { mimalloc::MiMalloc.dealloc(p, l) } }
    unsafe fn realloc(&self, p: *mut u8, l: std::alloc::Layout, n: usize) -> *mut u8 { count(l.size(), -1); count(n, 1); unsafe { mimalloc::MiMalloc.realloc(p, l, n) } }
}
unsafe extern "C" { fn mi_stats_get_json(size: usize, buf: *mut std::ffi::c_char) -> *mut std::ffi::c_char; }
fn report_live() {
    let Some(at) = std::env::var_os("MI_LIVE") else { return };
    let _ = std::thread::Builder::new().name("mi-live".into()).spawn(move || {
        let mut path = at; path.push(format!(".{}", std::process::id()));
        let mut tmp = path.clone(); tmp.push("~");
        let mut buf = vec![0u8; 1 << 20];
        loop {
            // SAFETY: the buffer is ours and its size is given.
            unsafe { mi_stats_get_json(buf.len() - 1, buf.as_mut_ptr().cast()) };
            let end = buf.iter().position(|b| *b == 0).unwrap_or(0);
            let read = |a: &[std::sync::atomic::AtomicI64; 40]| a.iter().map(|v| v.load(std::sync::atomic::Ordering::Relaxed).to_string()).collect::<Vec<_>>().join(",");
            let body = format!("{{\\"bytes\\":[{}],\\"blocks\\":[{}],\\"mi\\":{}}}", read(&LIVE_BYTES), read(&LIVE_BLOCKS), String::from_utf8_lossy(&buf[..end]));
            if std::fs::write(&tmp, body).is_ok() { let _ = std::fs::rename(&tmp, &path); }
            std::thread::sleep(std::time::Duration::from_millis(400));
        }
    });
}'''),
("        mi_option_set(MI_OPTION_ARENA_RESERVE, 64 * 1024);\n    }\n","        mi_option_set(MI_OPTION_ARENA_RESERVE, 64 * 1024);\n    }\n    report_live();\n"))
