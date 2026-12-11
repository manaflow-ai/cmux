#!/usr/bin/env bash
# base-autofix-repair.sh pulls the Swift 6.2 image again when a pull fails partway through unpacking a
# layer. Base autofix run 46298440468 failed in its CI target graph and autofix jobs, on two runners,
# with containerd's "failed to Lchown ... no such file or directory" from a single `docker run`, and
# nothing wrong in the base.
# guard-inputs: scripts/cmux-next/base-autofix-repair.sh
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
script="$here/../base-autofix-repair.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

mkdir -p "$tmp/bin" "$tmp/repo"
# A fake docker: no image is present until a pull succeeds; the first FAKE_PULL_FAILS pulls fail the
# way the runner's did. run prints a package dump.
cat > "$tmp/bin/docker" <<'DOCKER'
#!/usr/bin/env bash
echo "docker $1 $2" >> "$FAKE_CALLS"
case "$1 $2" in
  "image inspect") [[ -e "$FAKE_STATE/pulled" ]] ;;
  "pull -q")
    n=$(( $(cat "$FAKE_STATE/pulls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_STATE/pulls"
    if (( n <= FAKE_PULL_FAILS )); then
      echo 'failed to register layer: failed to Lchown "/var/lib/containerd/x/usr/lib/liblldb.so.17.0.0" for UID 0, GID 0: no such file or directory' >&2
      exit 1
    fi
    touch "$FAKE_STATE/pulled" ;;
  run*) [[ -e "$FAKE_STATE/pulled" ]] || { echo "docker: failed to extract layer" >&2; exit 125; }; echo '{"name":"CmuxNext"}' ;;
esac
DOCKER
cat > "$tmp/bin/sleep" <<'SLEEP'
#!/usr/bin/env bash
echo "sleep $*" >> "$FAKE_CALLS"
SLEEP
# The repair itself only records the package dump it was handed.
cat > "$tmp/autofix" <<'AUTOFIX'
#!/usr/bin/env bash
prev=
for a; do [[ "$prev" == --package-dump ]] && cp "$a" "$FAKE_STATE/dump.json"; prev="$a"; done
exit 0
AUTOFIX
chmod +x "$tmp/bin/docker" "$tmp/bin/sleep" "$tmp/autofix"

run() { # FAILS: pulls that fail before one succeeds
  rm -rf "$tmp/state"; mkdir -p "$tmp/state"; : > "$tmp/calls"
  PATH="$tmp/bin:$PATH" FAKE_CALLS="$tmp/calls" FAKE_STATE="$tmp/state" FAKE_PULL_FAILS="$1" \
    GRAPH=true CMUX_BASE_AUTOFIX_SCRIPT="$tmp/autofix" "$script" "$tmp/repo" >"$tmp/out" 2>&1
}

run 2 || { cat "$tmp/out" >&2; fail "two failed pulls then a good one should dump the package"; }
grep -q CmuxNext "$tmp/state/dump.json" || fail "the dump did not reach the repair"
[[ "$(grep -c '^docker pull' "$tmp/calls")" == 3 ]] || fail "expected 3 pulls: $(cat "$tmp/calls")"
grep -q 'try 2 of 3' "$tmp/out" || fail "each failed try should say so"
grep -q '^sleep 10$' "$tmp/calls" || fail "the first retry should wait 10 s"
grep -q '^sleep 20$' "$tmp/calls" || fail "the second retry should wait 20 s"

run 0 || fail "a first good pull should pass"
[[ "$(grep -c '^docker pull' "$tmp/calls")" == 1 ]] || fail "one pull expected when it works"
grep -q '^sleep' "$tmp/calls" && fail "no wait when the pull works"

if run 3; then fail "three failed pulls should fail the repair"; fi
grep -q 'could not pull the Swift 6.2 image after 3 tries' "$tmp/out" || fail "the final error should name the tries"
grep -q '^docker run' "$tmp/calls" && fail "no docker run after the pull gave up"
grep -q '^sleep 30$' "$tmp/calls" && fail "no wait after the last try"

echo "ok: base-autofix-repair pulls the Swift image again after a failed unpack"
