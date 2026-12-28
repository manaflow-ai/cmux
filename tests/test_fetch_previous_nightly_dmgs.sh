#!/usr/bin/env bash
# Behavioral check for scripts/ci/fetch-previous-nightly-dmgs.py through a fake gh.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TOOL="$ROOT_DIR/scripts/ci/fetch-previous-nightly-dmgs.py"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cmux-fetch-previous.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT
mkdir -p "$TMP_DIR/bin"

# Each asset's bytes are "fixture-<id>". The listing carries the digest of those
# bytes, except asset 9, whose listed digest does not match what it serves.
digest() { printf 'sha256:%s' "$(printf 'fixture-%s' "$1" | shasum -a 256 | cut -d' ' -f1)"; }
asset() { # id name
  printf ' {"id":%s,"name":"%s","state":"uploaded","apiUrl":"https://api.example.invalid/assets/%s","digest":"%s"}' \
    "$1" "$2" "$1" "$(digest "$1")"
}
{
  printf '{"assets":[\n'
  asset 1 cmux-nightly-macos-arm64-300.dmg; printf ',\n'
  asset 2 cmux-nightly-macos-arm64-100.dmg; printf ',\n'
  asset 3 cmux-nightly-macos-x86_64-200.dmg; printf ',\n'
  asset 4 cmux-nightly-macos-arm64-200.dmg; printf ',\n'
  asset 5 cmux-nightly-macos-arm64-300-200.delta; printf ',\n'
  asset 6 cmux-nightly-macos-arm64.dmg; printf ',\n'
  asset 7 cmux-nightly-macos-arm64-50.dmg; printf ',\n'
  asset 8 cmux-rc-macos-arm64-400.dmg; printf ',\n'
  asset 10 cmux-rc-macos-arm64-410.dmg; printf ',\n'
  printf ' {"id":9,"name":"cmux-nightly-macos-universal-250.dmg","state":"uploaded","apiUrl":"https://api.example.invalid/assets/9","digest":"sha256:%064d"},\n' 0
  printf ' {"id":11,"name":"cmux-nightly-macos-universal-240.dmg","state":"uploaded","apiUrl":"https://api.example.invalid/assets/11","digest":"%s"},\n' "$(digest 11)"
  printf ' {"id":12,"name":"cmux-nightly-macos-universal-230.dmg","state":"uploaded","apiUrl":"https://api.example.invalid/assets/12","digest":"%s"},\n' "$(digest 12)"
  printf ' {"id":13,"name":"cmux-nightly-macos-universal-220.dmg","state":"starter","apiUrl":"https://api.example.invalid/assets/13","digest":"%s"}\n' "$(digest 13)"
  printf ']}\n'
} > "$TMP_DIR/release.json"

cat > "$TMP_DIR/bin/gh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
printf 'gh %s\n' "$*" >> "$CMUX_TEST_CALL_LOG"
case "$1 $2" in
  "release view")
    cat "$CMUX_TEST_RELEASE_JSON"
    ;;
  "release download")
    # Real gh resolves --pattern against the REST release object, whose embedded
    # asset list is incomplete on a release with ~1000 assets. Model the newest
    # assets being absent there even though the paginated listing has them.
    echo "no assets match the file pattern" >&2
    exit 1
    ;;
  "api "*)
    url="${*: -1}"
    id="${url##*/}"
    if [ "$id" = "12" ]; then
      echo "HTTP 502: Bad Gateway" >&2
      exit 1
    fi
    printf 'fixture-%s' "$id"
    ;;
  *)
    echo "unexpected gh call: $*" >&2
    exit 2
    ;;
esac
EOF
chmod +x "$TMP_DIR/bin/gh"
export CMUX_TEST_CALL_LOG="$TMP_DIR/calls.log"
export CMUX_TEST_RELEASE_JSON="$TMP_DIR/release.json"
# Exercise all retry attempts on fake-gh HTTP 502 without burning 2s+4s of dead wall-clock sleep.
export NIGHTLY_DELTA_FETCH_RETRY_DELAY_S="${NIGHTLY_DELTA_FETCH_RETRY_DELAY_S:-0}"
fail() { echo "FAIL: $*" >&2; exit 1; }
run_tool() { PATH="$TMP_DIR/bin:$PATH" python3 "$TOOL" --repo o/r "$@"; }

good="$(digest 4)"
bad="$(digest 2)"

run_group_basic() {
  export CMUX_TEST_CALL_LOG="$TMP_DIR/calls-basic.log"
: > "$CMUX_TEST_CALL_LOG"
run_tool --release-tag nightly --variant arm64 --exclude-build 300 --count 2 --out "$TMP_DIR/prev" >/dev/null
[ -f "$TMP_DIR/prev/cmux-nightly-macos-arm64-200.dmg" ] || fail "newest previous arm64 build was not downloaded"
[ -f "$TMP_DIR/prev/cmux-nightly-macos-arm64-100.dmg" ] || fail "second previous arm64 build was not downloaded"
[ "$(cat "$TMP_DIR/prev/cmux-nightly-macos-arm64-200.dmg")" = "fixture-4" ] || fail "downloaded bytes are not the listed asset's"
[ ! -f "$TMP_DIR/prev/cmux-nightly-macos-arm64-300.dmg" ] || fail "the current build was downloaded as a previous build"
[ ! -f "$TMP_DIR/prev/cmux-nightly-macos-arm64-50.dmg" ] || fail "more than --count builds were downloaded"
[ ! -f "$TMP_DIR/prev/cmux-nightly-macos-x86_64-200.dmg" ] || fail "another track's build was downloaded"
[ "$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG")" -eq 2 ] || fail "expected exactly two downloads"
! grep -q '^gh release download' "$CMUX_TEST_CALL_LOG" || fail "downloads must use the listed asset id, not a second name lookup"


# A retry with verified bytes already at the destination needs no asset GET.
: > "$CMUX_TEST_CALL_LOG"
run_tool --release-tag nightly --variant arm64 --exclude-build 300 --count 2 --out "$TMP_DIR/prev" >/dev/null
! grep -q '^gh api' "$CMUX_TEST_CALL_LOG" || fail "an exact retry downloaded the previous builds again"

# A read-only directory can hold the exact same objects for multiple stages.
mkdir -p "$TMP_DIR/reusable"
good="$(digest 4)"; bad="$(digest 2)"
printf 'fixture-4' > "$TMP_DIR/reusable/${good#sha256:}.dmg"
printf 'bad-cache-bytes' > "$TMP_DIR/reusable/${bad#sha256:}.dmg"
: > "$CMUX_TEST_CALL_LOG"
run_tool --release-tag nightly --variant arm64 --exclude-build 300 --count 2 \
  --out "$TMP_DIR/reused" --reuse-dir "$TMP_DIR/reusable" >/dev/null
[ "$(cat "$TMP_DIR/reused/cmux-nightly-macos-arm64-200.dmg")" = fixture-4 ] || fail "local digest hit not copied"
[ "$(cat "$TMP_DIR/reused/cmux-nightly-macos-arm64-100.dmg")" = fixture-2 ] || fail "corrupt cache did not fall back"
[ "$(cat "$TMP_DIR/reusable/${bad#sha256:}.dmg")" = bad-cache-bytes ] || fail "reused store was mutated"
[ "$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG")" -eq 1 ] || fail "expected only one download for the corrupt object"
! grep -q '/assets/4$' "$CMUX_TEST_CALL_LOG" || fail "digest hit still downloaded the exact object"
[ -z "$(find "$TMP_DIR/reused" -name '.*.reuse.*')" ] || fail "local reuse left a temporary file"

# First publish of a track: nothing to fetch, still exit 0 with an empty dir.
: > "$CMUX_TEST_CALL_LOG"
run_tool --release-tag nightly --variant x86_64 --exclude-build 200 --count 2 --out "$TMP_DIR/none" >/dev/null || fail "no previous build must not fail the job"
[ -z "$(ls -A "$TMP_DIR/none")" ] || fail "unexpected download for a track with no history"

# Deltas are optional. A digest mismatch or a failed download skips that build
# instead of failing the publish, and never leaves a partial or unverified DMG.
: > "$CMUX_TEST_CALL_LOG"
mkdir -p "$TMP_DIR/universal"
printf 'stale' > "$TMP_DIR/universal/cmux-nightly-macos-universal-230.dmg"
run_tool --release-tag nightly --variant universal --exclude-build 300 --count 3 --out "$TMP_DIR/universal" >/dev/null 2>"$TMP_DIR/universal.err" \
  || fail "an unusable previous build must not fail the job"
[ ! -e "$TMP_DIR/universal/cmux-nightly-macos-universal-250.dmg" ] || fail "a DMG with a mismatched digest was kept"
[ -f "$TMP_DIR/universal/cmux-nightly-macos-universal-240.dmg" ] || fail "a valid previous universal build was skipped"
[ ! -e "$TMP_DIR/universal/cmux-nightly-macos-universal-230.dmg" ] || fail "a failed download left a file behind"
[ ! -e "$TMP_DIR/universal/cmux-nightly-macos-universal-220.dmg" ] || fail "an incomplete upload was downloaded"
[ -z "$(ls -A "$TMP_DIR/universal" | grep -v '\.dmg$' || true)" ] || fail "temporary download files were left behind"
grep -q 'digest' "$TMP_DIR/universal.err" || fail "the digest mismatch was not reported"

# The RC channel names its immutable DMGs cmux-rc-macos-<variant>-<build>.dmg and
# must never pick up nightly assets that share the release listing shape.
: > "$CMUX_TEST_CALL_LOG"
run_tool --release-tag rc --name-prefix cmux-rc-macos- --variant arm64 --exclude-build 410 --count 2 --out "$TMP_DIR/rc" >/dev/null
[ -f "$TMP_DIR/rc/cmux-rc-macos-arm64-400.dmg" ] || fail "previous rc build was not downloaded"
[ ! -f "$TMP_DIR/rc/cmux-rc-macos-arm64-410.dmg" ] || fail "the current rc build was downloaded as a previous build"
[ -z "$(ls "$TMP_DIR/rc" | grep nightly || true)" ] || fail "nightly assets leaked into the rc track"
[ "$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG")" -eq 1 ] || fail "expected exactly one rc download"
# A duplicated listing may be a repeated page or an inconsistent snapshot.
# Exact repeats must not consume a second slot; a conflicting name must not
# reuse a stale destination or share another asset's verification verdict.
{
  printf '{"assets":[\n'
  asset 14 cmux-nightly-macos-arm64-290.dmg; printf ',\n'
  asset 15 cmux-nightly-macos-arm64-290.dmg; printf ',\n'
  asset 4 cmux-nightly-macos-arm64-200.dmg; printf ',\n'
  asset 4 cmux-nightly-macos-arm64-200.dmg; printf ',\n'
  asset 2 cmux-nightly-macos-arm64-100.dmg; printf '\n]}\n'
} > "$TMP_DIR/duplicate.json"
mkdir -p "$TMP_DIR/duplicate"
printf 'fixture-14' > "$TMP_DIR/duplicate/cmux-nightly-macos-arm64-290.dmg"
: > "$CMUX_TEST_CALL_LOG"
CMUX_TEST_RELEASE_JSON="$TMP_DIR/duplicate.json" run_tool --release-tag nightly --variant arm64 \
  --exclude-build 300 --count 2 --out "$TMP_DIR/duplicate" >/dev/null 2>"$TMP_DIR/duplicate.err"
[ ! -e "$TMP_DIR/duplicate/cmux-nightly-macos-arm64-290.dmg" ] || fail "ambiguous listed name left a stale DMG"
[ "$(cat "$TMP_DIR/duplicate/cmux-nightly-macos-arm64-200.dmg")" = fixture-4 ] || fail "identical repeat lost the asset"
[ "$(cat "$TMP_DIR/duplicate/cmux-nightly-macos-arm64-100.dmg")" = fixture-2 ] || fail "duplicate listing consumed a slot"
[ "$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG")" -eq 2 ] || fail "expected exactly two distinct valid assets"
grep -q 'conflicting release asset identities' "$TMP_DIR/duplicate.err" || fail "ambiguous listing was not reported"

}

run_group_owned() {
  export CMUX_TEST_CALL_LOG="$TMP_DIR/calls-owned.log"
# A normal trusted self-hosted release job retains verified assets by default,
# even when the next invocation's output directory has no previous files.
mkdir -p "$TMP_DIR/home"
# Use the real entrypoint with deterministic capacity for the routing fixture;
# separate assertions below exercise real cap logic with a small byte budget.
cat > "$TMP_DIR/owned-entry.py" <<'PY'
import runpy
import shutil
import sys
from unittest.mock import patch

script = sys.argv.pop(1)
sys.argv[0] = script
with patch.object(shutil, "disk_usage", return_value=shutil._ntuple_diskusage(100 << 30, 0, 100 << 30)):
    runpy.run_path(script, run_name="__main__")
PY
run_owned() {
  HOME="$TMP_DIR/home" GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=self-hosted \
    GITHUB_REPOSITORY=manaflow-ai/cmux GITHUB_EVENT_NAME=workflow_dispatch \
    PATH="$TMP_DIR/bin:$PATH" python3 "$TMP_DIR/owned-entry.py" "$TOOL" --repo manaflow-ai/cmux "$@"
}
: > "$CMUX_TEST_CALL_LOG"
run_owned --release-tag nightly --variant arm64 --exclude-build 300 --count 2 \
  --out "$TMP_DIR/first-owned" >/dev/null
[ "$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG")" -eq 2 ] || fail "cold owned job should download two DMGs"
: > "$CMUX_TEST_CALL_LOG"
run_owned --release-tag nightly --variant arm64 --exclude-build 300 --count 2 \
  --out "$TMP_DIR/second-owned" >/dev/null
! grep -q '^gh api' "$CMUX_TEST_CALL_LOG" || fail "fresh output downloaded verified local bases"
cmp -s "$TMP_DIR/first-owned/cmux-nightly-macos-arm64-200.dmg" "$TMP_DIR/second-owned/cmux-nightly-macos-arm64-200.dmg" \
  || fail "default reuse changed the bytes"
cache="$TMP_DIR/home/.cache/cmux-nightly-delta-bases-v1"
printf corrupt > "$cache/${good#sha256:}.dmg"
: > "$CMUX_TEST_CALL_LOG"
run_owned --release-tag nightly --variant arm64 --exclude-build 300 --count 2 \
  --out "$TMP_DIR/repaired-owned" >/dev/null
[ "$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG")" -eq 1 ] || fail "corrupt cached object should download exactly once"
[ "$(cat "$cache/${good#sha256:}.dmg")" = fixture-4 ] || fail "corrupt cached object was not repaired"
: > "$CMUX_TEST_CALL_LOG"
NIGHTLY_DELTA_BASE_CACHE=off run_owned --release-tag nightly --variant arm64 --exclude-build 300 --count 2 \
  --out "$TMP_DIR/disabled-owned" >/dev/null
[ "$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG")" -eq 2 ] || fail "emergency disable did not bypass local cache"
: > "$CMUX_TEST_CALL_LOG"
HOME="$TMP_DIR/home" GITHUB_ACTIONS=true RUNNER_ENVIRONMENT=self-hosted \
  GITHUB_REPOSITORY=manaflow-ai/cmux GITHUB_EVENT_NAME=pull_request \
  PATH="$TMP_DIR/bin:$PATH" python3 "$TOOL" --repo manaflow-ai/cmux \
    --release-tag nightly --variant arm64 --exclude-build 300 --count 2 --out "$TMP_DIR/pr-owned" >/dev/null
[ "$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG")" -eq 2 ] || fail "PR job used trusted release cache"

}

run_group_cap_sized() {
  export CMUX_TEST_CALL_LOG="$TMP_DIR/calls-cap-sized.log"
# A reduced byte cap exercises eviction without allocating real DMGs; a
# denied insertion must leave the last useful cached object in place.
python3 - "$TOOL" <<'PY'
import importlib.util
import shutil
import sys
import tempfile
from pathlib import Path
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("fetch_previous", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
with tempfile.TemporaryDirectory() as folder:
    base = Path(folder)
    root = base / "cache"
    root.mkdir(mode=0o700)
    source = base / "source"
    source.write_bytes(b"a" * 32)
    a = {"digest": mod.digest_of(source)}
    source2 = base / "source2"
    source2.write_bytes(b"b" * 32)
    b = {"digest": mod.digest_of(source2)}
    unrelated = root / "keep.txt"
    unrelated.write_text("keep")
    mod.CACHE_LIMIT_BYTES = 40
    mod.CACHE_RESERVE_BYTES = 10
    with patch.object(shutil, "disk_usage", return_value=shutil._ntuple_diskusage(1000, 0, 1000)):
        mod.remember_local_asset(root, a, source)
        assert mod.read_local_cache(root, a, base / "out")
        with mod.local_cache_lock(root):
            assert not mod.read_local_cache(root, a, base / "contended")
        mod.remember_local_asset(root, b, source2)
        assert not (root / mod.cache_key(a)).exists()
        assert (root / mod.cache_key(b)).is_file()
    with patch.object(shutil, "disk_usage", return_value=shutil._ntuple_diskusage(1000, 999, 1)):
        mod.remember_local_asset(root, a, source)
    assert (root / mod.cache_key(b)).is_file(), "failed insertion evicted a useful base"
    assert not (root / mod.cache_key(a)).exists()
    assert unrelated.read_text() == "keep"
print("PASS: cache contention, cap, disk reserve and eviction scope")

# A barrier proves simultaneous starts without a wall-clock performance test.
# The third object starts only after one of the two slots is available.
import threading
with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    pair = threading.Barrier(2, timeout=5)
    guard = threading.Lock()
    active = 0
    peak = 0
    seen = []

    def fake_download(asset, destination):
        global active, peak
        with guard:
            active += 1
            peak = max(peak, active)
            seen.append(asset["name"])
        try:
            if asset["name"] in ("a", "b"):
                pair.wait()
            if asset["name"] == "c":
                raise OSError("fixture transfer failure")
            destination.write_bytes(asset["name"].encode())
            return True
        finally:
            with guard:
                active -= 1

    missing = [({"name": name}, root / name) for name in ("a", "b", "c", "a")]
    with patch.object(mod, "download_asset", side_effect=fake_download):
        result = mod.fetch_missing(missing, 2)
    assert result == {root / "a": True, root / "b": True, root / "c": False}, result
    assert peak == 2, peak
    assert sorted(seen) == ["a", "b", "c"], seen
    assert not (root / "c").exists()
    assert (root / "a").read_bytes() == b"a"
    assert (root / "b").read_bytes() == b"b"

    with patch.object(mod, "download_asset", return_value=True) as fetch:
        assert mod.fetch_missing([], 2) == {}
        fetch.assert_not_called()
        assert mod.fetch_missing(missing[:1], 1) == {root / "a": True}
        fetch.assert_called_once()
print("PASS: bounded parallel misses, duplicate path coalescing, and isolated failure")
PY

# Size-incompatible bases (<50% of target DMG, e.g. pre-Chromium 165 MB RC vs
# 650 MB target) are skipped before download so CI never burns 20+ min building
# a ~94%-of-DMG delta. Assets with no listed size pass through untouched.
{
  printf '{"assets":[\n'
  printf ' {"id":41,"name":"cmux-rc-macos-universal-500.dmg","state":"uploaded","size":649000000,"apiUrl":"https://api.example.invalid/assets/41","digest":"%s"},\n' "$(digest 41)"
  printf ' {"id":42,"name":"cmux-rc-macos-universal-490.dmg","state":"uploaded","size":165000000,"apiUrl":"https://api.example.invalid/assets/42","digest":"%s"},\n' "$(digest 42)"
  printf ' {"id":43,"name":"cmux-rc-macos-universal-480.dmg","state":"uploaded","apiUrl":"https://api.example.invalid/assets/43","digest":"%s"}\n' "$(digest 43)"
  printf ']}\n'
} > "$TMP_DIR/sized.json"
: > "$CMUX_TEST_CALL_LOG"
CMUX_TEST_RELEASE_JSON="$TMP_DIR/sized.json" run_tool --release-tag rc --name-prefix cmux-rc-macos- \
  --variant universal --exclude-build 510 --target-size 650000000 --count 3 --out "$TMP_DIR/sized" \
  >"$TMP_DIR/sized.out"
[ -f "$TMP_DIR/sized/cmux-rc-macos-universal-500.dmg" ] || fail "compatible-size base was skipped"
[ ! -e "$TMP_DIR/sized/cmux-rc-macos-universal-490.dmg" ] || fail "size-incompatible 25% base was downloaded"
[ -f "$TMP_DIR/sized/cmux-rc-macos-universal-480.dmg" ] || fail "sizeless base was unexpectedly skipped"
grep -q "skipping previous universal build 490:" "$TMP_DIR/sized.out" || fail "skipped base was not logged"
[ "$(grep -c '^gh api' "$CMUX_TEST_CALL_LOG")" -eq 2 ] || fail "expected 2 downloads after skipping small base"
echo "PASS: previous nightly builds are fetched per track by asset id, verified, newest first, size-checked, and optional"

}

run_group_retry() {
  export CMUX_TEST_CALL_LOG="$TMP_DIR/calls-retry.log"
# Transient GitHub API failures on both `gh release view` and `gh api` asset
# downloads retry with bounded backoff and recover without losing Sparkle deltas.
python3 - "$TOOL" "$TMP_DIR" <<'RETRY_PY'
import hashlib
import importlib.util
import json
import subprocess
import sys
from pathlib import Path
from unittest.mock import patch

tool = Path(sys.argv[1])
root = Path(sys.argv[2]) / "retry-unit"
root.mkdir(parents=True, exist_ok=True)
spec = importlib.util.spec_from_file_location("fetch_previous_nightly_dmgs_retry", tool)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

# 1. list_release_assets retries transient failure once and succeeds on attempt 2.
list_calls = 0
def fake_list_run(cmd, **kwargs):
    global list_calls
    list_calls += 1
    assert kwargs.get("timeout") is not None, "gh release view must pass explicit timeout"
    if list_calls == 1:
        return subprocess.CompletedProcess(cmd, 1, stdout="", stderr="HTTP 502 Bad Gateway")
    return subprocess.CompletedProcess(cmd, 0, stdout=json.dumps({"assets": [{"name": "ok.dmg"}]}), stderr="")

with patch.object(mod.subprocess, "run", side_effect=fake_list_run), patch.object(mod, "_sleep", lambda _: None):
    got = mod.list_release_assets("manaflow-ai/cmux", "nightly", attempts=3, retry_delay_s=0.01)
assert got == [{"name": "ok.dmg"}], got
assert list_calls == 2, list_calls

# 2. download_asset retries transient non-zero exit once and succeeds with verified digest.
payload = b"recovered-dmg-bytes"
digest = "sha256:" + hashlib.sha256(payload).hexdigest()
dl_calls = 0
def fake_dl_run(cmd, **kwargs):
    global dl_calls
    dl_calls += 1
    if dl_calls == 1:
        return subprocess.CompletedProcess(cmd, 1, stdout=b"", stderr=b"connection reset by peer")
    kwargs["stdout"].write(payload)
    return subprocess.CompletedProcess(cmd, 0, stdout=b"", stderr=b"")

dest = root / "recovered.dmg"
with patch.object(mod.subprocess, "run", side_effect=fake_dl_run), patch.object(mod, "_sleep", lambda _: None):
    ok = mod.download_asset(
        {"name": "recovered.dmg", "apiUrl": "https://api.example.invalid/assets/99", "digest": digest},
        dest,
        attempts=3,
        retry_delay_s=0.01,
    )
assert ok is True
assert dl_calls == 2, dl_calls
assert dest.read_bytes() == payload

# 3. Permanent digest mismatch fails closed on attempt 1 (no wasted retry).
bad_calls = 0
def fake_bad_digest_run(cmd, **kwargs):
    global bad_calls
    bad_calls += 1
    kwargs["stdout"].write(b"wrong-bytes")
    return subprocess.CompletedProcess(cmd, 0, stdout=b"", stderr=b"")

bad_dest = root / "bad.dmg"
with patch.object(mod.subprocess, "run", side_effect=fake_bad_digest_run), patch.object(mod, "_sleep", lambda _: None):
    ok_bad = mod.download_asset(
        {"name": "bad.dmg", "apiUrl": "https://api.example.invalid/assets/100", "digest": digest},
        bad_dest,
        attempts=3,
        retry_delay_s=0.01,
    )
assert ok_bad is False
assert bad_calls == 1, bad_calls
assert not bad_dest.exists()
print("PASS: bounded retry recovers transient release-list and asset-download blips while failing closed on bad digests")
RETRY_PY
}

specs=""
for grp in run_group_basic run_group_owned run_group_cap_sized run_group_retry; do
  log_path="$TMP_DIR/${grp}.log"
  ("$grp") >"$log_path" 2>&1 &
  specs="${specs}${grp}:$!:${log_path} "
done

failed=0
for spec in $specs; do
  grp="${spec%%:*}"
  rest="${spec#*:}"
  pid="${rest%%:*}"
  log_path="${rest#*:}"
  rc=0
  wait "$pid" || rc=$?
  cat "$log_path"
  if [ "$rc" -ne 0 ]; then
    echo "FAIL: parallel group $grp exited $rc" >&2
    failed=1
  fi
done
[ "$failed" -eq 0 ]
