"""Proof only: every mimalloc dependency at 3.7.3, huge pages off (feature no_thp)."""
import re,glob,sys
PLAIN=sys.argv[1:]==["plain"]
for p in glob.glob("cmux-tui/crates/*/Cargo.toml"):
    s=open(p).read(); t=s
    t=re.sub(r'mimalloc = \{ version = "0\.1", default-features = false, features = \["v2"\] \}','mimalloc = { version = "3.7.3", default-features = false }',t)
    t=t.replace('mimalloc = { version = "0.1", default-features = false }','mimalloc = { version = "3.7.3", default-features = false, features = ["no_thp"] }').replace('mimalloc = { version = "0.1", default-features = false, optional = true }','mimalloc = { version = "3.7.3", default-features = false, optional = true }')
    t=t.replace('libmimalloc-sys = { version = "0.1"','libmimalloc-sys = { version = "3.7.3"').replace('libmimalloc-sys = { version = "3.7.3", default-features = false, features = ["v2"] }','libmimalloc-sys = { version = "3.7.3", default-features = false }')
    if PLAIN: t=t.replace(', features = ["no_thp"] }',' }')
    if t!=s: open(p,"w").write(t); print(p)
