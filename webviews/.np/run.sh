set -e
cd webviews
OUT=${FAST_CHECKS_OUT:-$(pwd)/.np/out}; mkdir -p $OUT
(bun run typecheck 2>&1 | grep -iE "NoticePlacement|error" | head -20) || true
NP_OUT=$OUT bun test ./.np/capture.test.ts 2>&1 | tail -20
ls $OUT | head -40
