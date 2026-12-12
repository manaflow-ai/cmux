#!/usr/bin/env bash
# nightly.yml build-sign-notarize-nightly: "Fetch the published Chromium framework" runs `start`, which fetches in
# the background (scripts/ci/background_build.py) beside the steps before signing; "Codesign apps" runs `join`
# (at most 5 min, then the fetch is stopped) and hands the copy to sign-cef.sh as CMUX_CEF_REUSE_FRAMEWORK.
#
#   sign-fetch-published-chromium.sh start|join|fetch <out-dir>
#
# `fetch` copies "Chromium Embedded Framework.framework" out of the DMG the feed serves now (the newest item's
# full archive in $CHANNEL_FEED_BASE's feed for $NIGHTLY_VARIANT) into <out-dir>. It also copies the
# on-demand runtime pin only from a verified Developer ID app of this channel and team. The pin
# is sealed in that app's signature; cef-runtime-pack.sh compares the remote pin with it before
# signing another app that reuses the pack. sign-cef.sh puts the framework copy in place of its
# fresh signature only when both are the same code signed by the same signer, so while the Chromium engine
# (cef-manifest.json) is unchanged every build ships the same framework bytes and each Sparkle delta leaves the
# 270 MB framework out (Lawrence, relayed by Leo: "if chromium version doesn't change, update doesnt have to
# include chromium parts").
#
# Failed or timed-out fetches fall back to fresh signing after their process group has stopped.
# Every network call is bounded.
set -uo pipefail

mode="${1:-}"
out="${2:?usage: sign-fetch-published-chromium.sh start|join|fetch <out-dir>}"
if [[ -z "${RUNNER_TEMP:-}" || "$out" != "$RUNNER_TEMP/cef-reuse" ]]; then
  echo "refusing Chromium reuse output outside RUNNER_TEMP/cef-reuse: $out" >&2
  exit 2
fi
state="$out.state"
cancelled="$state/published-chromium.cancelled"
background_build="$(dirname "$0")/../background_build.py"
clear_output() {
  if ! rm -rf -- "$out" || [[ -e "$out" || -L "$out" ]]; then
    echo "could not clear the published Chromium reuse output: $out" >&2
    return 1
  fi
}
case "$mode" in
  start)
    clear_output || exit 1
    python3 "$background_build" start --state "$state" published-chromium -- bash "$0" fetch "$out" ||
      echo "could not start the published Chromium framework fetch"
    exit 0 ;;
  join)
    [[ -d "$state" ]] || exit 0
    # The one-Mac publisher can join before the stray-process guard and again at Codesign.
    if [[ -d "$cancelled" && ! -L "$cancelled" ]]; then
      clear_output || exit 1
      exit 0
    fi
    result=0
    python3 "$background_build" join --state "$state" published-chromium --timeout 300 --cancel-on-failure || result=$?
    case "$result" in
      0) exit 0 ;;
      3|124)
        clear_output || exit 1
        mkdir -- "$cancelled" || exit 1
        echo "::warning::no published Chromium framework to reuse; signing the embedded one"
        exit 0 ;;
      *) exit 1 ;;  # The helper did not confirm the writer stopped.
    esac ;;
  fetch) clear_output || exit 1 ;;
  *) echo "usage: sign-fetch-published-chromium.sh start|join|fetch <out-dir>" >&2; exit 2 ;;
esac
# The feed names of "Inject nightly identities and metadata", which runs after this starts.
if [[ "${NIGHTLY_VARIANT:?}" == universal ]]; then appcast=appcast.xml; else appcast="appcast-$NIGHTLY_VARIANT.xml"; fi
feed_url="${CHANNEL_FEED_BASE:?}/$appcast"
work="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/cef-reuse.XXXXXX")"
mnt="$work/mnt"
attached=""
cleanup() {
  if [[ -n "$attached" ]]; then hdiutil detach -quiet -force "$mnt" >/dev/null 2>&1 || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
skip() { echo "no published Chromium framework to reuse: $*"; exit 0; }

curl -fsSL --retry 3 --max-time 60 -A "cmux-cef-reuse/1" -o "$work/feed.xml" "$feed_url" ||
  skip "could not read $feed_url"
# The first item is the build the feed serves; its full archive is the enclosure without sparkle:deltaFrom.
dmg_url="$(python3 -I - "$work/feed.xml" <<'PY'
import sys
import xml.etree.ElementTree as ET

SPARKLE = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
for item in ET.parse(sys.argv[1]).getroot().iter("item"):
    for enclosure in item.findall("enclosure"):
        if enclosure.get(SPARKLE + "deltaFrom") is None and enclosure.get("url"):
            print(enclosure.get("url"))
            sys.exit(0)
    break
sys.exit(1)
PY
)" || skip "$feed_url has no full archive"
case "$dmg_url" in https://*) ;; *) skip "the feed's archive is not https: $dmg_url" ;; esac

# The DMG (about 300 MB, files-next.cmux.com, not cached at the edge) is immutable per URL. The green run 49015880341
# fetched it in 31 s; run 49016452800 ran past the 300 s join. So it is kept on the runner (a rerun or the next tick on
# the same build never downloads twice) and a download that crawls (under 2 MB/s for 15 s) is cut and resumed with a
# range request instead of crawling on, all inside one 270 s budget (the join waits 300 s).
cache="${CMUX_CEF_REUSE_CACHE:-${HOME:-$work}/.cache/cmux-cef-reuse}"
mkdir -p "$cache" 2>/dev/null || cache="$work"
dmg="$cache/$(printf '%s' "$dmg_url" | shasum -a 256 | cut -c1-16).dmg"
if [[ ! -s "$dmg" ]]; then
  deadline=$(( SECONDS + 270 ))
  for attempt in 1 2 3 4 5 6 7 8; do
    left=$(( deadline - SECONDS ))
    (( left > 5 )) || break
    curl -fsSL -C - --speed-limit 2000000 --speed-time 15 --connect-timeout 15 --max-time "$left" \
      -A "cmux-cef-reuse/1" -o "$dmg.part" "$dmg_url" && { mv "$dmg.part" "$dmg"; break; }
    echo "published Chromium download attempt $attempt stopped after $(( SECONDS - (deadline - 270) )) s ($(stat -f %z "$dmg.part" 2>/dev/null || echo 0) bytes so far); resuming" >&2
  done
fi
[[ -s "$dmg" ]] || skip "could not download $dmg_url"
# Older copies are dropped; the part file of a stopped download stays for the next try.
find "$cache" -maxdepth 1 -name "*.dmg" -mmin +180 -delete 2>/dev/null || true
cp -c "$dmg" "$work/app.dmg" 2>/dev/null || ln -s "$dmg" "$work/app.dmg"
mkdir "$mnt"
hdiutil attach -quiet -nobrowse -readonly -noautoopen -mountpoint "$mnt" "$work/app.dmg" ||
  skip "could not attach $dmg_url"
attached=1
app=""
for candidate in "$mnt"/*.app; do
  if [[ -d "$candidate" ]]; then app="$candidate"; break; fi
done
[[ -n "$app" ]] || skip "$dmg_url has no app"
mkdir "$work/copy"
framework="$app/Contents/Frameworks/Chromium Embedded Framework.framework"
if [[ -d "$framework" ]]; then
  ditto "$framework" "$work/copy/Chromium Embedded Framework.framework" || skip "could not copy the framework"
fi
prior_pin="$app/Contents/Resources/cef-runtime.json"
# Plain codesign --verify establishes integrity, but an explicit Apple-issued
# Developer ID requirement also anchors the signer of this old app.
if [[ -f "$prior_pin" && ! -L "$prior_pin" && -n "${CHANNEL_BUNDLE_ID:-}" ]] &&
  /usr/bin/codesign --verify --strict \
    -R '=anchor apple generic and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "7WLXT3NR37"' \
    "$app" >/dev/null 2>&1; then
  signature="$(/usr/bin/codesign -dv --verbose=2 "$app" 2>&1 || true)"
  if grep -Fxq "Identifier=$CHANNEL_BUNDLE_ID" < <(printf '%s\n' "$signature") &&
    grep -Fxq 'TeamIdentifier=7WLXT3NR37' < <(printf '%s\n' "$signature"); then
    cp "$prior_pin" "$work/copy/cef-runtime.json"
  else
    echo "no trusted Chromium runtime pin: published app has another identity" >&2
  fi
elif [[ -f "$prior_pin" ]]; then
  echo "no trusted Chromium runtime pin: published app signature did not verify" >&2
fi
[[ -n "$(ls -A "$work/copy")" ]] || skip "$dmg_url has neither a reusable framework nor a trusted runtime pin"
# Copied aside and moved into place, so <out-dir> never holds a partial result.
clear_output || exit 1
mv "$work/copy" "$out" || { echo "could not install the published Chromium reuse output" >&2; exit 1; }
echo "fetched the verified Chromium reuse inputs of $dmg_url into $out"
