#!/usr/bin/env bash
# Build Sparkle deltas to this nightly build from the newest earlier builds of
# its track, and the revised appcast that offers them.
#
#   scripts/ci/generate-nightly-deltas.sh <new.dmg> <full-feed.xml> <out-dir>
#
# Environment: CHANNEL_RELEASE_TAG, CHANNEL_DMG_PREFIX, NIGHTLY_VARIANT,
# NIGHTLY_BUILD, GH_TOKEN (the fetch only), the key variables scripts/ci/nightly-sparkle-key.sh
# reads, and optionally SPARKLE_CHANNEL, GITHUB_REPOSITORY, SPARKLE_PREBUILT_DELTAS_DIR,
# SPARKLE_PREBUILT_BASES_DIR, NIGHTLY_DELTA_BASE_REUSE_DIR (verified read-only objects), and
# NIGHTLY_DELTAS_PREBUILD_ONLY (below).
#
# A Mac downloads a delta only when its installed build is a delta base; any
# other Mac downloads the full DMG. Macs check hourly and nightly-next ships
# every 20-40 minutes, so a running Mac is usually 1-3 builds behind and a Mac
# that slept is a day or more behind. The bases are the three newest earlier
# builds plus the newest ones at least 24 and 72 hours old.
#
# <out-dir> receives the revised feed (named like <full-feed.xml>) and one
# "<prefix>-<variant>-<new>-<old>.delta" per base. With no earlier build to
# diff from, the full feed is copied unchanged.
set -euo pipefail
{ set +x; } 2>/dev/null  # signing/notary secrets: never in an xtrace (tests/test_secret_scripts_never_trace.py)

if [[ $# -ne 3 ]]; then
  sed -n '2,5p' "$0" >&2
  exit 2
fi
DMG="$1"
FULL_FEED="$2"
OUT_DIR="$3"
: "${CHANNEL_RELEASE_TAG:?}" "${CHANNEL_DMG_PREFIX:?}" "${NIGHTLY_VARIANT:?}" "${NIGHTLY_BUILD:?}"
RECENT_BASES=3
OLDER_BASE_HOURS=(24 72)
# NIGHTLY_DELTAS_NEAREST_SHIPPED=true (nightly.yml, nightly-next track): the build already shipped the deltas
# from its 3 nearest builds (appcast-with-nearest-deltas.sh, hq#13299), so this tail adds only the ~1 and
# ~3 day bases, which the republish merges into the live item.
if [[ "${NIGHTLY_DELTAS_NEAREST_SHIPPED:-}" == true ]]; then
  RECENT_BASES=0
fi

scripts_dir="$(cd "$(dirname "$0")/.." && pwd)"
feed="$(basename "$FULL_FEED")"
test -s "$DMG"
dmg_size="$(wc -c < "$DMG" | tr -d ' ')"
# Deltas at or above this share of the full DMG are discarded so Sparkle users
# download the full DMG instead of an oversized patch (and CI skips uploading it).
MAX_DELTA_RATIO_PERCENT="${NIGHTLY_DELTA_MAX_RATIO_PERCENT:-70}"
case "$MAX_DELTA_RATIO_PERCENT" in
  ''|*[!0-9]*) echo "NIGHTLY_DELTA_MAX_RATIO_PERCENT must be an integer 1..100, got: $MAX_DELTA_RATIO_PERCENT" >&2; exit 2 ;;
esac
if [[ "$MAX_DELTA_RATIO_PERCENT" -lt 1 || "$MAX_DELTA_RATIO_PERCENT" -gt 100 ]]; then
  echo "NIGHTLY_DELTA_MAX_RATIO_PERCENT must be 1..100, got: $MAX_DELTA_RATIO_PERCENT" >&2
  exit 2
fi
# LZFSE compresses ~2.8x faster and applies ~3x faster than LZMA on Sparkle
# format 4 deltas with modest size growth; callers may override explicitly.
export SPARKLE_DELTA_COMPRESSION="${SPARKLE_DELTA_COMPRESSION:-lzfse}"
mkdir -p "$OUT_DIR"
previous="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nightly-delta-previous.XXXXXX")"
previous_dates="$(mktemp "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/nightly-delta-dates.XXXXXX")"
trap 'rm -rf "$previous" "$previous_dates"' EXIT

prune_oversized_deltas() {
  local dir="$1" feed_xml="${2:-}"
  [[ "$MAX_DELTA_RATIO_PERCENT" -lt 100 && "$dmg_size" -gt 0 ]] || return 0
  python3 - "$dir" "$dmg_size" "$MAX_DELTA_RATIO_PERCENT" "$feed_xml" <<'PY'
import pathlib, re, sys, urllib.parse
out_dir = pathlib.Path(sys.argv[1])
dmg_size = int(sys.argv[2])
max_pct = int(sys.argv[3])
feed_path = pathlib.Path(sys.argv[4]) if sys.argv[4] else None
limit = (dmg_size * max_pct) // 100
dropped = []
oversized_bases = []
for delta in sorted(out_dir.glob("*.delta")):
    size = delta.stat().st_size
    if size >= limit:
        pct = (size * 100.0) / dmg_size
        print(f"discarding oversized delta {delta.name} ({size} bytes = {pct:.1f}% of {dmg_size}-byte DMG >= {max_pct}%)")
        delta.unlink()
        dropped.append(delta.name)
        m = re.search(r"-(\d+)\.delta$", delta.name)
        if m:
            oversized_bases.append(m.group(1))
if oversized_bases and not feed_path:
    # Record pruned bases during prebuild so the keyed signing run skips
    # recomputing already-proven-oversized deltas (e.g. x86_64/universal RCs).
    record = out_dir / "oversized-bases.txt"
    existing = set()
    if record.is_file():
        existing = {line.strip() for line in record.read_text(encoding="utf-8").splitlines() if line.strip().isdigit()}
    record.write_text("\n".join(sorted(existing | set(oversized_bases))) + "\n", encoding="utf-8")
if dropped and feed_path and feed_path.is_file():
    xml = feed_path.read_text(encoding="utf-8")
    for name in dropped:
        names = {name, urllib.parse.quote(name)}
        for candidate in names:
            xml = re.sub(
                r"\s*<enclosure\b[^>]*url=\"[^\"]*/" + re.escape(candidate) + r"\"[^>]*/>",
                "",
                xml,
            )
    xml = re.sub(r"\s*<sparkle:deltas>\s*</sparkle:deltas>", "", xml)
    feed_path.write_text(xml, encoding="utf-8")
PY
}

# SPARKLE_PREBUILT_BASES_DIR (generate-nightly-deltas, on the signer): the bases build-nightly-deltas fetched
# and handed over beside its deltas, with their upload dates (dates.json). The signer makes no GitHub call
# (RFD 0217, the signer only signs): only regular files named like an earlier build of this variant are taken,
# and with no handed bases the build keeps its full-only feed. Unset (build-nightly-deltas), the bases are
# fetched from the release here.
if [[ -n "${SPARKLE_PREBUILT_BASES_DIR+set}" ]]; then
  handed="$SPARKLE_PREBUILT_BASES_DIR"
  base_prefix="${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}-"
  if [[ -d "$handed" && -f "$handed/dates.json" && ! -L "$handed/dates.json" ]] && [[ -z "$(find "$handed" -type l)" ]]; then
    for base in "$handed/$base_prefix"*.dmg; do
      [[ -f "$base" ]] || continue
      build="$(basename "$base" .dmg)"
      build="${build#"$base_prefix"}"
      [[ "$build" =~ ^[0-9]+$ && "$build" != "$NIGHTLY_BUILD" ]] || continue
      cp "$base" "$previous/"
    done
    cp "$handed/dates.json" "$previous_dates"
  fi
  echo "bases: $(find "$previous" -maxdepth 1 -name '*.dmg' | wc -l | tr -d ' ') handed by build-nightly-deltas; GitHub calls: 0"
else
  reuse_args=()
  if [[ -n "${NIGHTLY_DELTA_BASE_REUSE_DIR:-}" ]]; then
    reuse_args+=(--reuse-dir "$NIGHTLY_DELTA_BASE_REUSE_DIR")
  fi
  python3 "$scripts_dir/ci/fetch-previous-nightly-dmgs.py" \
    --repo "${GITHUB_REPOSITORY:-manaflow-ai/cmux}" \
    --release-tag "$CHANNEL_RELEASE_TAG" \
    --name-prefix "${CHANNEL_DMG_PREFIX}-" \
    --variant "$NIGHTLY_VARIANT" \
    --exclude-build "$NIGHTLY_BUILD" \
    --target-size "$dmg_size" \
    --count "$RECENT_BASES" \
    $(printf -- '--older-than-hours %s ' "${OLDER_BASE_HOURS[@]}") \
    --out "$previous" \
    --dates-out "$previous_dates" \
    ${reuse_args[@]+"${reuse_args[@]}"}
fi

# Drop previous DMGs whose delta was already proven oversized during prebuild so
# generate_appcast on the signing Mac never recomputes and re-discards them.
if [[ "${NIGHTLY_DELTAS_PREBUILD_ONLY:-}" != 1 && -n "${SPARKLE_PREBUILT_DELTAS_DIR:-}" && -f "${SPARKLE_PREBUILT_DELTAS_DIR}/oversized-bases.txt" ]]; then
  while IFS= read -r oversized_base; do
    [[ "$oversized_base" =~ ^[0-9]+$ ]] || continue
    for candidate in "$previous"/*-"$oversized_base".dmg; do
      [[ -f "$candidate" ]] || continue
      echo "skipping previous base $(basename "$candidate"): prebuild already pruned oversized delta"
      rm -f "$candidate"
    done
  done < "${SPARKLE_PREBUILT_DELTAS_DIR}/oversized-bases.txt"
fi

if ! compgen -G "$previous/*.dmg" >/dev/null; then
  echo "No previous $NIGHTLY_VARIANT archive; retaining the full-only appcast"
  cp "$FULL_FEED" "$OUT_DIR/$feed"
  exit 0
fi
# NIGHTLY_DELTAS_PREBUILD_ONLY=1 (build-nightly-deltas): only the delta files, with no key, into <out-dir>.
# The keyed run (generate-nightly-deltas) reuses them through SPARKLE_PREBUILT_DELTAS_DIR, drops any whose
# base it drops, and builds any that are missing.
if [[ "${NIGHTLY_DELTAS_PREBUILD_ONLY:-}" == 1 ]]; then
  SPARKLE_PREBUILD_ONLY_DIR="$OUT_DIR" \
  SPARKLE_PREVIOUS_ARCHIVES_DIR="$previous" \
  SPARKLE_MAXIMUM_DELTAS="$(find "$previous" -maxdepth 1 -name '*.dmg' | wc -l | tr -d ' ')" \
    "$scripts_dir/sparkle_generate_appcast.sh" "$DMG" "$CHANNEL_RELEASE_TAG"
  prune_oversized_deltas "$OUT_DIR"
  # The keyed run on the signer takes these bases (SPARKLE_PREBUILT_BASES_DIR) instead of fetching them.
  mkdir -p "$OUT_DIR/bases"
  mv "$previous"/*.dmg "$OUT_DIR/bases/"
  cp "$previous_dates" "$OUT_DIR/bases/dates.json"
  exit 0
fi
SPARKLE_PRIVATE_KEY="$("$scripts_dir/ci/nightly-sparkle-key.sh")"
export SPARKLE_PRIVATE_KEY
SPARKLE_PUBLIC_KEY="$(
  printf '%s' "$SPARKLE_PRIVATE_KEY" |
    env -u SPARKLE_PRIVATE_KEY \
      -u SHARED_SPARKLE_PRIVATE_KEY \
      -u NIGHTLY_SPARKLE_PRIVATE_KEY \
      -u NEXT_SPARKLE_PRIVATE_KEY \
      swift "$scripts_dir/derive_sparkle_public_key.swift" --stdin
)"
export SPARKLE_PUBLIC_KEY
"$scripts_dir/ci/drop-previous-nightlies-with-other-sparkle-key.sh" "$previous" "$SPARKLE_PUBLIC_KEY"
# The full feed's item for this DMG already carries the bundle's macOS floor
# (appcast_minimum_system_version.py floor); keep it.
SPARKLE_MINIMUM_SYSTEM_VERSION="$(python3 - "$FULL_FEED" "$(basename "$DMG")" <<'PY'
import re, sys
feed, archive = sys.argv[1], sys.argv[2]
for item in re.findall(r"<item>.*?</item>", open(feed, encoding="utf-8").read(), re.S):
    if archive in item:
        m = re.search(r"<sparkle:minimumSystemVersion>\s*([^<]*?)\s*</sparkle:minimumSystemVersion>", item)
        if m:
            print(m.group(1))
            sys.exit(0)
sys.exit(f"no sparkle:minimumSystemVersion for {archive} in {feed}")
PY
)"
export SPARKLE_MINIMUM_SYSTEM_VERSION
SPARKLE_PREVIOUS_ARCHIVES_DIR="$previous" \
SPARKLE_MAXIMUM_DELTAS="$(find "$previous" -maxdepth 1 -name '*.dmg' | wc -l | tr -d ' ')" \
SPARKLE_DELTA_NAME_PREFIX="${CHANNEL_DMG_PREFIX}-${NIGHTLY_VARIANT}-" \
  "$scripts_dir/sparkle_generate_appcast.sh" "$DMG" "$CHANNEL_RELEASE_TAG" "$OUT_DIR/$feed"
# generate_appcast rewrites the items; keep the full feed's changelog
# <description> for this build (cx-lntk).
python3 "$scripts_dir/ci/appcast_carry_description.py" "$FULL_FEED" "$OUT_DIR/$feed" "$NIGHTLY_BUILD"
# generate_appcast dates every item by its archive's mtime, so each item would
# get this run's time. Keep each build's first-publish date: this build's from
# the full feed it was published with, earlier builds' from their upload time.
python3 "$scripts_dir/ci/appcast_keep_pubdates.py" "$OUT_DIR/$feed" --feed "$FULL_FEED" --dates "$previous_dates"
prune_oversized_deltas "$OUT_DIR" "$OUT_DIR/$feed"
