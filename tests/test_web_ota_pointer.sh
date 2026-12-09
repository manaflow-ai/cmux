#!/usr/bin/env bash
# The signed web update pointer (scripts/cmux-next/web-ota-pointer.py, plans/cmux-next/web-ota.md):
# a pointer signed by a listed key verifies; a changed payload, an unlisted key, a key file entry
# whose id does not match and the wrong channel are refused; `newer` moves only forward and
# replaces a pointer no trusted key covers. Needs openssl 3 (ed25519 with pkeyutl -rawin).
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/.." && pwd)
PTR="$ROOT/scripts/cmux-next/web-ota-pointer.py"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail() { printf 'FAIL: %s\n' "$@" >&2; exit 1; }

keyfile() { # PEM OUT: a key list holding PEM's public key
  python3 - "$1" "$2" <<'PY'
import base64, hashlib, json, subprocess, sys
der = subprocess.run(["openssl", "pkey", "-in", sys.argv[1], "-pubout", "-outform", "DER"], capture_output=True, check=True).stdout
raw = der[-32:]
json.dump({"keys": [{"id": hashlib.sha256(raw).hexdigest()[:16], "ed25519": base64.b64encode(raw).decode()}]}, open(sys.argv[2], "w"))
PY
}
openssl genpkey -algorithm ed25519 -out "$TMP/a.pem" 2>/dev/null
openssl genpkey -algorithm ed25519 -out "$TMP/b.pem" 2>/dev/null
keyfile "$TMP/a.pem" "$TMP/keys-a.json"
keyfile "$TMP/b.pem" "$TMP/keys-b.json"

sha=$(printf 'x%.0s' {1..64} | tr x b)
key=$(printf 'x%.0s' {1..64} | tr x a)
cat >"$TMP/manifest.json" <<JSON
{"schema": 1, "key": "$key", "archive": "web-bundles-$sha.tar.gz", "sha256": "$sha", "size": 42,
 "outputs": "$key", "commit": "0000000000000000000000000000000000000000"}
JSON
printf '{"abi": 3}\n' >"$TMP/abi.json"
payload() { # COMMITTED_AT OUT
  python3 "$PTR" payload --manifest "$TMP/manifest.json" --abi-file "$TMP/abi.json" --channel every-merge \
    --commit 1111111111111111111111111111111111111111 --committed-at "$1" --out "$2"
}
payload 100 "$TMP/p1"
python3 "$PTR" sign --payload "$TMP/p1" --key "$TMP/a.pem" --keys "$TMP/keys-a.json" --out "$TMP/ptr1.json"
out=$(python3 "$PTR" verify --pointer "$TMP/ptr1.json" --keys "$TMP/keys-a.json" --channel every-merge)
python3 -c 'import json,sys; v=json.loads(sys.argv[1]); assert v["abi"]==3 and v["committed_at"]==100 and v["size"]==42 and v["expires_at"]==v["published_at"]+30*86400, v' "$out" \
  || fail "the verified payload lost a field or default expires_at"

# The signer must be listed: an unlisted key never signs a pointer the app would refuse.
python3 "$PTR" sign --payload "$TMP/p1" --key "$TMP/b.pem" --keys "$TMP/keys-a.json" --out "$TMP/x.json" 2>/dev/null \
  && fail "signing with an unlisted key succeeded"
python3 "$PTR" verify --pointer "$TMP/ptr1.json" --keys "$TMP/keys-b.json" 2>/dev/null \
  && fail "a pointer verified against another key"
python3 "$PTR" verify --pointer "$TMP/ptr1.json" --keys "$TMP/keys-a.json" --channel nightly 2>/dev/null \
  && fail "an every-merge pointer verified as nightly"

# --cas adds cas/1's manifest and pack (RFD 0166); a bad id is refused, and a pointer with it verifies.
m=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
printf '{"manifest": "%s", "pack": "%s", "tree_bytes": 1, "pack_bytes": 1}\n' "$m" "${m//a/b}" >"$TMP/cas.json"
python3 "$PTR" payload --manifest "$TMP/manifest.json" --abi-file "$TMP/abi.json" --channel every-merge \
  --commit 1111111111111111111111111111111111111111 --committed-at 100 --out "$TMP/cas-payload" --cas "$TMP/cas.json"
python3 "$PTR" sign --payload "$TMP/cas-payload" --key "$TMP/a.pem" --keys "$TMP/keys-a.json" --out "$TMP/cas-ptr.json"
out=$(python3 "$PTR" verify --pointer "$TMP/cas-ptr.json" --keys "$TMP/keys-a.json" --channel every-merge)
python3 -c 'import json,sys; c=json.loads(sys.argv[1])["cas"]; assert c=={"prefix":"cmux-next-web/cas/","manifest":"a"*64,"pack":"b"*64}, c' "$out" \
  || fail "the cas field did not round-trip"
printf '{"manifest": "x", "pack": "%s"}\n' "$m" >"$TMP/bad-cas.json"
python3 "$PTR" payload --manifest "$TMP/manifest.json" --abi-file "$TMP/abi.json" --channel every-merge \
  --commit 1111111111111111111111111111111111111111 --committed-at 100 --out "$TMP/x" --cas "$TMP/bad-cas.json" 2>/dev/null \
  && fail "a bad cas manifest id was accepted"

# --rollout-pct stages the pointer (RFD 0224): the payload names `rollout {pct}`, which the
# app's reader buckets by (cmux-app-ffi web_updates.rs); left out, no field (every app); out of
# range, refused.
python3 "$PTR" payload --manifest "$TMP/manifest.json" --abi-file "$TMP/abi.json" --channel every-merge \
  --commit 1111111111111111111111111111111111111111 --committed-at 100 --out "$TMP/staged-payload" --rollout-pct 10
python3 "$PTR" sign --payload "$TMP/staged-payload" --key "$TMP/a.pem" --keys "$TMP/keys-a.json" --out "$TMP/staged.json"
out=$(python3 "$PTR" verify --pointer "$TMP/staged.json" --keys "$TMP/keys-a.json" --channel every-merge)
python3 -c 'import json,sys; r=json.loads(sys.argv[1])["rollout"]; assert r=={"pct":10}, r' "$out" \
  || fail "the rollout field did not round-trip"
python3 -c 'import json,sys; assert "rollout" not in json.load(open(sys.argv[1])), "unstaged payload names rollout"' "$TMP/p1" \
  || fail "a payload without --rollout-pct named a rollout"
python3 "$PTR" payload --manifest "$TMP/manifest.json" --abi-file "$TMP/abi.json" --channel every-merge \
  --commit 1111111111111111111111111111111111111111 --committed-at 100 --out "$TMP/x" --rollout-pct 101 2>/dev/null \
  && fail "a rollout pct over 100 was accepted"

# The promoted NEXT workflow publishes a distinct nightly pointer. Its payload
# and read-back verification use the same signed channel contract.
python3 "$PTR" payload --manifest "$TMP/manifest.json" --abi-file "$TMP/abi.json" --channel nightly \
  --commit 1111111111111111111111111111111111111111 --committed-at 100 --out "$TMP/nightly-payload"
python3 "$PTR" sign --payload "$TMP/nightly-payload" --key "$TMP/a.pem" --keys "$TMP/keys-a.json" --out "$TMP/nightly.json"
python3 "$PTR" verify --pointer "$TMP/nightly.json" --keys "$TMP/keys-a.json" --channel nightly >/dev/null \
  || fail "the nightly pointer did not verify"

# One changed payload byte (the size) breaks the signature.
python3 - "$TMP/ptr1.json" "$TMP/tampered.json" <<'PY'
import base64, json, sys
e = json.load(open(sys.argv[1]))
e["payload"] = base64.b64encode(base64.b64decode(e["payload"]).replace(b'"size":42', b'"size":43')).decode()
json.dump(e, open(sys.argv[2], "w"))
PY
python3 "$PTR" verify --pointer "$TMP/tampered.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  && fail "a changed payload verified"

# A key entry whose id is not its key's digest is refused.
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["keys"][0]["id"]="0"*16; json.dump(d, open(sys.argv[2],"w"))' \
  "$TMP/keys-a.json" "$TMP/keys-bad.json"
python3 "$PTR" verify --pointer "$TMP/ptr1.json" --keys "$TMP/keys-bad.json" 2>/dev/null \
  && fail "a key list with a wrong id was accepted"

# newer: first publish, forward, same commit time, backward, unverifiable current.
python3 "$PTR" newer --pointer "$TMP/ptr1.json" --keys "$TMP/keys-a.json" --current "$TMP/none.json" \
  || fail "the first pointer was not taken"
sed -i.bak "s/$key/$(printf 'x%.0s' {1..64} | tr x c)/" "$TMP/manifest.json"
payload 200 "$TMP/p2"
python3 "$PTR" sign --payload "$TMP/p2" --key "$TMP/a.pem" --keys "$TMP/keys-a.json" --out "$TMP/ptr2.json"
python3 "$PTR" newer --pointer "$TMP/ptr2.json" --keys "$TMP/keys-a.json" --current "$TMP/ptr1.json" \
  || fail "a newer pointer did not move forward"
rc=0; python3 "$PTR" newer --pointer "$TMP/ptr1.json" --keys "$TMP/keys-a.json" --current "$TMP/ptr2.json" 2>/dev/null || rc=$?
[[ $rc == 3 ]] || fail "an older pointer was not kept back (exit $rc)"
rc=0; python3 "$PTR" newer --pointer "$TMP/ptr2.json" --keys "$TMP/keys-a.json" --current "$TMP/ptr2.json" 2>/dev/null || rc=$?
[[ $rc == 3 ]] || fail "the same pointer was not kept back (exit $rc)"
# A pointer that does not verify is an error, not "keep the published one".
rc=0; python3 "$PTR" newer --pointer "$TMP/tampered.json" --keys "$TMP/keys-a.json" --current "$TMP/ptr2.json" 2>/dev/null || rc=$?
[[ $rc == 1 ]] || fail "an unverifiable new pointer exited $rc"
python3 "$PTR" newer --pointer "$TMP/ptr1.json" --keys "$TMP/keys-a.json" --current "$TMP/tampered.json" 2>/dev/null \
  || fail "an unverifiable published pointer was kept"

# A published pointer with a malformed signature is replaced, not an error.
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["signatures"][0]["sig"]="not base64!"; json.dump(d, open(sys.argv[2],"w"))' \
  "$TMP/ptr1.json" "$TMP/badsig.json"
python3 "$PTR" newer --pointer "$TMP/ptr2.json" --keys "$TMP/keys-a.json" --current "$TMP/badsig.json" 2>/dev/null \
  || fail "a published pointer with a malformed signature was kept"

# A manifest from before manifests carried outputs is skipped, not an error.
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["outputs"]=None; json.dump(d, open(sys.argv[2],"w"))' \
  "$TMP/manifest.json" "$TMP/manifest-old.json"
rc=0; python3 "$PTR" payload --manifest "$TMP/manifest-old.json" --abi-file "$TMP/abi.json" --channel every-merge \
  --commit "$(printf '1%.0s' {1..40})" --committed-at 1 --out "$TMP/p-old" 2>/dev/null || rc=$?
[[ $rc == 3 ]] || fail "a manifest without outputs exited $rc"

# The Linux release files (purpose cmux-linux-release) and the Cloud machine channel
# (cmux-cloud-machine-update) share the key: `verify --purpose` keeps each from standing in for the other.
release() { # OUT [FIELD=JSON]...: a Linux release payload, fields overridden
  python3 - "$@" <<'PY'
import json, sys, time
commit = "c" * 40
now = int(time.time())
files = lambda target: {name: {"url": f"https://files.cmux.com/cmux-tui/{commit}/{name}-{target}",
                               "sha256": "d" * 64, "size": 7} for name in ("cmux-tui", "cmux-tui-hook")}
value = {"schema": 1, "purpose": "cmux-linux-release", "channel": "feat-cmux-next",
         # 1794207612 is 2026-11-09 07:00:12 UTC.
         "version": f"1.0.0+20261109070012.{commit[:12]}", "commit": commit, "committed_at": 1794207612,
         "published_at": now, "expires_at": now + 30 * 86400,
         "targets": {t: files(t) for t in ("x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu",
                                           "x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")}}
for change in sys.argv[2:]:
    if change.startswith("@tree="):  # a tree's release file: tree_key and every URL under tree/<key>/
        value["tree_key"] = change[len("@tree="):]
        for named in value["targets"].values():
            for entry in named.values():
                entry["url"] = entry["url"].replace(f"/cmux-tui/{commit}/", f"/cmux-tui/tree/{value['tree_key']}/")
        continue
    field, _, raw = change.partition("=")
    node, *path = field.split(".")
    holder = value
    keys = [node, *path]
    for key in keys[:-1]:
        holder = holder[key]
    holder[keys[-1]] = json.loads(raw)
open(sys.argv[1], "wb").write(json.dumps(value, sort_keys=True, separators=(",", ":")).encode())
PY
}
signed() { # NAME [FIELD=JSON]...: $TMP/NAME.json, a signed Linux release file
  local name=$1; shift
  release "$TMP/$name.payload" "$@"
  python3 "$PTR" sign --payload "$TMP/$name.payload" --key "$TMP/a.pem" --keys "$TMP/keys-a.json" --out "$TMP/$name.json"
}
accepts() { # WHAT FILE VERIFY-ARGS...
  local what=$1 file=$2; shift 2
  python3 "$PTR" verify --pointer "$file" --keys "$TMP/keys-a.json" "$@" >/dev/null || fail "$what was refused"
}
refuses() { # WHAT FILE VERIFY-ARGS...
  local what=$1 file=$2; shift 2
  python3 "$PTR" verify --pointer "$file" --keys "$TMP/keys-a.json" "$@" 2>/dev/null >/dev/null && fail "$what verified"
  return 0
}
LR=(--purpose cmux-linux-release --channel feat-cmux-next)
signed rel
out=$(python3 "$PTR" verify --pointer "$TMP/rel.json" --keys "$TMP/keys-a.json" "${LR[@]}")
python3 -c '
import json, sys
v = json.loads(sys.argv[1])
assert v["purpose"] == "cmux-linux-release" and v["version"] == "1.0.0+20261109070012.cccccccccccc", v
assert v["targets"]["x86_64-unknown-linux-gnu"]["cmux-tui-hook"]["size"] == 7, v' "$out" \
  || fail "the verified Linux release payload lost a field"
refuses "a Linux release file for another channel" "$TMP/rel.json" --purpose cmux-linux-release --channel nightly
refuses "a Linux release file as a Cloud machine update" "$TMP/rel.json" --purpose cmux-cloud-machine-update
refuses "a Linux release file as the Cloud machine channel" "$TMP/rel.json" --channel cloud-machine
# A Cloud machine channel file, the same key, is not a Linux release file.
python3 - "$TMP/machine.payload" <<'PY'
import json, sys, time
c = "c" * 40
t = "x86_64-unknown-linux-musl"
now = int(time.time())
v = {"schema": 1, "purpose": "cmux-cloud-machine-update", "channel": "cloud-machine", "key": "e" * 64,
     "commit": c, "committed_at": 1794207612, "published_at": now, "expires_at": now + 86400,
     "targets": {t: {n: {"url": f"https://files.cmux.com/cmux-tui/{c}/{n}-{t}", "sha256": "d" * 64, "size": 7}
                     for n in ("cmux-tui", "cmux-tui-hook")}}}
open(sys.argv[1], "wb").write(json.dumps(v, sort_keys=True, separators=(",", ":")).encode())
PY
python3 "$PTR" sign --payload "$TMP/machine.payload" --key "$TMP/a.pem" --keys "$TMP/keys-a.json" --out "$TMP/machine.json"
accepts "the Cloud machine channel" "$TMP/machine.json" --purpose cmux-cloud-machine-update --channel cloud-machine
accepts "the Cloud machine channel without --purpose" "$TMP/machine.json" --channel cloud-machine
refuses "a Cloud machine channel file as a Linux release file" "$TMP/machine.json" --purpose cmux-linux-release
signed relmachine purpose='"cmux-cloud-machine-update"'
refuses "a Linux-shaped payload of the machine purpose" "$TMP/relmachine.json" --purpose cmux-linux-release
# A web pointer (no purpose) is neither.
refuses "a web pointer as a Linux release file" "$TMP/ptr1.json" --purpose cmux-linux-release

# Expiry: a channel pointer is held to expires_at; the per-commit file (--allow-expired) is not.
signed expired committed_at=1600000000 published_at=1600000100 expires_at=1602592100 'version="1.0.0+20200913122640.cccccccccccc"'
refuses "an expired Linux release pointer" "$TMP/expired.json" "${LR[@]}"
accepts "an expired per-commit release file" "$TMP/expired.json" "${LR[@]}" --allow-expired
python3 "$PTR" verify --pointer "$TMP/expired.json" --keys "$TMP/keys-a.json" --allow-expired 2>/dev/null \
  && fail "--allow-expired without --purpose was accepted"

# URLs stay under https://files.cmux.com/cmux-tui/<commit>/; binaries carry their own name.
signed offhost 'targets.x86_64-unknown-linux-gnu.cmux-tui.url="https://example.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/cmux-tui-x86_64-unknown-linux-gnu"'
refuses "a URL on another host" "$TMP/offhost.json" "${LR[@]}"
signed othercommit "targets.x86_64-unknown-linux-gnu.cmux-tui.url=\"https://files.cmux.com/cmux-tui/$(printf 'f%.0s' {1..40})/cmux-tui-x86_64-unknown-linux-gnu\""
refuses "a URL under another commit" "$TMP/othercommit.json" "${LR[@]}"
signed traversal 'targets.x86_64-unknown-linux-gnu.cmux-tui.url="https://files.cmux.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/../x/cmux-tui-x86_64-unknown-linux-gnu"'
refuses "a URL that leaves the commit prefix" "$TMP/traversal.json" "${LR[@]}"
signed swapped 'targets.x86_64-unknown-linux-gnu.cmux-tui.url="https://files.cmux.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/cmux-tui-aarch64-unknown-linux-musl"'
refuses "another target's binary" "$TMP/swapped.json" "${LR[@]}"
signed extra 'targets.x86_64-unknown-linux-gnu.deb={"url":"https://files.cmux.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/cmux_1.0.0_amd64.deb","sha256":"'"$(printf 'd%.0s' {1..64})"'","size":9}'
accepts "a package under the commit prefix" "$TMP/extra.json" "${LR[@]}"
signed badsha 'targets.x86_64-unknown-linux-gnu.cmux-tui.sha256="nothex"'
refuses "a bad sha256" "$TMP/badsha.json" "${LR[@]}"
# Every Linux target an installer may ask for, with both binaries (review of #39452, F1).
signed notarget 'targets.aarch64-unknown-linux-gnu=null'
refuses "a release file without one Linux target" "$TMP/notarget.json" "${LR[@]}"
signed nohook 'targets.x86_64-unknown-linux-musl={"cmux-tui":{"url":"https://files.cmux.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/cmux-tui-x86_64-unknown-linux-musl","sha256":"'"$(printf 'd%.0s' {1..64})"'","size":7}}'
refuses "a release file whose target lacks cmux-tui-hook" "$TMP/nohook.json" "${LR[@]}"
signed badversion 'version="1.0.0+20261109070013.cccccccccccc"'
refuses "a version that is not the commit time" "$TMP/badversion.json" "${LR[@]}"

# same-build: the per-commit file is written once. A re-sign of the same build (another
# published_at and expires_at) is the same build; any other field is not.
signed resigned published_at=1794209999 expires_at=1796809999
python3 "$PTR" same-build --pointer "$TMP/rel.json" --current "$TMP/resigned.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  || fail "a re-sign of the same build was not the same build"
# The .deb and .rpm carry the signing run's version, so a re-sign that built others is the same build.
python3 "$PTR" same-build --pointer "$TMP/rel.json" --current "$TMP/extra.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  || fail "a file that only adds packages was not the same build"
signed otherbin 'targets.x86_64-unknown-linux-gnu.cmux-tui.sha256="'"$(printf 'e%.0s' {1..64})"'"'
python3 "$PTR" same-build --pointer "$TMP/rel.json" --current "$TMP/otherbin.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  && fail "a file with another binary was the same build"
signed notdeb 'targets.x86_64-unknown-linux-gnu.deb={"url":"https://files.cmux.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/cmux-tui-x86_64-unknown-linux-gnu","sha256":"'"$(printf 'd%.0s' {1..64})"'","size":9}'
refuses "a deb entry that is not a .deb" "$TMP/notdeb.json" "${LR[@]}"
python3 "$PTR" same-build --pointer "$TMP/rel.json" --current "$TMP/machine.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  && fail "a Cloud machine file was the same build as a Linux release file"
python3 "$PTR" same-build --pointer "$TMP/rel.json" --current "$TMP/tampered.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  && fail "an unsigned file was the same build"

# newer orders Linux release pointers (no `key` field) by commit time.
signed later committed_at=1794207700 'version="1.0.0+20261109070140.cccccccccccc"'
python3 "$PTR" newer --pointer "$TMP/later.json" --keys "$TMP/keys-a.json" --current "$TMP/rel.json" \
  || fail "a later Linux release did not move the pointer"
rc=0; python3 "$PTR" newer --pointer "$TMP/rel.json" --keys "$TMP/keys-a.json" --current "$TMP/later.json" 2>/dev/null || rc=$?
[[ $rc == 3 ]] || fail "an older Linux release moved the pointer back (exit $rc)"
rc=0; python3 "$PTR" newer --pointer "$TMP/rel.json" --keys "$TMP/keys-a.json" --current "$TMP/resigned.json" 2>/dev/null || rc=$?
[[ $rc == 3 ]] || fail "a re-sign of the published Linux release moved the pointer (exit $rc)"
# A Cloud machine file where the Linux pointer should be is replaced, never kept as newer.
python3 "$PTR" newer --pointer "$TMP/rel.json" --keys "$TMP/keys-a.json" --current "$TMP/machine.json" 2>/dev/null \
  || fail "a Cloud machine file kept the Linux release pointer"
rc=0; python3 "$PTR" newer --pointer "$TMP/badversion.json" --keys "$TMP/keys-a.json" 2>/dev/null || rc=$?
[[ $rc == 1 ]] || fail "a malformed Linux release payload was taken (exit $rc)"

# Key rotation (linux-signed-packages.md section 3): --extra-key adds a second signature when the
# list names it, so the file verifies with either key alone; an unlisted extra key is skipped, not fatal.
python3 - "$TMP/keys-a.json" "$TMP/keys-b.json" "$TMP/keys-ab.json" <<'PY2'
import json, sys
a, b = (json.load(open(p))["keys"] for p in sys.argv[1:3])
json.dump({"keys": a + b}, open(sys.argv[3], "w"))
PY2
python3 "$PTR" sign --payload "$TMP/p1" --key "$TMP/a.pem" --extra-key "$TMP/b.pem" --keys "$TMP/keys-ab.json" \
  --out "$TMP/dual.json" || fail "dual signing failed"
python3 -c 'import json,sys; assert len(json.load(open(sys.argv[1]))["signatures"]) == 2' "$TMP/dual.json" \
  || fail "a dual-signed file does not carry two signatures"
python3 "$PTR" verify --pointer "$TMP/dual.json" --keys "$TMP/keys-a.json" >/dev/null || fail "dual-signed: old key alone refused"
python3 "$PTR" verify --pointer "$TMP/dual.json" --keys "$TMP/keys-b.json" >/dev/null || fail "dual-signed: new key alone refused"
warn=$(python3 "$PTR" sign --payload "$TMP/p1" --key "$TMP/a.pem" --extra-key "$TMP/b.pem" --keys "$TMP/keys-a.json" \
  --out "$TMP/single.json" 2>&1) || fail "an unlisted extra key failed the signing"
[[ "$warn" == *"extra signing key skipped"* ]] || fail "an unlisted extra key was skipped silently: $warn"
python3 -c 'import json,sys; assert len(json.load(open(sys.argv[1]))["signatures"]) == 1' "$TMP/single.json" \
  || fail "an unlisted extra key signed"
python3 "$PTR" sign --payload "$TMP/p1" --key "$TMP/a.pem" --extra-key "$TMP/a.pem" --keys "$TMP/keys-a.json" \
  --out "$TMP/same.json" 2>/dev/null || fail "the same key as --extra-key failed"
python3 -c 'import json,sys; assert len(json.load(open(sys.argv[1]))["signatures"]) == 1' "$TMP/same.json" \
  || fail "the same key signed twice"
python3 "$PTR" sign --payload "$TMP/p1" --key "$TMP/b.pem" --extra-key "$TMP/a.pem" --keys "$TMP/keys-a.json" \
  --out "$TMP/x.json" 2>/dev/null && fail "an unlisted primary key signed because the extra key is listed"

# Phase 1b: `sequence` (publish order, YYYYMMDDHHMMSS) orders the files and the version carries it; a
# phase-1 file (no sequence) is ordered by the commit-time stamp in its version.
signed seq sequence=20261122110500 'version="1.0.0+20261122110500.cccccccccccc"' \
  'targets.x86_64-unknown-linux-musl.cmux-tui-acpmux={"url":"https://files.cmux.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/cmux-tui-acpmux-x86_64-unknown-linux-musl","sha256":"'"$(printf 'd%.0s' {1..64})"'","size":7}'
accepts "a phase-1b file with sequence and acpmux" "$TMP/seq.json" "${LR[@]}"
signed seqversion sequence=20261122110500 'version="1.0.0+20261109070012.cccccccccccc"'
refuses "a version that does not carry the sequence" "$TMP/seqversion.json" "${LR[@]}"
signed seqearly sequence=20261109070011 'version="1.0.0+20261109070011.cccccccccccc"'
refuses "a sequence before the commit" "$TMP/seqearly.json" "${LR[@]}"
signed seqbool sequence=true
refuses "a sequence that is not a 14-digit integer" "$TMP/seqbool.json" "${LR[@]}"
signed seqswap sequence=20261122110500 'version="1.0.0+20261122110500.cccccccccccc"' \
  'targets.x86_64-unknown-linux-musl.cmux-tui-acpmux={"url":"https://files.cmux.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/cmux-tui-x86_64-unknown-linux-musl","sha256":"'"$(printf 'd%.0s' {1..64})"'","size":7}'
refuses "acpmux at another binary's URL" "$TMP/seqswap.json" "${LR[@]}"
[[ "$(python3 "$PTR" sequence --pointer "$TMP/seq.json" --keys "$TMP/keys-a.json" --channel feat-cmux-next)" == 20261122110500 ]] \
  || fail "sequence did not print the file's sequence"
[[ "$(python3 "$PTR" sequence --pointer "$TMP/rel.json" --keys "$TMP/keys-a.json" --channel feat-cmux-next)" == 20261109070012 ]] \
  || fail "sequence did not print a phase-1 file's version stamp"
[[ "$(python3 "$PTR" sequence --pointer "$TMP/missing.json" --keys "$TMP/keys-a.json" --channel feat-cmux-next 2>/dev/null)" == 0 ]] \
  || fail "sequence of a missing pointer was not 0"
[[ "$(python3 "$PTR" sequence --pointer "$TMP/machine.json" --keys "$TMP/keys-a.json" --channel feat-cmux-next 2>/dev/null)" == 0 ]] \
  || fail "sequence of a Cloud machine file was not 0"
# A phase-1b file of a later commit moves a phase-1 pointer (its sequence is above the commit stamp).
signed seqlater committed_at=1794207700 sequence=20261122110500 'version="1.0.0+20261122110500.cccccccccccc"'
python3 "$PTR" newer --pointer "$TMP/seqlater.json" --keys "$TMP/keys-a.json" --current "$TMP/rel.json" \
  || fail "a phase-1b file did not move a phase-1 pointer"
# A later commit whose sequence is not above the published one keeps the pointer (installers refuse lower).
signed seqlow committed_at=1794207800 sequence=20261122110500 'version="1.0.0+20261122110500.cccccccccccc"'
rc=0; python3 "$PTR" newer --pointer "$TMP/seqlow.json" --keys "$TMP/keys-a.json" --current "$TMP/seqlater.json" 2>/dev/null || rc=$?
[[ $rc == 3 ]] || fail "a file with an equal sequence moved the pointer (exit $rc)"
signed seqhigh committed_at=1794207800 sequence=20261122110501 'version="1.0.0+20261122110501.cccccccccccc"'
python3 "$PTR" newer --pointer "$TMP/seqhigh.json" --keys "$TMP/keys-a.json" --current "$TMP/seqlater.json" \
  || fail "a later commit with a higher sequence did not move the pointer"
# A rerun signs the same build with another sequence: the write-once per-commit file keeps the first.
signed seqrerun sequence=20261122120000 'version="1.0.0+20261122120000.cccccccccccc"' \
  'targets.x86_64-unknown-linux-musl.cmux-tui-acpmux={"url":"https://files.cmux.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/cmux-tui-acpmux-x86_64-unknown-linux-musl","sha256":"'"$(printf 'd%.0s' {1..64})"'","size":7}'
python3 "$PTR" same-build --pointer "$TMP/seqrerun.json" --current "$TMP/seq.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  || fail "a rerun with another sequence was not the same build"
python3 "$PTR" same-build --pointer "$TMP/seqrerun.json" --current "$TMP/rel.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  && fail "a file with acpmux was the same build as one without"

# The committed key list is well formed.
python3 - "$ROOT/Packages/macOS/CmuxNext/Sources/CmuxNextUpdater/Resources/web-update-keys.json" <<'PY' || fail "the committed key list is malformed"
import base64, hashlib, json, sys
keys = json.load(open(sys.argv[1]))["keys"]
assert keys
for k in keys:
    raw = base64.b64decode(k["ed25519"])
    assert len(raw) == 32 and hashlib.sha256(raw).hexdigest()[:16] == k["id"], k
PY

# A release file naming a tree_key lists the tree's copies (cmux-tui/tree/<key>/), one without lists
# the commit's (cmux-tui/<commit>/): the run that published the tree signs it, and commits sharing the
# tree get an alias with the same targets (cmux-machine-channel.py alias).
TK=$(printf 'e%.0s' {1..40})
signed tree "@tree=$TK" sequence=20261122110500 'version="1.0.0+20261122110500.cccccccccccc"'
accepts "a tree release file" "$TMP/tree.json" "${LR[@]}"
signed treecommiturl "@tree=$TK" sequence=20261122110500 'version="1.0.0+20261122110500.cccccccccccc"' \
  'targets.x86_64-unknown-linux-gnu.cmux-tui.url="https://files.cmux.com/cmux-tui/cccccccccccccccccccccccccccccccccccccccc/cmux-tui-x86_64-unknown-linux-gnu"'
refuses "a tree release file with a commit URL" "$TMP/treecommiturl.json" "${LR[@]}"
signed committreeurl \
  "targets.x86_64-unknown-linux-gnu.cmux-tui.url=\"https://files.cmux.com/cmux-tui/tree/$TK/cmux-tui-x86_64-unknown-linux-gnu\""
refuses "a commit release file with a tree URL" "$TMP/committreeurl.json" "${LR[@]}"
signed othertree "@tree=$TK" sequence=20261122110500 'version="1.0.0+20261122110500.cccccccccccc"' \
  "targets.x86_64-unknown-linux-gnu.cmux-tui.url=\"https://files.cmux.com/cmux-tui/tree/$(printf 'f%.0s' {1..40})/cmux-tui-x86_64-unknown-linux-gnu\""
refuses "a tree release file with another tree's URL" "$TMP/othertree.json" "${LR[@]}"
for bad in '"EEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEEE"' '"eeee"' '"../x"' '40' 'null'; do
  signed badtree "@tree=$TK" sequence=20261122110500 'version="1.0.0+20261122110500.cccccccccccc"' "tree_key=$bad"
  refuses "a bad tree_key $bad" "$TMP/badtree.json" "${LR[@]}"
done

# same-build --same-tree: an alias (another commit, its own commit time) keeps a tree's release file
# when the targets are the same; plain same-build does not take another commit.
D=$(printf 'd%.0s' {1..40})
signed treealias "@tree=$TK" commit="\"$D\"" committed_at=1794207700 sequence=20261122110600 \
  'version="1.0.0+20261122110600.dddddddddddd"'
python3 "$PTR" same-build --same-tree --pointer "$TMP/treealias.json" --current "$TMP/tree.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  || fail "an alias of the same tree did not keep the tree's release file"
python3 "$PTR" same-build --pointer "$TMP/treealias.json" --current "$TMP/tree.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  && fail "another commit was the same build without --same-tree"
signed treeother "@tree=$TK" commit="\"$D\"" committed_at=1794207700 sequence=20261122110600 \
  'version="1.0.0+20261122110600.dddddddddddd"' 'targets.x86_64-unknown-linux-gnu.cmux-tui.size=8'
python3 "$PTR" same-build --same-tree --pointer "$TMP/treeother.json" --current "$TMP/tree.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  && fail "other targets of the same tree were the same build"
python3 "$PTR" same-build --same-tree --pointer "$TMP/rel.json" --current "$TMP/rel.json" --keys "$TMP/keys-a.json" 2>/dev/null \
  && fail "--same-tree took a release file without a tree"

echo "web-ota pointer: ok"
