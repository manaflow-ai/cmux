#!/usr/bin/env bash
# Moved verbatim from an inline run: block of .github/workflows/nightly.yml (job build-nightly-app).
set -e
version=$(xcodebuild -version)
printf '%s\n' "$version"
test "$version" = $'Xcode 27.2\nBuild version 27B52'

