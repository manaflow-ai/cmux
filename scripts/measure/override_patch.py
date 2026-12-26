"""Proof only: C code (ghostty-vt, sqlite) allocates from mimalloc too, not from musl's malloc."""
for p in ("cmux-tui/crates/acpmux-standalone/Cargo.toml","cmux-tui/crates/cmux-tui/Cargo.toml"):
    s=open(p).read(); i=s.index("cfg(all(target_os = \"linux\", target_env = \"musl\"))'.dependencies]"); a="default-features = false"
    k=s.index("mimalloc = {",i); k=s.index(a,k); rest=s[k+len(a):]
    line=s[s.rindex("\n",0,k)+1:s.index("\n",k)]; print(p,line)
    s=s[:k]+a+', features = ["override"]'+rest if not rest.startswith(", features") else s[:k]+a+', features = ["override", '+rest[len(', features = ['):]
    open(p,"w").write(s)
