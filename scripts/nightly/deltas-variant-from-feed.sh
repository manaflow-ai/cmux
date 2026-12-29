#!/usr/bin/env bash
# build-nightly-deltas / generate-nightly-deltas: fetch the already-published variant DMG and
# appcast directly from the channel's public CDN feed (or GitHub Release fallback when the CDN
# feed returns 404, e.g. rc/** channels published on the `rc` release tag) before falling back
# to downloading the ~700 MB GitHub Actions artifact zip from Azure Blob storage. Any miss or
# integrity mismatch cleans up and exits non-zero so the artifact downloader runs next.
set -euo pipefail

feed_base="${CHANNEL_FEED_BASE:-}"
release_tag="${CHANNEL_RELEASE_TAG:-}"
repo="${GITHUB_REPOSITORY:-manaflow-ai/cmux}"
prefix="${CHANNEL_DMG_PREFIX:-}"
variant="${NIGHTLY_VARIANT:-}"
build="${NIGHTLY_BUILD:-}"
out_dir="${DELTA_INPUT_DIR:-}"
release_download_base="${DELTA_RELEASE_DOWNLOAD_BASE:-}"

[[ "$build" =~ ^[0-9]+$ && "$prefix" =~ ^[A-Za-z0-9._-]+$ && "$variant" =~ ^[A-Za-z0-9._-]+$ && -n "$out_dir" ]] \
  || { echo "deltas-variant-from-feed: invalid inputs (prefix=$prefix variant=$variant build=$build)" >&2; exit 1; }

candidate_bases=()
if [[ "$feed_base" =~ ^https?:// ]]; then
  candidate_bases+=("${feed_base%/}")
fi
if [[ -n "$release_download_base" && "$release_download_base" =~ ^https?:// ]]; then
  rel_base="${release_download_base%/}"
  if [[ ${#candidate_bases[@]} -eq 0 || "${candidate_bases[0]}" != "$rel_base" ]]; then
    candidate_bases+=("$rel_base")
  fi
elif [[ "$release_tag" =~ ^[A-Za-z0-9._-]+$ && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
  rel_base="https://github.com/${repo}/releases/download/${release_tag}"
  if [[ ${#candidate_bases[@]} -eq 0 || "${candidate_bases[0]}" != "$rel_base" ]]; then
    candidate_bases+=("$rel_base")
  fi
fi

if [[ ${#candidate_bases[@]} -eq 0 ]]; then
  echo "deltas-variant-from-feed: no CHANNEL_FEED_BASE or CHANNEL_RELEASE_TAG; using artifact fallback" >&2
  exit 1
fi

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

# Fetch URL with retries and an automatic HTTP/1.1 retry on transient TLS/HTTP2 framing EOFs
# (curl exits 16=HTTP2, 35=TLS handshake/EOF, 56=recv failure, 92=HTTP2 stream error).
fetch_url() {
  local max_time="$1"
  local dest="$2"
  local url="$3"
  local rc=0
  curl -fsSL --connect-timeout 15 --max-time "$max_time" --retry 4 --retry-delay 2 --retry-all-errors \
    -A "cmux-delta-prebuild/1" -o "$dest" "$url" || rc=$?
  if [[ "$rc" == 0 ]]; then
    return 0
  fi
  case "$rc" in
    16|35|56|92)
      echo "deltas-variant-from-feed: transient curl exit $rc on $url; retrying with --http1.1" >&2
      rm -f "$dest"
      curl -fsSL --http1.1 --connect-timeout 15 --max-time "$max_time" --retry 3 --retry-delay 2 --retry-all-errors \
        -A "cmux-delta-prebuild/1" -o "$dest" "$url"
      return $?
      ;;
    *)
      return "$rc"
      ;;
  esac
}

parse_appcast_entry() {
  python3 -I - "$1" "$2" <<'PY'
import sys
import xml.etree.ElementTree as ET
from urllib.parse import urlparse

feed_path, dmg = sys.argv[1], sys.argv[2]
try:
    root = ET.parse(feed_path).getroot()
except ET.ParseError:
    sys.exit(1)
for enc in root.iter():
    if enc.tag == "enclosure" or enc.tag.endswith("}enclosure"):
        url = enc.attrib.get("url", "").strip()
        if urlparse(url).path.rsplit("/", 1)[-1] == dmg:
            length = enc.attrib.get("length", "").strip()
            print(f"{length}\t{url}")
            sys.exit(0)
sys.exit(1)
PY
}

started=$SECONDS
for base in "${candidate_bases[@]}"; do
  rm -f "$feed_path" "$dmg_path"
  if ! fetch_url 60 "$feed_path" "${base}/$feed"; then
    echo "deltas-variant-from-feed: $feed unavailable at $base; trying next source" >&2
    continue
  fi

  entry="$(parse_appcast_entry "$feed_path" "$dmg")" || {
    echo "deltas-variant-from-feed: $feed at $base does not list $dmg yet; trying next source" >&2
    continue
  }
  expected_len="${entry%%$'\t'*}"
  enclosure_url="${entry#*$'\t'}"

  dmg_fetched=0
  dmg_src="${base}/$dmg"
  if fetch_url 300 "$dmg_path" "$dmg_src"; then
    dmg_fetched=1
  elif [[ -n "$enclosure_url" && "$enclosure_url" != "$dmg_src" && "$enclosure_url" =~ ^https?:// ]]; then
    echo "deltas-variant-from-feed: $dmg unavailable at $dmg_src; trying enclosure URL $enclosure_url" >&2
    if fetch_url 300 "$dmg_path" "$enclosure_url"; then
      dmg_fetched=1
      dmg_src="$enclosure_url"
    fi
  fi
  if [[ "$dmg_fetched" != 1 ]]; then
    echo "deltas-variant-from-feed: failed to fetch $dmg from $base; trying next source" >&2
    continue
  fi

  actual_len="$(wc -c < "$dmg_path" | tr -d "[:space:]")"
  if [[ ! "$actual_len" =~ ^[0-9]+$ || "$actual_len" -le 0 ]]; then
    echo "deltas-variant-from-feed: downloaded $dmg from $dmg_src is empty; trying next source" >&2
    continue
  fi
  if [[ "$expected_len" =~ ^[0-9]+$ && "$expected_len" -gt 0 && "$actual_len" != "$expected_len" ]]; then
    echo "deltas-variant-from-feed: $dmg size mismatch from $dmg_src (got $actual_len, appcast length $expected_len)" >&2
    continue
  fi

  kept=1
  echo "deltas-variant-from-feed: fetched $dmg ($actual_len bytes) and $feed from $base in $((SECONDS - started)) s"
  exit 0
done

echo "deltas-variant-from-feed: exhausted all feed/release sources for $dmg; falling back to artifact download" >&2
exit 1
