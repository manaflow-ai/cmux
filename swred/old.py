p="crates/cmux-live-sync/src/replica/put.rs"; s=open(p).read()
def sub(a,b):
    global s
    assert s.count(a)==1,a; s=s.replace(a,b)
sub("        let Some(expect) = expect else {","        if std::env::var_os(\"NEW\").is_none() { let _ = (expect, ours); gap(Gap::Taken, abs); fs::rename(tmp, abs)?; return Ok(true); }\n        let Some(expect) = expect else {")
sub("        let aside = tmp_beside(abs);\n","        if std::env::var_os(\"NEW\").is_none() { gap(Gap::Taken, abs); fs::remove_file(abs)?; return Ok(true); }\n        let aside = tmp_beside(abs);\n")
sub(".filter(same)",".filter(|m| std::env::var_os(\"NEW\").is_none() || same(m))")
open(p,"w").write(s)
