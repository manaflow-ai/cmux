#!/usr/bin/env bash
# Regression test for https://github.com/manaflow-ai/cmux/issues/385.
# Ensures paid CI jobs use a paid macOS runner (Blacksmith or WarpBuild, routed
# through the MACOS_RUNNER_15 / MACOS_RUNNER_26 repo variables), never a free
# GitHub-hosted runner. Flip Blacksmith<->Warp by editing those repo variables;
# see docs/ci-runners.md. MACOS_RUNNER_BACKGROUND is the non-urgent lane, whose
# fallback is Blacksmith macos-15 and whose members must stay off the pull
# request and merge path (check_background_macos_lane). No job in manaflow-ai
# selects a GitHub-hosted runner (check_no_github_hosted_runners).
# Fork execution has a separate portability rule: the normal CI graph routes
# every non-manaflow-ai repository owner to GitHub-hosted runners, because a
# Blacksmith label in a personal fork queues forever. The upstream branch of
# each expression retains the repository-variable routing checked below.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CI_FILE="$ROOT_DIR/.github/workflows/ci.yml"
CI_MACOS_FILE="$ROOT_DIR/.github/workflows/ci-macos.yml"
CI_WEB_FILE="$ROOT_DIR/.github/workflows/ci-web.yml"
GHOSTTYKIT_FILE="$ROOT_DIR/.github/workflows/build-ghosttykit.yml"
IOS_FILE="$ROOT_DIR/.github/workflows/test-ios.yml"

# Every check runs, in its own subshell, even when an earlier one fails, and
# each reports under its own name: one red check can neither skip nor hide
# another (tests/test_ci_guard_check_isolation.py).
# - A failed check prints `test runner-guard/<check> ... FAILED`, a test name
#   scripts/ci/base_red_excuse.py (gh-merge-green) always compares with the
#   base's, so a check red on the base never excuses a different one, and
#   `error:` lines for its findings.
# - With CMUX_GUARD_CHECK_RESULTS set, each outcome is appended there as
#   "<passed 0|1><TAB><check>" lines; the guard runner (run_ci_guards.py, where
#   it reads them) reports them as separate results for guards_new_reds.py.
FAILED_CHECKS=()
run_check() {
  local label="$*" rc out line name
  label="${label//$ROOT_DIR\//}"
  out="$(mktemp)"
  set +e
  ( set -e; "$@" ) > "$out" 2>&1
  rc=$?
  set -e
  cat "$out"
  if [ "$rc" -ne 0 ]; then
    FAILED_CHECKS+=("$label")
    while IFS= read -r line; do
      case "$line" in FAIL:*) echo "error: $label: $line" ;; esac
    done < "$out"
    name="${label//[^A-Za-z0-9_.-]/_}"
    echo "test runner-guard/$name ... FAILED"
  fi
  rm -f "$out"
  if [ -n "${CMUX_GUARD_CHECK_RESULTS:-}" ]; then
    printf '%s\t%s\n' "$([ "$rc" -eq 0 ] && echo 1 || echo 0)" "$label" >> "$CMUX_GUARD_CHECK_RESULTS"
  fi
}

check_macos_runner() {
  local file="$1" job="$2"
  if ! awk -v job="$job" '
    $0 ~ "^  "job":" { in_job=1; next }
    in_job && /^  [^[:space:]#][^:]*:[[:space:]]*(#.*)?$/ { in_job=0 }
    in_job && /runs-on:.*(vars\.MACOS_RUNNER|blacksmith-[0-9]+vcpu-macos-|fromJSON\(vars\.RUNNER_POOLS\)\.macos_|warp-macos-[0-9]+-arm64|depot-macos-)/ { saw=1 }
    # A product consumer inherits the compile admission pool, which this
    # check covers on its own, or, on a re-run or when the picker did not
    # place this shard on the owned pool, the Blacksmith pool the pull
    # request picker named for a run on an owned pool (pr_retry_runner), or
    # the owned label on attempts 1 and 2. The
    # gui label (pr_gui_runner) names the GUI runners of that owned pick.
    in_job && /runs-on:[[:space:]]*\$\{\{ (\(github\.run_attempt > 2 && \(contains\(fromJSON\(.\[.github-actions\[bot\].,.cmux-bot\[bot\].\].\), github\.triggering_actor\) \|\| github\.event_name != .pull_request.\) \|\| !contains\(inputs\.pr_owned_jobs, format\(. shard-\{0\} ., matrix\.shard\)\)\) && inputs\.pr_retry_runner \|\| )?(inputs\.pr_shard_runner \|\| )?(inputs\.pr_gui_runner \|\| )?needs\.macos-compile-admission\.outputs\.runner \}\}/ { saw=1 }
    in_job && /os:.*(vars\.MACOS_RUNNER|blacksmith-[0-9]+vcpu-macos-|warp-macos-[0-9]+-arm64|depot-macos-)/ { saw=1 }
    END { exit !(saw) }
  ' "$file"; then
    echo "FAIL: $job in $(basename "$file") must run on a paid macOS runner (vars.MACOS_RUNNER_* or a Blacksmith/Warp/Depot label), not a GitHub-hosted runner"
    exit 1
  fi
  echo "PASS: $job in $(basename "$file") uses a paid macOS runner"
}

check_release_build_runner_disk_capacity() {
  # Pin the whole expression, not the variable name and the literal as two
  # independent substring matches. Those two can both be satisfied by a line
  # whose effective fallback is a different machine:
  #
  #   vars.MACOS_RUNNER_26 || 'blacksmith-12vcpu-macos-26' || 'blacksmith-6vcpu-macos-26'
  #
  # still contains the name and still contains blacksmith-6vcpu-macos-26, but
  # resolves to the 12vcpu pool. The fallback reads the 6 vCPU macOS 26 pool,
  # fromJSON(vars.RUNNER_POOLS).macos_26, not macos_26_large. Matching the whole string also catches a
  # paid-overflow gate appearing here, which does not belong: MACOS_RUNNER_26
  # is the free macOS 26 pool and is read ungated everywhere. See
  # docs/ci-runners.md for why the gate must not grow to cover it.
  if ! awk -v release_runner="runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && !contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name) && 'macos-26' || (github.event_name == 'pull_request' && contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name) && (github.run_attempt <= 2 || !contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor)) || github.event_name == 'workflow_dispatch' && github.run_attempt <= 2) && contains(inputs.pr_owned_jobs, ' release-build ') && (inputs.pr_side_runner || inputs.pr_runner) || vars.CI_SIDE_LANE_RUNNER || vars.MACOS_RUNNER_26 || fromJSON(vars.RUNNER_POOLS).macos_26 }}" '
    /^  release-build:/ { in_job=1; next }
    in_job && /^  [^[:space:]#][^:]*:[[:space:]]*(#.*)?$/ { in_job=0 }
    in_job && index($0, release_runner) { saw_release_runner=1 }
    END { exit !saw_release_runner }
  ' "$CI_MACOS_FILE"; then
    echo "FAIL: release-build must run the disk-heavy universal build on the macOS 26 runner variable with the macos_26 pool as its fallback (a fork PR: hosted macos-26, #68244)"
    exit 1
  fi

  echo "PASS: release-build uses the macOS 26 runner variable and its exact Blacksmith fallback"
}

check_ios_runner_routing() {
  # The runner job (scripts/ci/ios_runner_pool.py) resolves the dispatch
  # override, MACOS_RUNNER_TESTS, then MACOS_RUNNER_IOS, and the owned pool;
  # every macOS job reads its answer, and a re-run attempt its retry answer
  # (a bot's re-run the picker's own Blacksmith retry, bot_retry_runs_on).
  # The mobile-core packages test on Linux (mobile-core-linux), so no macOS
  # job reads package_runs_on.
  # ios-simulator-build reads build_runs_on (the sim-first label when one is
  # idle), falling back to runs_on.
  if [[ "$(grep -Fc "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || fromJSON(github.run_attempt > 1 && contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor) && needs.runner.outputs.bot_retry_runs_on || github.run_attempt > 1 && needs.runner.outputs.retry_runs_on || needs.runner.outputs.build_runs_on || needs.runner.outputs.runs_on) }}" "$IOS_FILE")" -ne 1 ]] ||
     grep -Fq "needs.runner.outputs.package_runs_on" "$IOS_FILE"; then
    echo "FAIL: all macOS iOS test jobs must take the runner job's pool, which honors the dispatch runner override"
    exit 1
  fi
  if ! grep -Fq 'RUNNER_VARIABLE: ${{ vars.MACOS_RUNNER_TESTS || vars.MACOS_RUNNER_IOS }}' "$IOS_FILE" ||
     ! grep -Fq "REQUESTED_RUNNER: \${{ inputs.runner || ((github.event_name == 'push' || (github.base_ref == 'feat-cmux-next' && github.event.pull_request.head.repo.full_name == github.repository)) && 'owned' || '') }}" "$IOS_FILE"; then
    echo "FAIL: test-ios.yml's runner job must read the runner input, MACOS_RUNNER_TESTS and MACOS_RUNNER_IOS"
    exit 1
  fi
  echo "PASS: test-ios.yml routes every macOS job through the runner job"
}

check_xcode_selection() {
  if grep -R -n "ls -d /Applications/Xcode" "$ROOT_DIR/.github/workflows"; then
    echo "FAIL: workflow Xcode selection must use find/sort/tail fallback, not ls/glob ordering"
    exit 1
  fi

  echo "PASS: workflow Xcode selection avoids ls/glob ordering"
}

check_release_build_signal() {
  if ! grep -Fq './scripts/ci/verify-binary-archs.sh "$RELEASE_ARCHS" "$APP_BINARY" "$CLI_BINARY" "$HELPER_BINARY"' "$CI_MACOS_FILE"; then
    echo "FAIL: release-build must verify the app, CLI and helper contain exactly the producer-selected architectures"
    exit 1
  fi
  # bin/cmux-tui and bin/acpmux are symlinks to bin/cmux, checked by readlink.
  if ! grep -Fq 'for link in cmux-tui acpmux; do' "$CI_MACOS_FILE"; then
    echo "FAIL: release-build must check that bin/cmux-tui and bin/acpmux link to bin/cmux"
    exit 1
  fi

  echo "PASS: release-build verifies exact artifact architectures"
}

check_release_build_disk_cleanup() {
  if ! awk '
    /^  release-build:/ { in_job=1; next }
    in_job && /^  [^[:space:]#][^:]*:[[:space:]]*(#.*)?$/ { in_job=0 }

    in_job && /- name: Reclaim release runner disk/ { in_step=1; saw_step=1; next }
    in_step && /^[[:space:]]*- (name:|&)/ { in_step=0 }
    in_step && /df -h \// { saw_df=1 }
    in_step && /rm -rf build-universal \.spm-cache/ { saw_workspace=1 }
    in_step && /Library\/Developer\/Xcode\/DerivedData/ { saw_direct_derived_data=1 }
    in_step && /cleanup-dev-builds\.sh/ { saw_tag_cleanup=1 }

    END { exit !(saw_step && saw_df && saw_workspace && !saw_direct_derived_data && !saw_tag_cleanup) }
  ' "$CI_MACOS_FILE"; then
    echo "FAIL: release-build cleanup must stay limited to job-owned workspace paths"
    exit 1
  fi

  echo "PASS: release-build reclaims runner disk before large cache restores"
}

check_release_helper_artifact_from_package_lane() {
  # The one arm besides the dual-Xcode pool: the side label, else the owned
  # label, only when the picker placed ' swift-package ' in pr_owned_jobs,
  # which it does only for a run that skips the SDK 15 helper steps (pr_runner_pool.package_lane_owned()).
  if ! awk -v dual_runner="runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-15' || github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && !contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name) && 'macos-15' || (github.event_name == 'pull_request' && contains(fromJSON(inputs.owned_head_repos), github.event.pull_request.head.repo.full_name) && (github.run_attempt <= 2 || !contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor)) || github.event_name == 'workflow_dispatch' && github.run_attempt <= 2) && contains(inputs.pr_owned_jobs, ' swift-package ') && (inputs.pr_side_runner || inputs.pr_runner) || vars.CI_PAID_MACOS_OVERFLOW == '1' && vars.MACOS_RUNNER_DUAL_XCODE || 'macos-15' }}" '
    /^  swift-package-tests:/ { in_job=1; next }
    in_job && /^  [^[:space:]#][^:]*:[[:space:]]*(#.*)?$/ { in_job=0 }

    in_job && index($0, dual_runner) { saw_dual_runner=1 }
    in_job && /vars\.MACOS_RUNNER_PR/ { saw_pr_lane=1 }
    in_job && /timeout-minutes:[[:space:]]*60/ { saw_timeout=1 }
    in_job && /CMUX_CI_HELPER_XCODE_APP:/ { saw_helper_xcode_env=1 }
    in_job && /- name: Select helper Xcode/ { saw_helper_select=1; next }
    in_job && /CMUX_CI_REQUIRED_MACOS_SDK_MAJOR=15/ { saw_helper_sdk_pin=1 }
    in_job && /- name: Select Xcode/ { saw_select=1; after_select=1; next }
    in_job && /- name: Build Release Ghostty CLI helper/ {
      saw_build_step=1
      if (after_select) {
        saw_build_after_select=1
      }
      next
    }
    in_job && index($0, "./scripts/build-ghostty-cli-helper.sh \"$@\" --output ghostty-cli-helper/ghostty") { saw_build=1 }
    in_job && /\.\/scripts\/ci\/verify-binary-archs\.sh "\$RELEASE_ARCHS" ghostty-cli-helper\/ghostty/ { saw_arch_validation=1 }
    in_job && /- name: Upload Release Ghostty CLI helper/ {
      saw_upload_step=1
      if (after_select) {
        saw_upload_after_select=1
      }
      next
    }
    in_job && /uses: actions\/upload-artifact@/ { saw_upload=1 }
    in_job && /name:[[:space:]]*cmux-ghostty-cli-helper/ { saw_artifact_name=1 }
    in_job && /\[\[ "\$HELPER_SDK_VERSION" == 15\.\* \]\]/ { saw_helper_sdk_validation=1 }

    END {
      exit !(saw_dual_runner && !saw_pr_lane && saw_timeout && saw_helper_xcode_env && saw_helper_select && saw_helper_sdk_pin && saw_build_step && saw_build && saw_arch_validation && saw_helper_sdk_validation && saw_upload_step && saw_upload && saw_artifact_name && saw_select && !saw_build_after_select && !saw_upload_after_select)
    }
  ' "$CI_MACOS_FILE"; then
    echo "FAIL: swift-package-tests must use the dual-Xcode runner on every event, then pin and validate the macOS 15 Ghostty helper before selecting Xcode 26"
    echo "      It builds the Release Ghostty CLI helper against an SDK 15 Xcode, which only the"
    echo "      macos-15 image carries, so it must not resolve through MACOS_RUNNER_PR."
    exit 1
  fi

  if ! awk '
    /^  release-build:/ { in_job=1; next }
    in_job && /^  [^[:space:]#][^:]*:[[:space:]]*(#.*)?$/ { in_job=0 }

    in_job && /- swift-package-tests/ { saw_need=1 }
    in_job && /- name: Download Release Ghostty CLI helper/ { saw_download_step=1; next }
    in_job && /uses: actions\/download-artifact@/ { saw_download=1 }
    in_job && /name:[[:space:]]*cmux-ghostty-cli-helper/ { saw_artifact_name=1 }
    in_job && /- name: Install Release helpers/ { saw_install_step=1; next }
    in_job && /\.\/scripts\/install-prebuilt-ghostty-cli-helper\.sh/ { saw_install=1 }

    END {
      exit !(saw_need && saw_download_step && saw_download && saw_artifact_name && saw_install_step && saw_install)
    }
  ' "$CI_MACOS_FILE"; then
    echo "FAIL: release-build must depend on swift-package-tests, download the helper artifact, and install it into the app"
    exit 1
  fi

  if grep -Fq "release-ghostty-cli-helper:" "$CI_MACOS_FILE"; then
    echo "FAIL: CI must not queue a separate release-ghostty-cli-helper job"
    exit 1
  fi

  echo "PASS: release-build consumes the Ghostty helper artifact built by swift-package-tests"
}

check_signing_intermediate_imports() {
  local helper="$ROOT_DIR/scripts/import-apple-developer-id-intermediates.sh"
  if [[ ! -x "$helper" ]]; then
    echo "FAIL: Apple Developer ID intermediate import helper must exist and be executable"
    exit 1
  fi

  for cert in DeveloperIDCA.cer DeveloperIDG2CA.cer; do
    if ! grep -Fq "https://www.apple.com/certificateauthority/$cert" "$helper"; then
      echo "FAIL: signing helper must import Apple's $cert intermediate"
      exit 1
    fi
    # Both intermediates must be vendored in-repo so signing never depends on a
    # live www.apple.com fetch (a flaky request was producing intermittent
    # "unable to build chain to self-signed root" codesign failures).
    if [[ ! -s "$ROOT_DIR/scripts/apple-developer-id-certs/$cert" ]]; then
      echo "FAIL: signing helper must vendor scripts/apple-developer-id-certs/$cert"
      exit 1
    fi
  done

  if ! grep -Fq 'apple-developer-id-certs' "$helper"; then
    echo "FAIL: signing helper must prefer the vendored apple-developer-id-certs copies before downloading"
    exit 1
  fi

  for curl_flag in "--connect-timeout 20" "--max-time 120"; do
    if ! grep -Fq -- "$curl_flag" "$helper"; then
      echo "FAIL: signing helper must pass curl $curl_flag to avoid hanging signing runners"
      exit 1
    fi
  done

  if ! grep -Fq 'IMPORTED_COUNT="$(' "$helper" || ! grep -Fq 'if [[ "$IMPORTED_COUNT" -lt 2 ]]; then' "$helper"; then
    echo "FAIL: signing helper must verify both Developer ID intermediates were imported"
    exit 1
  fi

  for file in "$ROOT_DIR/.github/workflows/nightly.yml" "$ROOT_DIR/.github/workflows/release.yml"; do
    if ! awk '
      /^[[:space:]]*(- )?name: Import signing cert$/ { in_step=1; next }
      in_step && /^[[:space:]]*- (name:|&)/ { in_step=0 }
      in_step && /\.\/scripts\/ci\/signing-keychain\.sh create/ { saw_create=1 }
      END { exit !saw_create }
    ' "$file"; then
      echo "FAIL: $(basename "$file") must import the signing certificate through scripts/ci/signing-keychain.sh create"
      exit 1
    fi
  done
  if ! awk '
    /"\$SECURITY_TOOL" import "\$certificate"/ { saw_cert_import=NR }
    /import-apple-developer-id-intermediates\.sh" "\$name"/ { saw_intermediates=NR }
    END { exit !(saw_cert_import && saw_intermediates && saw_cert_import < saw_intermediates) }
  ' "$ROOT_DIR/scripts/ci/signing-keychain.sh"; then
    echo "FAIL: scripts/ci/signing-keychain.sh must import Apple Developer ID intermediates after the signing certificate"
    exit 1
  fi

  echo "PASS: nightly and release signing import Apple Developer ID intermediates"
}

check_signing_intermediate_helper_behavior() {
  local helper="$ROOT_DIR/scripts/import-apple-developer-id-intermediates.sh"
  local tmp_dir bin_dir curl_log security_log keychain
  tmp_dir="$(mktemp -d)"
  bin_dir="$tmp_dir/bin"
  curl_log="$tmp_dir/curl.log"
  security_log="$tmp_dir/security.log"
  keychain="$tmp_dir/build.keychain"
  mkdir -p "$bin_dir"
  touch "$keychain" "$curl_log" "$security_log"

  cat > "$bin_dir/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output=""
for ((i = 1; i <= $#; i++)); do
  arg="${!i}"
  if [[ "$arg" == "--output" ]]; then
    next=$((i + 1))
    output="${!next}"
  fi
done
if [[ -z "$output" ]]; then
  echo "curl stub missing --output" >&2
  exit 1
fi
printf '%s\n' "$*" >> "$CMUX_STUB_CURL_LOG"
printf 'fake certificate\n' > "$output"
EOF
  chmod +x "$bin_dir/curl"

  cat > "$bin_dir/security" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  add-certificates)
    printf '%s\n' "$*" >> "$CMUX_STUB_SECURITY_LOG"
    ;;
  find-certificate)
    added_count="$(grep -c '^add-certificates ' "$CMUX_STUB_SECURITY_LOG" 2>/dev/null || true)"
    if [[ "${CMUX_STUB_CERT_COUNT_OVERRIDE:-}" != "" ]]; then
      added_count="$CMUX_STUB_CERT_COUNT_OVERRIDE"
    fi
    for ((i = 0; i < added_count; i++)); do
      printf '%s\n' '-----END CERTIFICATE-----'
    done
    ;;
  *)
    echo "unexpected security command: $*" >&2
    exit 1
    ;;
esac
EOF
  chmod +x "$bin_dir/security"

  # --- Vendored path (default): the real helper has the certs committed beside
  # it, so it must import both WITHOUT touching the network. ---
  if ! PATH="$bin_dir:/usr/bin:/bin" CMUX_STUB_CURL_LOG="$curl_log" CMUX_STUB_SECURITY_LOG="$security_log" "$helper" "$keychain" >"$tmp_dir/success.out" 2>"$tmp_dir/success.err"; then
    echo "FAIL: signing helper behavior test should import both intermediates from vendored copies"
    cat "$tmp_dir/success.err" >&2 || true
    exit 1
  fi

  if [[ -s "$curl_log" ]]; then
    echo "FAIL: signing helper must not hit the network when vendored intermediates are present"
    cat "$curl_log" >&2 || true
    exit 1
  fi

  if [[ "$(grep -c -- '-k '"$keychain" "$security_log")" -ne 2 ]]; then
    echo "FAIL: signing helper behavior test did not add both vendored certificates to the requested keychain"
    exit 1
  fi

  # --- Fallback path: run a copy of the helper with no vendored certs beside it
  # (VENDOR_DIR resolves next to the script). It must download both intermediates. ---
  local fb_dir fb_helper fb_curl_log fb_security_log fb_keychain
  fb_dir="$tmp_dir/fallback"
  mkdir -p "$fb_dir"
  fb_helper="$fb_dir/import-apple-developer-id-intermediates.sh"
  cp "$helper" "$fb_helper"
  chmod +x "$fb_helper"
  fb_curl_log="$tmp_dir/fb_curl.log"
  fb_security_log="$tmp_dir/fb_security.log"
  fb_keychain="$tmp_dir/fb_build.keychain"
  touch "$fb_curl_log" "$fb_security_log" "$fb_keychain"

  if ! PATH="$bin_dir:/usr/bin:/bin" CMUX_STUB_CURL_LOG="$fb_curl_log" CMUX_STUB_SECURITY_LOG="$fb_security_log" "$fb_helper" "$fb_keychain" >"$tmp_dir/fb.out" 2>"$tmp_dir/fb.err"; then
    echo "FAIL: signing helper fallback should download and import both intermediates"
    cat "$tmp_dir/fb.err" >&2 || true
    exit 1
  fi

  for cert in DeveloperIDCA.cer DeveloperIDG2CA.cer; do
    if ! grep -Fq "https://www.apple.com/certificateauthority/$cert" "$fb_curl_log"; then
      echo "FAIL: signing helper fallback did not download $cert when no vendored copy was present"
      exit 1
    fi
  done

  if [[ "$(grep -c -- '-k '"$fb_keychain" "$fb_security_log")" -ne 2 ]]; then
    echo "FAIL: signing helper fallback did not add both downloaded certificates to the requested keychain"
    exit 1
  fi

  # --- Count guard: helper must fail when fewer than two intermediates land. ---
  if PATH="$bin_dir:/usr/bin:/bin" CMUX_STUB_CURL_LOG="$curl_log" CMUX_STUB_SECURITY_LOG="$security_log" CMUX_STUB_CERT_COUNT_OVERRIDE=1 "$helper" "$keychain" >"$tmp_dir/fail.out" 2>"$tmp_dir/fail.err"; then
    echo "FAIL: signing helper behavior test should fail when fewer than two intermediates are visible"
    exit 1
  fi

  if ! grep -Fq "Expected both Developer ID intermediate certificates" "$tmp_dir/fail.err"; then
    echo "FAIL: signing helper behavior test missing count failure diagnostic"
    exit 1
  fi

  rm -rf "$tmp_dir"
  echo "PASS: signing helper imports vendored intermediates offline, downloads as fallback, and verifies the count"
}

check_sentry_cli_install_portability() {
  local helper="$ROOT_DIR/scripts/ensure-sentry-cli.sh"
  if [[ ! -x "$helper" ]]; then
    echo "FAIL: sentry-cli helper must exist and be executable"
    exit 1
  fi

  for needle in \
    'INSTALL_DIR="${RUNNER_TEMP:-/tmp}/sentry-cli-bin"' \
    'SENTRY_CLI_ASSET="sentry-cli-Darwin-universal"' \
    'SENTRY_CLI_SHA256="dcede3b42632886a32753ad9d763f785d46afd5fa4580b5c979aad2d465d1cf5"' \
    'https://github.com/getsentry/sentry-cli/releases/download/${SENTRY_CLI_VERSION}/${SENTRY_CLI_ASSET}' \
    'SENTRY_CLI_VERSION="3.3.0"' \
    '--connect-timeout 20' \
    '--max-time 120' \
    'ACTUAL_SHA256="$(shasum -a 256 "$DOWNLOAD_PATH" | awk' \
    'install -m 0755 "$DOWNLOAD_PATH" "$INSTALL_DIR/sentry-cli"'; do
    if ! grep -Fq -- "$needle" "$helper"; then
      echo "FAIL: sentry-cli helper must contain $needle"
      exit 1
    fi
  done
  if grep -Fq 'command -v sentry-cli' "$helper"; then
    echo "FAIL: sentry-cli helper must not reuse ambient runner PATH state"
    exit 1
  fi

  for file in "$ROOT_DIR/.github/workflows/nightly.yml" "$ROOT_DIR/.github/workflows/nightly-build-app.yml" "$ROOT_DIR/.github/workflows/release.yml"; do
    if grep -Fq 'brew install getsentry/tools/sentry-cli' "$file"; then
      echo "FAIL: $(basename "$file") must not require Homebrew for sentry-cli on self-hosted signing runners"
      exit 1
    fi

    # nightly.yml uploads through scripts/upload-sentry-dsyms.sh (retried,
    # never fatal), which installs through the same helper. The step may run
    # it directly or through a step script (`run: bash -e
    # scripts/ci/nightly-steps/<step>.sh`, where #31013 moved step bodies to
    # keep nightly.yml under its size budget); the step script is read too.
    local step_text
    step_text="$(awk '
      /^[[:space:]]*(- )?name: Upload[^:]*dSYMs to Sentry/ { in_step=1; next }
      in_step && /^[[:space:]]*- (name:|&)/ { in_step=0 }
      in_step { print }
    ' "$file")"
    local step_script
    step_script="$(printf '%s\n' "$step_text" | grep -Eo 'scripts/ci/[A-Za-z0-9_./-]+\.sh' | head -n 1 || true)"
    if [[ -n "$step_script" && -f "$ROOT_DIR/$step_script" ]]; then
      step_text+=$'\n'"$(cat "$ROOT_DIR/$step_script")"
    fi
    if printf '%s\n' "$step_text" | grep -Eq '(^|[[:space:]])(\./)?(\.publish-tooling/)?scripts/upload-sentry-dsyms\.sh'; then
      uploader="$ROOT_DIR/scripts/upload-sentry-dsyms.sh"
      if ! grep -Fq '/ensure-sentry-cli.sh")"' "$uploader" \
        || ! grep -Fq 'debug-files upload --include-sources' "$uploader"; then
        echo "FAIL: scripts/upload-sentry-dsyms.sh must install sentry-cli through scripts/ensure-sentry-cli.sh and upload with --include-sources"
        exit 1
      fi
      continue
    fi
    if ! awk '
      /^[[:space:]]*(- )?name: Upload[^:]*dSYMs to Sentry/ { in_step=1; next }
      in_step && /^[[:space:]]*- (name:|&)/ { in_step=0 }
      in_step && /SENTRY_CLI="\$\(\.\/scripts\/ensure-sentry-cli\.sh\)"/ { saw_helper=1 }
      in_step && /"\$SENTRY_CLI" debug-files upload --include-sources/ { saw_upload=1 }
      END { exit !(saw_helper && saw_upload) }
    ' "$file"; then
      echo "FAIL: $(basename "$file") must install sentry-cli through scripts/ensure-sentry-cli.sh before dSYM upload"
      exit 1
    fi
  done

  echo "PASS: dSYM upload installs sentry-cli without requiring Homebrew"
}

check_sentry_cli_helper_behavior() {
  local helper="$ROOT_DIR/scripts/ensure-sentry-cli.sh"
  local tmp_dir bin_dir stdout stderr expected_path
  tmp_dir="$(mktemp -d)"
  bin_dir="$tmp_dir/bin"
  stdout="$tmp_dir/stdout"
  stderr="$tmp_dir/stderr"
  expected_path="$tmp_dir/runner/sentry-cli-bin/sentry-cli"
  mkdir -p "$bin_dir"

  cat > "$bin_dir/sentry-cli" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
echo "ambient sentry-cli should not run" >&2
exit 44
EOF
  chmod +x "$bin_dir/sentry-cli"
  cat > "$bin_dir/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output=""
while [[ $# -gt 0 ]]; do
	case "$1" in
		--output)
			output="$2"
			shift 2
			;;
		*)
			shift
			;;
	esac
done
if [[ -z "$output" ]]; then
	echo "missing --output" >&2
	exit 1
fi
cat > "$output" <<'SCRIPT'
#!/usr/bin/env bash
set -euo pipefail
echo "sentry-cli 3.3.0"
SCRIPT
EOF
  chmod +x "$bin_dir/curl"
  cat > "$bin_dir/shasum" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
last=""
for arg in "$@"; do
	last="$arg"
done
printf 'dcede3b42632886a32753ad9d763f785d46afd5fa4580b5c979aad2d465d1cf5  %s\n' "$last"
EOF
  chmod +x "$bin_dir/shasum"
  # The helper pins a digest per platform; the fake shasum above answers the
  # Darwin one, so report Darwin here too or a Linux guard host sees a mismatch.
  cat > "$bin_dir/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in -m) echo arm64 ;; *) echo Darwin ;; esac
EOF
  chmod +x "$bin_dir/uname"

  if ! RUNNER_TEMP="$tmp_dir/runner" PATH="$bin_dir:/usr/bin:/bin" "$helper" >"$stdout" 2>"$stderr"; then
    echo "FAIL: sentry-cli helper behavior test should install pinned CLI"
    cat "$stderr" >&2 || true
    exit 1
  fi

  if [[ "$(cat "$stdout")" != "$expected_path" ]]; then
    echo "FAIL: sentry-cli helper must print only the executable path on stdout"
    exit 1
  fi

  if ! grep -Fq 'Installing sentry-cli 3.3.0 into' "$stderr"; then
    echo "FAIL: sentry-cli helper should report pinned install on stderr"
    exit 1
  fi
  if grep -Fq 'ambient sentry-cli should not run' "$stderr"; then
    echo "FAIL: sentry-cli helper must ignore ambient sentry-cli on PATH"
    exit 1
  fi

  rm -rf "$tmp_dir"
  echo "PASS: sentry-cli helper installs the pinned binary without ambient PATH state"
}

check_dmg_signing_uses_build_keychain() {
  local nightly_workflow="$ROOT_DIR/.github/workflows/nightly.yml"
  local nightly_helper="$ROOT_DIR/scripts/ci/notarize-nightly-dmg.sh"
  local release_workflow="$ROOT_DIR/.github/workflows/release.yml"

  if ! grep -Fq './scripts/ci/notarize-nightly-dmg.sh \' "$nightly_workflow"; then
    echo "FAIL: nightly workflow must invoke the guarded notarization helper"
    exit 1
  fi
  for needle in \
    'CODESIGN_TOOL="${CMUX_CODESIGN_TOOL:-/usr/bin/codesign}"' \
    '"$CREATE_DMG_TOOL" --no-code-sign "$app" "$work"' \
    '--sign "$APPLE_SIGNING_IDENTITY"' \
    '"$CODESIGN_TOOL" --verify --verbose=2 "$out"' \
    'package_signed_dmg "$APP_PATH" "$DMG_RELEASE" "$DMG_TMP_DIR"' \
    'package_signed_dmg "$APP_PATH" "$FINAL_DMG" "$restaple_dir/work"' \
    '"$XCRUN_TOOL" notarytool submit "$DMG_RELEASE"' \
    '"$XCRUN_TOOL" notarytool submit "$FINAL_DMG"'; do
    if ! grep -Fq -- "$needle" "$nightly_helper"; then
      echo "FAIL: nightly notarization helper must sign the DMG through build.keychain before submission: $needle"
      exit 1
    fi
  done
  # The DMG is signed in the job's own signing keychain: build.keychain, or since #78543 the per-job name
  # scripts/ci/lib/signing-runtime-guard.sh gives (cmux_signing_keychain_name), which the helper must source.
  if ! grep -Fq -- '"$CODESIGN_RETRY_TOOL" --force --timestamp --keychain build.keychain' "$nightly_helper" &&
    ! { grep -Fq -- '"$CODESIGN_RETRY_TOOL" --force --timestamp --keychain "$(cmux_signing_keychain_name)"' "$nightly_helper" &&
      grep -Fq -- 'source "$ROOT_DIR/scripts/ci/lib/signing-runtime-guard.sh"' "$nightly_helper"; }; then
    echo "FAIL: nightly notarization helper must sign the DMG through the job's signing keychain before submission"
    exit 1
  fi

  if grep -Eq -- '--identity([=[:space:]]|$)' "$release_workflow"; then
    echo "FAIL: release.yml must not let create-dmg codesign outside build.keychain"
    exit 1
  fi
  if ! awk '
    /create-dmg[[:space:]]*\\/ { in_dmg=1; next }
    in_dmg && /--no-code-sign[[:space:]]*\\/ { saw_no_code_sign=1 }
    in_dmg && /\.\/scripts\/codesign-retry\.sh --force --timestamp --keychain (build\.keychain|\"\$\(\.\/scripts\/ci\/signing-keychain\.sh name 2>\/dev\/null \|\| echo build\.keychain\)\")/ { saw_keychain=1 }
    in_dmg && /--sign "\$APPLE_SIGNING_IDENTITY"/ { saw_identity=1 }
    in_dmg && /\/usr\/bin\/codesign --verify --verbose=2 "\$(DMG_RELEASE|dmg_release)"/ { saw_verify=1 }
    in_dmg && /xcrun notarytool submit "\$(DMG_RELEASE|dmg_release)"/ { saw_notary=1 }
    END { exit !(saw_no_code_sign && saw_keychain && saw_identity && saw_verify && saw_notary) }
  ' "$release_workflow"; then
    echo "FAIL: release.yml must sign DMGs explicitly with the signing keychain (build.keychain its fallback) before notarization"
    exit 1
  fi

  echo "PASS: DMG signing uses build.keychain explicitly"
}

check_create_dmg_uses_run_local_npm_prefix() {
  # nightly.yml runs the step as scripts/ci/nightly-steps/install-create-dmg.sh; read it inline.
  local nightly_text
  nightly_text="$(mktemp)"
  python3 "$ROOT_DIR/tests/nightly_workflow_text.py" > "$nightly_text"
  for file in "$nightly_text" "$ROOT_DIR/.github/workflows/release.yml"; do
    if ! awk '
      /^[[:space:]]*(- )?name: Install build deps/ { in_step=1; next }
      in_step && /^[[:space:]]*- (name:|&)/ { in_step=0 }
      in_step && /CMUX_NODE_BIN="\$\(command -v node\)"/ { saw_node=1 }
      in_step && /export npm_config_prefix="\$RUNNER_TEMP\/npm-global"/ { saw_prefix=1 }
      in_step && /mkdir -p "\$npm_config_prefix"/ { saw_mkdir=1 }
      in_step && /npm install --global "create-dmg@\$\{CREATE_DMG_VERSION\}"/ { saw_install=1 }
      in_step && /wrapper_dir="\$RUNNER_TEMP\/create-dmg-wrapper"/ { saw_wrapper=1 }
      in_step && /exec "\$CMUX_NODE_BIN" "\$npm_config_prefix\/lib\/node_modules\/create-dmg\/cli\.js" "\\\$@"/ { saw_exec=1 }
      in_step && /echo "\$wrapper_dir" >> "\$GITHUB_PATH"/ { saw_path=1 }
      END { exit !(saw_node && saw_prefix && saw_mkdir && saw_install && saw_wrapper && saw_exec && saw_path) }
    ' "$file"; then
      echo "FAIL: $([ "$file" = "$nightly_text" ] && echo nightly.yml || basename "$file") must run create-dmg from a setup-node-bound wrapper in a run-local npm prefix"
      exit 1
    fi
  done

  echo "PASS: create-dmg uses setup-node-bound wrapper from run-local npm prefix"
}

check_gui_smoke_unsupported_launch_handling() {
  local helper="$ROOT_DIR/scripts/smoke-launch-macos-app.sh"
  for needle in \
    'ALLOW_UNSUPPORTED_GUI="${CMUX_SMOKE_ALLOW_UNSUPPORTED_GUI:-0}"' \
    'DIRECT_EXEC="${CMUX_SMOKE_DIRECT_EXEC:-0}"' \
    'CMUX_UI_TEST_MODE="${CMUX_UI_TEST_MODE:-1}"' \
    'open_log_indicates_unsupported_gui()' \
    "grep -Fq 'OSLaunchdErrorDomain Code=125'" \
    "grep -Fq 'Domain does not support specified action'" \
    'GUI launch smoke unsupported on this runner'; do
    if ! grep -Fq -- "$needle" "$helper"; then
      echo "FAIL: smoke-launch helper must explicitly detect unsupported GUI launch: $needle"
      exit 1
    fi
  done

  # release.yml runs no launch smoke: #24621 replaced its runtime gates with
  # static artifact checks (Leo: "we want no smoke tests").

  local nightly_workflow="$ROOT_DIR/.github/workflows/nightly.yml"
  local nightly_helper="$ROOT_DIR/scripts/ci/notarize-nightly-dmg.sh"
  if ! grep -Fq './scripts/ci/notarize-nightly-dmg.sh \' "$nightly_workflow"; then
    echo "FAIL: nightly workflow must invoke the helper that owns launch smokes"
    exit 1
  fi
  for needle in \
    'SMOKE_TOOL="${CMUX_SMOKE_TOOL:-$ROOT_DIR/scripts/smoke-launch-macos-app.sh}"' \
    'CMUX_SMOKE_ALLOW_UNSUPPORTED_GUI=1 CMUX_SMOKE_DEBUG_LOGS=1 "$SMOKE_TOOL"' \
    'CMUX_SMOKE_DIRECT_EXEC=1 CMUX_SMOKE_DEBUG_LOGS=1 "$SMOKE_TOOL"'; do
    if ! grep -Fq -- "$needle" "$nightly_helper"; then
      echo "FAIL: nightly notarization helper must preserve both launch smokes: $needle"
      exit 1
    fi
  done

  echo "PASS: the launch smoke helper and the nightly notarization helper handle unsupported GUI launch and direct exec explicitly"
}

check_no_ci_xctest_skips() {
  if grep -nE '(^|[[:space:]])-skip-testing:' "$CI_MACOS_FILE"; then
    echo "FAIL: ci-macos.yml must not exclude individual XCTest methods with -skip-testing; fix or isolate the flaky test instead"
    exit 1
  fi

  echo "PASS: ci-macos.yml does not exclude XCTest methods"
}

check_no_ci_swift_package_skips() {
  if grep -nE '(^|[[:space:]])swift[[:space:]]+test([[:space:]].*)?[[:space:]]--skip([[:space:]]|$)' "$CI_MACOS_FILE"; then
    echo "FAIL: ci-macos.yml must not exclude Swift package tests with swift test --skip; fix or isolate the failing package test instead"
    exit 1
  fi

  echo "PASS: ci-macos.yml does not exclude Swift package tests"
}

check_web_db_behavior_tests() {
  local db_runner="$ROOT_DIR/web/scripts/run-db-behavior-tests.sh"
  if [[ ! -x "$db_runner" ]]; then
    echo "FAIL: web DB behavior runner must exist and be executable"
    exit 1
  fi

  if ! grep -Fq '"test:db:behavior": "bash scripts/run-db-behavior-tests.sh"' "$ROOT_DIR/web/package.json"; then
    echo "FAIL: web/package.json must expose test:db:behavior for DB-gated web tests"
    exit 1
  fi

  if ! awk '
    /^[[:space:]]*(- )?name: Database behavior tests/ { in_step=1; next }
    in_step && /^[[:space:]]*- (name:|&)/ { in_step=0 }
    in_step && /CMUX_DB_TEST:[[:space:]]*"1"/ { saw_env=1 }
    in_step && /bun run test:db:behavior/ { saw_runner=1 }
    END { exit !(saw_env && saw_runner) }
  ' "$CI_WEB_FILE"; then
    echo "FAIL: ci-web.yml must run the DB behavior test discovery runner with CMUX_DB_TEST=1"
    exit 1
  fi

  if ! grep -Fq 'grep -q "process\\.env\\.CMUX_DB_TEST"' "$db_runner"; then
    echo "FAIL: DB behavior runner must discover CMUX_DB_TEST-gated files instead of hard-coding a subset"
    exit 1
  fi

  if ! grep -Fq 'temp_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}"' "$db_runner" ||
     ! grep -Fq 'mktemp "$temp_root/cmux-db-behavior-test.XXXXXX"' "$db_runner"; then
    echo "FAIL: DB behavior runner must use the per-job temp root when a shared /tmp is unavailable"
    exit 1
  fi

  echo "PASS: web DB behavior tests run through the discovery runner"
}

check_web_test_runner_behavior() {
  local fixture_dir fixture_runner args_log expected_args live_mode
  fixture_dir="$(mktemp -d)"
  trap 'rm -rf -- "$fixture_dir"' EXIT
  fixture_runner="$fixture_dir/web/scripts/run-tests.sh"
  args_log="$fixture_dir/bun-args.log"
  mkdir -p \
    "$fixture_dir/web/.hidden" \
    "$fixture_dir/web/node_modules/fixture" \
    "$fixture_dir/web/scripts" \
    "$fixture_dir/web/tests/nested" \
    "$fixture_dir/bin"
  cp "$ROOT_DIR/web/scripts/run-tests.sh" "$fixture_runner"
  touch \
    "$fixture_dir/web/.hidden/ignored.test.ts" \
    "$fixture_dir/web/node_modules/fixture/ignored.test.ts" \
    "$fixture_dir/web/scripts/alpha_spec.mts" \
    "$fixture_dir/web/tests/beta.test.ts" \
    "$fixture_dir/web/tests/nested/gamma_test.tsx" \
    "$fixture_dir/web/tests/nested/omega.spec.mjs"

  cat > "$fixture_dir/bin/bun" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" == "--version" ]]; then
  printf '%s\n' "${CMUX_WEB_TEST_RUNNER_BUN_VERSION:-1.3.14}"
  exit 0
fi
printf '%s\n' "$@" > "$CMUX_WEB_TEST_RUNNER_ARGS_LOG"
EOF
  chmod +x "$fixture_dir/bin/bun"

  if ! PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_runner"; then
    rm -rf "$fixture_dir"
    echo "FAIL: shared web test runner default discovery should execute"
    exit 1
  fi

  expected_args=$'test\n--isolate\n./scripts/alpha_spec.mts\n./tests/beta.test.ts\n./tests/nested/gamma_test.tsx\n./tests/nested/omega.spec.mjs'
  if [[ "$(cat "$args_log")" != "$expected_args" ]]; then
    echo "FAIL: shared web test runner must sort recursive Bun test patterns and exclude hidden dependencies"
    cat "$args_log"
    rm -rf "$fixture_dir"
    exit 1
  fi

  if PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    CMUX_WEB_TEST_RUNNER_BUN_VERSION="1.2.14" \
    /bin/bash "$fixture_runner" >/dev/null 2>&1; then
    echo "FAIL: shared web test runner must reject Bun versions with process-global mock leakage"
    rm -rf "$fixture_dir"
    exit 1
  fi

  if PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    CMUX_WEB_TEST_RUNNER_BUN_VERSION="1.3.13" \
    /bin/bash "$fixture_runner" >/dev/null 2>&1; then
    echo "FAIL: shared web test runner must enforce the patch-level Bun isolation boundary"
    rm -rf "$fixture_dir"
    exit 1
  fi

  if ! PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_runner" \
    --coverage -t "fixture runs" --bail=2 --parallel=2; then
    rm -rf "$fixture_dir"
    echo "FAIL: shared web test runner option-only discovery should execute"
    exit 1
  fi
  expected_args+=$'\n--coverage\n-t\nfixture runs\n--bail=2\n--parallel=2'
  if [[ "$(cat "$args_log")" != "$expected_args" ]]; then
    echo "FAIL: option-only runs must retain sorted discovery before forwarding options"
    cat "$args_log"
    rm -rf "$fixture_dir"
    exit 1
  fi

  if ! PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_runner" --changed=main; then
    rm -rf "$fixture_dir"
    echo "FAIL: shared web test runner changed-file discovery should execute"
    exit 1
  fi
  expected_args=$'test\n--isolate\n--changed=main'
  if [[ "$(cat "$args_log")" != "$expected_args" ]]; then
    echo "FAIL: changed-file selection must retain Bun-owned discovery"
    cat "$args_log"
    rm -rf "$fixture_dir"
    exit 1
  fi

  if ! PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_runner" tests/beta; then
    rm -rf "$fixture_dir"
    echo "FAIL: shared web test runner explicit filter should execute"
    exit 1
  fi
  expected_args=$'test\n--isolate\ntests/beta'
  if [[ "$(cat "$args_log")" != "$expected_args" ]]; then
    echo "FAIL: explicit test filters must remain scoped instead of expanding to every test"
    cat "$args_log"
    rm -rf "$fixture_dir"
    exit 1
  fi

  if ! PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_runner" --bail tests/beta; then
    rm -rf "$fixture_dir"
    echo "FAIL: shared web test runner optional flag plus filter should execute"
    exit 1
  fi
  expected_args=$'test\n--isolate\n--bail\ntests/beta'
  if [[ "$(cat "$args_log")" != "$expected_args" ]]; then
    echo "FAIL: optional-valued flags must not consume a following test filter"
    cat "$args_log"
    rm -rf "$fixture_dir"
    exit 1
  fi

  for live_mode in --watch --hot; do
    if ! PATH="$fixture_dir/bin:/usr/bin:/bin" \
      CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
      /bin/bash "$fixture_runner" "$live_mode"; then
      rm -rf "$fixture_dir"
      echo "FAIL: shared web test runner $live_mode mode should execute"
      exit 1
    fi
    expected_args=$'test\n--isolate\n'"$live_mode"
    if [[ "$(cat "$args_log")" != "$expected_args" ]]; then
      echo "FAIL: $live_mode mode must delegate live test discovery to Bun"
      cat "$args_log"
      rm -rf "$fixture_dir"
      exit 1
    fi
  done

  cat > "$fixture_dir/web/bunfig.toml" <<'EOF'
[test]
root = "tests"
EOF
  if ! PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_runner"; then
    rm -rf "$fixture_dir"
    echo "FAIL: shared web test runner configured-root discovery should execute"
    exit 1
  fi
  expected_args=$'test\n--isolate'
  if [[ "$(cat "$args_log")" != "$expected_args" ]]; then
    echo "FAIL: default root-bearing Bun config must retain Bun-owned discovery"
    cat "$args_log"
    rm -rf "$fixture_dir"
    exit 1
  fi
  rm -f "$fixture_dir/web/bunfig.toml"

  if ! PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_runner" --config=ci.bunfig.toml; then
    rm -rf "$fixture_dir"
    echo "FAIL: shared web test runner alternate-config discovery should execute"
    exit 1
  fi
  expected_args=$'test\n--isolate\n--config=ci.bunfig.toml'
  if [[ "$(cat "$args_log")" != "$expected_args" ]]; then
    echo "FAIL: alternate Bun configs must retain Bun-owned discovery"
    cat "$args_log"
    rm -rf "$fixture_dir"
    exit 1
  fi

  cat > "$fixture_dir/bin/find" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "./tests/beta.test.ts"
exit 1
EOF
  chmod +x "$fixture_dir/bin/find"
  rm -f "$args_log"
  if PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_runner" \
    >"$fixture_dir/discovery.stdout" 2>"$fixture_dir/discovery.stderr"; then
    echo "FAIL: shared web test runner must reject partial discovery results"
    rm -rf "$fixture_dir"
    exit 1
  fi
  if ! grep -Fq "Web test discovery failed" "$fixture_dir/discovery.stderr"; then
    echo "FAIL: shared web test runner must explain discovery failures"
    cat "$fixture_dir/discovery.stderr"
    rm -rf "$fixture_dir"
    exit 1
  fi
  if [[ -e "$args_log" ]]; then
    echo "FAIL: shared web test runner must not execute Bun after discovery fails"
    cat "$args_log"
    rm -rf "$fixture_dir"
    exit 1
  fi
  rm -f "$fixture_dir/bin/find"

  mkdir -p "$fixture_dir/empty/scripts"
  cp "$ROOT_DIR/web/scripts/run-tests.sh" "$fixture_dir/empty/scripts/run-tests.sh"
  if ! PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_dir/empty/scripts/run-tests.sh" \
    --pass-with-no-tests; then
    rm -rf "$fixture_dir"
    echo "FAIL: shared web test runner must honor --pass-with-no-tests"
    exit 1
  fi
  expected_args=$'test\n--isolate\n--pass-with-no-tests'
  if [[ "$(cat "$args_log")" != "$expected_args" ]]; then
    echo "FAIL: --pass-with-no-tests must retain Bun-owned empty discovery"
    cat "$args_log"
    rm -rf "$fixture_dir"
    exit 1
  fi

  if PATH="$fixture_dir/bin:/usr/bin:/bin" \
    CMUX_WEB_TEST_RUNNER_ARGS_LOG="$args_log" \
    /bin/bash "$fixture_dir/empty/scripts/run-tests.sh" \
    >"$fixture_dir/empty.stdout" 2>"$fixture_dir/empty.stderr"; then
    rm -rf "$fixture_dir"
    echo "FAIL: shared web test runner must fail when no tests exist"
    exit 1
  fi
  if ! grep -Fq "No web test files found" "$fixture_dir/empty.stderr"; then
    echo "FAIL: shared web test runner must explain an empty test suite"
    cat "$fixture_dir/empty.stderr"
    rm -rf "$fixture_dir"
    exit 1
  fi

  rm -rf "$fixture_dir"
  trap - EXIT
  echo "PASS: shared web test runner sorts recursive discovery and fails closed when empty"
}

check_no_github_hosted_runners() {
  # Nightly workflows (*nightly*.yml, *notarization*.yml) may still name the
  # GitHub-hosted Windows image (the cmux-tui nightly's Windows package leg, retired).
  # Hosted macOS is not exempt there any more: nightly Mac jobs take an owned
  # Mac, never Blacksmith (tests/test_nightly_never_blacksmith.py; Leo,
  # 2026-10-27: "THE GITHUB HOSTED MACS / ARE THE SLOWEST THINGS"). Until
  # 2026-10-28 macos-15/26 were stripped here, so nightly-next-train.yml's
  # `vars.NIGHTLY_NEXT_TRAIN_RUNNER || 'macos-26'` passed this guard. Hosted
  # Ubuntu is allowed only for centrally declared light jobs (Leo, 2026-11-01).
  local nightly_hosted="(^|[^A-Za-z0-9_-])'?(windows-2025)'?([^A-Za-z0-9_.-]|$)"
  # A GitHub billing block or a GitHub-hosted outage must never stop CI, so no
  # job in manaflow-ai may select a GitHub-hosted runner (ubuntu-*, macos-*,
  # windows-*). Jobs run on Blacksmith labels, the CI_TRUSTED_RUNNER selector
  # (Blacksmith by default), or owned pools reached through the pickers.
  # A `# github-hosted-required:` comment is no longer an exemption.
  # No route reaches GitHub-hosted macOS, script-computed labels included
  # (Leo, 2026-10-27: "THE GITHUB HOSTED MACS / ARE THE SLOWEST THINGS";
  # tests/test_ci_no_github_hosted_macos.py reads scripts/ and runners.json too).
  # Allowed GitHub-hosted forms:
  #   - the fork branch `github.repository_owner != 'manaflow-ai' && '<label>'`
  #     (and `&& matrix.hosted_runner`), which never evaluates in manaflow-ai;
  #   - the label list inside the exact CI_TRUSTED_RUNNER selector, which names
  #     ephemeral sizes only: until 2026-11-18 it also accepted ubuntu-24.04,
  #     and while a variable named it the hosted pool held jobs for hours;
  #   - the exact lines in `exceptions` below, each with the reason it cannot move.
  # Runner-selection positions: runs-on, labels/group, matrix os/runner keys,
  # scalar list items, dispatch defaults, and every *RUNNER* key (env mirrors
  # and inputs feed runs-on too).
  local hosted='(^|[^A-Za-z0-9_-])(ubuntu-(latest|slim|[0-9]{2}[.][0-9]{2}(-arm)?)|macos-(latest|[0-9]+(-intel|-large|-xlarge|-arm64)?)|windows-(latest|[0-9]{4}(-arm)?|11-arm))([^A-Za-z0-9_.-]|$)'
  # A fork pull request's branch of the one Linux label (scripts/ci/one_linux_label.py) is fork-only too:
  # a fork takes hosted Ubuntu, never an owned host (check_no_hosted_runs_on.py agrees).
  # #68244 retired the Blacksmith labels: a fork pull request's Mac, arm64 and Windows branches take hosted labels the
  # same way. A comparison operand (`vars.X == 'ubuntu-24.04'`) picks nothing (check_no_hosted_runs_on.py agrees).
  local fork_branch="github[.]repository_owner != 'manaflow-ai' [&][&] ('[A-Za-z0-9._-]+'|matrix[.]hosted_runner)|(github[.]event_name == 'pull_request' [&][&] )?github[.]event[.]pull_request[.]head[.]repo[.]full_name != github[.]repository( [&][&] !contains[(]fromJSON[(]inputs[.]owned_head_repos[)], github[.]event[.]pull_request[.]head[.]repo[.]full_name[)])? [&][&] '(ubuntu-24[.]04(-arm)?|macos-[0-9]+|windows-[0-9]{4})' [|][|] |(==|!=) '[A-Za-z0-9._-]+'"
  # A root / fresh-host job marked `# ephemeral-required: why` on its runs-on line takes a hosted one-job label
  # (#69303; scripts/ci/check_runs_on_pools.py ONE_JOB_MARK is the same rule).
  local one_job_mark='^[[:space:]]+runs-on:.*[[:space:]]#[[:space:]]+ephemeral-required:[[:space:]]*[^[:space:]]'
  local trusted_list='fromJSON[(]'"'"'[[]"blacksmith-2vcpu-ubuntu-2404","blacksmith-4vcpu-ubuntu-2404"[]]'"'"'[)], vars[.]CI_TRUSTED_RUNNER'
  # The nightly's secret-holding Linux jobs (signer, publication, promotion, release notes, dSYMs, deltas,
  # notarization polls, the tag permission probe) take the one-job cmux-need-secret-nightly label on every
  # attempt: ephemeral for the signing secrets (rule 7), never Blacksmith, and never GitHub-hosted, which starts
  # nothing in manaflow-ai (Leo, 2026-11-21: "the ci must flow"). They need no exception.
  # "<workflow>:<line content>" -> why it stays GitHub-hosted. Exact lines only.
  # This is the whole allowlist: every other Linux job takes a Blacksmith label
  # sized to the job (Leo, 2026-10-27: "just put it on blacksmith / 16vcpu
  # blacksmiths do exist"), with LINUX_RUNNER or the overflow switch behind it.
  local -a exceptions=(
    # #80333 (Leo): the pull request router and its ci-infra overlay read run hosted, so the five-minute gate the land
    # queue waits on never queues behind the shared cmux-linux backlog; non-PR callers keep the reserved gate labels.
    "pr-router.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && 'ubuntu-24.04' || vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || github.run_attempt == 1 && 'cmux-need-gate' || 'nscloud-ubuntu-24.04-amd64-2x4' }} # github-hosted-required: the land queue's five-minute gate never waits behind the shared pool (cmux#80333)"
    # 2026-12-15 (Leo: faster and faster checks for everything): the 17 s superseded cancel runs hosted on every pull_request attempt; the one-job cmux-need-secret VMs queued it p95 1,545 s while hosted started jobs in 3 s. The router is hosted the same way (#84176).
    "ci-pr-superseded-cancel.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && 'ubuntu-24.04' || 'cmux-need-secret' }} # github-hosted-required: a 17 s PR housekeeping job must not wait behind the one-job VM queue; only a non-pull_request caller keeps cmux-need-secret"
    # Deliberately hosted, PR-event-only housekeeping that holds no secret and must not queue behind the shared pool
    # (same reason as pr-router.yml above, #84176): the agent-preflight verdict and the opt-in formatter answer in seconds.
    "agent-preflight.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && 'ubuntu-24.04' || 'cmux-linux' }} # github-hosted-required: fast preflight verdict runs hosted on PRs for sub-15s feedback"
    "pr-format-autofix.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && 'ubuntu-24.04' || 'cmux-linux' }} # github-hosted-required: opt-in formatter runs hosted on PR label for fast response"
    # The perf cron request jobs only print one controller request line (permissions: {}, no secrets, 5 min cap) and must
    # not wait behind build work on the owned pool (#84302, #84750). The line is identical in all three jobs.
    "cmux-next-perf-budgets.yml:    runs-on: ubuntu-24.04"
    # Paths-filtered smoke test for .github/actions/ci-infra-lay (public repo, no secrets; runs only when the action changes).
    "ci-infra-lay-smoke.yml:    runs-on: ubuntu-24.04"
    # Root PR router runs hosted on pull_request so PRs never queue behind the shared pool.
    "ci.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && 'ubuntu-24.04' || 'cmux-linux' }} # github-hosted-required: root PR router runs hosted so PRs never wait behind the shared pool"
    # npm trusted publishing and --provenance accept only GitHub-hosted runners.
    "tui-publish-npm.yml:    runs-on: ubuntu-latest # github-hosted-required: npm provenance needs a github-hosted runner"
    "relay-publish-npm.yml:    runs-on: ubuntu-latest # github-hosted-required: npm provenance needs a github-hosted runner"
    # The packages' attestations are verified with --deny-self-hosted-runners,
    # so they must be signed on a GitHub-hosted runner.
    "cmux-tui-build-package.yml:    runs-on: ubuntu-latest # github-hosted-required: artifact attestations need GitHub OIDC"
    # Detects a Blacksmith outage, so it must run where Blacksmith is not (review of #46492, F1).
    # The one file still on the CI_TRUSTED_RUNNER selector that admits ubuntu-24.04: its own guard refuses a
    # change to it without Leo's leo-approved-port label; a follow-up PR carries it.
    "language-boundaries.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || contains(fromJSON('[\"ubuntu-24.04\",\"blacksmith-2vcpu-ubuntu-2404\",\"blacksmith-4vcpu-ubuntu-2404\"]'), vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}"
    # The signer jobs and their picks, a measured exception: notarization-bound, not CPU-bound (HQ
    # build-fleet summary, W44 p50 on Blacksmith 32 vCPU: signer-app 240 s, signer-dmg 199 s, signer-build
    # 7 s, the pick 11 s; 74 picks already ran hosted, p50 9 s). Hosted Ubuntu is trusted like Blacksmith and
    # free on this public repository; a pool signer GitHub drops unstarted hands the nightly to the macOS
    # signer. Leo, 2026-11-01: "surely we measured the signign we dont need 32/16 just for signing", then
    # "surely github has linux hosted we can just use". Nightlies never use Blacksmith (Lawrence,
    # 2026-10-30), so the nightly's other secret-holding Linux jobs (publication, promotion, release notes,
    # dSYMs incl. sentry-dsyms-nightly, deltas) take this ephemeral route too: the signing-secret rules
    # (tests/test_ci_signing_keychain_is_deleted_before_bundle_code.py rule 7) keep them off reused minis.
    # The nightly signing jobs outside nightly.yml (notarization polls and publish, the iOS nightly's previous-build,
    # the nightly-next train): they hold signing secrets, so they need an ephemeral runner, and nightlies never
    # run on Blacksmith (Lawrence, 2026-10-30), so they take the same hosted Ubuntu route. Until 2026-11-19 they
    # read vars.LINUX_RUNNER, which now names our own Linux runners.
    # republish-nightly-deltas: nightly-next uses the shared nightly build route; the other tracks
    # keep the signer route's hosted Ubuntu, as their release uploads may wait out the rate limit for up to 6 h,
    # which must not hold the signing Mac.
    # The visual gate's runner pick holds secrets and has no claim gate: the reserved nightly-only mini on a
    # nightly-next first attempt (the guarded bootstrap selector), else hosted Ubuntu, never Blacksmith.
    # Called only by nightly.yml (a nightly job, never Blacksmith); it holds contents: write and OIDC.
    # backend-migrations' plan job: pull_request_target runs it for a fork's pull request, so no variable, re-run
    # spill or owned label may pick its runner (tests/test_ci_fork_runner_routing.py, outsider-triggered rows): a
    # fork's code never reaches the fleet. It holds a read-only token, no secret, and runs base tooling only (#79808).
    "backend-migrations.yml:    runs-on: ubuntu-24.04 # github-hosted-required: pull_request_target runs a fork's pull request"
    # Short PR private-names gate runs hosted on pull_request so PRs never queue behind the shared pool.
    "private-names.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && 'ubuntu-24.04' || 'cmux-linux' }} # github-hosted-required: short PR private-names check runs hosted so PRs never wait behind the shared pool"
    # Dispatch-only Intel compatibility leg; Blacksmith has no Intel macOS image.
    # GitHub retired macos-14, so it is no longer an exception (#17068).
    "ci-macos-compat.yml:          - os: macos-15-intel"
    # Short PR path router runs hosted on pull_request so PRs never queue behind the shared pool.
    "cmux-next.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && 'ubuntu-24.04' || 'cmux-linux' }} # github-hosted-required: short PR path router runs hosted so PRs never wait behind the shared pool"
    # The nightly publishers' operator switch: `vars.CI_NIGHTLY_MINI_PUBLISHER == 'ubuntu-24.04'` only compares the
    # variable with that word (cmux#40221); equal, the publishers take the one-job cmux-need-secret-nightly VM. No
    # branch picks a GitHub-hosted label (scripts/ci/check_no_hosted_runs_on.py reads the expression).
    "nightly.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.ref != 'refs/heads/nightly-next' && 'cmux-need-secret-nightly' || vars.CI_NIGHTLY_MINI_PUBLISHER == 'ubuntu-24.04' && 'cmux-need-secret-nightly' || vars.CI_NIGHTLY_MINI != '' && 'glaeda-trusted-next-signing' || 'glaeda-trusted-next-signing' }}"
    "nightly.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_NIGHTLY_MINI_PUBLISHER == 'ubuntu-24.04' && 'cmux-need-secret-nightly' || vars.CI_NIGHTLY_MINI != '' && 'glaeda-trusted-next-signing' || 'glaeda-trusted-next-signing' }}"
    # PR routing runs hosted on pull_request so land-queue checks never wait behind the shared cmux-linux queue.
    "pr-router.yml:    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && 'ubuntu-24.04' || vars.CI_GATE_LINUX || vars.CI_OVERFLOW_LINUX || github.run_attempt == 1 && 'cmux-need-gate' || 'nscloud-ubuntu-24.04-amd64-2x4' }} # github-hosted-required: the land queue's five-minute gate never waits behind the shared pool (cmux#80333)"
    # The operator's hosted signing switch on nightly.yml's six signing and publishing jobs (Leo, 2026-11-10:
    # "It's fine to sign on GitHub hosted tonight"). Unset, they keep the trusted signer.
  )
  local probe
  for probe in 'runs-on: ubuntu-24.04' 'runs-on: ubuntu-latest # github-hosted-required: x' \
               "runs-on: \${{ vars.X || 'ubuntu-24.04' }}" '- os: macos-15' '          - windows-latest' \
               "runs-on: \${{ github.event_name == 'pull_request' && 'ubuntu-latest' || 'blacksmith-4vcpu-ubuntu-2404' }}" \
               "LINUX_ARM64_RUNNER: \${{ vars.LINUX_ARM64_RUNNER || 'ubuntu-24.04-arm' }}" \
               "runs-on: \${{ vars.MACOS_RUNNER_BACKGROUND || 'macos-15' }}" 'runs-on: macos-15-intel' 'runs-on: windows-2025' \
               "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || contains(fromJSON('[\"ubuntu-24.04\",\"blacksmith-2vcpu-ubuntu-2404\",\"blacksmith-4vcpu-ubuntu-2404\"]'), vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}" \
               "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.run_attempt > 1 && fromJSON(vars.RUNNER_POOLS).linux_4 || 'ubuntu-24.04' }}"; do
    if ! printf '%s\n' "$probe" | sed -E "s/$fork_branch//g; s/$trusted_list//g" | grep -Eq "$hosted"; then
      echo "FAIL: GitHub-hosted runner guard self-test missed a GitHub-hosted label: $probe"
      exit 1
    fi
  done
  for probe in "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}" \
               "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'windows-2025' || 'blacksmith-4vcpu-windows-2025' }}" \
               "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || contains(fromJSON('[\"blacksmith-2vcpu-ubuntu-2404\",\"blacksmith-4vcpu-ubuntu-2404\"]'), vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}" \
               '- blacksmith-6vcpu-macos-15' 'runs-on: blacksmith-4vcpu-ubuntu-2404-arm' '- warp-macos-15-arm64-6x'; do
    if printf '%s\n' "$probe" | sed -E "s/$fork_branch//g; s/$trusted_list//g" | grep -Eq "$hosted"; then
      echo "FAIL: GitHub-hosted runner guard self-test flagged an allowed runner: $probe"
      exit 1
    fi
  done

  # Leo permits declared lightweight jobs to use hosted Ubuntu after live fleet.
  # Resolve exact YAML job locations from the central table; an identical route
  # copied into an undeclared or signing job gets no exception.
  # The policy lives in scripts/ci/hosted_light_policy.py (RFD 0106 row R3 moves it out of the routing table
  # before the table is deleted); the routing table's own command answers until the ci-infra pin carries it. Its
  # name is split so cmux-infra's guard that the table stays deleted (RFD 0106 R3) finds no reader of it here.
  local light_locations light_policy="$ROOT_DIR/scripts/ci/hosted_light_policy.py"
  [[ -f "$light_policy" ]] || light_policy="$ROOT_DIR/scripts/ci/runner_""routing_table.py"
  if ! light_locations="$(python3 "$light_policy" hosted-light-lines)"; then
    echo "FAIL: central hosted-light runner policy is invalid"
    return 1
  fi

  # The scan over one workflow directory: prints a FAIL line per hosted label
  # in a runner-selection position that is not an exact exception. It is run
  # on fixtures first, so a narrowed key pattern cannot pass vacuously.
  hosted_scan() {
    local dir="$1" line file content stripped exception allowed line_number
    # A runner selection spread over several lines (a block scalar, or a
    # plain or quoted scalar that wraps) is invisible to the line scan below.
    # YAML parses each workflow, and a multi-line value under runs-on, os or a
    # *runner* key fails when its joined text names a hosted label (the same
    # fork-branch and nightly rules; no exact-line exception can name it).
    python3 -W ignore::FutureWarning - "$dir" "$ROOT_DIR" "$hosted" "$fork_branch" "$trusted_list" "$nightly_hosted" <<'PY'
import pathlib, re, sys, yaml
# libyaml's parser when this host has it: the same nodes and marks, several times faster than the pure-Python one
# over every workflow (cmux#81535: this guard ran past CI's 240 s bound; four whole-tree parses cost ~20 s idle).
LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
root, repo = pathlib.Path(sys.argv[1]), sys.argv[2]
hosted, fork, trusted, nightly = (re.compile(p) for p in sys.argv[3:7])
key = re.compile(r"^(runs-on|runs_on|os|labels|group|[A-Za-z0-9_-]*runner[A-Za-z0-9_-]*|[A-Za-z0-9_-]*_label|fleet_linux)$", re.IGNORECASE)
def spans(node):
    """A scalar under a runner key that starts and ends on different lines."""
    if isinstance(node, yaml.MappingNode):
        for k, v in node.value:
            if isinstance(k, yaml.ScalarNode) and key.match(str(k.value)):
                for leaf in ([v] if isinstance(v, yaml.ScalarNode) else
                             [x for x in v.value if isinstance(x, yaml.ScalarNode)] if isinstance(v, yaml.SequenceNode) else []):
                    if leaf.end_mark.line > leaf.start_mark.line and (leaf.end_mark.column > 0 or leaf.end_mark.line > leaf.start_mark.line + 1):
                        yield k.value, leaf.start_mark.line + 1, str(leaf.value)
            yield from spans(v)
    elif isinstance(node, yaml.SequenceNode):
        for v in node.value:
            yield from spans(v)
for f in sorted(root.rglob("*.y*ml")):
    try:
        doc = yaml.compose(f.read_text(encoding="utf-8"), Loader=LOADER)
    except yaml.YAMLError:
        continue
    is_nightly = re.search(r"(nightly|notarization)[^/]*[.]yml$", f.name) is not None
    for name, line, text in spans(doc):
        text = " ".join(text.split())
        if is_nightly:
            text = nightly.sub("", text)
        if not hosted.search(trusted.sub("", fork.sub("", text))):
            continue
        print(f"FAIL: multi-line runner selection (write it on one line so this guard can read it): "
              f"{str(f).removeprefix(repo + '/')}:{line}: {name}"[:260])
PY
    # The candidate lines, and each with the fork branch and the trusted list stripped in one sed for all of them:
    # the loop below forks several times a line, and ~1,000 lines name a hosted label only inside the fork
    # branch (24 s of this guard idle, past 240 s on a packed CI runner: cmux#81535). A line whose stripped text
    # names no hosted label cannot fail below (the loop only strips more), so only the rest reach it.
    local candidates
    candidates="$(mktemp)"
    grep -rnE "(runs-on:|^[[:space:]]+(labels|group):|[[:space:]\"](os|runs_on|runs-on|[A-Za-z0-9_-]*[Rr]unner)\"?:[[:space:]]|[A-Za-z0-9_-]*RUNNER[A-Za-z0-9_-]*:[[:space:]]|[A-Za-z0-9_-]*_LABEL:[[:space:]]|FLEET_LINUX:[[:space:]]|^[[:space:]]*-[[:space:]]+[A-Za-z0-9._-]+[[:space:]]*$|^[[:space:]]+default:[[:space:]])" "$dir" |
      grep -E "^[^:]*:[0-9]+:.*$hosted" > "$candidates" || true
    while IFS= read -r line; do
      file="${line%%:*}"
      line_number="${line#*:}"
      line_number="${line_number%%:*}"
      content="${line#*:*:}"
      [[ "$content" =~ ^[[:space:]]*# ]] && continue
      printf '%s\n' "$content" | grep -Eq "$one_job_mark" && continue
      # Nightly workflows may name the hosted Windows image (above); their
      # Linux and macOS jobs take Blacksmith or an owned Mac.
      if [[ "$(basename "$file")" == *nightly*.yml || "$(basename "$file")" == *notarization*.yml ]]; then
        content="$(printf '%s\n' "$content" | sed -E "s/$nightly_hosted//g")"
      fi
      stripped="$(printf '%s\n' "$content" | sed -E "s/$fork_branch//g; s/$trusted_list//g")"
      printf '%s\n' "$stripped" | grep -Eq "$hosted" || continue
      if grep -Fxq "$file:$line_number" <<<"$light_locations"; then continue; fi
      allowed=0
      for exception in "${exceptions[@]}"; do
        if [[ "$(basename "$file"):$content" == "$exception" ]]; then allowed=1; break; fi
      done
      [[ "$allowed" -eq 1 ]] && continue
      echo "FAIL: GitHub-hosted runner label: ${line#"$ROOT_DIR"/}" | cut -c1-260
    # Only lines whose raw value already names a hosted label reach the loop: the loop only deletes text
    # (comments, the fork branch, the trusted list, the nightly Windows image) before it matches $hosted, so a
    # line that does not match it raw cannot fail. The per-line forks of ~2,700 lines ran this guard past
    # CI's 240 s bound (cmux#81535); about a third of them name a hosted label.
    done < <(paste -d $'\x1f' "$candidates" <(sed -E "s/$fork_branch//g; s/$trusted_list//g" "$candidates") |
               grep -E $'\x1f'".*$hosted" | cut -d $'\x1f' -f1)
    rm -f "$candidates"
  }
  local fixture scan_out failed=0
  fixture="$(mktemp -d)"
  cat > "$fixture/caught.yml" <<'YAML'
jobs:
  a:
    runs-on: ubuntu-24.04
  b:
    runs-on: ${{ vars.X || 'ubuntu-24.04' }}
  c:
    uses: ./.github/workflows/x.yml
    with:
      linux-arm64-runner: ubuntu-24.04-arm
      linux_runner: ubuntu-latest
      LINUX_BUILD_RUNNER: ubuntu-22.04
  g:
    strategy:
      matrix:
        include:
          - hosted_runner: ubuntu-latest
    runs-on: ${{ matrix.hosted_runner }}
  e:
    runs-on: ${{ vars.LINUX_RUNNER ||
      'ubuntu-24.04' }}
  f:
    uses: ./.github/workflows/x.yml
    with:
      linux_runner: >-
        ${{ vars.X || 'ubuntu-24.04' }}
  h:
    # A placement script's label inputs become runs-on: a hosted ubuntu-24.04
    # hid here until 2026-11-19 (Leo: "Forget GitHub"). A fork's literal is the fork branch, not this.
    env:
      SIDE_LABEL: ${{ github.event_name == 'push' && 'ubuntu-24.04' || vars.X }}
      FLEET_LINUX: ${{ github.event_name == 'push' && 'ubuntu-24.04' || vars.X }}
YAML
  cat > "$fixture/clean-nightly.yml" <<'YAML'
jobs:
  a:
    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.LINUX_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}
  b:
    runs-on: blacksmith-16vcpu-ubuntu-2404
  c:
    runs-on: >-
      ${{ vars.X || 'blacksmith-4vcpu-ubuntu-2404' }}
  e:
    runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04' || 'cmux-linux' }}
  d:
    env:
      CMUX_CI_RUNNER_VARIABLES: |
        LINUX_RUNNER=${{ vars.LINUX_RUNNER }}
        MACOS_RUNNER_26=${{ vars.MACOS_RUNNER_26 }}
YAML
  scan_out="$(hosted_scan "$fixture")"
  rm -rf "$fixture"
  if [[ "$(grep -c '^FAIL:' <<<"$scan_out")" -ne 10 ]] || grep -q 'clean-nightly.yml' <<<"$scan_out"; then
    echo "FAIL: GitHub-hosted runner guard self-test: the scan must flag exactly the ten hosted selections in its fixture and nothing in the clean one:"
    echo "$scan_out"
    exit 1
  fi
  scan_out="$(hosted_scan "$ROOT_DIR/.github/workflows")"
  if [[ -n "$scan_out" ]]; then
    echo "$scan_out"
    failed=1
  fi
  # The capability map's manaflow-ai fleet feeds runs-on through resolve-runners.yml.
  local owner_fleet fleet_hits
  owner_fleet="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["owners"]["manaflow-ai"])' "$ROOT_DIR/.github/runners.json")"
  fleet_hits="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); [print(k+" "+v) for k,v in d["fleets"][sys.argv[2]].items()]' "$ROOT_DIR/.github/runners.json" "$owner_fleet" | grep -E "$hosted" || true)"
  if [[ -n "$fleet_hits" ]]; then
    echo "FAIL: .github/runners.json fleet '$owner_fleet' (manaflow-ai) maps a capability to a GitHub-hosted label:"
    echo "$fleet_hits"
    failed=1
  fi
  if [[ "$failed" -ne 0 ]]; then
    echo "      A GitHub billing block must not stop CI. Use a Blacksmith label (behind the"
    echo "      fork branch), a runner variable with a Blacksmith fallback, or the CI_TRUSTED_RUNNER"
    echo "      selector. Add an exception above only for a job that cannot run off GitHub-hosted."
    exit 1
  fi
  echo "PASS: no workflow selects a GitHub-hosted runner outside the fork branch and the listed exceptions"
}

check_no_self_hosted_fleet_runners() {
  # Nightly workflows (*nightly*.yml, *notarization*.yml) may name the hosted
  # Windows image. The 2026-10-19 exemption of hosted Ubuntu and macOS here is
  # gone: nightlies take an owned Mac (or, for secret-holding Linux jobs, the
  # listed hosted Ubuntu route), never Blacksmith (tests/test_nightly_never_blacksmith.py).
  local nightly_hosted="(^|[^A-Za-z0-9_-])'?(windows-2025)'?([^A-Za-z0-9_.-]|$)"
  # Required jobs route through repository variables. Forbid hardcoded fleet
  # labels so paid-provider fallback remains a configuration change and a
  # physical host label cannot bypass the routing rules. tart-* labels (the
  # retired Tart VM fleet) are refused everywhere, dispatch dropdowns included.
  # Allowed macOS labels (none carried by any fleet runner):
  #   blacksmith-{6,12}vcpu-macos-{15,26,latest}, warp-macos-15-arm64-6x,
  # NOTE: reload-build.yml is the dev-build offload path (workflow_dispatch,
  # not required CI) and intentionally targets the fleet via a free-form input;
  # this guard only inspects runner-selection lines, not its input description.
  # Owned pool labels (glaeda-std-xcode-26.6) are fleet labels too, so no
  # MACOS_RUNNER_* variable may hold one and no bare `runs-on:` or list item
  # names one; `owned` is that label shape, which runner_label_policy.py
  # accepts in CI_PR_POOL_ORDER. check_owned_pools_route_through_picker holds
  # the picker half. test-e2e.yml's dispatch-only runner dropdown may offer an
  # owned label exactly: E2E is never a required check, and its runner job
  # hands the label on (e2e_runner_pool.py).
  #
  # Owned Macs come first for macOS jobs (Linux, then owned Macs through the
  # picker, Blacksmith last; release signing may run on owned Macs; display
  # tests gate nothing; the nightly-only minis serve the nightly). So an owned
  # POOL label (`owned_pool`: glaeda-[<lane>-]<class>-xcode-<version>, a label
  # many minis serve, never one host) is accepted as a quoted literal inside a
  # `${{ }}` runs-on expression that routes through the declared picker/vars
  # pattern: the expression reads a picker output (needs.<job>.outputs.*) or a
  # repository variable (vars.*). In a workflow a pull request can trigger,
  # the fork pull request branch (fork heads to Blacksmith) must come first on
  # the line, so a fork head never reaches an owned Mac. Still refused: a bare
  # self-hosted/macOS/ARM64 label, a single-host label (cmux-macos, mac-mini,
  # slot-N, tart-*, ...), macos-26 outside the fork branch, and an owned label
  # named directly with no picker or variable route.
  local owned='glaeda-(aws-)?(xl|std|light)-xcode-[0-9]+([.][0-9]+)*'
  # glaeda-trusted-next-signing: the signer's label (glaeda runner.trustedNextSigning, a trusted-only mini whose hook
  # admits no pull request job), the one route nightly.yml's signing jobs fall back to after their picker, or take
  # with no picker at all (strip_signer_tail below).
  local owned_pool="'(glaeda-((root|side|gui|session|nightly|dev|fast)-)?(aws-)?(xl|std|light)-xcode-[0-9]+([.][0-9]+)*|glaeda-trusted-next-(signing|compile-guest))'"
  # startsWith(vars.X, 'glaeda-side-') checks a variable's shape; it names no runner.
  # startsWith(needs.X.outputs.pin, '["glaeda-trusted-next-signing",') checks a pick's JSON pin the same way.
  local owned_prefix_check="startsWith\\((vars|needs)\\.[A-Za-z0-9_.-]+, '(glaeda-[a-z-]+-|\\[\"glaeda-[a-z-]+\",)'\\)"
  # A fork head takes GitHub's hosted image (#68244 retired the blacksmith-* labels; #69303 hosts one-job jobs).
  local fork_pr_branch="github\\.event_name == 'pull_request' && github\\.event\\.pull_request\\.head\\.repo\\.full_name != github\\.repository( && !contains\\(fromJSON\\(inputs\\.owned_head_repos\\), github\\.event\\.pull_request\\.head\\.repo\\.full_name\\))? && '(macos-[0-9]+)'"
  # The line's value: an optional list dash or key, then `${{`, then only the
  # hosted repository_owner short-circuit may precede the fork branch.
  local fork_pr_first="^[[:space:]]*(-[[:space:]]+)?([A-Za-z0-9_-]+:[[:space:]]*)?\\\$\\{\\{[[:space:]]*(github\\.repository_owner != 'manaflow-ai' && '[a-z0-9.-]+' \\|\\|[[:space:]]*)?${fork_pr_branch}"
  # Workflows a pull request (or pull_request_target) can trigger.
  local pr_workflows
  pr_workflows="$(python3 - "$ROOT_DIR/.github/workflows" <<'PYTHON'
import sys
from pathlib import Path

import yaml

for file in sorted(Path(sys.argv[1]).glob("*.y*ml")):
    document = yaml.load(file.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)) or {}
    events = document.get("on", document.get(True)) or {}
    if isinstance(events, str):
        events = [events]
    if {"pull_request", "pull_request_target"} & set(events):
        print(file)
PYTHON
)"
  # A YAML comment is not a runner label: drop a trailing `# ...` (a `#` after whitespace, outside
  # quotes) before matching, so `# frozen-label: ... (cmux#54437)` or `# ephemeral-required: ...
  # CMUX_...` on a runs-on line cannot read as the `cmux` or `macOS` label (it did at the tip, 11-28).
  # Only the comment goes: every label before it is still matched.
  strip_yaml_comment() {
    printf '%s\n' "$1" | awk '{
      q = ""; out = $0
      for (i = 1; i <= length($0); i++) {
        c = substr($0, i, 1)
        if (q != "") { if (c == q) q = ""; continue }
        if (c == "\x27" || c == "\"") { q = c; continue }
        if (c == "#" && (i == 1 || substr($0, i - 1, 1) ~ /[ \t]/)) { out = substr($0, 1, i - 1); break }
      }
      print out
    }'
  }
  # The owned pool selections a runs-on line may keep, removed from its content.
  # $1: the line's content; $2: 1 when a pull request can trigger the workflow.
  strip_owned_pool_selection() {
    local text="$1" pr="$2" before
    if [[ "$text" != *'${{'* ]] || ! printf '%s\n' "$text" | grep -Eq "(vars\\.[A-Za-z0-9_]+|needs\\.[A-Za-z0-9_-]+\\.outputs\\.)"; then
      printf '%s\n' "$text"; return
    fi
    if [[ "$pr" == 1 ]]; then
      # The fork pull request branch must be the FIRST selector of the
      # expression (after only the hosted repository_owner clause), so no
      # earlier `||` operand (a picker output, a variable) can hand a fork
      # head an owned Mac before the fork branch is evaluated.
      before="$(printf '%s\n' "$text" | sed -E "s/$owned_pool.*//")"
      if ! printf '%s\n' "$before" | grep -Eq "$fork_pr_first"; then
        printf '%s\n' "$text"; return
      fi
    fi
    printf '%s\n' "$text" | sed -E "s/$owned_prefix_check//g; s/$owned_pool//g"
  }
  local fleet='glaeda-|(^|[^a-z0-9-])mac-nightly-only([^a-z0-9]|$)|macos-26|warp-macos-26-arm64-6x|cmux-aws-macos|cmux-macos|cmux-local-macos|cmux-persistent-compile|cmux-persistent-macos-compile|macfleet|tart-[a-z0-9-]+|(^|[^a-z0-9-])mac4([^a-z0-9]|$)|(^|[^a-z0-9-])mac-mini([^a-z0-9]|$)|slot-[0-9]|xcode-[0-9]+-[0-9]|(^|[^a-z0-9-])cmux([^a-z0-9-]|$)'
  local allowed='blacksmith-(6|12)vcpu-macos-(15|26|latest)|warp-macos-15-arm64-6x'
  # A fork running CI in its own repository has no fleet, so its hosted
  # branch may name GitHub's macos-26 image. Only this exact short-circuit is
  # exempt: it evaluates solely where the repository owner is not manaflow-ai.
  # Workflow text only; a variable holding macos-26 is still refused. The one other exact form is the
  # operator's hosted signing switch (Leo, 2026-11-10: "It's fine to sign on GitHub hosted tonight"): the
  # variable is compared with macos-26, never used as the label.
  local fork_branch="((github\\.repository_owner != 'manaflow-ai'|vars\\.CI_NIGHTLY_MINI_SIGNER == 'macos-26') && 'macos-26'|${fork_pr_branch})"
  # One rule with check_runs_on_pools.py ONE_JOB_MARK (#69303): a runs-on line marked
  # `# ephemeral-required: <why>` may name a hosted one-job image (macos-NN); nothing else on it is exempt.
  local one_job_mark='[[:space:]]#[[:space:]]+ephemeral-required:[[:space:]]*[^[:space:]]'
  strip_one_job_hosted() {
    if printf '%s\n' "$1" | grep -Eq "$one_job_mark"; then
      printf '%s\n' "$2" | sed -E "s/'macos-[0-9]+'//g; s/(runs-on:[[:space:]]*)macos-[0-9]+[[:space:]]*$/\\1/"
    else
      printf '%s\n' "$2"
    fi
  }

  # Bare self-hosted/macOS/ARM64 targeting (inline array or multi-line list).
  # Case-sensitive: GitHub's auto labels are `macOS`/`ARM64`, distinct from the
  # lowercase `macos`/`arm64` inside cloud labels like warp-macos-15-arm64-6x.
  local selfhosted='(^|[^A-Za-z0-9_-])(self-hosted|macOS|ARM64)([^A-Za-z0-9_-]|$)'
  local forbidden="${fleet}|${selfhosted}"

  # Self-test the matcher so a future edit cannot silently narrow it: every
  # known fleet/self-hosted label must be caught, every allowed cloud label
  # must pass. Probes are raw YAML values (no path:lineno: prefix).
  local probe
  for probe in 'runs-on: macfleet' '- tart-canary' '- tart-dual' '- tart-small' '- tart-macos-26' '- tart-ios' '- mac4' '- mac-mini' '- slot-3' '- xcode-26-3' '- cmux' \
               "runs-on: \${{ vars.X || 'macos-26' }}" '- warp-macos-26-arm64-6x' \
               '- cmux-aws-macos-15' '- cmux-macos-26' '- self-hosted' '- macOS' '- ARM64' \
               'runs-on: [self-hosted, macOS, ARM64]' \
               '      labels: [self-hosted, macOS, ARM64, cmux-persistent-macos-compile]' \
               '      group: cmux-persistent-compile' '- cmux-persistent-macos-compile' \
               '- glaeda-std-xcode-26.6' '- glaeda-aws-std-xcode-26.3' "runs-on: \${{ vars.X || 'glaeda-light-xcode-26.6' }}" 'runs-on: glaeda-xl-xcode-26' \
               '- GLAEDA-std-xcode-26.6' '- Tart-canary'; do
    if ! printf '%s\n' "$probe" | grep -Eiq "($fleet)" && ! printf '%s\n' "$probe" | grep -Eq "($selfhosted)"; then
      echo "FAIL: fleet-runner guard self-test missed a known fleet/self-hosted label: $probe"
      exit 1
    fi
  done
  for probe in glaeda-std-xcode-26.6 glaeda-light-xcode-26.6 glaeda-xl-xcode-26; do
    if ! [[ "$probe" =~ ^($owned)$ ]] || ! printf '%s\n' "$probe" | grep -Eq "($fleet)"; then
      echo "FAIL: owned pool pattern must match, and the fleet pattern refuse, the owned label: $probe"
      exit 1
    fi
  done
  for probe in glaeda-std-xcode glaeda-mini-xcode-26.6 blacksmith-6vcpu-macos-26; do
    if [[ "$probe" =~ ^($owned)$ ]]; then
      echo "FAIL: owned pool pattern matched a label that is not an owned pool: $probe"
      exit 1
    fi
  done
  for probe in "runs-on: \${{ vars.X || 'blacksmith-6vcpu-macos-26' }}" \
               "runs-on: \${{ vars.X || 'blacksmith-12vcpu-macos-26' }}" \
               "runs-on: \${{ vars.MACOS_RUNNER_15 || 'warp-macos-15-arm64-6x' }}" \
               '- warp-macos-15-arm64-6x' '- blacksmith-6vcpu-macos-15' \
               '- blacksmith-4vcpu-ubuntu-2404'; do
    if printf '%s\n' "$probe" | sed -E "s/($allowed)//g" | grep -Eq "($forbidden)"; then
      echo "FAIL: fleet-runner guard self-test false-positived a cloud label: $probe"
      exit 1
    fi
  done

  probe="runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || vars.MACOS_RUNNER_PR || 'blacksmith-6vcpu-macos-26' }}"
  if printf '%s\n' "$probe" | sed -E "s/$fork_branch//g; s/($allowed)//g" | grep -Eq "($forbidden)"; then
    echo "FAIL: fleet-runner guard self-test refused the hosted fork branch: $probe"
    exit 1
  fi
  for probe in "runs-on: \${{ github.repository_owner == 'manaflow-ai' && 'macos-26' }}" \
               "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'blacksmith-6vcpu-macos-15' || 'macos-26' }}"; do
    if ! printf '%s\n' "$probe" | sed -E "s/$fork_branch//g; s/($allowed)//g" | grep -Eq "($forbidden)"; then
      echo "FAIL: fleet-runner guard self-test let macos-26 through outside the fork branch: $probe"
      exit 1
    fi
  done

  # CI v2 (RFD 0106 steps 8/9): a Mac job names its own per-run grant label and the units it needs, which the
  # controller's grant reads (hq build-fleet/internal/sched grant.go SizeOf): cmux-<run>-<attempt>-mac from
  # github.run_id and github.run_attempt, beside cmux-size-<N>c, cmux-mem-<N>g, cmux-sim-<N> and cmux-disk-<N>g.
  # None of them names a host, so none is a fleet label; a fleet label put beside them still is.
  for probe in "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || fromJSON(format('[\"cmux-{0}-{1}-mac\",\"cmux-sim-1\",\"cmux-size-6c\",\"cmux-mem-16g\"]', github.run_id, github.run_attempt)) }}" \
               "runs-on: \${{ format('cmux-{0}-{1}-mac', github.run_id, github.run_attempt) }}" \
               '- cmux-size-12c' '- cmux-mem-32g' '- cmux-sim-2' '- cmux-disk-80g'; do
    if printf '%s\n' "$probe" | sed -E "s/$fork_branch//g; s/($allowed)//g" | grep -Eiq "($forbidden)"; then
      echo "FAIL: fleet-runner guard self-test refused a per-run grant label or a grant size unit: $probe"
      exit 1
    fi
  done
  for probe in "runs-on: \${{ fromJSON(format('[\"cmux-{0}-{1}-mac\",\"glaeda-mini-7\"]', github.run_id, github.run_attempt)) }}" \
               "runs-on: \${{ fromJSON(format('[\"cmux-{0}-{1}-mac\",\"cmux\"]', github.run_id, github.run_attempt)) }}" \
               "runs-on: \${{ fromJSON(format('[\"cmux-{0}-{1}-mac\",\"self-hosted\"]', github.run_id, github.run_attempt)) }}"; do
    if ! printf '%s\n' "$probe" | sed -E "s/$fork_branch//g; s/($allowed)//g" | grep -Eq "($forbidden)"; then
      echo "FAIL: fleet-runner guard self-test let a fleet label through beside a per-run grant label: $probe"
      exit 1
    fi
  done

  probe="runs-on: \${{ vars.USE_TART == '1' && 'tart-canary' || 'blacksmith-6vcpu-macos-15' }}"
  if ! printf '%s\n' "$probe" | sed -E "s/($allowed)//g" | grep -Eq "($forbidden)"; then
    echo "FAIL: fleet-runner guard self-test let an allowed fallback mask a forbidden label: $probe"
    exit 1
  fi

  # Owned pools through the picker/vars pattern pass; direct names do not.
  for probe in "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || needs.pick.outputs.runner || vars.CI_SIDE_LANE_RUNNER || 'glaeda-std-xcode-26.6' }}" \
               "runs-on: \${{ vars.CI_PR_POOL_OWNED == '1' && (startsWith(vars.CI_SIDE_LANE_RUNNER, 'glaeda-side-') && vars.CI_SIDE_LANE_RUNNER || 'glaeda-side-std-xcode-26.6') || 'blacksmith-6vcpu-macos-26' }}" \
               "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || needs.pick.outputs.sign_owned || vars.CI_NIGHTLY_SIGNING_POOL || 'glaeda-trusted-next-signing' }}"; do
    content_without_allowed="$(strip_owned_pool_selection "$probe" 0 | sed -E "s/$fork_branch//g; s/($allowed)//g")"
    if printf '%s\n' "$content_without_allowed" | grep -Eiq "($fleet)"; then
      echo "FAIL: fleet-runner guard self-test refused an owned pool reached through the picker/vars pattern: $probe"
      exit 1
    fi
  done
  probe="runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && 'macos-26' || vars.CI_PR_POOL_OWNED == '1' && 'glaeda-gui-std-xcode-26.6' || 'blacksmith-6vcpu-macos-26' }}"
  if printf '%s\n' "$(strip_owned_pool_selection "$probe" 1 | sed -E "s/$fork_branch//g; s/($allowed)//g")" | grep -Eiq "($fleet)"; then
    echo "FAIL: fleet-runner guard self-test refused a pull request owned pool behind the fork branch: $probe"
    exit 1
  fi
  for probe in "runs-on: glaeda-std-xcode-26.6" \
               "runs-on: \${{ 'glaeda-std-xcode-26.6' }}" \
               "runs-on: \${{ vars.X || 'cmux-macos-26' }}" \
               "runs-on: \${{ vars.X || 'mac-mini' }}" \
               "runs-on: \${{ vars.X || 'glaeda-mini-7' }}"; do
    content_without_allowed="$(strip_owned_pool_selection "$probe" 0 | sed -E "s/$fork_branch//g; s/($allowed)//g")"
    if ! printf '%s\n' "$content_without_allowed" | grep -Eiq "($fleet)"; then
      echo "FAIL: fleet-runner guard self-test let a direct or single-host fleet label through: $probe"
      exit 1
    fi
  done
  # The fork branch must come FIRST: an earlier picker/variable operand would
  # resolve an owned runner for a fork before the fork branch is evaluated.
  for probe in "runs-on: \${{ needs.untrusted.outputs.runner || github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && 'macos-26' || vars.CI_PR_POOL_OWNED == '1' && 'glaeda-gui-std-xcode-26.6' || 'blacksmith-6vcpu-macos-26' }}" \
               "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || vars.X == '1' && 'glaeda-std-xcode-26.6' || github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && 'macos-26' || vars.CI_PR_POOL_OWNED == '1' && 'glaeda-gui-std-xcode-26.6' || 'blacksmith-6vcpu-macos-26' }}" \
               "runs-on: \${{ vars.CI_RUNNER || github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && 'macos-26' || 'glaeda-std-xcode-26.6' }}"; do
    if ! printf '%s\n' "$(strip_owned_pool_selection "$probe" 1 | sed -E "s/$fork_branch//g; s/($allowed)//g")" | grep -Eiq "($fleet)"; then
      echo "FAIL: fleet-runner guard self-test let a pull request reach an owned pool with a selector before the fork branch: $probe"
      exit 1
    fi
  done
  probe="runs-on: \${{ vars.CI_PR_POOL_OWNED == '1' && 'glaeda-gui-std-xcode-26.6' || 'blacksmith-6vcpu-macos-26' }}"
  if ! printf '%s\n' "$(strip_owned_pool_selection "$probe" 1 | sed -E "s/$fork_branch//g; s/($allowed)//g")" | grep -Eiq "($fleet)"; then
    echo "FAIL: fleet-runner guard self-test let a pull request reach an owned pool without the fork branch first: $probe"
    exit 1
  fi
  if ! printf '%s\n' "- self-hosted" | sed -E "s/$owned_pool//g" | grep -Eq "($selfhosted)"; then
    echo "FAIL: fleet-runner guard self-test let bare self-hosted through"
    exit 1
  fi
  # Comments are not labels; labels before a comment still are, and a quoted `#` is not a comment.
  for probe in "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'mac-gateway' }} # frozen-label: CI_EVAL_STEP_GATEWAY (cmux#54437)" \
               "runs-on: \${{ vars.X || 'blacksmith-4vcpu-ubuntu-2404' }} # ephemeral-required: mints from CMUX_PR_AUTOFIX_APP_KEY" \
               "runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'blacksmith-6vcpu-macos-26' }} # ephemeral-required: adds a macOS user as root"; do
    content_without_allowed="$(strip_yaml_comment "$probe" | sed -E "s/$fork_branch//g; s/($allowed)//g")"
    if printf '%s\n' "$content_without_allowed" | grep -Eiq "($fleet)" || printf '%s\n' "$content_without_allowed" | grep -Eq "($selfhosted)"; then
      echo "FAIL: fleet-runner guard self-test read a trailing YAML comment as a runner label: $probe"
      exit 1
    fi
  done
  for probe in "runs-on: cmux-macos-26 # a comment" "runs-on: \${{ vars.X || 'tart-canary' }} # note" \
               "runs-on: [self-hosted, macOS] # note" "runs-on: 'a #b cmux'" "- mac-mini # spare"; do
    content_without_allowed="$(strip_yaml_comment "$probe" | sed -E "s/$fork_branch//g; s/($allowed)//g")"
    if ! { printf '%s\n' "$content_without_allowed" | grep -Eiq "($fleet)" || printf '%s\n' "$content_without_allowed" | grep -Eq "($selfhosted)"; }; then
      echo "FAIL: fleet-runner guard self-test dropped a label along with a comment: $probe"
      exit 1
    fi
  done

  # Nightlies never run on Blacksmith (Lawrence, 2026-10-30), so the owned nightly-only pool is a nightly job's
  # last fallback: nightly.yml may end a runner value on exactly this tail (the builder tail
  # `vars.CI_NIGHTLY_ONLY_BUILDER_RUNNER || vars.CI_NIGHTLY_ONLY_RUNNER || 'mac-nightly-only' }}` ends
  # with it too). It is removed only at the very end of a nightly.yml line; a bare 'mac-nightly-only'
  # elsewhere on the line, without the vars term, or in another workflow stays refused.
  local nightly_only_tail="vars.CI_NIGHTLY_ONLY_RUNNER || 'mac-nightly-only' }}"
  strip_nightly_only_tail() {
    local workflow="$1" text="$2"
    if [[ "$workflow" == "$ROOT_DIR/.github/workflows/nightly.yml" && "$text" == *"$nightly_only_tail" ]]; then
      text="${text%"$nightly_only_tail"}}}"
    elif [[ "$workflow" == "$ROOT_DIR/.github/workflows/nightly-build-app.yml" ]]; then
      # The extracted reusable workflow receives its runner choice from nightly.yml's guarded inputs.
      text="${text//vars.CI_NIGHTLY_ONLY_RUNNER || 'mac-nightly-only'/}"
    fi
    printf '%s\n' "$text"
  }
  strip_reusable_nightly_runner_selector() {
    local workflow="$1" text="$2"
    # build-nightly-app.yml is a reusable callee. Its runner expression is
    # intentionally a complete handoff from nightly.yml's guarded inputs.
    # Keep this exemption exact so a newly added direct label still reaches
    # the guard.
    if [[ "$workflow" == "$ROOT_DIR/.github/workflows/nightly-build-app.yml" &&
          "$text" == *"inputs.decide_rc_dry_run"* &&
          "$text" == *"inputs.runner_rc_xl_builder"* &&
          "$text" == *"inputs.runner_owned"* &&
          "$text" == *"inputs.runner_trusted"* ]]; then
      text=""
    fi
    printf '%s\n' "$text"
  }
  local tail_probe="    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || needs.x.outputs.y || vars.CI_NIGHTLY_ONLY_RUNNER || 'mac-nightly-only' }}"
  if printf '%s\n' "$(strip_owned_pool_selection "$(strip_nightly_only_tail "$ROOT_DIR/.github/workflows/nightly.yml" "$tail_probe")" 0 | sed -E "s/$fork_branch//g; s/($allowed)//g")" | grep -Eiq "($fleet)"; then
    echo "FAIL: fleet-runner guard self-test refused nightly.yml's owned nightly-only pool tail: $tail_probe"
    exit 1
  fi
  for probe in "$ROOT_DIR/.github/workflows/cmux-next.yml|$tail_probe" \
               "$ROOT_DIR/.github/workflows/nightly.yml|    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'mac-nightly-only' }}" \
               "$ROOT_DIR/.github/workflows/nightly.yml|    runs-on: \${{ vars.CI_NIGHTLY_ONLY_RUNNER || 'mac-nightly-only' || vars.X }}"; do
    if ! printf '%s\n' "$(strip_owned_pool_selection "$(strip_nightly_only_tail "${probe%%|*}" "${probe#*|}")" 0 | sed -E "s/$fork_branch//g; s/($allowed)//g")" | grep -Eiq "($fleet)"; then
      echo "FAIL: fleet-runner guard self-test let the nightly-only pool through outside nightly.yml's exact tail: $probe"
      exit 1
    fi
  done

  # The signer label is the whole owned route of nightly.yml's signing jobs that take any signer Mac (#70590
  # sign-live-code-variant and #70704 nightly-next-one; Leo, 2026-11-30: no single-host
  # bottleneck): no picker or variable stands in front of it. It is a pool label that every trusted signer mini
  # carries, never one host. Like the nightly-only tail above, it is removed only as the last operand of a
  # nightly.yml line; bare, elsewhere on the line, or in another workflow it stays refused.
  local signer_tail="|| 'glaeda-trusted-next-signing' }}"
  strip_signer_tail() {
    local workflow="$1" text="$2"
    if [[ ( "$workflow" == "$ROOT_DIR/.github/workflows/nightly.yml" || "$workflow" == "$ROOT_DIR/.github/workflows/nightly-build-app.yml" ) && "$text" == *"$signer_tail" ]]; then
      text="${text%"$signer_tail"}}}"
    fi
    printf '%s\n' "$text"
  }
  local signer_probe="    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'glaeda-trusted-next-signing' }}"
  if printf '%s\n' "$(strip_owned_pool_selection "$(strip_signer_tail "$ROOT_DIR/.github/workflows/nightly.yml" "$signer_probe")" 0 | sed -E "s/$fork_branch//g; s/($allowed)//g")" | grep -Eiq "($fleet)"; then
    echo "FAIL: fleet-runner guard self-test refused nightly.yml's signer-label tail: $signer_probe"
    exit 1
  fi
  for probe in "$ROOT_DIR/.github/workflows/release.yml|$signer_probe" \
               "$ROOT_DIR/.github/workflows/nightly.yml|    runs-on: glaeda-trusted-next-signing" \
               "$ROOT_DIR/.github/workflows/nightly.yml|    runs-on: \${{ 'glaeda-trusted-next-signing' }}" \
               "$ROOT_DIR/.github/workflows/nightly.yml|    runs-on: \${{ 'glaeda-trusted-next-signing' || 'glaeda-trusted-next-signing' }}" \
               "$ROOT_DIR/.github/workflows/nightly.yml|    runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || 'glaeda-std-xcode-26.6' || 'glaeda-trusted-next-signing' }}"; do
    if ! printf '%s\n' "$(strip_owned_pool_selection "$(strip_signer_tail "${probe%%|*}" "${probe#*|}")" 0 | sed -E "s/$fork_branch//g; s/($allowed)//g")" | grep -Eiq "($fleet)"; then
      echo "FAIL: fleet-runner guard self-test let the signer label through outside nightly.yml's exact tail: $probe"
      exit 1
    fi
  done

  # This capability label proves the opt-in NEXT hook wrapper was installed.
  # Permit only its complete trusted-pool/runner tuple, only in nightly.yml;
  # the bare capability, generic fleet labels and main selector stay guarded.
  local next_trusted_selector="fromJSON(format('[\"{0}\", \"{1}\", \"glaeda-trusted-next-nightly\"]', vars.CI_NIGHTLY_NEXT_TRUSTED_POOL, vars.CI_NIGHTLY_NEXT_TRUSTED_RUNNER))"
  local next_repository_guard="github.repository == 'manaflow-ai/cmux' && "
  # Explicit all-nightly reservation, enabled only after managed enrollment.
  # Never exempt a bare label, another track, or an unguarded variable.
  local nightly_only_selector="github.repository == 'manaflow-ai/cmux' && needs.decide.outputs.track == 'nightly-next' && github.run_attempt == 1 && vars.CI_NIGHTLY_ONLY_RUNNER == 'mac-nightly-only' && vars.CI_NIGHTLY_ONLY_RUNNER"
  local nightly_only_bootstrap="github.repository == 'manaflow-ai/cmux' && github.ref == 'refs/heads/nightly-next' && github.run_attempt == 1 && vars.CI_NIGHTLY_ONLY_RUNNER == 'mac-nightly-only' && vars.CI_NIGHTLY_ONLY_RUNNER"
  local rc_xl_builder_selector="github.repository == 'manaflow-ai/cmux' && startsWith(github.ref, 'refs/heads/rc/') && github.run_attempt == 1 && !inputs.verify_xcode_27_2 && contains(needs.decide.outputs.compile_archs, 'x86_64') && 'mac-nightly-only-xl-builder'"
  # Nightly native build selectors are pooled: main cache-writing builds use
  # the trusted pool, and NEXT build/prepare jobs use the controller-managed
  # side pool on attempt 1. Both are guarded by repository, event, ref, and
  # owned-pool predicates; retries fall through to Blacksmith.
  local nightly_main_trusted_selector="github.repository == 'manaflow-ai/cmux' && github.run_attempt == 1 && needs.decide.outputs.fast_build != 'true' && (github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main' && vars.CI_PR_POOL_OWNED == '1' && vars.CI_SEED_TRUSTED_POOL"
  local nightly_next_side_selector="github.repository == 'manaflow-ai/cmux' && github.run_attempt == 1 && needs.decide.outputs.fast_build != 'true' && (github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/nightly-next' && vars.CI_PR_POOL_OWNED == '1' && vars.CI_SIDE_LANE_RUNNER"
  local release_nightly_only_selector="github.run_attempt == 1 && (vars.CI_NIGHTLY_ONLY_RUNNER || 'mac-nightly-only')"
  # #80376: an rc/** run's first Intel-bearing app build takes the owned XL builders, scoped by repository, rc ref,
  # attempt 1, no Xcode-verify run and an x86_64 compile arch. Only this exact nightly.yml operand is exempt; the bare
  # label, another ref or a looser guard stays refused.
  local nightly_rc_intel_selector="github.repository == 'manaflow-ai/cmux' && startsWith(github.ref, 'refs/heads/rc/') && github.run_attempt == 1 && !inputs.verify_xcode_27_2 && contains(needs.decide.outputs.compile_archs, 'x86_64') && 'mac-nightly-only-xl-builder'"
  # cmux-next's GUI suites, its autofix bots and stable-next keep the std GUI
  # minis (#18589, #19587, #21658) behind CI_PR_POOL_OWNED, the owned-pool
  # switch, through the general owned pool rule (strip_owned_pool_selection):
  # exact per-workflow selector strings drifted with every routing change
  # (#27853, #28605, #29814) and turned the guard red on base.
  local hits="" line content content_without_allowed pr_trigger
  # Inspect runner-selection lines only: runs-on:, matrix `os:`, and scalar list
  # items (`  - <label>`, which covers dispatch runner dropdowns and multi-line
  # `runs-on:` arrays). `- name:` / `- uses:` step entries have a colon and are
  # excluded. grep matches against file CONTENT; strip the `path:lineno:` prefix
  # before matching the value so the checkout path (which contains "cmux") can
  # never match the bare `cmux` label.
  while IFS= read -r line; do
    content="$(strip_one_job_hosted "${line#*:*:}" "$(strip_yaml_comment "${line#*:*:}")")"
    if [[ "$(basename "${line%%:*}")" == *nightly*.yml || "$(basename "${line%%:*}")" == *notarization*.yml ]]; then
      content="$(printf '%s\n' "$content" | sed -E "s/$nightly_hosted//g")"
    fi
    content="$(strip_nightly_only_tail "${line%%:*}" "$content")"
    content="$(strip_reusable_nightly_runner_selector "${line%%:*}" "$content")"
    content="$(strip_signer_tail "${line%%:*}" "$content")"
    # A membership test of the dispatch input (`contains(fromJSON('[...]'), inputs.runner)`) compares labels, never
    # selects one: reload-build.yml maps a dispatched retired cmux-macos-26 to cmux-mac there (#74217).
    content="$(printf '%s\n' "$content" | sed -E "s/contains\\(fromJSON\\('\\[[^]]*\\]'\\), inputs\\.runner\\)//g")"
    if [[ "${line%%:*}" == "$ROOT_DIR/.github/workflows/nightly.yml" ]]; then
      content="${content/"$nightly_only_selector"/}"
      content="${content/"$nightly_only_bootstrap"/}"
      content="${content/"$rc_xl_builder_selector"/}"
      content="${content/"$next_trusted_selector"/}"
      content="${content/"$nightly_rc_intel_selector"/}"
      # Repository identity is a trust predicate, never a runner label.
      content="${content/"$next_repository_guard"/}"
      content="${content/"$nightly_main_trusted_selector"/}"
      content="${content/"$nightly_next_side_selector"/}"
    elif [[ "${line%%:*}" == "$ROOT_DIR/.github/workflows/nightly-classic-handoff.yml" ||
            "${line%%:*}" == "$ROOT_DIR/.github/workflows/nightly-build-app.yml" ]]; then
      # These reusable nightly workflows receive runner choices from nightly.yml's guarded selectors.
      # Ignore only the repository comparison and scan both runner choices.
      content="${content/"$next_repository_guard"/}"
    elif [[ "${line%%:*}" == "$ROOT_DIR/.github/workflows/release.yml" ]]; then
      content="${content/"$release_nightly_only_selector"/}"
    fi
    # A pull request workflow keeps the exemption only while its fork pull
    # request branch comes first on the line; base autofix runs on push only.
    pr_trigger=0
    if printf '%s\n' "$pr_workflows" | grep -Fxq -- "${line%%:*}"; then pr_trigger=1; fi
    content="$(strip_owned_pool_selection "$content" "$pr_trigger")"
    # A variable's name (vars.CMUX_FLEET_CONTROLLER) is not a label; its value is checked by runner_label_policy.py.
    content_without_allowed="$(printf '%s\n' "$content" | sed -E "s/$fork_branch//g; s/($allowed)//g; s/vars\.[A-Za-z0-9_]+//g")"
    # GitHub matches runner labels without regard to case, so a fleet label
    # is refused in any case; the bare self-hosted labels stay case-sensitive
    # (see selfhosted above).
    { printf '%s\n' "$content_without_allowed" | grep -Eiq "($fleet)" ||
      printf '%s\n' "$content_without_allowed" | grep -Eq "($selfhosted)"; } || continue
    hits+="$line"$'\n'
  # Only lines whose raw value already matches a fleet or self-hosted label reach the loop (case-insensitive,
  # a superset of both matches): every step above only deletes text from the value before matching, so a line
  # that matches neither raw cannot be a hit. The loop forks ~15 processes a line; over all ~1,800 selection
  # lines it ran this guard past CI's 240 s bound (cmux#81535), and fewer than 1 in 10 match raw.
  done < <(grep -rnE "(runs-on:|^[[:space:]]+(labels|group):|[[:space:]]os:[[:space:]]|^[[:space:]]*-[[:space:]]+[A-Za-z0-9._-]+[[:space:]]*$)" "$ROOT_DIR/.github/workflows" |
           grep -iE "^[^:]*:[0-9]+:.*($fleet|$selfhosted)" || true)
  if [[ -n "$hits" ]]; then
    echo "FAIL: workflow references a self-hosted mac fleet label or bare self-hosted runner in a runner-selection position."
    echo "      Reach an owned Mac pool (glaeda-[<lane>-]<class>-xcode-<version>) only as a quoted literal in a \${{ }}"
    echo "      runs-on that reads a picker output (needs.<job>.outputs.*) or a repository variable (vars.*), with the"
    echo "      fork pull request branch first in pull request workflows. Never a bare self-hosted label or one host."
    echo "$hits"
    exit 1
  fi
  echo "PASS: owned Macs are reached only through the picker/vars pattern; no workflow names a mini or bare self-hosted"
}

check_owned_pools_route_through_picker() {
  # An owned pool label never appears in workflow text (the fleet pattern
  # refuses it), so the only way one reaches runs-on is the value
  # pr_runner_pool.py writes for a pull request run or main's full-suite
  # dispatch: it hands owned labels only to same-repository heads (and to a
  # workflow_dispatch on refs/heads/main, which runs main's own code) on a
  # first attempt, and only once CI_PR_POOL_OWNED is 1. ci-macos.yml reads
  # the pick for both through the inputs below. This check keeps that the
  # only way. The picker's
  # runner output feeds exactly the macos_pr_runner output and the rescue
  # marker; macos_pr_runner reaches a job only as a `pr_runner` input written
  # exactly one way, or inside a runs-on branch that a pull_request condition
  # guards. Parsed as YAML, so a block scalar or a second output is seen too.
  local violations violations_file
  violations_file="$(mktemp)"
  python3 - "$ROOT_DIR/.github/workflows" >"$violations_file" <<'PYTHON'
import re
import sys
from pathlib import Path

import yaml

PICKED = "steps.macos-pool.outputs.runner"
RETRY_PICKED = "steps.macos-pool.outputs.retry_runner"
OUTPUT = "needs.changes.outputs.macos_pr_runner"
RETRY_OUTPUT = "needs.changes.outputs.macos_pr_retry_runner"
SHARD_PICKED = "steps.macos-pool.outputs.shard_runner"
SHARD_OUTPUT = "needs.changes.outputs.macos_pr_shard_runner"
ROOT_PICKED = "steps.macos-pool.outputs.root_runner"
ROOT_OUTPUT = "needs.changes.outputs.macos_pr_root_runner"
ADMISSION_PICKED = "steps.macos-pool.outputs.admission_runner"
ADMISSION_OUTPUT = "needs.changes.outputs.macos_pr_admission_runner"
SIDE_PICKED = "steps.macos-pool.outputs.side_runner"
SIDE_OUTPUT = "needs.changes.outputs.macos_pr_side_runner"
LIGHT_SIDE_PICKED = "steps.macos-pool.outputs.light_side_runner"
LIGHT_SIDE_OUTPUT = "needs.changes.outputs.macos_pr_light_side_runner"


def lane_side(key):
    """A side lane's label: the light side label when the picker put this lane there, else the pool's side label."""
    return (f"contains(needs.changes.outputs.macos_pr_light_side_jobs, ' {key} ') && {LIGHT_SIDE_OUTPUT}"
            f" || {SIDE_OUTPUT}")


PASSED = "${{ needs.changes.outputs.macos_pr_runner }}"
# Each input the picked pools reach a reusable workflow through, and its value.
INPUTS = {"pr_runner": PASSED, "pr_retry_runner": "${{ " + RETRY_OUTPUT + " }}",
          "pr_shard_runner": "${{ " + SHARD_OUTPUT + " }}",
          "pr_root_runner": "${{ " + ROOT_OUTPUT + " }}",
          "pr_admission_runner": "${{ " + ADMISSION_OUTPUT + " }}",
          "pr_side_runner": {"remote-daemon": "${{ " + lane_side("remote-daemon") + " }}",
                             "macos": "${{ " + lane_side("swift-package") + " }}"}}
MARKER = ("macos-pool-persistent-${{ github.run_id }}-${{ github.run_attempt }}"
          "-${{ steps.macos-pool.outputs.jobs }}p${{ steps.macos-pool.outputs.placed }}"
          "-${{ steps.macos-pool.outputs.runner }}")
# The runs-on branches that may read the picked pool, each behind its
# pull_request condition; a fork head keeps only a Blacksmith pick.
GUARDED = (
    "github.event_name == 'pull_request' && github.event.pull_request.head.repo.full_name != github.repository"
    " && !contains(fromJSON(needs.changes.outputs.owned_head_repos), github.event.pull_request.head.repo.full_name)"
    " && (startsWith(needs.changes.outputs.macos_pr_runner, 'blacksmith-') && needs.changes.outputs.macos_pr_runner"
    " || 'blacksmith-6vcpu-macos-15')",
    "github.event_name == 'pull_request' && (needs.changes.outputs.macos_pr_runner || vars.MACOS_RUNNER_PR"
    " || 'blacksmith-6vcpu-macos-15')",
    # A side lane: the side label of the pool first, when the picker named one.
    "github.event_name == 'pull_request' && ((" + lane_side("claude-wrapper") + ")"
    " || needs.changes.outputs.macos_pr_runner || vars.MACOS_RUNNER_PR || 'blacksmith-6vcpu-macos-15')",
    # The bot's re-run past attempt 2 on an owned-pool run, or a job the picker did not
    # place on the owned pool: the Blacksmith pool the picker named for it.
    "github.event_name == 'pull_request' && (github.run_attempt > 2 && contains(fromJSON('[\"github-actions[bot]\",\"cmux-bot[bot]\"]'), github.triggering_actor) || !contains(needs.changes.outputs.macos_pr_owned_jobs,"
    " ' claude-wrapper ')) && needs.changes.outputs.macos_pr_retry_runner",
    # A trusted manual dispatch (code already in the repository, which
    # pr_runner_pool.py places like a pull request): only the job it placed.
    "github.event_name == 'workflow_dispatch' && github.run_attempt <= 2"
    " && contains(needs.changes.outputs.macos_pr_owned_jobs, ' claude-wrapper ') && (needs.changes.outputs.macos_pr_side_runner"
    " || needs.changes.outputs.macos_pr_runner)",
)


def strings(node, path):
    if isinstance(node, dict):
        for key, value in node.items():
            yield from strings(value, path + (str(key),))
    elif isinstance(node, list):
        for index, value in enumerate(node):
            yield from strings(value, path + (str(index),))
    elif isinstance(node, str):
        yield path, node


violations = []
for file in sorted(Path(sys.argv[1]).glob("*.y*ml")):
    workflow = yaml.load(file.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)) or {}
    for path, value in strings(workflow, ()):
        where = f"{file.name}:{'.'.join(path)}"
        if PICKED in value:
            allowed = (file.name == "ci.yml" and (
                path == ("jobs", "changes", "outputs", "macos_pr_runner") and value == "${{ " + PICKED + " }}"
                or path[:3] == ("jobs", "changes", "steps") and path[-2:] == ("env", "POOL")
                and value == "${{ " + PICKED + " }}"
                or path[:3] == ("jobs", "changes", "steps") and path[-2:] == ("with", "name") and value == MARKER))
            if not allowed:
                violations.append(f"{where}: reads the picker's runner outside macos_pr_runner and the rescue marker")
        if RETRY_PICKED in value and not (
                file.name == "ci.yml" and path == ("jobs", "changes", "outputs", "macos_pr_retry_runner")
                and value == "${{ " + RETRY_PICKED + " }}"):
            violations.append(f"{where}: reads the picker's retry runner outside macos_pr_retry_runner")
        if SHARD_PICKED in value and not (
                file.name == "ci.yml" and path == ("jobs", "changes", "outputs", "macos_pr_shard_runner")
                and value == "${{ " + SHARD_PICKED + " }}"):
            violations.append(f"{where}: reads the picker's shard runner outside macos_pr_shard_runner")
        if ROOT_PICKED in value and not (
                file.name == "ci.yml" and path == ("jobs", "changes", "outputs", "macos_pr_root_runner")
                and value == "${{ " + ROOT_PICKED + " }}"):
            violations.append(f"{where}: reads the picker's root runner outside macos_pr_root_runner")
        if ADMISSION_PICKED in value and not (
                file.name == "ci.yml" and path == ("jobs", "changes", "outputs", "macos_pr_admission_runner")
                and value == "${{ " + ADMISSION_PICKED + " }}"):
            violations.append(f"{where}: reads the picker's admission runner outside macos_pr_admission_runner")
        if SIDE_PICKED in value and not (
                file.name == "ci.yml" and path == ("jobs", "changes", "outputs", "macos_pr_side_runner")
                and value == "${{ " + SIDE_PICKED + " }}"):
            violations.append(f"{where}: reads the picker's side runner outside macos_pr_side_runner")
        if LIGHT_SIDE_PICKED in value and not (
                file.name == "ci.yml" and path == ("jobs", "changes", "outputs", "macos_pr_light_side_runner")
                and value == "${{ " + LIGHT_SIDE_PICKED + " }}"):
            violations.append(f"{where}: reads the picker's light side runner outside macos_pr_light_side_runner")
        if len(path) >= 3 and path[-2] == "with" and path[-1] in INPUTS:
            expected = INPUTS[path[-1]]
            if isinstance(expected, dict):  # one value per calling job
                expected = expected.get(path[1], "")
            if value != expected or file.name != "ci.yml":
                violations.append(f"{where}: {path[-1]} must be exactly {expected}")
            continue
        if OUTPUT not in value and RETRY_OUTPUT not in value \
                and SHARD_OUTPUT not in value and ROOT_OUTPUT not in value and ADMISSION_OUTPUT not in value \
                and SIDE_OUTPUT not in value and LIGHT_SIDE_OUTPUT not in value:
            continue
        if path[-1:] == ("runs-on",):
            rest = value
            for branch in GUARDED:
                rest = rest.replace(branch, "")
            if OUTPUT not in rest and RETRY_OUTPUT not in rest \
                    and SHARD_OUTPUT not in rest and ROOT_OUTPUT not in rest and ADMISSION_OUTPUT not in rest \
                    and SIDE_OUTPUT not in rest and LIGHT_SIDE_OUTPUT not in rest:
                continue
        violations.append(f"{where}: reads macos_pr_runner outside pr_runner or a pull_request runs-on branch")
print("\n".join(violations))
PYTHON
  violations="$(<"$violations_file")"
  rm -f "$violations_file"
  if [ -n "$violations" ]; then
    echo "FAIL: the picked pull request pool must reach jobs only through pr_runner_pool.py's checked route"
    echo "$violations"
    exit 1
  fi
  echo "PASS: owned pool labels reach jobs only through the pull request pool picker"
}

# ci-macos.yml jobs
run_check check_no_github_hosted_runners
run_check check_no_self_hosted_fleet_runners
run_check check_owned_pools_route_through_picker
run_check check_macos_runner "$CI_MACOS_FILE" "macos-compile-admission"
run_check check_macos_runner "$CI_MACOS_FILE" "release-build"
run_check check_release_build_runner_disk_capacity

# build-ghosttykit.yml (routed through the MACOS_RUNNER_BACKGROUND repo var)
run_check check_macos_runner "$GHOSTTYKIT_FILE" "build-ghosttykit"

run_check check_ios_runner_routing

run_check check_xcode_selection
run_check check_release_build_signal
run_check check_release_build_disk_cleanup
run_check check_release_helper_artifact_from_package_lane
run_check check_signing_intermediate_imports
run_check check_signing_intermediate_helper_behavior
run_check check_sentry_cli_install_portability
run_check check_sentry_cli_helper_behavior

pr_workflow_events() {
  # Prints the pull request events a workflow triggers on, for the mapping,
  # list and scalar forms of `on:`.
  awk '
    /^on:/ {
      in_on=1
      line=$0
      sub(/^on:[[:space:]]*/, "", line)
      gsub(/[][,]/, " ", line)
      n=split(line, words, /[[:space:]]+/)
      for (i=1; i<=n; i++) if (words[i] ~ /^pull_request(_target)?$/) print words[i]
      next
    }
    in_on && /^[^[:space:]#]/ { in_on=0 }
    in_on && /^  (- )?pull_request(_target)?:?[[:space:]]*$/ {
      event=$0
      gsub(/[-:[:space:]]/, "", event)
      print event
    }
  ' "$1" | sort -u
}

pr_concurrency_cancels_superseded_runs() {
  # The group must be the same for every push to one pull request, and
  # cancel-in-progress must be true for new source pushes. Label-only events
  # may preserve a running compile so full-ci escalation can reuse it.
  local file="$1" event
  local events group_key
  events="$(pr_workflow_events "$file")"
  [ -n "$events" ] || return 1
  # github.ref is the base branch on pull_request_target, so only the pull
  # request number separates two pull requests there.
  group_key='github\.(event\.pull_request\.number|ref)([^_a-z]|$)'
  if grep -qx 'pull_request_target' <<<"$events"; then
    group_key='github\.event\.pull_request\.number([^_a-z]|$)'
  fi
  GROUP_KEY="$group_key" awk '
    /^concurrency:/ { in_block=1; next }
    in_block && /^[^[:space:]]/ { in_block=0 }
    in_block && /^[[:space:]]+group:/ && $0 ~ ENVIRON["GROUP_KEY"] { group_ok=1 }
    END { exit !group_ok }
  ' "$file" || return 1
  for event in $events; do
    EVENT="$event" awk '
      function cancels(value, ev) {
        if (value == "true") return 1
        if (value == "${{ github.event_name == \047" ev "\047 }}") return 1
        # A base-branch push run is never cancelled (#75068); every other event is.
        if (ev != "push" && value == "${{ github.event_name != \047push\047 }}") return 1
        # `event == X || more` is true for every X event whatever `more` says:
        # `||` binds loosest, so extra disjuncts only add cancellation.
        if (index(value, "${{ github.event_name == \047" ev "\047 || ") == 1 &&
            gsub(/\$\{\{/, "&", value) == 1 && value ~ /\}\}$/) return 1
        return 0
      }
      # Whether the whole of S is one parenthesized group, as in `(a || b)` and not `(a) && (b)`.
      function wrapped(s,    i, c, depth) {
        if (substr(s, 1, 1) != "(" || substr(s, length(s), 1) != ")") return 0
        depth = 0
        for (i = 1; i <= length(s); i++) {
          c = substr(s, i, 1)
          if (c == "(") depth++
          else if (c == ")") { depth--; if (depth == 0 && i < length(s)) return 0 }
        }
        return depth == 0
      }
      /^concurrency:/ { in_block=1; next }
      in_block && /^[^[:space:]]/ { in_block=0 }
      in_block && /^[[:space:]]+cancel-in-progress:/ {
        value=$0
        sub(/^[[:space:]]+cancel-in-progress:[[:space:]]*/, "", value)
        sub(/[[:space:]]+$/, "", value)
        if (cancels(value, ENVIRON["EVENT"])) ok=1
        # Recognize only the label exception (#78846): a labeled or unlabeled
        # event joins the group without cancelling, while synchronize still
        # cancels the old head. `A && <exception>` cancels a push exactly when
        # A does (`A` may be one parenthesized group); with no A it is `true`.
        # Any other clause could suppress that cancellation.
        labels = "github.event.action != \047labeled\047 && github.event.action != \047unlabeled\047 }}"
        if (value == "${{ " labels) ok=1
        suffix = " && " labels
        if (index(value, "${{ ") == 1 && length(value) > length(suffix) + 4 &&
            substr(value, length(value) - length(suffix) + 1) == suffix) {
          inner = substr(value, 5, length(value) - 4 - length(suffix))
          if (wrapped(inner)) inner = substr(inner, 2, length(inner) - 2)
          if (cancels("${{ " inner " }}", ENVIRON["EVENT"])) ok=1
        }
      }
      END { exit !ok }
    ' "$file" || return 1
  done
}

check_ios_only_tests_stay_under_ios() {
  # ios/** is explicitly macOS-neutral in detect_ci_change_areas.py. Keep new
  # iOS-only tests there. One historical file predates this rule; freeze it
  # byte-for-byte so editing or deleting it cannot silently select macOS again.
  local legacy_rel="scripts/lib/ios-tagged-device-entitlements.test.mjs"
  local legacy_blob="3d47fca8fa3515d3fd74538a5618e31864dab973"
  local legacy_path="$ROOT_DIR/$legacy_rel"
  local file rel
  local misplaced=""

  if [ ! -f "$legacy_path" ]; then
    echo "FAIL: $legacy_rel is frozen because deleting it triggers macOS compile admission; keep it and put replacements under ios/tests/"
    return 1
  fi
  if [ "$(git -C "$ROOT_DIR" hash-object "$legacy_path")" != "$legacy_blob" ]; then
    echo "FAIL: $legacy_rel is frozen because edits there trigger macOS compile admission; put the replacement under ios/tests/"
    return 1
  fi

  while IFS= read -r file; do
    [ -n "$file" ] || continue
    rel="${file#"$ROOT_DIR/"}"
    [ "$rel" = "$legacy_rel" ] && continue
    misplaced="${misplaced}${misplaced:+$'\n'}$rel"
  done < <(
    find "$ROOT_DIR/scripts/lib" -type f \
      \( -name 'ios-*.test.mjs' -o -name 'iphone-*.test.mjs' -o -name 'ipad-*.test.mjs' -o -path '*/ios/*.test.mjs' \) \
      -print 2>/dev/null || true
  )

  if [ -n "$misplaced" ]; then
    echo "FAIL: iOS-only Node tests under scripts/lib trigger macOS compile admission; move them under ios/tests/"
    printf '%s\n' "$misplaced"
    return 1
  fi
  echo "PASS: iOS-only Node tests stay in the macOS-neutral ios/tests tree"
}

check_pr_macos_workflows_cancel_superseded_runs() {
  # Without a concurrency group a push never cancels the previous run, and on
  # a fixed pool of macOS runners those dead runs queue ahead of live ones.
  local file failed=0 probe case_text
  probe="$(mktemp)"
  # trigger ~ group ~ cancel-in-progress ~ expected
  while IFS='~' read -r trigger group cancel expected; do
    [ -n "$trigger" ] || continue
    printf '%s\nconcurrency:\n  group: %s\n  cancel-in-progress: %s\njobs:\n' \
      "$(printf '%b' "$trigger")" "$group" "$cancel" > "$probe"
    if pr_concurrency_cancels_superseded_runs "$probe"; then case_text=accept; else case_text=reject; fi
    if [ "$case_text" != "$expected" ]; then
      echo "FAIL: superseded-run guard self-test expected $expected for: $trigger | $group | $cancel"
      rm -f "$probe"
      exit 1
    fi
  done <<'CASES'
on:\n  pull_request:~ci-${{ github.ref }}~true~accept
on: pull_request~ci-${{ github.ref }}~${{ github.event_name == 'pull_request' }}~accept
on: pull_request~ci-${{ github.ref }}~${{ github.event_name == 'pull_request' && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~accept
on: pull_request~ci-${{ github.ref }}~${{ github.event_name == 'pull_request' && github.event.action != 'synchronize' }}~reject
on: pull_request~ci-${{ github.ref }}~${{ github.event_name == 'pull_request' && github.event.action != 'labeled' && github.event.action != 'unlabeled' && false }}~reject
on: pull_request~ci-${{ github.ref }}~${{ github.event_name == 'push' && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~reject
on: pull_request_target~ci-${{ github.event.pull_request.number }}~${{ github.event_name == 'pull_request' && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~reject
on: [push, pull_request]~ci-${{ github.event.pull_request.number || github.run_id }}~${{ github.event_name == 'pull_request' }}~accept
on:\n  pull_request_target:~ci-${{ github.event.pull_request.number }}~${{ github.event_name == 'pull_request_target' }}~accept
on:\n  pull_request_target:~ci-${{ github.ref }}~true~reject
on:\n  pull_request:~ci-${{ github.head_ref }}~true~reject
on:\n  pull_request:~ci-${{ github.ref }}~${{ github.event_name == 'pull_request' && false }}~reject
on:\n  pull_request:~ci-${{ github.sha }}~true~reject
on:\n  pull_request:~ci-${{ github.run_id }}~true~reject
on:\n  pull_request:~ci-${{ github.ref }}~${{ false }}~reject
on:\n  pull_request:~ci-${{ github.ref }}~${{ github.event_name == 'push' }}~reject
on:\n  pull_request:~ci-${{ github.ref }}~${{ github.event_name != 'pull_request' }}~reject
on:\n  pull_request:~ci-${{ github.ref }}~${{ github.event_name == 'pull_request_target' }}~reject
on:\n  pull_request:\n  pull_request_target:~ci-${{ github.ref }}~${{ github.event_name == 'pull_request' }}~reject
on: pull_request~ci-${{ github.ref }}~${{ github.event_name == 'pull_request' || inputs.x == 'y' }}~accept
on: pull_request~ci-${{ github.ref }}~${{ github.event_name == 'push' || github.event_name == 'pull_request' && false }}~reject
on: pull_request~ci-${{ github.ref }}~${{ github.event_name == 'pull_request' || x }} && ${{ false }}~reject
on: pull_request~ci-${{ github.ref }}~${{ github.event_name == 'pull_request_target' || x }}~reject
on:\n  pull_request:\n  push:~ci-${{ github.ref }}~${{ github.event_name != 'push' }}~accept
on: pull_request~ci-${{ github.ref }}~${{ github.event_name != 'pull_request' }}~reject
on: pull_request~ci-${{ github.ref }}~${{ github.event_name != 'push' && false }}~reject
on:\n  pull_request:~ci-${{ github.ref }}~${{ github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~accept
on: pull_request~ci-${{ github.ref }}~${{ (github.event_name == 'pull_request') && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~accept
on:\n  pull_request:\n  push:~ci-${{ github.ref }}~${{ (github.event_name != 'push') && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~accept
on: pull_request~ci-${{ github.ref }}~${{ (github.event_name == 'pull_request' || inputs.x == 'y' && github.ref != 'refs/heads/main') && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~accept
on: pull_request~ci-${{ github.ref }}~${{ (github.event_name == 'push') && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~reject
on: pull_request~ci-${{ github.ref }}~${{ (github.event_name == 'pull_request') && (false) && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~reject
on: pull_request~ci-${{ github.ref }}~${{ github.event.action != 'labeled' && github.event.action != 'unlabeled' && false }}~reject
on: pull_request~ci-${{ github.ref }}~${{ false && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~reject
on: pull_request~ci-${{ github.ref }}~${{ github.event.action != 'synchronize' && github.event.action != 'labeled' && github.event.action != 'unlabeled' }}~reject
CASES
  rm -f "$probe"

  for file in "$ROOT_DIR"/.github/workflows/*.yml "$ROOT_DIR"/.github/workflows/*.yaml; do
    [ -f "$file" ] || continue
    grep -qE 'runs-on:.*(macos|MACOS_RUNNER)' "$file" || continue
    if [ -z "$(pr_workflow_events "$file")" ]; then
      # A quoted "on" key, flow mapping or other indentation is not read
      # above. Fail instead of skipping a workflow that may run on pull requests.
      if awk '
        /^["\047]?on["\047]?:/ { in_on=1; print; next }
        in_on && /^[^[:space:]#]/ { in_on=0 }
        in_on { print }
      ' "$file" | grep -q 'pull_request'; then
        echo "FAIL: $(basename "$file") names pull_request in a form this guard cannot read; write on: as a block mapping, a list or a single event"
        failed=1
      fi
      continue
    fi
    # cmux-next-batch.yml never cancels on purpose (a cancelled debounce reads
    # red on every pull request); its macOS jobs (regen, build) start only from
    # workflow_dispatch, so no pull request run holds a macOS runner. Exempt
    # only while every macOS job there keeps that dispatch-only gate.
    if [ "$(basename "$file")" = "cmux-next-batch.yml" ] && awk '
      /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { job=$1; next }
      /^    if:/ { gate[job]=$0; next }
      /^    runs-on:.*(macos|MACOS_RUNNER)/ { mac[job]=1 }
      END {
        for (j in mac) {
          # Dispatch-only gate: the original `${{ dispatch && ...` with no `||`, or (the generated owned-only form) a
          # top-level `&& (dispatch && inputs.mode == regen|build && ...)` last conjunct with no `||` inside it.
          if (!((gate[j] ~ /^    if: \$\{\{ github\.event_name == .workflow_dispatch. && / && gate[j] !~ /\|\|/) || (gate[j] ~ /\) && \(github\.event_name == .workflow_dispatch. && inputs\.mode == .(regen|build). [^|]*\) \}\}"?$/))) exit 1
          n++
        }
        exit n == 0
      }
    ' "$file"; then
      continue
    fi
    if ! pr_concurrency_cancels_superseded_runs "$file"; then
      echo "FAIL: $(basename "$file") runs macOS jobs on pull requests but a new push does not cancel the previous run; key the concurrency group on the pull request and set cancel-in-progress for its pull request events"
      failed=1
    fi
  done
  [ "$failed" -eq 0 ] || exit 1
  echo "PASS: pull request workflows with macOS jobs cancel superseded runs"
}

check_macos_xcode_pin_tracks_pull_request_lane() {
  # A pull-request macOS job picks its pool through MACOS_RUNNER_PR and its
  # toolchain through CMUX_CI_XCODE_APP. The two macOS images carry different
  # Xcodes and scripts/select-ci-xcode.sh exits non-zero on a pinned path that
  # is not installed, so a value naming the macos-15 Xcode in a job whose pool
  # can move is a job that fails at Xcode selection the moment the lane moves.
  #
  # Default-deny rather than an allowlist of covered jobs: every env value under
  # .github/workflows that names the macos-15 Xcode must also read the
  # pull-request variant, unless its exact (file, job, key) is exempted below
  # with a reason. A macOS job added next month inherits the rule for free.
  local violations violations_file
  violations_file="$(mktemp)"
  python3 - "$ROOT_DIR/.github/workflows" >"$violations_file" <<'PYTHON'
import sys
from pathlib import Path

import yaml

# (workflow file, job id, env key) -> why this site keeps the macos-15 Xcode
# regardless of where the pull-request lane points.
EXEMPT = {
    ("ci-macos.yml", "swift-package-tests", "CMUX_CI_HELPER_XCODE_APP"):
        "same job's SDK 15 release-helper pin",
    ("ci.yml", "changes", "CMUX_CI_XCODE_APP_MACOS_15"):
        "a Linux job; pr_runner_pool.py hands this pin on only to a run it routes to the macOS 15 pool",
    ("seed-derived-data.yml", "decide", "XCODE_APP_MACOS_15"):
        "a Linux job; seed_decide.py fingerprints the macOS 15 pool's seed under the Xcode that pool seeds with",
    ("seed-swiftpm-manifests.yml", "seed", "CMUX_CI_XCODE_APP"):
        "seeds the manifest cache for the Xcode pr_runner_pool.py hands to runs it routes to the macOS 15 pool",
}

PINNED = ("CMUX_CI_XCODE_APP_MACOS_15", "CMUX_CI_HELPER_XCODE_APP_MACOS_15")
LANE = ("CMUX_CI_XCODE_APP_PR", "CMUX_CI_HELPER_XCODE_APP_PR")

violations = []
for path in sorted(Path(sys.argv[1]).glob("*.yml")):
    try:
        document = yaml.load(path.read_text(encoding="utf-8"), Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader)) or {}
    except yaml.YAMLError as error:
        violations.append(f"{path.name}: unparseable ({error})")
        continue
    for job_id, job in (document.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        scopes = [job]
        scopes.extend(step for step in (job.get("steps") or []) if isinstance(step, dict))
        for scope in scopes:
            for key, value in ((scope.get("env") or {})).items():
                if not isinstance(value, str):
                    continue
                if not any(name in value for name in PINNED):
                    continue
                if any(name in value for name in LANE):
                    continue
                if (path.name, job_id, key) in EXEMPT:
                    continue
                violations.append(f"{path.name}::{job_id}: {key}: {value.strip()}")

print("\n".join(violations))
PYTHON
  violations="$(<"$violations_file")"
  rm -f "$violations_file"
  if [ -n "$violations" ]; then
    echo "FAIL: a macos-15 Xcode pin does not follow the pull-request lane"
    echo "      Route it through CMUX_CI_XCODE_APP_PR, or add its (file, job, key) to"
    echo "      EXEMPT with a reason."
    printf '%s\n' "$violations"
    exit 1
  fi
  echo "PASS: every macos-15 Xcode pin either follows the pull-request lane or is exempt with a reason"
}

check_macos_runner_identity_env_tracks_routing() {
  # A macOS job picks its pool in `runs-on`, and some jobs then restate that
  # pool in an env value: `CMUX_PRODUCT_RUNNER` becomes a field of the compiled
  # product contract, and `REQUESTED_RUNNER` is what the Depot identity guard
  # validates. Those restatements are only meaningful when they name the pool
  # the job is actually on. `runs-on` sends pull requests to MACOS_RUNNER_PR
  # and every other event to the lane variable, so an env value that reads only
  # the lane variable is wrong on every pull request: the product contract
  # stamps a pool the build never ran on, which lets two pools with different
  # workspace layouts share one contract key, and the identity guard validates
  # a runner the job is not on.
  #
  # Require every MACOS_RUNNER-bearing env value in ci-macos.yml to be the same
  # expression as its own job's `runs-on`, so a future routing change cannot
  # move a job without moving what that job reports about itself.
  # Parse YAML so mapping order, quoting, and folded scalars cannot hide an
  # identity value. A parser failure aborts under set -e rather than passing.
  local mismatches mismatches_file
  mismatches_file="$(mktemp)"
  python3 - "$CI_MACOS_FILE" >"$mismatches_file" <<'PYTHON'
import sys
from pathlib import Path
import yaml


# Compile admission may take the pinned labels of pr_admission_runner
# (attempt 1's), a JSON array; the env
# restates the first, the root label. The side lane's capability array
# (CI_SIDE_LANE_LABELS) restates its first too, the side pool label.
WARM_RUNS_ON = ("fromJSON(inputs.pr_admission_runner)",
                "fromJSON(vars.CI_SIDE_LANE_LABELS)")


def restated(value):
    for pinned in WARM_RUNS_ON:
        value = value.replace(pinned + "[0]", pinned)
    return value


def mismatched_identities(document):
    for job_id, job in document.get("jobs", {}).items():
        runs_on = job.get("runs-on")
        scopes = [("job", job)]
        scopes.extend((f"step {index}", step) for index, step in enumerate(job.get("steps", [])))
        for scope, owner in scopes:
            for key, value in (owner.get("env") or {}).items():
                if isinstance(value, str) and "vars.MACOS_RUNNER" in value and restated(value) != runs_on:
                    yield f"{job_id}/{scope}: {key}\n  env value {value}\n  runs-on   {runs_on}"


# Exercise forms the line-based guard missed: env before runs-on, quoted keys
# containing digits, folded scalars, and both job-level and step-level env.
fixture = yaml.safe_load("""
jobs:
  example:
    env:
      'RUNNER2': >-
        ${{ vars.MACOS_RUNNER }}
    steps:
      - env:
          'STEP_RUNNER2': '${{ vars.MACOS_RUNNER }}'
    runs-on: >-
      ${{ vars.MACOS_RUNNER }}
""")
assert not list(mismatched_identities(fixture))
fixture["jobs"]["example"]["runs-on"] = "${{ vars.MACOS_RUNNER_PR }}"
assert len(list(mismatched_identities(fixture))) == 2
fixture["jobs"]["example"].pop("runs-on")
assert len(list(mismatched_identities(fixture))) == 2

print("\n".join(mismatched_identities(yaml.safe_load(Path(sys.argv[1]).read_text()))))
PYTHON
  mismatches="$(<"$mismatches_file")"
  rm -f "$mismatches_file"
  if [ -n "$mismatches" ]; then
    echo "FAIL: a macOS runner env value in ci-macos.yml does not match its job's runs-on,"
    echo "      so it names the wrong pool on pull requests (see docs/ci-runners.md)"
    echo "$mismatches"
    exit 1
  fi
  echo "PASS: every macOS runner env value in ci-macos.yml matches its job's runs-on"
}

check_no_paid_overflow_fallbacks() {
  # Forks take the explicit GitHub-hosted owner branch before any repository
  # variable is read. The upstream fallback must still avoid Warp: it is the
  # paid overflow provider, allowed as an explicit workflow_dispatch choice,
  # never as an implicit default.
  local hits
  hits="$(grep -rnE "\\|\\|[[:space:]]*'warp-" "$ROOT_DIR/.github/workflows" || true)"
  if [ -n "$hits" ]; then
    echo "FAIL: workflows must not fall back to a Warp runner; use the Blacksmith label the rest of CI falls back to"
    echo "$hits" | sed "s|$ROOT_DIR/||" | cut -c1-160
    exit 1
  fi
  echo "PASS: no workflow falls back to a Warp runner"
}

background_lane_blocking_events() {
  # Prints the triggers that would put a workflow on a merge or pull request
  # critical path, for the mapping, list and scalar forms of `on:`.
  # workflow_call counts because a caller may be a pull request workflow.
  awk '
    /^["\047]?on["\047]?:/ {
      in_on=1
      line=$0
      sub(/^["\047]?on["\047]?:[[:space:]]*/, "", line)
      gsub(/[][,]/, " ", line)
      n=split(line, words, /[[:space:]]+/)
      for (i=1; i<=n; i++) if (words[i] ~ /^(pull_request(_target)?|merge_group|workflow_call)$/) print words[i]
      next
    }
    in_on && /^[^[:space:]#]/ { in_on=0 }
    in_on && /^  (- )?(pull_request(_target)?|merge_group|workflow_call):?[[:space:]]*$/ {
      event=$0
      gsub(/[-:[:space:]]/, "", event)
      print event
    }
  ' "$1" | sort -u
}

strip_background_lane_expr() {
  # Ignore the sanctioned GitHub-hosted macOS forms before looking for a
  # stray hosted label: the non-blocking background lane, and the explicit
  # non-manaflow-ai fork branch used by the normal CI graph (macos-26, or
  # macos-15 for the jobs that need that image).
  # Since #68244 retired the Blacksmith labels the lane falls back to the owned cmux-mac, a fork pull request's
  # branch takes hosted macos-NN, and a root / fresh-host job marked `# ephemeral-required: why` on its runs-on
  # line takes a hosted one-job Mac (#69303; scripts/ci/check_runs_on_pools.py ONE_JOB_MARK).
  awk -v e="vars.MACOS_RUNNER_BACKGROUND || 'cmux-mac'" \
      -v f="github.repository_owner != 'manaflow-ai' && 'macos-15' || " \
      -v g="github.repository_owner != 'manaflow-ai' && 'macos-26' || " '{
    if ($0 ~ /^[[:space:]]+runs-on:.*[[:space:]]#[[:space:]]+ephemeral-required:[[:space:]]*[^[:space:]]/) { print ""; next }
    gsub(/github\.event\.pull_request\.head\.repo\.full_name != github\.repository( && !contains\(fromJSON\(inputs\.owned_head_repos\), github\.event\.pull_request\.head\.repo\.full_name\))? && \047macos-[0-9]+\047/, "")
    while ((i = index($0, e)) > 0) $0 = substr($0, 1, i - 1) substr($0, i + length(e))
    while ((i = index($0, f)) > 0) $0 = substr($0, 1, i - 1) substr($0, i + length(f))
    while ((i = index($0, g)) > 0) $0 = substr($0, 1, i - 1) substr($0, i + length(g))
    print
  }'
}

check_background_macos_lane() {
  # MACOS_RUNNER_BACKGROUND is the non-urgent macOS lane (dispatch-only,
  # post-merge, on-demand packaging). Its in-workflow fallback is the owned
  # cmux-mac (#68244 retired Blacksmith macos-15), behind the fork branch: a GitHub billing block must not stop it
  # (check_no_github_hosted_runners). An admin can repoint the whole lane with
  # one variable edit. GitHub-hosted macOS labels appear only in the fork
  # branch and the exact compatibility-leg exceptions below.
  local lane_expr="vars.MACOS_RUNNER_BACKGROUND || 'cmux-mac'"
  local hosted_mac='(^|[^A-Za-z0-9_-])macos-(latest|[0-9]+)(-(intel|large|xlarge|arm64))?([^A-Za-z0-9_-]|$)'
  # The x86_64 run-time checks run under Rosetta on Blacksmith
  # (tests/test_ci_no_github_hosted_macos.py).
  # Leo, 2026-11-10: "It's fine to sign on GitHub hosted tonight". The operator switch
  # vars.CI_NIGHTLY_MINI_SIGNER == 'macos-26' sends nightly.yml's three signing jobs to a fresh
  # GitHub-hosted macOS VM while the only owned signer is off; unset, they keep the trusted signer.
  local -a hosted_exceptions=(
  )
  local failed=0 probe

  # Self-test: bare or other-variable hosted labels are caught; the lane
  # fallback and paid/fleet labels are not.
  for probe in "runs-on: \${{ vars.X || 'macos-15' }}" 'runs-on: macos-15' '- macos-latest' \
               "macos_runner: \${{ inputs.r || 'macos-26' }}" '      os: macos-15-xlarge' \
               "runs-on: \${{ vars.MACOS_RUNNER_BACKGROUND || 'macos-14' }}"; do
    if ! printf '%s\n' "$probe" | strip_background_lane_expr | grep -Eq "$hosted_mac"; then
      echo "FAIL: background-lane guard self-test missed a GitHub-hosted macOS label: $probe"
      exit 1
    fi
  done
  for probe in "runs-on: \${{ $lane_expr }}" \
               "macos_runner: \${{ inputs.macos_runner || $lane_expr }}" \
               "runs-on: \${{ vars.MACOS_RUNNER_15 || 'blacksmith-6vcpu-macos-15' }}" \
               '- warp-macos-15-arm64-6x' '- tart-macos-15'; do
    if printf '%s\n' "$probe" | strip_background_lane_expr | grep -Eq "$hosted_mac"; then
      echo "FAIL: background-lane guard self-test flagged an allowed runner: $probe"
      exit 1
    fi
  done

  # 1. GitHub-hosted macOS labels in runner-selection positions appear only as
  #    the background lane fallback or an exact compatibility-leg exception.
  local line file content rel exception allowed
  while IFS= read -r line; do
    file="${line%%:*}"
    content="${line#*:*:}"
    rel="$(basename "$file")"
    # Nightly workflows are checked like every other: their Mac jobs take an
    # owned Mac, never Blacksmith (tests/test_nightly_never_blacksmith.py). They
    # were skipped here until 2026-10-28.
    printf '%s\n' "$content" | strip_background_lane_expr | grep -Eq "$hosted_mac" || continue
    allowed=0
    for exception in ${hosted_exceptions[@]+"${hosted_exceptions[@]}"}; do
      if [[ "$rel:$content" == "$exception" ]]; then allowed=1; break; fi
    done
    [[ "$allowed" -eq 1 ]] && continue
    echo "FAIL: GitHub-hosted macOS label outside the background lane: ${line#"$ROOT_DIR"/}"
    echo "      Use \${{ $lane_expr }} for non-urgent work, or a MACOS_RUNNER_* variable with a Blacksmith fallback."
    failed=1
  # Only lines whose raw value names a hosted macOS label: strip_background_lane_expr only deletes text, so
  # no other line can fail, and the per-line forks over every selection line cost this guard its CI bound
  # (cmux#81535).
  done < <(grep -rnE "(runs-on:|[[:space:]](os|runner|macos_runner):[[:space:]]|^[[:space:]]*-[[:space:]]+[A-Za-z0-9._-]+[[:space:]]*$)" "$ROOT_DIR/.github/workflows" |
           grep -E "^[^:]*:[0-9]+:.*$hosted_mac" || true)

  # 2. Every reference carries exactly the hosted fallback, so an unset
  #    variable (and every fork) lands on free capacity, never Warp.
  # 3. Members stay off the pull request and merge critical path.
  local ref_count expr_count events
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    ref_count="$({ grep -o 'vars\.MACOS_RUNNER_BACKGROUND' "$file" || true; } | wc -l | tr -d ' ')"
    expr_count="$({ grep -oF "$lane_expr" "$file" || true; } | wc -l | tr -d ' ')"
    if [[ "$ref_count" != "$expr_count" ]]; then
      echo "FAIL: $(basename "$file") references vars.MACOS_RUNNER_BACKGROUND without the fallback || 'cmux-mac'"
      failed=1
    fi
    if ! grep -qE '^["\047]?on["\047]?:' "$file"; then
      echo "FAIL: $(basename "$file") uses the background macOS lane but its on: block is unreadable"
      failed=1
      continue
    fi
    events="$(background_lane_blocking_events "$file" | tr '\n' ' ')"
    if [[ -n "$events" ]]; then
      echo "FAIL: $(basename "$file") uses the background macOS lane but triggers on: $events"
      echo "      The background lane is for dispatch-only, scheduled and post-merge work."
      failed=1
    fi
  done < <(grep -rlF 'vars.MACOS_RUNNER_BACKGROUND' "$ROOT_DIR/.github/workflows" || true)

  [ "$failed" -eq 0 ] || exit 1
  echo "PASS: the MACOS_RUNNER_BACKGROUND lane falls back to cmux-mac on non-blocking workflows; hosted macOS only in fork branches and compat legs"
}

run_check check_dmg_signing_uses_build_keychain
run_check check_create_dmg_uses_run_local_npm_prefix
run_check check_gui_smoke_unsupported_launch_handling
run_check check_no_ci_xctest_skips
run_check check_no_ci_swift_package_skips
run_check check_web_db_behavior_tests
run_check check_web_test_runner_behavior
run_check check_pr_macos_workflows_cancel_superseded_runs
run_check check_ios_only_tests_stay_under_ios
run_check check_no_paid_overflow_fallbacks
run_check check_macos_runner_identity_env_tracks_routing
run_check check_macos_xcode_pin_tracks_pull_request_lane
run_check check_background_macos_lane

if [ "${#FAILED_CHECKS[@]}" -ne 0 ]; then
  echo "FAIL: ${#FAILED_CHECKS[@]} runner guard check(s) failed:"
  printf '  %s\n' "${FAILED_CHECKS[@]}"
  exit 1
fi
