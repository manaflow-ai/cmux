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

# Replay release 49676786085. The helper builds once, before the signing matrix.
PYTHONPATH="$ROOT_DIR/tests" python3 - "$RELEASE_FILE" <<'PY'
import sys
from pathlib import Path

import yaml
from test_ci_nightly_labels_reserved import evaluate

jobs = yaml.safe_load(Path(sys.argv[1]).read_text())["jobs"]
probe = jobs["resolve-release-ghostty-cli-helper"]
assert probe["permissions"] == {"contents": "read"}
assert "environment" not in probe and probe["needs"] == "pick-sign-runner"
assert "(github.event_name != 'push' || needs.pick-sign-runner.outputs.tag_route == 'build')" in probe["if"]

helper = jobs["build-ghostty-cli-helper"]
context = {
    "github.repository_owner": "manaflow-ai",
    "github.repository": "manaflow-ai/cmux",
    "github.repository_id": "1144115288",
    "github.event_name": "workflow_dispatch",
    "github.ref": "refs/heads/rc/v2.0.0-latest",
    "github.run_attempt": 1,
    "needs.pick-sign-runner.outputs.runner": "blacksmith-6vcpu-macos-26",
    "needs.pick-sign-runner.outputs.alternate": "blacksmith-12vcpu-macos-26",
    "vars.MACOS_RUNNER_26": "override-26",
    "vars.RUNNER_POOLS.macos_26": "pool-26",
}
for changes, expected in [
    ({}, "blacksmith-6vcpu-macos-26"),
    ({"github.run_attempt": 2}, "blacksmith-12vcpu-macos-26"),
    ({"needs.pick-sign-runner.outputs.runner": ""}, "override-26"),
    ({"needs.pick-sign-runner.outputs.runner": "", "vars.MACOS_RUNNER_26": ""}, "pool-26"),
    ({"github.repository_owner": "fork", "github.repository": "fork/cmux"}, "macos-15"),
]:
    actual = evaluate(helper["runs-on"], {**context, **changes})
    assert actual == expected, (changes, actual, expected)

assert helper["permissions"] == {"contents": "read"}
assert "environment" not in helper and set(helper["needs"]) == {"pick-sign-runner", "resolve-release-ghostty-cli-helper"}
assert "(github.event_name != 'push' || needs.pick-sign-runner.outputs.tag_route == 'build')" in helper["if"]
assert "needs.resolve-release-ghostty-cli-helper.outputs.hit != 'true'" in helper["if"]
steps = {step["name"]: step for step in helper["steps"]}
assert steps["Checkout"]["with"]["ref"] == "${{ github.sha }}"
assert steps["Checkout"]["with"]["persist-credentials"] is False
producer = steps["Build universal Ghostty CLI helper"]
assert producer["env"]["CMUX_SKIP_ZIG_BUILD"] == "0"
assert producer["env"]["CMUX_DISABLE_GHOSTTY_HELPER_CACHE"] == "1"
build = producer["run"]
assert "./scripts/build-ghostty-cli-helper.sh --universal" in build
assert "for arch in arm64 x86_64" in build and '-verify_arch "$arch"' in build
upload = steps["Upload universal Ghostty CLI helper"]["with"]
download = next(step["with"] for step in jobs["build-sign-notarize"]["steps"]
                if step["name"] == "Download universal Ghostty CLI helper")
assert download["name"] == upload["name"] == "cmux-ghostty-cli-helper"
assert not {"run-id", "github-token", "repository", "artifact-ids"} & download.keys()
for job in ("build-sign-notarize", "build-sign-notarize-blacksmith"):
    assert "build-ghostty-cli-helper" in jobs[job]["needs"]
PY

require_job_contains \
  "$RELEASE_FILE" \
  "build-sign-notarize" \
  'runs-on: ${{ github.repository_owner != '\''manaflow-ai'\'' && '\''macos-26'\'' || github.run_attempt == 1 && needs.pick-sign-runner.outputs.owned && fromJSON(needs.pick-sign-runner.outputs.owned) || github.run_attempt > 1 && needs.pick-sign-runner.outputs.alternate || needs.pick-sign-runner.outputs.runner || '\''cmux-mac'\'' }}' \
  "release must sign+notarize on the picker's owned Mac or Blacksmith macOS 26 label (scripts/ci/signing_runner.py, held whole and guarded by tests/test_ci_signing_owned_mac.py), else the literal own-branch Mac label cmux-mac (#68244 retired the Blacksmith literal; tests/test_ci_runs_on_live_set.py), never a raw repository variable"

release_section="$(job_section "$CI_FILE" "release-build")"
# The macOS 26 fallback is the declared pool (fromJSON(vars.RUNNER_POOLS).macos_26); #68244 retired the
# blacksmith-6vcpu-macos-26 literal this list used to pin.
for needle in \
  "github.event.pull_request.head.repo.full_name != github.repository" \
  "!contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name)" \
  "contains(inputs.pr_owned_jobs, ' release-build ')" \
  "vars.MACOS_RUNNER_26" \
  "fromJSON(vars.RUNNER_POOLS).macos_26"; do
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
# built with that pin, as it failed CI's release-build on main (#79526).
sign_section="$(job_section "$RELEASE_FILE" "build-sign-notarize")"
# The signing job gets one immutable ci-stable overlay. A duplicated download
# repeats artifact/network work and can overwrite scripts/ci in a reused runner
# immediately before signing, which made this release lane slower and flaky.
overlay_lays="$(grep -Fc '      - name: Lay ci-stable scripts/ci (RFD 0284)' <<<"$sign_section")"
if [ "$overlay_lays" -ne 1 ]; then
  echo "FAIL: release build-sign-notarize must lay ci-stable scripts/ci exactly once, got $overlay_lays" >&2
  exit 1
fi
if [[ "$sign_section" == *'[[ "$SDK_VERSION" == 26.* ]]'* ]]; then
  echo "FAIL: release.yml must verify the SDK major of the Xcode it selected, not a literal 26" >&2
  exit 1
fi
RELEASE_HELPERS_SCRIPT="$ROOT_DIR/.github/scripts/public_release_helpers.py"
if [[ "$sign_section" != *'python3 -IB .github/scripts/public_release_helpers.py verify-archs --mode variant'* ]]; then
  echo "FAIL: release.yml must delegate build-sign-notarize architecture and SDK verification to public_release_helpers.py" >&2
  exit 1
fi
for needle in \
  'MIN_MACOS_SDK_MAJOR = 26' \
  '"xcrun", "--sdk", "macosx", "--show-sdk-version"' \
  'if selected_major < min_major:' \
  'if not app_sdk.startswith(f"{selected_major}."):' ; do
  if ! grep -Fq "$needle" "$RELEASE_HELPERS_SCRIPT"; then
    echo "FAIL: public_release_helpers.py must verify the app SDK is the selected Xcode's SDK major, at least 26 (missing: $needle)" >&2
    exit 1
  fi
done

if [[ "$release_section" != *'[[ "$SDK_VERSION" == "${CMUX_CI_REQUIRED_MACOS_SDK_MAJOR:?}".* ]]'* ]]; then
  echo "FAIL: CI release-build must verify the SDK major selected by the job" >&2
  exit 1
fi
if [[ "$release_section" != *"'Xcode_27') && '27' || '26' }}"* ]]; then
  echo "FAIL: CI release-build must require SDK 26 unless it selected Xcode 27" >&2
  exit 1
fi

# CI's release-build keeps its own SDK check (#79583 moves it to the selected major).
if ! grep -Fq '[[ "$SDK_VERSION" == ' "$CI_FILE"; then
  echo "FAIL: ci-macos.yml must verify the app binary's macOS SDK" >&2
  exit 1
fi

if ! grep -Fq "actions/download-artifact@37930b1c2abaa49bbe596cd826c3c89aef350131 # v7.0.0" "$RELEASE_FILE"; then
  echo "FAIL: release.yml must download the universal helper artifact" >&2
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
# (the build-fleet gateway route, hq#794, is gone from ci-macos.yml).
# The last fallback is GitHub's macos-15 image (marked ephemeral-required) since
# #68244 retired the blacksmith-6vcpu-macos-15 literal (#70115).
for needle in \
  "github.event.pull_request.head.repo.full_name != github.repository" \
  "!contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name)" \
  "vars.CI_PAID_MACOS_OVERFLOW == '1' && vars.MACOS_RUNNER_DUAL_XCODE || 'macos-15' }}" \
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
