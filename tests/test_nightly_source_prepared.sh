#!/usr/bin/env bash
# Prepare once, then reuse the same exact source pack in two offline workspaces.
set -euo pipefail
script="$(cd "$(dirname "$0")/../scripts/ci" && pwd)/nightly-source.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/producer/.github" "$tmp/store" "$tmp/one" "$tmp/two" "$tmp/miss"
git -C "$tmp/producer" init -q
printf '{"sparse_checkout":["/*"]}\n' >"$tmp/producer/.github/checkout-lean.json"
printf 'tracked fixture\n' >"$tmp/producer/source.txt"
git -C "$tmp/producer" add .
git -C "$tmp/producer" -c user.email=fixture@example.invalid -c user.name=Fixture commit -qm fixture
sha="$(git -C "$tmp/producer" rev-parse HEAD)"
# A leftover local policy must not override the immutable commit's policy.
printf '{"sparse_checkout":["/*","!/source.txt"]}\n' >"$tmp/producer/.github/checkout-lean.json"
# Count real Git packing work, not merely the number of published directories.
# Hold the first pack until the second caller has reached the same-key lock.
export REAL_GIT="$(command -v git)" PACK_CALLS="$tmp/pack-calls" PACK_RELEASE="$tmp/release"
: >"$PACK_CALLS"
mkdir -p "$tmp/shim"
cat >"$tmp/shim/git" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == pack-objects ]]; then
  if [[ "${PACK_INTERRUPT:-0}" == 1 ]]; then
    printf 'interrupted fixture bytes'
  fi
  printf 'pack\n' >>"$PACK_CALLS"
  for ((i=0; i<200; i++)); do
    [[ -e "$PACK_RELEASE" ]] && break
    sleep 0.05
  done
  [[ -e "$PACK_RELEASE" ]] || exit 42
fi
exec "$REAL_GIT" "$@"
SH
chmod +x "$tmp/shim/git"
export PATH="$tmp/shim:$PATH"
GITHUB_WORKSPACE="$tmp/producer" bash "$script" prepare "$sha" "$tmp/store" >"$tmp/first.log" 2>&1 &
first=$!
for ((i=0; i<100; i++)); do
  [[ -s "$PACK_CALLS" ]] && break
  sleep 0.05
done
[[ -s "$PACK_CALLS" ]]
GITHUB_WORKSPACE="$tmp/producer" bash "$script" prepare "$sha" "$tmp/store" >"$tmp/second.log" 2>&1 &
second=$!
for ((i=0; i<100; i++)); do
  grep -q 'joining in-flight' "$tmp/second.log" && break
  if [[ "$(wc -l <"$PACK_CALLS")" -gt 1 ]]; then
    touch "$PACK_RELEASE"
    wait "$first"; wait "$second"
    echo "same-key producer repeated git pack-objects" >&2; exit 1
  fi
  sleep 0.05
done
grep -q 'joining in-flight' "$tmp/second.log"
if GITHUB_WORKSPACE="$tmp/producer" NIGHTLY_SOURCE_PREPARE_LOCK_WAIT_SECONDS=0 \
  bash "$script" prepare "$sha" "$tmp/store" >"$tmp/timeout.log" 2>&1; then
  echo "contender should have timed out while the lock is held" >&2; exit 1
fi
grep -q 'timed out joining' "$tmp/timeout.log"
touch "$PACK_RELEASE"
wait "$first"
wait "$second"
grep -q 'joined=true' "$tmp/second.log"
[[ "$(wc -l <"$PACK_CALLS")" -eq 1 ]]
[[ -z "$(find "$tmp/store/v1" -name '.singleflight-source-*' -print)" ]]
pack="$tmp/store/v1/$sha/source.pack"
[[ -s "$pack" ]]
GITHUB_WORKSPACE="$tmp/producer" bash "$script" prepare "$sha" "$tmp/store" | grep -q 'already present'
for workspace in one two; do
  GITHUB_WORKSPACE="$tmp/$workspace" bash "$script" use-prepared "$sha" "$tmp/store"
  [[ "$(git -C "$tmp/$workspace" rev-parse HEAD)" == "$sha" ]]
  grep -qx 'tracked fixture' "$tmp/$workspace/source.txt"
  [[ -s "$pack" ]]
done
printf '/*\n!/source.txt\n' >"$tmp/store/v1/$sha/sparse-checkout"
if GITHUB_WORKSPACE="$tmp/miss" bash "$script" use-prepared "$sha" "$tmp/store"; then
  echo "accepted an inconsistent sparse policy" >&2; exit 1
fi
[[ ! -e "$tmp/miss/.git" && -s "$pack" ]]
if GITHUB_WORKSPACE="$tmp/miss" bash "$script" use-prepared 0000000000000000000000000000000000000000 "$tmp/store"; then
  echo "accepted a missing source commit" >&2; exit 1
fi
echo "PASS: staged exact source is reused offline and mismatches fail closed"

# Kill an actual producer after it starts writing its pack; a retry must reclaim
# only that protocol's abandoned stage for the same SHA, then publish valid bytes.
python3 -I - "$script" "$sha" "$tmp" <<'PY'
import os
import pathlib
import signal
import subprocess
import sys
import time

script, sha, root = sys.argv[1:]
root = pathlib.Path(root)
store = root / "recovery"
(store / "v1").mkdir(parents=True)
calls = root / "interrupted-calls"
env = dict(os.environ, GITHUB_WORKSPACE=str(root / "producer"))
interrupted = dict(env, PACK_CALLS=str(calls),
                   PACK_RELEASE=str(root / "never-release"), PACK_INTERRUPT="1")
cmd = ["/bin/bash", script, "prepare", sha, str(store)]
proc = subprocess.Popen(cmd, env=interrupted, start_new_session=True,
                        stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
prefix = f".singleflight-source-{sha}."
try:
    deadline = time.monotonic() + 10
    while not calls.exists() or not calls.stat().st_size:
        if proc.poll() is not None or time.monotonic() >= deadline:
            raise AssertionError("producer failed to enter pack-objects")
        time.sleep(0.05)
    stages = list((store / "v1").glob(prefix + "*"))
    assert len(stages) == 1
    stage = stages[0]
    assert (stage / "source.pack").stat().st_size > 0
    blocked = subprocess.run(cmd, env=dict(interrupted, NIGHTLY_SOURCE_PREPARE_LOCK_WAIT_SECONDS="0"),
                             capture_output=True, text=True, timeout=10)
    assert blocked.returncode != 0 and "timed out joining" in blocked.stderr, blocked
    assert stage.exists(), "live producer's stage removed"
finally:
    if proc.poll() is None:
        os.killpg(proc.pid, signal.SIGKILL)
    proc.communicate(timeout=10)
assert stage.exists() and not (store / "v1" / sha).exists()
other = store / "v1" / (".singleflight-source-" + "0" * 40 + ".unrelated")
legacy = store / "v1" / f".source-{sha}.legacy"
other.mkdir()
legacy.mkdir()
recovered = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=30)
assert recovered.returncode == 0, recovered
assert "reclaimed abandoned source stage" in recovered.stdout, recovered
assert not stage.exists() and other.is_dir() and legacy.is_dir()
subprocess.run([os.environ["REAL_GIT"], "index-pack", str(store / "v1" / sha / "source.pack")],
               check=True, stdout=subprocess.DEVNULL, timeout=10)
print("PASS: killed producer's partial pack reclaimed; other stages preserved")
PY
