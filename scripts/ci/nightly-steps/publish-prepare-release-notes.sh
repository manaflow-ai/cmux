#!/usr/bin/env bash
# nightly.yml publish-nightly: "Prepare nightly release notes and appcast summaries".
# Moved out of the workflow verbatim to keep nightly.yml under GitHub's
# workflow file size limit; the step's env: still sets every input.
#
# The step's notes, moved from nightly.yml:
# The notes take seconds. Bounded here, a slow notes run fails before
# any asset upload instead of using up the job's time and being
# cancelled mid-upload (run 37611677848 left partial assets that way).
# 60 of these minutes are the most its gh calls may wait for a rate-limit
# reset (gh_budget_wait.sh); the job's timeout leaves 20 after them.
# nightly-next runs are pushes to nightly-next; their PRs merge into feat-cmux-next.
set -euo pipefail
read -ra feeds < <(printf '%s\n' "$NIGHTLY_FEEDS")
# `prefetch` (nightly-next-one's one-job.sh deltas-start, in the background beside the bundle's checks, with no
# token): only the git fetch of the span the notes cover, from the same live-feed commit as below, so this
# step's own fetch finds it there. Run 44893172356 spent 30 s of this step's 91 s on it (2026-11-21).
if [ "${1:-}" = prefetch ]; then
  since="$(python3 "$PUBLISH_TOOLING/ci/nightly_version.py" published-source --feed "${NIGHTLY_NEXT_FEED_BASE}/${feeds[0]}")" \
    || since="${PUBLISHED_SHA:-}"
  [[ "$since" =~ ^[0-9a-f]{40}$ && "$since" != "$NOTES_HEAD" ]] || exit 0
  exec ./scripts/cmux-next/fetch-release-notes-span.sh origin "$NOTES_HEAD" nightly-next "$since"
fi
# nightly-next: the previous published commit is the live feed's newest cmux:sourceCommit. The feed is written
# by the publishing job itself (a compare-and-swap that only moves to a descendant source); the release body and
# tag that decide read come from the previous run's tail, after its feed, and the push slot no longer waits for
# that tail (nightly.yml's concurrency, nightly-next-one-push). An unreadable feed, a newest item with no
# source, or this build's own source (a re-attempt after its feed write) keeps decide's commit.
notes_base=()
if [ "$NIGHTLY_TRACK" = nightly-next ] && [ -n "${NIGHTLY_NEXT_FEED_BASE:-}" ] && [ "${#feeds[@]}" -gt 0 ]; then
  if from_feed="$(python3 "$PUBLISH_TOOLING/ci/nightly_version.py" published-source \
      --feed "${NIGHTLY_NEXT_FEED_BASE}/${feeds[0]}")" && [[ "$from_feed" =~ ^[0-9a-f]{40}$ ]] \
      && [ "$from_feed" != "$NOTES_HEAD" ]; then
    if [ "$from_feed" != "${PUBLISHED_SHA:-}" ]; then
      echo "::notice title=Published commit from the feed::the live feed serves $from_feed; decide read ${PUBLISHED_SHA:-nothing} from the release body"
    fi
    PUBLISHED_SHA="$from_feed"
    notes_base=(--base "$from_feed")
  else
    echo "::warning::could not read the published commit from ${NIGHTLY_NEXT_FEED_BASE}/${feeds[0]}; using decide's ${PUBLISHED_SHA:-<none>}"
  fi
fi
echo "published_sha=${PUBLISHED_SHA:-}" >> "$GITHUB_OUTPUT"
# The appcast's and release body's PR list start here. With no published commit (an unreadable feed, or this
# build's own source already newest on a re-attempt, and none from decide) it is the commit of the live
# feed's newest item below this build, so a publish never ships without its PR list.
span_since="${PUBLISHED_SHA:-}"
if [ -z "$span_since" ] && [ "$NIGHTLY_TRACK" = nightly-next ] && [ -n "${NIGHTLY_NEXT_FEED_BASE:-}" ] && [ "${#feeds[@]}" -gt 0 ]; then
  span_since="$(python3 "$PUBLISH_TOOLING/ci/nightly_version.py" published-source --before "$NIGHTLY_BUILD" \
    --feed "${NIGHTLY_NEXT_FEED_BASE}/${feeds[0]}" || true)"
  [[ "$span_since" =~ ^[0-9a-f]{40}$ ]] || span_since=""
  echo "::notice title=PR list span::no published commit recorded; the PR list starts at the feed's previous build ${span_since:-<none>}"
fi
download="https://github.com/${GITHUB_REPOSITORY}/releases/download/${CHANNEL_RELEASE_TAG}"
arm64_line="- [Apple silicon: ${CHANNEL_DMG_PREFIX}-arm64.dmg](${download}/${CHANNEL_DMG_PREFIX}-arm64.dmg), feed \`appcast-arm64.xml\`"
if [ "$NIGHTLY_TRACK" = nightly-next ] && [[ " ${NIGHTLY_PUBLISH_VARIANTS:-arm64} " == *" x86_64 "* ]]; then
  intel_line="- [Intel: ${CHANNEL_DMG_PREFIX}-x86_64.dmg](${download}/${CHANNEL_DMG_PREFIX}-x86_64.dmg), feed \`appcast-x86_64.xml\`"
  downloads="**${NOTES_APP_NAME}** ships for Apple silicon and Intel Macs (bundle ID \`${NOTES_BUNDLE_ID}\`):
${arm64_line}
${intel_line}"
elif [ "$NIGHTLY_TRACK" = rc ]; then
  downloads="**${NOTES_APP_NAME}** ships for Apple silicon and Intel Macs (bundle ID \`${NOTES_BUNDLE_ID}\`):"
  if [[ " ${NIGHTLY_PUBLISH_VARIANTS:-arm64} " == *" universal "* ]]; then
    downloads+="
- [Universal (Apple silicon & Intel): ${CHANNEL_DMG_PREFIX}.dmg](${download}/${CHANNEL_DMG_PREFIX}.dmg), feed \`appcast.xml\`"
  fi
  if [[ " ${NIGHTLY_PUBLISH_VARIANTS:-arm64} " == *" arm64 "* ]]; then
    downloads+="
${arm64_line}"
  fi
  if [[ " ${NIGHTLY_PUBLISH_VARIANTS:-arm64} " == *" x86_64 "* ]]; then
    downloads+="
- [Intel: ${CHANNEL_DMG_PREFIX}-x86_64.dmg](${download}/${CHANNEL_DMG_PREFIX}-x86_64.dmg), feed \`appcast-x86_64.xml\`"
  fi
else
  downloads="**${NOTES_APP_NAME}** ships for Apple silicon only (bundle ID \`${NOTES_BUNDLE_ID}\`):
${arm64_line}"
fi
# The release metadata steps below list the same downloads.
{
  echo "downloads<<CMUX_DOWNLOADS_EOF"
  printf '%s\n' "$downloads"
  echo "CMUX_DOWNLOADS_EOF"
} >> "$GITHUB_OUTPUT"
cat > nightly-downloads.md <<EOF
Automated ${CHANNEL} build for \`${NOTES_HEAD:0:7}\` from \`${NOTES_BRANCH}\`.
Published commit: \`${NOTES_HEAD}\`.
${downloads}
EOF
# nightly-next builds its appcast changelog and PR list below from local git
# via scripts/cmux-next/release-notes.py and does not publish nightly-notes.md.
if [ "$NIGHTLY_TRACK" != nightly-next ]; then
  # Older builds on this rolling release bundle GNU libintl in the ghostty
  # CLI helper; keep the LGPL source notice while the source is attached.
  if gh release view "$CHANNEL_RELEASE_TAG" --repo "$GITHUB_REPOSITORY" --json assets \
      -q '.assets[].name' | grep -qx 'gettext-0.24.tar.gz'; then
    cat >> nightly-downloads.md <<'EOF'

Nightly builds whose ghostty CLI helper contains GNU libintl from gettext 0.24 (LGPL-2.1-or-later) have the complete corresponding source and license text attached to this release (`gettext-0.24.tar.gz`, `COPYING.LIB`).
EOF
  fi
  # Read the live completed publication under the channel writer lock,
  # rather than the decide job's baseline from before the build started.
  # nightly_release_notes.py preserves the cmux-published-sha: marker
  # used for the next exact range and its repair/recovery path.
  python3 "$PUBLISH_TOOLING/ci/nightly_release_notes.py" \
    --repo "$GITHUB_REPOSITORY" --tag "$CHANNEL_RELEASE_TAG" \
    --head "$NOTES_HEAD" --branch "$NOTES_BRANCH" \
    --details nightly-downloads.md --out nightly-notes.md \
    --appcasts nightly-out --build "$NIGHTLY_BUILD" --feeds "${feeds[@]}" ${notes_base[@]+"${notes_base[@]}"}
fi
# cmux-next lands commits, not PRs: its appcast item carries a short
# changelog of the user-facing commit subjects since the previous
# published build (New / Fixed / Changed, at most 8 lines, plain
# text; cx-lntk). The app shows the same lines from the signed notes.
if [ "$NIGHTLY_TRACK" = nightly-next ] && [ -n "$span_since" ] && [ "$span_since" != "$NOTES_HEAD" ]; then
  ./scripts/cmux-next/fetch-release-notes-span.sh origin "$NOTES_HEAD" nightly-next "$span_since"
  # The changelog gate (2026-10-20, Lawrence: "the change log needs to be better at all
  # times"): before any asset uploads, the span's What's New digest must validate, so a
  # malformed entry fails here. A span with nothing user-facing publishes the generic
  # "Fixes and improvements" entry with a warning (a coordinator, 2026-10-27: that failure
  # threw away 9 of 79 notarized builds); sign-release-notes builds the same notes later.
  gate_dir="$(mktemp -d)"
  next_base="$(python3 "$PUBLISH_TOOLING/ci/nightly_version.py" next-base --root .)"
  python3 scripts/cmux-next/release-notes.py build --build "$NIGHTLY_BUILD" \
    --short "${next_base}-nightly.$NIGHTLY_BUILD" --date "$(date -u +%Y-%m-%d)" \
    --head "$NOTES_HEAD" --since "$span_since" --out "$gate_dir" --pr-descriptions >/dev/null
  python3 scripts/cmux-next/release-notes.py check --notes "$gate_dir/$NIGHTLY_BUILD.json"
  rm -rf "$gate_dir"
  python3 scripts/cmux-next/release-notes.py appcast --head "$NOTES_HEAD" --since "$span_since" \
    --appcasts nightly-out --build "$NIGHTLY_BUILD" --feeds "${feeds[@]}"
  # The GitHub release body lists the same span's PRs (the two release
  # metadata steps below append it), so a nightly names what it contains.
  python3 scripts/cmux-next/release-notes.py prs --head "$NOTES_HEAD" --since "$span_since" \
    --repo "$GITHUB_REPOSITORY" > "$RUNNER_TEMP/nightly-prs.md"
  # Next.js-style credits: a "Thank you" section naming each outside contributor whose PR is in the
  # span, and their profile's company. It prints nothing with no outside contributor, and a GitHub
  # error leaves the credits out with a warning instead of failing the publish.
  if thanks="$(python3 scripts/ci/release_thanks.py --repo "$GITHUB_REPOSITORY" \
      --head "$NOTES_HEAD" --since "$span_since")"; then
    if [ -n "$thanks" ]; then printf '\n%s\n' "$thanks" >> "$RUNNER_TEMP/nightly-prs.md"; fi
  else
    echo "::warning::release_thanks.py failed; this build's notes have no Thank you section"
  fi
fi
