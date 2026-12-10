#!/usr/bin/env bash
# Keep an unsigned archive's Assets.car byte-identical between builds of the
# same asset catalog inputs.
#
# actool renders the layered AppIcon.icon into generated renditions whose
# names carry a random UUID, the pid and the clock; the catalog's key tables
# sort by those names, so two builds of one commit differ in Assets.car even
# though every pixel is the same (measured 2026-12-02: 328 of 6,553,784 bytes,
# docs/design/ship-without-update.md in cmuxterm-hq). This reuses the
# Assets.car actool made the first time for the same inputs and toolchain,
# after checking that the cached file and the fresh one describe the same
# renditions, so later builds ship the earlier, identical bytes.
#
# Usage: stable-assets-car.sh <App.app> <cache dir> <key part>...
#   The key parts name everything that decides actool's output (the catalog
#   tree ids, the configuration); the toolchain versions are added here.
# Prints one line: "assets.car: reused|stored|kept fresh (<reason>)".
# Never fails the build: any problem leaves the fresh Assets.car in place.
set -uo pipefail

app=$1 dir=$2; shift 2
car="$app/Assets.car"
schema=1 keep=8
[[ -f "$car" ]] || { echo "assets.car: none in $app"; exit 0; }

toolchain=$(xcodebuild -version 2>/dev/null | tr '\n' ' ';
            xcrun --sdk iphoneos --show-sdk-build-version 2>/dev/null;
            xcrun actool --version 2>/dev/null | tr -d ' \n\t')
[[ -n "$toolchain" ]] || { echo "assets.car: kept fresh (no toolchain version)"; exit 0; }
key=$(printf '%s\n' "schema=$schema" "$toolchain" "$@" | shasum -a 256 | cut -c1-32)
entry="$dir/$key"

# The renditions a catalog holds, without the parts that change per run:
# the header timestamp, the random suffix of generated rendition names, and
# the digests that cover those names.
describe() {  # <Assets.car>
  xcrun assetutil --info "$1" 2>/dev/null | python3 -I -c '
import json, re, sys
items = json.load(sys.stdin)
gen = re.compile(r"[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}-\d+-[0-9A-Fa-f]+")
out = []
for item in items:
    item = {k: v for k, v in item.items() if k not in ("Timestamp", "SHA1Digest")}
    out.append(json.loads(gen.sub("GEN", json.dumps(item, sort_keys=True))))
out.sort(key=lambda i: json.dumps(i, sort_keys=True))
print(json.dumps(out, sort_keys=True))'
}

mkdir -p "$dir" || { echo "assets.car: kept fresh (cache dir not writable)"; exit 0; }
fresh=$(describe "$car")
[[ -n "$fresh" ]] || { echo "assets.car: kept fresh (assetutil could not read it)"; exit 0; }

if [[ -f "$entry/Assets.car" && -f "$entry/info.json" ]]; then
  if [[ $(stat -f %z "$entry/Assets.car") == $(stat -f %z "$car") ]] \
     && [[ "$(cat "$entry/info.json")" == "$fresh" ]] \
     && [[ "$(describe "$entry/Assets.car")" == "$fresh" ]]; then
    cp "$entry/Assets.car" "$car.stable" && mv -f "$car.stable" "$car" \
      || { rm -f "$car.stable"; echo "assets.car: kept fresh (copy failed)"; exit 0; }
    touch "$entry"
    echo "assets.car: reused $key"
    exit 0
  fi
  # Same key but other renditions: actool changed under the same version
  # strings. Replace the entry with this build's output.
  rm -rf "$entry"
fi

tmp="$dir/.tmp.$$"
rm -rf "$tmp"; mkdir -p "$tmp" \
  && cp "$car" "$tmp/Assets.car" && printf '%s' "$fresh" > "$tmp/info.json" \
  && mv "$tmp" "$entry" \
  || { rm -rf "$tmp"; echo "assets.car: kept fresh (could not store)"; exit 0; }

# Bound the cache: keep the most recently used entries.
ls -1t "$dir" 2>/dev/null | grep -E '^[0-9a-f]{32}$' | tail -n +$((keep + 1)) \
  | while read -r old; do rm -rf "${dir:?}/$old"; done
echo "assets.car: stored $key"
