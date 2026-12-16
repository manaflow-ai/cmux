#!/usr/bin/env bash
# Give a restored standalone CLI a version source, then fail loudly if it still
# cannot say what version it is.
#
# The CLI resolves its version from the app bundle's Info.plist, or by walking up
# from its own executable to a cmux.xcodeproj. A product restored from the
# archive into $RUNNER_TEMP has neither: on the owned (glaeda) runners the
# DerivedData is a sibling of the checkout, so `cmux --version` printed
# "cmux version unknown" and the version-skew and PTY-resize CLI tests failed
# (run 49494609711).
#
# usage: stage-cli-version-source.sh CLI_PATH [SOURCE_ROOT]
set -euo pipefail
cli="${1:?usage: stage-cli-version-source.sh CLI_PATH [SOURCE_ROOT]}"
src="${2:-${GITHUB_WORKSPACE:-$PWD}}"
dir="$(dirname "$cli")"

version="$("$cli" --version 2>&1 || true)"
if [ -z "$version" ] || printf '%s' "$version" | grep -q 'version unknown'; then
  pbx="$src/cmux.xcodeproj/project.pbxproj"
  if [ ! -f "$pbx" ]; then
    echo "::error::no version source for the restored CLI: $pbx is missing" >&2
    exit 1
  fi
  mkdir -p "$dir/cmux.xcodeproj"
  cp "$pbx" "$dir/cmux.xcodeproj/project.pbxproj"
  version="$("$cli" --version 2>&1 || true)"
fi

echo "CLI version: $version"
if [ -z "$version" ] || printf '%s' "$version" | grep -q 'version unknown'; then
  echo "::error::the restored CLI cannot resolve its version ($cli --version: $version); stage a version source beside it" >&2
  exit 1
fi
