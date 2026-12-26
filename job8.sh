cd cloud-ts; bun install --frozen-lockfile 2>&1 | tail -1
f() { grep -E "^\((pass|fail)\)|^ *[0-9]+ (pass|fail)|error:|^ *[-+] " | sort | uniq -c | tail -40; }
T="test/relink.test.ts test/projection-hydrate.test.ts"
echo "== after"; bun test $T 2>&1 | f; (cd .. && git apply -R zoe-src.patch) && echo reversed; echo "== base"; bun test $T 2>&1 | f; echo DONE8
