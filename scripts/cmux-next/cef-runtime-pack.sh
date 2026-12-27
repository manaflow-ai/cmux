#!/usr/bin/env bash
# Chromium on demand (plans/cmux-next/bundle-size-DESIGN.md section 6.6):
# moves the signed Chromium engine out of a cmux-next app into a runtime pack
# the app downloads on first use, and writes the pin the app reads.
#
# Usage:
#   cef-runtime-pack.sh split <app> <out-dir> --base-url URL [--reuse-published]
#
# Run after scripts/cmux-next/sign-cef.sh signed the engine and before the
# outer app is signed (scripts/sign-cmux-bundle.sh does both when
# CMUX_NEXT_CEF_ON_DEMAND=1). It:
#   1. computes the pack key from what the engine is made of: the CEF artifact
#      (cef-manifest.json), the embed layout, the shim sources and ABI, the
#      product, the bundle id, the signing team and the architectures. The key
#      changes when the engine changes, not on every nightly;
#   2. moves the framework, the shim and the helper apps into one flat folder
#      "<Product> Chromium" (side by side, as the helpers expect; not an app
#      bundle: the helper sandbox can read only this folder, through the
#      cmux_runtime_outside_bundle CEF patch, so the app stays Chromium's main
#      bundle);
#   3. writes <out-dir>/cef-runtime-<key>.tar.xz (the folder plus
#      cef-runtime.json) and the pin <out-dir>/cef-runtime.json:
#      {schema, key, cef, chromium, shim_abi, sha256, size, url, team_id, folder};
#   4. copies the pin to <app>/Contents/Resources/cef-runtime.json.
# With --reuse-published, a pin already published for the key is used only
# when it is byte-identical to CMUX_CEF_RUNTIME_TRUSTED_PIN, extracted from a
# previously signed cmux app. The remote pin alone cannot choose what the new
# signed app downloads. No pack is written (<out-dir>/reused names the key).
#
# Env: CMUX_CEF_RUNTIME_REPO_ROOT overrides the repository root (tests).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${CMUX_CEF_RUNTIME_REPO_ROOT:-$(cd "$SCRIPT_DIR/../.." && pwd)}"
FRAMEWORK="Chromium Embedded Framework.framework"
SHIM="libcmux_cef_shim.dylib"

usage() { echo "usage: $0 split <app> <out-dir> --base-url URL [--reuse-published]" >&2; exit 2; }
die() { echo "cef-runtime-pack: $*" >&2; exit 1; }

[[ "${1:-}" == split ]] || usage
app="${2:-}"; out="${3:-}"
[[ -n "$app" && -n "$out" ]] || usage
shift 3
base_url=""; reuse=0
while (( $# )); do
  case "$1" in
    --base-url) base_url="${2:-}"; shift 2 ;;
    --reuse-published) reuse=1; shift ;;
    *) usage ;;
  esac
done
[[ "$base_url" == https://* || "$base_url" == http://127.0.0.1* || "$base_url" == http://localhost* ]] \
  || die "--base-url must be https (or http to localhost for tests): '$base_url'"
base_url="${base_url%/}"

frameworks="$app/Contents/Frameworks"
[[ -d "$frameworks/$FRAMEWORK" ]] || die "no $FRAMEWORK in $frameworks"
[[ -f "$frameworks/$SHIM" ]] || die "no $SHIM in $frameworks"
helpers=()
while IFS= read -r -d '' helper; do helpers+=("$helper"); done \
  < <(find "$frameworks" -mindepth 1 -maxdepth 1 -type d -name '* Helper*.app' -print0 | sort -z)
base_helper=""
for helper in "${helpers[@]}"; do
  case "$(basename "$helper")" in *" Helper.app") base_helper="$(basename "$helper")" ;; esac
done
[[ -n "$base_helper" ]] || die "no base helper (<Product> Helper.app) in $frameworks"
product="${base_helper% Helper.app}"
folder="$product Chromium"

# macOS (where packs are signed and published) uses PlistBuddy and bsdtar and
# refuses to run without them; plistlib and GNU tar serve only other hosts
# (the script tests run on Linux CI).
darwin=0
if [[ "$(uname -s)" == Darwin ]]; then
  darwin=1
  [[ -x /usr/libexec/PlistBuddy ]] || die "no /usr/libexec/PlistBuddy on this Mac"
  [[ "$(/usr/bin/tar --version 2>/dev/null || true)" == *bsdtar* ]] || die "/usr/bin/tar is not bsdtar on this Mac"
fi
plist() {
  [[ -f "$1" ]] || return 0
  if (( darwin )); then
    /usr/libexec/PlistBuddy -c "Print :$2" "$1" 2>/dev/null || true
  else
    /usr/bin/python3 -c 'import plistlib,sys; print(plistlib.load(open(sys.argv[1], "rb")).get(sys.argv[2], ""))' "$1" "$2" 2>/dev/null || true
  fi
}
bundle_id="$(plist "$app/Contents/Info.plist" CFBundleIdentifier)"
[[ -n "$bundle_id" ]] || die "no CFBundleIdentifier in $app/Contents/Info.plist"
# An unsigned engine (tests) makes codesign fail: no team.
team="$( { /usr/bin/codesign -dv "$frameworks/$FRAMEWORK" 2>&1 || true; } | sed -n 's/^TeamIdentifier=//p')"
[[ "$team" == "not set" ]] && team=""
binary="$frameworks/$FRAMEWORK/Chromium Embedded Framework"
archs="$( { /usr/bin/lipo -archs "$binary" 2>/dev/null || echo unknown; } | tr ' ' '\n' | sort | tr '\n' ' ')"

manifest="$REPO_ROOT/scripts/cmux-next/cef-manifest.json"
header="$REPO_ROOT/Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/Shim/cmux_cef_shim.h"
[[ -f "$manifest" && -f "$header" ]] || die "missing $manifest or $header"
# Single-process metadata + pack key digest: replaces python3 + sed + find|sort|xargs +
# 5x shasum|awk (~16 execve forks) with one python3 -I call (bit-for-bit identical key).
read -r cef_version chromium_version shim_abi key < <(
  /usr/bin/python3 -I - "$manifest" "$header" "$REPO_ROOT/scripts/cmux-next/embed-cef.sh" \
    "$REPO_ROOT/Packages/macOS/CmuxNext/CEFShim" "$REPO_ROOT/scripts/cmux-next/build-cef-shim.sh" \
    "$product" "$bundle_id" "$team" "$archs" <<'PY'
import hashlib
import json
import os
import re
import sys

manifest_p, header_p, embed_p, shim_dir, build_sh, product, bundle_id, team, archs = sys.argv[1:10]


def sha_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


with open(manifest_p, "r", encoding="utf-8") as f:
    m = json.load(f)
cef_ver = m["cef"]
chromium_ver = m["chromium"]
shim_abi = sha_file(header_p)
manifest_sha = sha_file(manifest_p)

layout = ""
if os.path.isfile(embed_p):
    with open(embed_p, "r", encoding="utf-8", errors="replace") as f:
        for line in f:
            mm = re.match(r'^LAYOUT="(.*)"\n?$', line)
            if mm:
                layout = mm.group(1)

lines = [f"manifest {manifest_sha}", f"layout {layout}", f"abi {shim_abi}"]
if os.path.isdir(shim_dir):
    shim_files = []
    stack = [shim_dir]
    while stack:
        d = stack.pop()
        with os.scandir(d) as it:
            for e in it:
                if e.is_dir(follow_symlinks=False):
                    stack.append(e.path)
                elif e.is_file(follow_symlinks=False) and (e.name.endswith(".h") or e.name.endswith(".mm")):
                    shim_files.append(e.path)
    shim_files.sort(key=lambda s: os.fsencode(s))
    for fp in shim_files:
        lines.append(sha_file(fp))
if os.path.isfile(build_sh):
    lines.append(sha_file(build_sh))
lines.extend([f"product {product}", f"bundle {bundle_id}", f"team {team}", f"archs {archs}"])

payload = ("\n".join(lines) + "\n").encode("utf-8", "surrogateescape")
key = hashlib.sha256(payload).hexdigest()[:16]
print(f"{cef_ver} {chromium_ver} {shim_abi} {key}")
PY
)

mkdir -p "$out"
pin="$out/cef-runtime.json"
rm -f "$out/reused" "$pin" "$out"/cef-runtime-*.tar.xz

remove_engine() {
  rm -rf "${frameworks:?}/$FRAMEWORK" "${frameworks:?}/$SHIM"
  for helper in "${helpers[@]}"; do rm -rf "$helper"; done
}

write_pin() { # <sha256> <size> <url> <file>
  /usr/bin/python3 - "$4" "$key" "$cef_version" "$chromium_version" "$shim_abi" "$1" "$2" "$3" "$team" "$folder" <<'PY'
import json, sys
path, key, cef, chromium, abi, sha, size, url, team, folder = sys.argv[1:]
pin = {"schema": 1, "key": key, "cef": cef, "chromium": chromium, "shim_abi": abi,
       "sha256": sha, "size": int(size), "url": url, "folder": folder}
if team:
    pin["team_id"] = team
with open(path, "w") as f:
    json.dump(pin, f, indent=2, sort_keys=True)
    f.write("\n")
PY
}

install_pin() {
  mkdir -p "$app/Contents/Resources"
  cp -c "$pin" "$app/Contents/Resources/cef-runtime.json" 2>/dev/null || cp "$pin" "$app/Contents/Resources/cef-runtime.json"
}

trusted_pin="${CMUX_CEF_RUNTIME_TRUSTED_PIN:-}"
if (( reuse )) && [[ -n "$trusted_pin" && -f "$trusted_pin" ]]; then
  published="$out/.published-pin.json"
  if curl -fsSL --retry 3 --connect-timeout 15 --max-time 60 --max-filesize 8192 \
    -o "$published" "$base_url/cef-runtime/$key/cef-runtime.json" 2>/dev/null; then
    if cmp -s "$published" "$trusted_pin" && \
      /usr/bin/python3 - "$trusted_pin" "$key" "$cef_version" "$chromium_version" "$shim_abi" "$folder" "$team" \
        "$base_url/cef-runtime/$key/cef-runtime-$key.tar.xz" <<'PY'
import json, re, sys
try:
    with open(sys.argv[1]) as f:
        pin = json.load(f)
    key, cef, chromium, abi, folder, team, url = sys.argv[2:]
    ok = (pin.get("schema") == 1 and pin.get("key") == key and
          pin.get("cef") == cef and pin.get("chromium") == chromium and
          pin.get("shim_abi") == abi and pin.get("folder") == folder and
          (pin.get("team_id") or "") == team and pin.get("url") == url and
          isinstance(pin.get("sha256"), str) and
          re.fullmatch(r"[0-9a-f]{64}", pin["sha256"]) is not None and
          type(pin.get("size")) is int and pin["size"] > 0)
except (OSError, ValueError, TypeError):
    ok = False
sys.exit(0 if ok else 1)
PY
    then
      cp -c "$trusted_pin" "$pin" 2>/dev/null || cp "$trusted_pin" "$pin"
      rm -f "$published"
      remove_engine
      install_pin
      echo "$key" > "$out/reused"
      echo "==> reused the published Chromium runtime $key"
      exit 0
    fi
    echo "==> the published pin for $key does not match this build; packing again" >&2
  fi
  rm -f "$published"
elif (( reuse )); then
  echo "==> no previously signed Chromium runtime pin; packing this engine" >&2
fi

stage="$(mktemp -d "${TMPDIR:-/tmp}/cef-runtime-pack.XXXXXX")"
trap 'rm -rf "$stage"' EXIT
runtime="$stage/$folder"
mkdir -p "$runtime"
# mv keeps the signatures (and their extended attributes) as sign-cef.sh wrote them.
mv "$frameworks/$FRAMEWORK" "$frameworks/$SHIM" "$runtime/"
for helper in "${helpers[@]}"; do mv "$helper" "$runtime/"; done
echo '{"schema": 1, "key": "'"$key"'"}' > "$stage/cef-runtime.json"

asset="cef-runtime-$key.tar.xz"
if (( darwin )); then
  COPYFILE_DISABLE=1 /usr/bin/tar --options xz:compression-level=9 -cJf "$out/$asset" -C "$stage" "$folder" cef-runtime.json
else # GNU tar (Linux CI) has no --options; xz reads its level from XZ_OPT.
  XZ_OPT=-9 /usr/bin/tar -cJf "$out/$asset" -C "$stage" "$folder" cef-runtime.json
fi
# Single-pass SHA-256 + stat size + pin write: avoids reading the multi-hundred-MB
# .tar.xz twice (shasum + wc -c) and eliminates 4 extra forks.
size="$(
  /usr/bin/python3 -I - "$out/$asset" "$pin" "$key" "$cef_version" "$chromium_version" "$shim_abi" \
    "$base_url/cef-runtime/$key/$asset" "$team" "$folder" <<'PY'
import hashlib
import json
import os
import sys

asset_p, pin_p, key, cef, chromium, abi, url, team, folder = sys.argv[1:10]
size = os.path.getsize(asset_p)
h = hashlib.sha256()
with open(asset_p, "rb") as f:
    for chunk in iter(lambda: f.read(1048576), b""):
        h.update(chunk)
pin = {
    "schema": 1,
    "key": key,
    "cef": cef,
    "chromium": chromium,
    "shim_abi": abi,
    "sha256": h.hexdigest(),
    "size": size,
    "url": url,
    "folder": folder,
}
if team:
    pin["team_id"] = team
with open(pin_p, "w", encoding="utf-8") as f:
    json.dump(pin, f, indent=2, sort_keys=True)
    f.write("\n")
print(size)
PY
)"
install_pin
echo "==> Chromium runtime $key: $out/$asset ($size bytes)"
