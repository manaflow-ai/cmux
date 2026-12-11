#!/usr/bin/env bash
# nightly.yml publish-nightly: "Upload nightly-next appcasts to R2". Moved out of the workflow to keep
# nightly.yml under GitHub's workflow file size limit; the step's env: still sets every input.
set -euo pipefail
# Compare-and-swap: written only while the live feed's newest build is below this
# one (If-Match on the bytes read), and only when this source descends from the
# live source. Build numbers are run ids, so they cannot establish source order.
: "${SOURCE_SHA:?the publication source SHA is required}"
# Validate the complete local batch before changing even one public feed.
# A malformed later appcast must leave the previous valid feeds untouched.
validated=false
for appcast in $NIGHTLY_FEEDS; do
  python3 "$PUBLISH_TOOLING/ci/nightly-next-guard.py" appcast "nightly-out/$appcast"
  validated=true
done
if [ "$validated" != true ]; then
  echo "No NIGHTLY NEXT appcasts to publish" >&2
  exit 1
fi
result="$(mktemp)"
trap 'rm -f "$result"' EXIT
written=false current=true refused=false readable=true
# The feed names this build only once every pack its app pins is public (2026-12-10: build
# 4848082832201 went live with no pack published, so its phone host could not start). The pins are
# the ones "Download the language packs" put in language-packs/; a build with none says so.
pins=()
for pin in language-packs/language-packs.json language-packs/tools/tool-packs.json; do
  if [ -f "$pin" ]; then pins+=(--pack-pins "$pin"); fi
done
if [ "${#pins[@]}" -eq 0 ]; then pins=(--no-pack-pins); fi
live_sources=()
for appcast in $NIGHTLY_FEEDS; do
  : > "$result"
  python3 "$PUBLISH_TOOLING/ci/publish-nightly-next-r2.py" write-feed --feed "nightly-out/$appcast" \
    --source-sha "$SOURCE_SHA" --github-output "$result" "${pins[@]}"
  if grep -qx 'feed_written=true' "$result"; then written=true; fi
  if ! grep -qx 'feed_current=true' "$result"; then current=false; fi
  if grep -qx 'publication_refused=true' "$result"; then
    refused=true
    live="$(sed -n 's/^publication_live_source=//p' "$result" | head -1)"
    if [[ -n "$live" ]]; then live_sources+=(--live "$live"); else readable=false; fi
  fi
done
# One refused feed must never be hidden by a later accepted feed's outputs.
printf 'feed_written=%s\nfeed_current=%s\npublication_refused=%s\n' "$written" "$current" "$refused" >> "$GITHUB_OUTPUT"
# Every refusal was this source or a newer one already live (one order read for all feeds, after the CAS loop):
# the job's "Fail when this build's publication was refused" step reads NEXT_FEED_REFUSAL and ends with a notice,
# not red. publication_refused stays true, so the GitHub release, tag and notes still skip this build.
if [[ "$refused" == true && "$readable" == true && ${#live_sources[@]} -gt 0 && -n "${GITHUB_ENV:-}" ]] \
  && python3 "$PUBLISH_TOOLING/ci/publish-nightly-next-r2.py" superseded "${live_sources[@]}" --source-sha "$SOURCE_SHA"; then
  echo "NEXT_FEED_REFUSAL=superseded" >> "$GITHUB_ENV"
fi
# Release push, only when a feed was actually written (write-feed
# records feed_written=true): the presence worker re-reads the public
# nightly-next feed and tells connected NEXT apps at once. No secret
# (it only reads an allowlisted public appcast, and a build only ever
# moves up); a failure never fails the step, and the worker's minute
# cron catches up. RELEASE_POKE_URL comes from the step env, so a test
# running this body without it never calls production.
if [[ -n "${RELEASE_POKE_URL:-}" ]] && grep -qx 'feed_written=true' "$GITHUB_OUTPUT"; then
  curl -fsS -X POST --max-time 10 --retry 3 "$RELEASE_POKE_URL" \
    || echo "::warning::release poke failed; the minute cron will catch up"
fi
