# runs on cmux34 in the lane checkout: builds jobs 1-3 with base files embedded (jobs cannot fetch other commits)
set -euo pipefail
cd /Users/cmux/.wt/checkouts/cmux/lane--remeasure-web
J=.rmjobs
emb() { # base_sha paths... -> b64 tar of webviews-relative files at base
  local sha=$1; shift; git archive --format=tar "$sha" "$@" | gzip -9 | base64 | tr -d '\n'; }
F1=webviews/src/agent-session/acpmux/direct/sealedPages.ts
{ cat $J/pre.sh; echo "echo $(base64 < $J/sealed-bench.ts | tr -d '\n') | base64 --decode > .rm/sealed-bench.ts"
  echo "mkdir -p .rm/base .rm/head; echo $(emb 9cd41ea007c2d6d24836ce6798a77d3bc382e969 $F1) | base64 --decode | tar -xzf - -O > .rm/base/sealedPages.ts; cp src/agent-session/acpmux/direct/sealedPages.ts .rm/head/sealedPages.ts"
  echo 'for r in 1 2 3 4 5; do bun .rm/sealed-bench.ts $PWD/.rm/base/sealedPages.ts base; bun .rm/sealed-bench.ts $PWD/.rm/head/sealedPages.ts head; done; uptime'
} > $J/job1.sh
F2=webviews/src/agent-session/acpmux/conversation/moreBelow.ts
{ cat $J/pre.sh; echo "echo $(base64 < $J/morebelow-count.tsx | tr -d '\n') | base64 --decode > .rm/mb.tsx"
  echo "mkdir -p .rm/base .rm/head; echo $(emb 23282735b1cbb171d41dfabfafb659ab44954a24 $F2) | base64 --decode | tar -xzf - -O > .rm/base/moreBelow.ts; cp src/agent-session/acpmux/conversation/moreBelow.ts .rm/head/moreBelow.ts"
  echo 'for r in 1 2 3; do bun .rm/mb.tsx $PWD/.rm/base/moreBelow.ts base; bun .rm/mb.tsx $PWD/.rm/head/moreBelow.ts head; done'
  echo 'bun test src/agent-session/acpmux/conversation/moreBelow.test.tsx 2>&1 | tail -4'
} > $J/job2.sh
B3=8f1ccf0ccd39bc6497778680dd77c4bfd4b03ba7
P3=$(git diff --name-only $B3 refs/pr/84140 | grep -v -e '\.test\.ts$' | tr '\n' ' ')
{ cat $J/pre.sh; echo "cd ..; mkdir -p webviews/.rm; echo $(emb $B3 $P3) | base64 --decode > webviews/.rm/base.tgz; tar -czf webviews/.rm/head.tgz $P3; cd webviews"
  echo 'tar -tzf .rm/base.tgz'
  cat <<'EOS'
for r in 1 2 3; do
 for arm in base head; do
  (cd .. && tar -xzf webviews/.rm/$arm.tgz)
  for bn in session-store-change model-picker-search fast-hotpaths search-engine; do
   echo "### ARM=$arm ROUND=$r BENCH=$bn"
   (BUN_OPTIONS="" timeout 600 bun bench/$bn.bench.ts 2>&1 | grep -v '^\s*$' | tail -40) || echo "exit=$?"
  done
 done
done
uptime
EOS
} > $J/job3.sh
sed -i '' '/need \$1\|need() /d' $J/job4.sh 2>/dev/null || true
grep -n "need" $J/job4.sh || true
wc -c $J/job*.sh; echo "$P3"
