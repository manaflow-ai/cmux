# Runs a tooling-tests-N step's tt- commands side by side instead of one after another (ci/steps.toml).
#
# Leo, 2026-12-02: "keep accelerating ci and just pick up whatever stats you need and build better tools for ourselves
# and the team". Each shard ran its tt- commands in a row on one core of a 15-core runner; tooling-tests-5 and -2 ended
# the linux job (pr pipeline / linux) on its slow heads, past their 300 s bound and again in the contended retry.
#
# Sourced by a shard's `run`:  . scripts/ci/tt_pool.sh; if want tt-x; then tt_run tt-x 'cmd ...'; fi; ...; tt_wait
# tt_run starts the command in the background (at most TT_POOL_JOBS at once, default a quarter of the cores, at least
# 2; TT_POOL_JOBS=1 runs them in a row again); tt_wait waits for all, prints each one's output as its own block in the
# order they were started, a line of seconds per tt- step, and returns 1 when any failed. Bash 3.2 parses it (no wait -n: the pool polls).

TT_POOL_DIR="$(mktemp -d)"
TT_POOL_NAMES=()
if [ -z "${TT_POOL_JOBS:-}" ]; then
  TT_POOL_JOBS=$(( $(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4) / 4 ))
  [ "$TT_POOL_JOBS" -ge 2 ] || TT_POOL_JOBS=2
fi

tt_run() {
  local name="$1" cmd="$2"
  while [ "$(jobs -rp | wc -l)" -ge "$TT_POOL_JOBS" ]; do
    sleep 0.2
  done
  TT_POOL_NAMES+=("$name")
  (
    set +e
    start=$SECONDS
    ( set -e; eval "$cmd" ) > "$TT_POOL_DIR/$name.log" 2>&1 < /dev/null
    rc=$?
    echo "$rc $(( SECONDS - start ))" > "$TT_POOL_DIR/$name.rc"
  ) &
}

tt_wait() {
  wait || true
  local name rc secs failed=0 summary=""
  for name in ${TT_POOL_NAMES[@]+"${TT_POOL_NAMES[@]}"}; do
    read -r rc secs < "$TT_POOL_DIR/$name.rc" 2>/dev/null || { rc=1; secs=?; }
    echo "=== $name: $([ "$rc" = 0 ] && echo passed || echo "exit $rc") in ${secs} s"
    cat "$TT_POOL_DIR/$name.log" 2>/dev/null || true
    [ "$rc" = 0 ] || failed=1
    summary+="$name ${secs}s $([ "$rc" = 0 ] && echo ok || echo FAIL); "
  done
  echo "tt-pool (${TT_POOL_JOBS} at once): ${summary:-no tt- step routed}"
  rm -rf "$TT_POOL_DIR"
  return "$failed"
}
