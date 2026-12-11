#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CI_FILE="$ROOT_DIR/.github/workflows/ci-macos.yml"
RELEASE_FILE="$ROOT_DIR/.github/workflows/release.yml"

# nightly.yml is intentionally not covered here. It has its own helper-build
# model and guards via test_ci_nightly_xcode_selection.sh plus
# test_nightly_universal_build.sh. This lane guards the release artifact-download
# model and the CI package-lane helper handoff model.

job_section() {
  local file="$1" job="$2"
  awk -v job="$job" '
    $0 ~ "^  "job":" { in_job=1; next }
    in_job && /^  [^[:space:]#][^:]*:[[:space:]]*(#.*)?$/ { exit }
    in_job { print }
  ' "$file"
}

require_job_contains() {
  local file="$1" job="$2" needle="$3" message="$4"
  local section
  section="$(job_section "$file" "$job")"
  if [[ "$section" != *"$needle"* ]]; then
    echo "FAIL: $message" >&2
    exit 1
  fi
}

require_job_contains \
  "$RELEASE_FILE" \
  "build-ghostty-cli-helper" \
  'runs-on: ${{ github.repository_owner != '\''manaflow-ai'\'' && '\''macos-15'\'' || (vars.CI_PAID_MACOS_OVERFLOW == '\''1'\'' && vars.MACOS_RUNNER_15 || fromJSON(vars.RUNNER_POOLS || '\''{}'\'')['\''cmux-need-mac15-6c'\'']) }}' \
  "release must build the real Ghostty CLI helper on macOS 15"

require_job_contains \
  "$RELEASE_FILE" \
  "build-sign-notarize" \
  'runs-on: ${{ github.repository_owner != '\''manaflow-ai'\'' && '\''macos-26'\'' || '\''cmux-need-mac26-6c-isolated'\'' && '\''blacksmith-6vcpu-macos-26'\'' }}' \
  "release must sign+notarize on the literal macOS 26 Blacksmith label, never a repository variable"

release_section="$(job_section "$CI_FILE" "release-build")"
for needle in \
  "github.event.pull_request.head.repo.full_name != github.repository" \
  "!contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name)" \
  "contains(inputs.pr_owned_jobs, ' release-build ')" \
  "vars.MACOS_RUNNER_26" \
  "blacksmith-6vcpu-macos-26"; do
  if [[ "$release_section" != *"$needle"* ]]; then
    echo "FAIL: CI release-build must use the trusted fork gate, owned side lane, and macOS 26 fallback" >&2
    exit 1
  fi
done

for workflow in "$CI_FILE" "$RELEASE_FILE"; do
  if ! grep -Fq "CMUX_SKIP_ZIG_BUILD=1 xcodebuild" "$workflow"; then
    echo "FAIL: $(basename "$workflow") must skip the in-build Zig helper on macOS 26" >&2
    exit 1
  fi

  if ! grep -Fq "./scripts/install-prebuilt-ghostty-cli-helper.sh" "$workflow"; then
    echo "FAIL: $(basename "$workflow") must install the prebuilt Ghostty CLI helper into the app" >&2
    exit 1
  fi

done

# release.yml's build-sign-notarize checks the app against the SDK of the Xcode its
# "Select Xcode" step chose (scripts/ci/xcode-pins.txt: Xcode 27.2 on macOS 26
# runners since 2026-11-29), never below SDK 26. A literal 26 fails every release
# built with that pin, as it failed CI's release-build (#79526).
sign_section="$(job_section "$RELEASE_FILE" "build-sign-notarize")"
if [[ "$sign_section" == *'[[ "$SDK_VERSION" == 26.* ]]'* ]]; then
  echo "FAIL: release.yml must verify the SDK major of the Xcode it selected, not a literal 26" >&2
  exit 1
fi
for needle in \
  'SELECTED_SDK_MAJOR="$(xcrun --sdk macosx --show-sdk-version)"' \
  'SELECTED_SDK_MAJOR="${SELECTED_SDK_MAJOR%%.*}"' \
  '(( SELECTED_SDK_MAJOR >= 26 ))' \
  '[[ "$SDK_VERSION" == "$SELECTED_SDK_MAJOR".* ]]'; do
  if [[ "$sign_section" != *"$needle"* ]]; then
    echo "FAIL: release.yml must verify the app SDK is the selected Xcode's SDK major, at least 26 (missing: $needle)" >&2
    exit 1
  fi
done

# CI's release-build checks the SDK of the Xcode it selected (#61194): 26 unless an
# owned lane picked an Xcode 27. A literal 26 there reddened main's dispatched full
# suite at 77b7bad6bb (Xcode_27.2, SDK 27.2, job 149067819613).
if [[ "$release_section" != *'[[ "$SDK_VERSION" == "${CMUX_CI_REQUIRED_MACOS_SDK_MAJOR:?}".* ]]'* ]]; then
  echo "FAIL: CI release-build must verify the SDK major it selected (CMUX_CI_REQUIRED_MACOS_SDK_MAJOR), not a literal" >&2
  exit 1
fi
if [[ "$release_section" != *"'Xcode_27') && '27' || '26' }}"* ]]; then
  echo "FAIL: CI release-build must require the macOS 26 SDK unless it selected an Xcode 27" >&2
  exit 1
fi

if ! grep -Fq "actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131 # v7.0.0" "$RELEASE_FILE"; then
  echo "FAIL: release.yml must download the macOS 15-built helper artifact" >&2
  exit 1
fi

swift_package_section="$(job_section "$CI_FILE" "swift-package-tests")"
# Every event, pull requests included, falls back to the dual-Xcode lane: this
# job builds the Release Ghostty CLI helper against an SDK 15 Xcode, which only
# the macos-15 image carries, so it must not follow MACOS_RUNNER_PR onto
# whatever pool that lane points at. The one exception is a same-repository
# pull request (or main's full-suite dispatch) whose picker placed
# ' swift-package ' on an owned Mac, which the
# picker does only for a run that builds no helper (package_lane_owned()),
# and the opt-in build-fleet gateway (hq#794), also only without the helper.
for needle in \
  "github.event.pull_request.head.repo.full_name != github.repository" \
  "!contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name)" \
  "blacksmith-6vcpu-macos-15" \
  "vars.CI_SWIFT_PACKAGE_TESTS_STEP_GATEWAY" \
  "contains(inputs.pr_owned_jobs, ' swift-package ')" \
  "vars.MACOS_RUNNER_DUAL_XCODE"; do
  if [[ "$swift_package_section" != *"$needle"* ]]; then
    echo "FAIL: CI swift-package-tests must use the dual-Xcode runner lane on every event" >&2
    exit 1
  fi
done

# Comments are stripped first: the job carries a comment naming MACOS_RUNNER_PR
# to explain why it does not use it, and that prose is not a routing decision.
swift_package_directives="$(printf '%s\n' "$swift_package_section" | sed 's/[[:space:]]*#.*$//')"
if [[ "$swift_package_directives" == *MACOS_RUNNER_PR* ]]; then
  echo "FAIL: CI swift-package-tests must not resolve through MACOS_RUNNER_PR" >&2
  echo "      The pull-request lane may point at a macos-26 pool, which has no SDK 15 Xcode." >&2
  exit 1
fi

if [[ "$swift_package_section" != *"timeout-minutes: 60"* ]]; then
  echo "FAIL: CI swift-package-tests must have enough timeout budget for helper build plus package tests" >&2
  exit 1
fi

if [[ "$swift_package_section" != *"CMUX_CI_HELPER_XCODE_APP"* ]]; then
  echo "FAIL: CI swift-package-tests must use a helper-specific Xcode pin" >&2
  exit 1
fi

if [[ "$swift_package_section" == *"/Applications/Xcode_16.4.app"* ]]; then
  echo "FAIL: CI swift-package-tests must scan for a macOS 15 SDK when the helper Xcode override is unset" >&2
  exit 1
fi

if [[ "$swift_package_section" != *'./scripts/build-ghostty-cli-helper.sh "$@" --output ghostty-cli-helper/ghostty'* ]]; then
  echo "FAIL: CI swift-package-tests must build the architecture-selected Ghostty CLI helper on the macOS 15 lane" >&2
  exit 1
fi

if [[ "$swift_package_section" != *"actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1"* ]]; then
  echo "FAIL: CI swift-package-tests must upload the macOS 15-built Ghostty helper artifact" >&2
  exit 1
fi

swift_package_before_xcode="${swift_package_section%%- name: Select Xcode*}"
if [[ "$swift_package_before_xcode" != *"CMUX_CI_REQUIRED_MACOS_SDK_MAJOR=15"* ]]; then
  echo "FAIL: CI swift-package-tests must require a macOS 15 SDK for the helper build" >&2
  exit 1
fi

if [[ "$swift_package_before_xcode" != *'./scripts/build-ghostty-cli-helper.sh "$@" --output ghostty-cli-helper/ghostty'* ]]; then
  echo "FAIL: CI swift-package-tests must build the Ghostty helper before selecting the Xcode 26 SDK" >&2
  exit 1
fi

if [[ "$swift_package_before_xcode" != *"actions/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7.0.1"* ]]; then
  echo "FAIL: CI swift-package-tests must upload the Ghostty helper before selecting the Xcode 26 SDK" >&2
  exit 1
fi

if [[ "$swift_package_section" != *'[[ "$HELPER_SDK_VERSION" == 15.* ]]'* ]]; then
  echo "FAIL: CI swift-package-tests must validate the uploaded Ghostty helper was built with a macOS 15 SDK" >&2
  exit 1
fi

release_build_section="$(job_section "$CI_FILE" "release-build")"
if [[ "$release_build_section" != *"actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131 # v7.0.0"* ]]; then
  echo "FAIL: CI release-build must download the macOS 15-built Ghostty helper artifact" >&2
  exit 1
fi

if [[ "$release_build_section" != *"- swift-package-tests"* ]]; then
  echo "FAIL: CI release-build must wait for the helper-producing swift-package-tests lane" >&2
  exit 1
fi

if [[ "$release_build_section" == *"./scripts/build-ghostty-cli-helper.sh"* ]]; then
  echo "FAIL: CI release-build must not build the Ghostty helper on macOS 26" >&2
  exit 1
fi

if grep -Fq "release-ghostty-cli-helper:" "$CI_FILE"; then
  echo "FAIL: CI must not define a separate release-ghostty-cli-helper job" >&2
  exit 1
fi

echo "PASS: release uses artifact helper handoff; CI release-build downloads the helper from the existing macOS 15 package lane"
