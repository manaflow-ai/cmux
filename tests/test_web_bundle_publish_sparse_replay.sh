#!/usr/bin/env bash
# Run: bash tests/test_web_bundle_publish_sparse_replay.sh (from the repo root, after a commit: it clones HEAD).
# Detector for run 48499994555 (gen-github-refs-wasm.mjs ENOENT: the crate was outside the sparse set).
# Replays cmux-next-web-bundle-publish.yml's build checkout (sparse patterns, then the "Add the rest" and cargo steps) at HEAD in a
# worktree of this repository, then checks the crate gen-github-refs-wasm.mjs reads and every cargo workspace member are present.
set -euo pipefail
src=$(git rev-parse --show-toplevel); cd "$src"; W=.github/workflows/cmux-next-web-bundle-publish.yml
tmp=$(mktemp -d); trap 'git -C "$src" worktree remove --force "$tmp/r" 2>/dev/null; rm -rf "$tmp"' EXIT
python3 - "$W" "$tmp" <<'PY'
import sys, yaml
steps=[s for j in yaml.safe_load(open(sys.argv[1]))["jobs"].values() for s in j.get("steps",[])]
co=next(s for s in steps if s.get("name")=="Check out the source key's dirs")
ex=next(s for s in steps if s.get("name")=="Add the rest of the source key's inputs")
open(sys.argv[2]+"/patterns","w").write(co["with"]["sparse-checkout"])
open(sys.argv[2]+"/expand.sh","w").write(ex["run"])
# The step after it adds the cmux-tui workspace members and path dependencies cargo loads (#79848).
cg=next((s for s in steps if s.get("name")=="Add the cmux-tui workspace cargo loads"),None)
open(sys.argv[2]+"/cargo.sh","w").write(cg["run"] if cg else "")
PY
# A worktree, not a clone: it shares this repository's objects and its promisor remote, so a blob the CI partial
# clone never fetched is fetched lazily. A file:// --filter clone copied every object and was killed; a --shared
# clone could not fetch one (run 48903647110: "could not fetch 4c86e40a from promisor remote", exit 128).
git worktree add -q --detach --no-checkout "$tmp/r" HEAD
cd "$tmp/r"
grep -v '^\s*#' "$tmp/patterns" | git sparse-checkout set --no-cone --no-sparse-index --stdin
git checkout -q --force HEAD
bash -e "$tmp/expand.sh"
bash -e "$tmp/cargo.sh"
test -d cmux-tui/crates/cmux-github-refs/src || { echo "FAIL: crate missing"; exit 1; }
python3 - <<'PY'
import tomllib, glob, os
ws=tomllib.load(open("cmux-tui/Cargo.toml", "rb"))["workspace"]
ex={os.path.normpath("cmux-tui/"+e) for e in ws.get("exclude",[])}
miss=[]
for m in ws["members"]:
    hits=glob.glob("cmux-tui/"+m+"/Cargo.toml")
    if not hits and "*" not in m: miss.append(m)
print("workspace members present; missing:", miss)
assert not miss
PY
# Every path the build's generators declare (web-bundle-key.py generator_inputs) is on disk.
python3 - <<'PY'
import importlib.util, subprocess
spec = importlib.util.spec_from_file_location("k", "scripts/cmux-next/web-bundle-key.py")
k = importlib.util.module_from_spec(spec); spec.loader.exec_module(k)
skipped = subprocess.run(["git", "ls-files", "-t", "--", *k.generator_inputs(".")], capture_output=True, text=True,
                         check=True).stdout.splitlines()
left = [l for l in skipped if l.startswith("S ")]
assert not left, left[:10]
print("generator inputs on disk")
PY
echo "sparse replay: ok"
