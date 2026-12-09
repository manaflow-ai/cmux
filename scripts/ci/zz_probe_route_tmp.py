import sys, os, json, importlib.util
from pathlib import Path
ROOT=Path(".").resolve()
sys.path.insert(0,str(ROOT/"scripts/ci"))
spec=importlib.util.spec_from_file_location("r", ROOT/"scripts/ci/fast_tier_cargo_route.py"); r=importlib.util.module_from_spec(spec); spec.loader.exec_module(r)
print("graph", None if r.graph_inputs(ROOT) is None else "ok", "inputs", r.inputs(ROOT) is not None)
try:
    import tomllib; from cargo_affected import AFFECTED_READS, RELATIVE_REF, TREE_INPUTS; print("imports ok", TREE_INPUTS)
except ImportError as e: print("importerror", e)
reg=json.loads((ROOT/r.REGISTRY).read_text())
for ws in sorted({(e.get("path") or "").rstrip("/") for e in reg["entries"] if e.get("kind")=="cargo" and e.get("path")}):
    members={m.parent.relative_to(ROOT).as_posix(): tomllib.loads(m.read_text()) for m in sorted((ROOT/ws).glob("crates/*/Cargo.toml"))+sorted((ROOT/ws).glob("crates/*/*/Cargo.toml"))}
    names={d.get("package",{}).get("name") for d in members.values()}
    print(ws, "missing pkgs:", [e.get("package") for e in reg["entries"] if e.get("kind")=="cargo" and (e.get("path") or "").rstrip("/")==ws and e.get("package") not in names])
    top=os.path.abspath(ROOT)
    for rel in members:
        for folder,dirs,files in os.walk(ROOT/rel):
            dirs[:]=[d for d in dirs if d not in ("target","node_modules",".git")]
            for f in files:
                if not f.endswith(".rs"): continue
                text=Path(folder,f).read_text(errors="replace")
                if "../" not in text: continue
                for lit in RELATIVE_REF.findall(text):
                    for anchor in (os.path.join(top, os.path.relpath(folder, ROOT)), os.path.join(top, rel)):
                        t=Path(os.path.relpath(os.path.normpath(os.path.join(anchor, lit.lstrip("/"))), top)).as_posix()
                        if t==".":
                            print("WHOLE-TREE", os.path.join(os.path.relpath(folder,ROOT),f), repr(lit), AFFECTED_READS.findall(text))
print("tree inputs exists", (ROOT/TREE_INPUTS).exists())
