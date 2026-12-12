#!/usr/bin/env bash
# What a new build's first exec costs on macOS when its code sits in a dylib rather than the executable.
# dev-loop-ceiling daemon_restart pays ~5 ms per MB on the first exec of each new 527 MB debug cmux-tui
# (DLC-FIRST-EXEC). This builds a fat executable and a thin executable plus a dylib of the same size, copies
# each fresh (a copy is a new file to macOS), and times the first and second exec of each layout.
# Usage: first-exec-dylib.sh [MB] [ROUNDS]. Prints one JSON line, FIRST-EXEC-DYLIB {...}.
set -euo pipefail
mb=${1:-500}
rounds=${2:-3}
[ "$(uname)" = Darwin ] || { echo "first-exec-dylib: macOS only" >&2; exit 2; }
work=$(mktemp -d "${TMPDIR:-/tmp}/first-exec-dylib.XXXXXX")
trap 'rm -rf "$work"' EXIT
cd "$work"
head -c "$((mb * 1024 * 1024))" /dev/urandom > blob.bin
blob_asm='__asm__(".section __TEXT,__const\n.globl _blob\n.p2align 4\n_blob:\n.incbin \"blob.bin\"\n.text\n");
extern const unsigned char blob[];'
cat > fat.c <<EOF
$blob_asm
int main(int argc, char **argv) { (void)argv; return argc > 9 ? blob[argc] : 0; }
EOF
cat > lib.c <<EOF
$blob_asm
int cmux_touch(int i) { return i > 9 ? blob[i] : 0; }
EOF
cat > thin.c <<'EOF'
int cmux_touch(int);
int main(int argc, char **argv) { (void)argv; return cmux_touch(argc); }
EOF
cat > dl.c <<'EOF'
#include <dlfcn.h>
#include <stdio.h>
int main(int argc, char **argv) {
  void *h = dlopen(argc > 1 ? argv[1] : "libcore.dylib", RTLD_NOW);
  if (!h) { fprintf(stderr, "%s\n", dlerror()); return 1; }
  return 0;
}
EOF
t0=$(python3 -c 'import time;print(time.time())')
clang -O1 -o fat fat.c
clang -O1 -dynamiclib -install_name @rpath/libcore.dylib -o libcore.dylib lib.c
clang -O1 -o thin thin.c -L. -lcore -Wl,-rpath,@loader_path
clang -O1 -o dl dl.c
echo "first-exec-dylib: built in $(python3 -c "import time;print(round(time.time()-$t0,1))") s; sizes: $(ls -l fat thin libcore.dylib | awk '{printf "%s=%s ", $9, $5}')" >&2

python3 -I - "$work" "$rounds" "$mb" <<'PY'
import json, os, shutil, subprocess, sys, time
work, rounds, mb = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])

def timed(argv, cwd):
    t = time.monotonic()
    r = subprocess.run(argv, cwd=cwd, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    ms = round((time.monotonic() - t) * 1000, 1)
    if r.returncode not in (0,):
        return {"ms": ms, "rc": r.returncode, "err": r.stderr.strip()[-200:]}
    return ms

def fresh(name, files):
    d = os.path.join(work, name)
    os.makedirs(d)
    for f in files:
        shutil.copy2(os.path.join(work, f), os.path.join(d, f))
    return d

out = {"mb": mb, "host_os": subprocess.run(["sw_vers", "-productVersion"], capture_output=True, text=True).stdout.strip()}
cases = {}
timed([os.path.join(work, "dl"), "/usr/lib/libSystem.B.dylib"], work)  # the loader's own first exec
for i in range(rounds):
    # fat executable, new
    d = fresh(f"fat{i}", ["fat"])
    cases.setdefault("fat_first", []).append(timed(["./fat"], d))
    cases.setdefault("fat_second", []).append(timed(["./fat"], d))
    # thin executable + dylib, both new (a whole new build)
    d = fresh(f"thin{i}", ["thin", "libcore.dylib"])
    cases.setdefault("thin_both_new_first", []).append(timed(["./thin"], d))
    cases.setdefault("thin_both_new_second", []).append(timed(["./thin"], d))
    # only the dylib new, the executable already run once (a live edit that leaves the exe the same)
    d2 = os.path.join(work, f"thinlib{i}")
    os.makedirs(d2)
    os.link(os.path.join(d, "thin"), os.path.join(d2, "thin"))
    shutil.copy2(os.path.join(work, "libcore.dylib"), os.path.join(d2, "libcore.dylib"))
    cases.setdefault("thin_new_dylib_first", []).append(timed(["./thin"], d2))
    # a warm loader dlopen()ing a new dylib
    d3 = fresh(f"dl{i}", ["libcore.dylib"])
    cases.setdefault("dlopen_new_dylib_first", []).append(timed([os.path.join(work, "dl"), os.path.join(d3, "libcore.dylib")], d3))
    cases.setdefault("dlopen_new_dylib_second", []).append(timed([os.path.join(work, "dl"), os.path.join(d3, "libcore.dylib")], d3))
out["cases"] = cases
print("FIRST-EXEC-DYLIB " + json.dumps(out))
PY
