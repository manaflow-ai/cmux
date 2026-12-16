#!/usr/bin/env bash
# build-nightly-deltas: fetch the already-published variant DMG and appcast directly from the
# channel's public CDN feed before falling back to downloading the ~700 MB GitHub Actions artifact
# zip from Azure Blob storage. Any miss or integrity mismatch cleans up and exits non-zero so the
# parallel artifact downloader runs next.
set -euo pipefail

feed_base="${CHANNEL_FEED_BASE:-}"
prefix="${CHANNEL_DMG_PREFIX:-}"
variant="${NIGHTLY_VARIANT:-}"
build="${NIGHTLY_BUILD:-}"
out_dir="${DELTA_INPUT_DIR:-}"

[[ "$feed_base" =~ ^https?:// ]] || { echo "deltas-variant-from-feed: no CHANNEL_FEED_BASE; using artifact fallback" >&2; exit 1; }
[[ "$build" =~ ^[0-9]+$ && "$prefix" =~ ^[A-Za-z0-9._-]+$ && "$variant" =~ ^[A-Za-z0-9._-]+$ && -n "$out_dir" ]] \
  || { echo "deltas-variant-from-feed: invalid inputs (prefix=$prefix variant=$variant build=$build)" >&2; exit 1; }

dmg="${prefix}-${variant}-${build}.dmg"
feed="appcast.xml"
if [[ "$variant" != "universal" ]]; then
  feed="appcast-${variant}.xml"
fi

mkdir -p "$out_dir"
feed_path="$out_dir/$feed"
dmg_path="$out_dir/$dmg"
kept=0
trap 'if [[ "$kept" != 1 ]]; then rm -f "$feed_path" "$dmg_path"; fi' EXIT

started=$SECONDS
curl -fsSL --max-time 60 --retry 3 --retry-all-errors -A "cmux-delta-prebuild/1" \
  -o "$feed_path" "${feed_base%/}/$feed"

expected_len="$(python3 -I - "$feed_path" "$dmg" <<'PY'
import sys
import xml.etree.ElementTree as ET
from urllib.parse import urlparse

feed_path, dmg = sys.argv[1], sys.argv[2]
root = ET.parse(feed_path).getroot()
for enc in root.iter():
    if enc.tag == "enclosure" or enc.tag.endswith("}enclosure"):
        url = enc.attrib.get("url", "")
        if urlparse(url).path.rsplit("/", 1)[-1] == dmg:
            print(enc.attrib.get("length", ""))
            sys.exit(0)
sys.exit(1)
PY
)" || {
  echo "deltas-variant-from-feed: $feed at $feed_base does not list $dmg yet; falling back" >&2
  exit 1
}

curl -fsSL --max-time 300 --retry 3 --retry-all-errors -A "cmux-delta-prebuild/1" \
  -o "$dmg_path" "${feed_base%/}/$dmg"

actual_len="$(wc -c < "$dmg_path" | tr -d "[:space:]")"
[[ "$actual_len" =~ ^[0-9]+$ && "$actual_len" -gt 0 ]] || {
  echo "deltas-variant-from-feed: downloaded $dmg is empty" >&2
  exit 1
}
if [[ "$expected_len" =~ ^[0-9]+$ && "$expected_len" -gt 0 && "$actual_len" != "$expected_len" ]]; then
  echo "deltas-variant-from-feed: $dmg size mismatch (got $actual_len, appcast length $expected_len)" >&2
  exit 1
fi

kept=1
echo "deltas-variant-from-feed: fetched $dmg ($actual_len bytes) and $feed from ${feed_base%/} in $((SECONDS - started)) s"
