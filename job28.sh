command -v bun >/dev/null || { echo "NO BUN"; exit 97; }; [ -f zoe-own-all.txt ] || { echo "NO PATCH"; exit 98; }
F=$(sed 's#^cloud-ts/##' zoe-files4.txt | tr '\n' ' '); (cd cloud-ts; bun install --frozen-lockfile 2>&1 | tail -1); echo "cpus $(nproc) load $(cat /proc/loadavg)"
r() { for n in 1 2 3; do (cd cloud-ts; bun test $F > /tmp/z28.a.$1.$n 2>&1); echo "== $1 alone"; grep -E "^\(fail" /tmp/z28.a.$1.$n; done
for i in $(seq 1 16); do (cd cloud-ts; bun test $F > /tmp/z28.$1.$i 2>&1) & done; wait; for i in $(seq 1 16); do echo "== $1 loaded"; grep -E "^\(fail|^ *[0-9]+ (pass|fail)$" /tmp/z28.$1.$i; done; }
r with; git apply -R zoe-own-all.txt || exit 98; r base; git apply zoe-own-all.txt; r with; git apply -R zoe-own-all.txt; r base; git apply zoe-own-all.txt; echo DONE28
