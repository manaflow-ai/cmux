"""Proof only. harness: extra lines. jemalloc: the musl binaries on jemalloc, writing their live bytes to $JE_STATS.<pid>."""
import re, subprocess, sys
def sub(path, *pairs):
    s=open(path).read()
    for a,b in pairs:
        assert s.count(a)==1,(path,s.count(a),a[:90]); s=s.replace(a,b)
    open(path,"w").write(s)
if sys.argv[1]=="harness":
    p="scripts/measure/infinite-items.py"
    sub(p,('''                if line.startswith(b"Pss:"):
                    out["pss"] = int(line.split()[1]) * 1024
                    break
''','''                if line.startswith(b"Pss:"):
                    out["pss"] = int(line.split()[1]) * 1024
                elif line.startswith((b"Pss_Anon:", b"Swap:", b"AnonHugePages:")):
                    out[line.split(b":")[0].decode().lower()] = int(line.split()[1]) * 1024
'''),('''    roles = {}
    for pid, s in after.items():
''','''    parts = {}
    for pid, s in after.items():
        q = parts.setdefault(s["role"], {"n": 0, "pss": 0, "pss_anon": 0, "swap": 0, "anonhugepages": 0})
        q["n"] += 1
        for k in ("pss", "pss_anon", "swap", "anonhugepages"):
            q[k] = round(q[k] + (s.get(k) or 0) / 1048576, 2)
        try:
            q["live"], q["active"], q["resident"] = [round(int(x) / 1048576, 2) for x in open(os.environ["JE_STATS"] + f".{pid}").read().split()]
        except (KeyError, OSError, ValueError):
            pass
    print("SELF-PARTS " + json.dumps(parts), flush=True)
    SHOT.append(1)
    for pid, s in after.items():
        if s["role"] in ("cmux-tui", "acpmux") and (len(SHOT) in (2, 3, 7, 12, 14, 15, 19, 24) or len(SHOT) > 24):
            with open(f"/proc/{pid}/smaps") as src, open(f"{os.environ['SMAPS']}/{s['role']}-{len(SHOT):02d}", "w") as dst:
                dst.write(src.read())
            names = {}
            for tid in os.listdir(f"/proc/{pid}/task"):
                try:
                    c = open(f"/proc/{pid}/task/{tid}/comm").read().strip().rstrip("0123456789")
                except OSError:
                    continue
                names[c] = names.get(c, 0) + 1
            cpu = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
            print("SELF-THREADS " + json.dumps({"shot": len(SHOT), "role": s["role"], "cpu_s": (int(cpu[11]) + int(cpu[12])) / os.sysconf("SC_CLK_TCK"), "names": dict(sorted(names.items(), key=lambda x: -x[1])[:8])}), flush=True)
    roles = {}
    for pid, s in after.items():
'''),('''        made = acp.call("session/new",''','''        began = time.monotonic()
        made = acp.call("session/new",'''),('''        self.prompt(acp, sid, self.turn_text(index, 0))
        return sid
''','''        self.prompt(acp, sid, self.turn_text(index, 0))
        FIRST.append(time.monotonic() - began)
        return sid
'''),('''        result["open_seconds"] = round(time.monotonic() - t0, 1)
''','''        result["open_seconds"] = round(time.monotonic() - t0, 1)
        f = sorted(FIRST); FIRST.clear()
        print("SELF-FIRST " + json.dumps({"n": len(f), "p50_ms": round(1000 * f[len(f) // 2], 1), "p95_ms": round(1000 * f[int(len(f) * .95)], 1)}), flush=True)
'''),('''SLOW_WAKE_S = 2.0
''','''SLOW_WAKE_S = 2.0
FIRST = []  # session/new to the first answer
SHOT = []
'''),('''        if args.open_probe > 0:
            result["open_ms"]''','''        if count >= 200:
            began, tui = time.monotonic(), Tui(run.tui_sock, timeout=300)
            for w in run.workspaces[50:]:
                try:
                    tui.call("close-workspace", workspace=w, end_terminals=True)
                except (OSError, RuntimeError, ValueError) as exc:
                    run.error("close-workspace", exc)
            left = len(tui.call("list-workspaces").get("workspaces", []))
            tui.close()
            acp = Acp(run.acp_sock, timeout=300)
            for sid in run.sessions[50:]:
                try:
                    acp.call("_acpmux/archive", {"sessionId": sid, "archived": True})
                except (OSError, RuntimeError, ValueError) as exc:
                    run.error("archive after close", exc)
            acp.close()
            shut = time.monotonic()
            print(f"SELF-CLOSED 150 of {count} in {shut - began:.0f} s, workspaces left {left}", flush=True)
            for after_s in (30, 120, 300, 900):
                time.sleep(max(0, shut + after_s - time.monotonic()))
                if after_s == 900:
                    run.advance_day_clock()
                    settle(args, run.top, run.rest_chats)
                print(f"SELF-CLOSED sample {after_s} s after", flush=True)
                idle_window(run.top, args.window, run.disks)
        if args.open_probe > 0:
            result["open_ms"]'''))
elif sys.argv[1]=="mi":
    p="cmux-tui/crates/cmux-tui/src/bin/cmux-tui.rs"
    sub(p,("        mi_option_set(MI_OPTION_ARENA_RESERVE, 64 * 1024);\n","""        mi_option_set(MI_OPTION_ARENA_RESERVE, 64 * 1024);
        for pair in std::env::var("MEASURE_MI").unwrap_or_default().split(',') {
            if let Some((id, value)) = pair.split_once(':') {
                mi_option_set(id.parse().unwrap(), value.parse().unwrap());
            }
        }
"""))
elif sys.argv[1]=="je":
    p="cmux-tui/crates/cmux-tui/src/bin/cmux-tui.rs"
    s=open(p).read(); s,n=re.subn(r"mimalloc::MiMalloc","tikv_jemallocator::Jemalloc",s); assert n>=2,n
    i=s.index("fn tune_allocator() {"); j=s.index("\n}\n",i); s=s[:i]+"fn tune_allocator() {"+s[j:]
    open(p,"w").write(s)
    p="cmux-tui/crates/cmux-tui/src/one_allocator.rs"
    s=open(p).read(); s,n=re.subn(r"fn in_mimalloc\((\w+): ([^)]*)\)([^{]*)\{.*?\n\}\n",r"fn in_mimalloc(_\1: \2)\3{\n    None\n}\n",s,flags=re.S); assert n>=1,n
    open(p,"w").write(s)
    for p in ("cmux-tui/crates/cmux-tui/Cargo.toml","cmux-tui/crates/cmux-tui-lib/Cargo.toml"):
        s=open(p).read(); a='mimalloc = { version = "0.1", default-features = false, features = ["override"] }\n'
        assert s.count(a)==1,(p,s.count(a))
        b='mimalloc = { version = "0.1", default-features = false }\n'
        if p.endswith("cmux-tui/Cargo.toml"): b+='tikv-jemallocator = { version = "0.6", features = ["unprefixed_malloc_on_supported_platforms"] }\n'
        open(p,"w").write(s.replace(a,b))
else:
    THREAD='''    let _ = std::thread::Builder::new().name("je-stats".into()).spawn(|| {
        let Some(at) = std::env::var_os("JE_STATS") else { return };
        let mut path = at; path.push(format!(".{}", std::process::id()));
        loop {
            let _ = tikv_jemalloc_ctl::epoch::advance();
            let read = |r: Result<usize, tikv_jemalloc_ctl::Error>| r.unwrap_or(0);
            let _ = std::fs::write(&path, format!("{} {} {}", read(tikv_jemalloc_ctl::stats::allocated::read()),
                read(tikv_jemalloc_ctl::stats::active::read()), read(tikv_jemalloc_ctl::stats::resident::read())));
            std::thread::sleep(std::time::Duration::from_secs(3));
        }
    });
'''
    for p in ("cmux-tui/crates/acpmux-standalone/src/main.rs","cmux-tui/crates/cmux-tui/src/bin/cmux-tui.rs"):
        s=open(p).read()
        s,n=re.subn(r"mimalloc::MiMalloc","tikv_jemallocator::Jemalloc",s); assert n>=2,(p,n)
        i=s.index("fn tune_allocator() {"); j=s.index("\n}\n",i)
        s=s[:i]+"fn tune_allocator() {\n"+THREAD+s[j+1:]
        open(p,"w").write(s)
    for p in ("cmux-tui/crates/acpmux-standalone/Cargo.toml","cmux-tui/crates/cmux-tui/Cargo.toml"):
        s=open(p).read(); i=s.index("cfg(all(target_os = \"linux\", target_env = \"musl\"))'.dependencies]"); a='mimalloc = { version = "0.1", default-features = false }\n'
        k=s.index(a,i); s=s[:k]+a+'tikv-jemallocator = { version = "0.6", features = ["stats"] }\ntikv-jemalloc-ctl = { version = "0.6", features = ["stats"] }\n'+s[k+len(a):]
        open(p,"w").write(s)
