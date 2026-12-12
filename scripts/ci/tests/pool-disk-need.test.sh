#!/usr/bin/env bash
# scripts/ci/pool-disk-need.sh: a package leg asks the pool VM's disk-floor hook for its own need.
# df is a stub reading $TMP/free; the hook is a stub that records its environment and may free space.
# - off a pool VM (no hook): ok, the hook never runs;
# - enough free: the hook never runs;
# - short, and the hook frees enough: the hook ran "started" with this leg's need as job and floor bytes;
# - short, and the hook frees too little: a ::warning:: with the numbers, exit 0 all the same;
# - on a pool VM the need is declared in bytes to CMUX_JOB_NEED_FILE for the meter, enough free or not; off one, not;
# - a bad argument: exit 2.
# --r2 (curl is a stub serving $TMP/r2/objects/KEY.tar.gz sizes and $TMP/r2/latest/PREFIX pointers):
# - the need is the object's size x 4 + headroom, from KEY or else the first prefix whose pointer resolves;
# - enough free: exit 0, the hook never runs; short and the hook frees enough: exit 0;
# - still short: an ::error:: titled pool-disk-short naming "No space left on device", exit 75;
# - no object, or not a pool VM: exit 0 unchecked; a declared need already larger is kept.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }
script="$ROOT/scripts/ci/pool-disk-need.sh"

mkdir -p "$TMP/bin"
cat > "$TMP/bin/df" <<EOF
#!/usr/bin/env bash
case "\$*" in
  *--output=iavail*fake-compiler-temp*) printf 'IAvail\\n0\\n'; exit 0 ;;
  *--output=iavail*) printf 'IAvail\\n100\\n'; exit 0 ;;
  *fake-workspace*) printf 'Avail\\n12884901888\\n'; exit 0 ;;
esac
printf 'Avail\n%s\n' "\$(cat "$TMP/free")"
EOF
cat > "$TMP/hook" <<EOF
#!/usr/bin/env bash
printf '%s %s %s %s\n' "\$1" "\$CMUX_DISK_JOB_BYTES" "\$CMUX_DISK_FLOOR_BYTES" "\$CMUX_DISK_START_WAIT" > "$TMP/called"
[ ! -f "$TMP/freed" ] || cp "$TMP/freed" "$TMP/free"
EOF
chmod +x "$TMP/bin/df" "$TMP/hook"
G=$((1 << 30))

run() { # <hook path> <need gib>: stdout+stderr to $TMP/log, status to $TMP/status
  rm -f "$TMP/called" "$TMP/need"; : > "$TMP/summary"
  set +e
  PATH="$TMP/bin:$PATH" CMUX_JOB_NEED_FILE="$TMP/need" CMUX_DISK_FLOOR_HOOK="$1" GITHUB_STEP_SUMMARY="$TMP/summary" bash "$script" "$2" > "$TMP/log" 2>&1
  echo $? > "$TMP/status"
  set -e
}

echo $((10 * G)) > "$TMP/free"; rm -f "$TMP/freed"
run "$TMP/no-such-hook" 45
[[ "$(cat "$TMP/status")" == 0 ]] || fail "no hook: exit $(cat "$TMP/status")"
[[ ! -e "$TMP/called" ]] || fail "no hook: something ran"
grep -q 'not a pool VM' "$TMP/log" || fail "no hook: $(cat "$TMP/log")"
[[ ! -e "$TMP/need" ]] || fail "no hook: declared a need off a pool VM"

echo $((60 * G)) > "$TMP/free"
run "$TMP/hook" 45
[[ ! -e "$TMP/called" ]] || fail "enough free: the hook ran"
grep -q '60.0 GiB free.*45 GiB: ok' "$TMP/log" || fail "enough free: $(cat "$TMP/log")"
[[ "$(cat "$TMP/need" 2>&1)" == "$((45 * G))" ]] || fail "enough free: need file $(cat "$TMP/need" 2>&1)"

echo $((20 * G)) > "$TMP/free"; echo $((50 * G)) > "$TMP/freed"
run "$TMP/hook" 45
[[ "$(cat "$TMP/called")" == "started $((45 * G)) $((45 * G)) 180" ]] || fail "short: hook got $(cat "$TMP/called" 2>&1)"
grep -q '20.0 -> 50.0 GiB free.*: ok' "$TMP/log" || fail "short, freed: $(cat "$TMP/log")"
! grep -q '::warning::' "$TMP/log" || fail "short, freed: warned"
grep -q ', ok' "$TMP/summary" || fail "short, freed: summary $(cat "$TMP/summary")"

echo $((20 * G)) > "$TMP/free"; echo $((30 * G)) > "$TMP/freed"
run "$TMP/hook" 45
[[ "$(cat "$TMP/status")" == 0 ]] || fail "still short: exit $(cat "$TMP/status")"
grep -q '::warning::.*20.0 -> 30.0 GiB free.*need 45 GiB' "$TMP/log" || fail "still short: $(cat "$TMP/log")"
grep -q ', short' "$TMP/summary" || fail "still short: summary $(cat "$TMP/summary")"
[[ "$(cat "$TMP/need" 2>&1)" == "$((45 * G))" ]] || fail "still short: need file $(cat "$TMP/need" 2>&1)"

echo $((149 * G)) > "$TMP/free"
GITHUB_WORKSPACE="$TMP/fake-workspace" TMPDIR="$TMP/fake-compiler-temp" run "$TMP/no-such-hook" 45
[[ "$(cat "$TMP/status")" == 0 ]] || fail "audit-only check must not change policy"
grep -q '149.0 GiB free on /' "$TMP/log" || fail "root evidence missing"
grep -q 'workspace reports 12.0 GiB free, below this leg' "$TMP/log" || fail "workspace pressure hidden by root"
grep -q 'compiler-temp has no free bytes or inodes' "$TMP/log" || fail "compiler temp inode exhaustion missing"
[[ ! -e "$TMP/called" ]] || fail "non-pool host unexpectedly called cleanup"

run "$TMP/hook" lots
[[ "$(cat "$TMP/status")" == 2 ]] || fail "bad argument: exit $(cat "$TMP/status")"

cat > "$TMP/bin/curl" <<EOF
#!/usr/bin/env bash
url="\${@: -1}"; name="\${url##*/}"
case "\$url" in
  */objects/*) f="$TMP/r2/objects/\$name"; [ -f "\$f" ] || exit 22
    printf 'HTTP/1.1 200 OK\r\nContent-Length: %s\r\n\r\n' "\$(cat "\$f")" ;;
  */latest/*) f="$TMP/r2/latest/\$name"; [ -f "\$f" ] || exit 22; cat "\$f" ;;
  *) exit 22 ;;
esac
EOF
cat > "$TMP/bin/zstd" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$TMP/bin/curl" "$TMP/bin/zstd"
mkdir -p "$TMP/r2/objects" "$TMP/r2/latest"
r2run() { # <hook path> <args...>
  rm -f "$TMP/called"; : > "$TMP/summary"
  set +e
  PATH="$TMP/bin:$PATH" CMUX_JOB_NEED_FILE="$TMP/need" CMUX_DISK_FLOOR_HOOK="$1" GITHUB_STEP_SUMMARY="$TMP/summary" \
    CI_CACHE_R2_PUBLIC_URL=https://r2.test RUNNER_OS=Linux RUNNER_ARCH=X64 bash "$script" --r2 "${@:2}" > "$TMP/log" 2>&1
  echo $? > "$TMP/status"
  set -e
}
# The incident: a 5.36 GB delta, ~17 GiB free after the clean, 4 GiB headroom: need 24 GiB, short.
echo 5360000000 > "$TMP/r2/objects/ws-old.tar.gz"
echo ws-old > "$TMP/r2/latest/ws-"
echo $((17 * G)) > "$TMP/free"; echo $((17 * G)) > "$TMP/freed"; rm -f "$TMP/need"
r2run "$TMP/hook" 4 ws-new base- ws-
[[ "$(cat "$TMP/status")" == 75 ]] || fail "r2 short: exit $(cat "$TMP/status"): $(cat "$TMP/log")"
grep -q 'ws-old is 5360000000 bytes; x4 + 4 GiB headroom = 24 GiB' "$TMP/log" || fail "r2 short: $(cat "$TMP/log")"
grep -q '::error title=pool-disk-short::.*17.0 -> 17.0 GiB free.*need 24 GiB.*No space left on device' "$TMP/log" \
  || fail "r2 short: no error line: $(cat "$TMP/log")"
[[ -e "$TMP/called" ]] || fail "r2 short: the hook never ran"
[[ "$(cat "$TMP/need")" == "$((5360000000 * 4 + 4 * G))" ]] || fail "r2 short: need file $(cat "$TMP/need")"
grep -q 'short: ended' "$TMP/summary" || fail "r2 short: summary $(cat "$TMP/summary")"

echo $((17 * G)) > "$TMP/free"; echo $((40 * G)) > "$TMP/freed"
r2run "$TMP/hook" 4 ws-new base- ws-
[[ "$(cat "$TMP/status")" == 0 ]] || fail "r2 freed: exit $(cat "$TMP/status"): $(cat "$TMP/log")"
grep -q '17.0 -> 40.0 GiB free.*need 24 GiB: ok' "$TMP/log" || fail "r2 freed: $(cat "$TMP/log")"

echo 1000000000 > "$TMP/r2/objects/ws-new.tar.zst"; echo $((30 * G)) > "$TMP/free"; echo $((45 * G)) > "$TMP/need"
r2run "$TMP/hook" 4 ws-new ws-
[[ "$(cat "$TMP/status")" == 0 ]] || fail "r2 exact key: exit $(cat "$TMP/status")"
grep -q 'ws-new is 1000000000 bytes; x4 + 4 GiB headroom = 8 GiB' "$TMP/log" || fail "r2 exact key: $(cat "$TMP/log")"
[[ ! -e "$TMP/called" ]] || fail "r2 exact key: the hook ran with room"
[[ "$(cat "$TMP/need")" == "$((45 * G))" ]] || fail "r2: lowered the declared need to $(cat "$TMP/need")"

echo $((1 * G)) > "$TMP/free"
r2run "$TMP/hook" 4 ws-gone nothing-
[[ "$(cat "$TMP/status")" == 0 ]] || fail "r2 no object: exit $(cat "$TMP/status")"
grep -q 'no R2 object size' "$TMP/log" || fail "r2 no object: $(cat "$TMP/log")"
r2run "$TMP/no-such-hook" 4 ws-old
[[ "$(cat "$TMP/status")" == 0 ]] || fail "r2 off the pool: exit $(cat "$TMP/status")"
r2run "$TMP/hook" four ws-old
[[ "$(cat "$TMP/status")" == 2 ]] || fail "r2 bad argument: exit $(cat "$TMP/status")"

echo "pool-disk-need: ok"
