#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Resolve immutable SSH daemon metadata". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
set -euo pipefail
app="build-universal/Build/Products/Release/cmux.app"
base_version="$("${PLISTBUDDY:-/usr/libexec/PlistBuddy}" -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
build="${RESOLVED_DAEMON_BUILD}"
[[ "$build" =~ ^[0-9]+$ ]]
track="${DAEMON_DECIDE_TRACK}"
version="$(python3 scripts/ci/nightly_version.py marketing --track "$track" \
  --project-version "$base_version" --build "$build" --next-base "$(python3 scripts/ci/nightly_version.py next-base)")"
if [[ "$track" == "nightly-next" && "${DECIDE_SHOULD_PUBLISH}" == "true" ]]; then
  # cmux-next and main's NIGHTLY install as the same app, so a published
  # cmux-next build must be above every build on both feeds: no feed
  # ever offers a downgrade after a switch between the two.
  feeds=()
  for appcast in appcast.xml appcast-arm64.xml appcast-x86_64.xml; do
    feeds+=(--feed "${NIGHTLY_NEXT_FEED_BASE}/${appcast}" --feed "https://files.cmux.com/nightly/${appcast}")
  done
  # A build this run minted (run id + attempt) is above every classic build that existed when this run
  # started: run ids only grow. A classic build above it can only come from a classic run that started
  # later and published while this one compiled (run 46312554076's 4631255407601 refused by classic run
  # 46312973775's 4631297377501): the same race publish-recheck-recovered.sh already drops (#35436).
  # A resumed or recovered build carries an older run's number, so it keeps the classic floor.
  if [[ -n "${GITHUB_RUN_ID:-}" && "$build" == "${GITHUB_RUN_ID}"[0-9][0-9] ]]; then
    next_feeds=()
    for ((i = 0; i < ${#feeds[@]}; i += 2)); do
      [[ "${feeds[i+1]}" == https://files.cmux.com/nightly/* ]] || next_feeds+=("${feeds[i]}" "${feeds[i+1]}")
    done
    feeds=("${next_feeds[@]}")
  fi
  check_args=(check-build --build "$build")
  check_args+=("${feeds[@]}")
  # A freshly minted cmux NEXT build may lose the publication race to a newer NEXT run while it compiles.
  # Resumed builds retain the strict check, including the classic NIGHTLY floor above.
  if [[ -n "${GITHUB_RUN_ID:-}" && "$build" == "${GITHUB_RUN_ID}"[0-9][0-9] ]]; then
    check_args+=(--superseded-ok)
  fi
  result="$(python3 scripts/ci/nightly_version.py "${check_args[@]}")"
  printf '%s\n' "$result"
  if grep -qx 'superseded=true' < <(printf '%s\n' "$result"); then
    echo "::notice title=Superseded::build $build is older than the nightly-next feed; a newer build published first, so nothing to do"
    echo "LEFT_SLOT=1" >> "$GITHUB_ENV"
    echo "superseded=true" >> "$GITHUB_OUTPUT"
  else
    echo "superseded=false" >> "$GITHUB_OUTPUT"
  fi
fi
echo "build=$build" >> "$GITHUB_OUTPUT"
echo "version=$version" >> "$GITHUB_OUTPUT"
