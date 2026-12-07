#!/usr/bin/env bash
# Regression test for the normal nightly macOS track and its fast arm64 dogfood path.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
WORKFLOW_FILE="$ROOT_DIR/.github/workflows/nightly.yml"

if ! awk '
  /^      - name: Build nightly app \(Release\)/ { in_build=1; next }
  in_build && /^      - name:/ { in_build=0 }
  in_build && /run-xcodebuild-with-diagnostics\.sh --/ { saw_wrapper=1 }
  in_build && /xcodebuild -jobs / { saw_jobs_cap=1 }
  END { exit !(saw_wrapper && !saw_jobs_cap) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly Release builds must retain failure diagnostics and must not cap xcodebuild concurrency (a -jobs cap serializes the per-arch whole-module compiles)"
  exit 1
fi

if ! awk '
  /^      - name: Build (universal nightly app|nightly app) \(Release\)/ { in_universal=1; next }
  in_universal && /^      - name:/ { in_universal=0 }
  in_universal && /-destination '\''generic\/platform=macOS'\''/ { saw_universal_destination=1 }
  # Nightly ships arm64 only; Intel and universal ship from the stable release.
  in_universal && (/ARCHS="arm64"/ || /archs="arm64"/) { saw_universal_archs=1 }
  in_universal && /x86_64/ { saw_intel=1 }
  in_universal && (/ONLY_ACTIVE_ARCH=NO/ || /only_active="NO"/) { saw_universal_only_active_arch=1 }
  in_universal && /-quiet/ { saw_quiet=1 }
  in_universal && /COMPILATION_CACHE_ENABLE_CACHING=YES/ { saw_compilation_cache=1 }
  in_universal && /COMPILER_INDEX_STORE_ENABLE=NO/ { saw_index_disabled=1 }
  in_universal && /-showBuildTimingSummary/ { saw_timing_summary=1 }
  END {
    exit !(saw_universal_destination && saw_universal_archs && !saw_intel && saw_universal_only_active_arch && !saw_quiet && saw_compilation_cache && saw_index_disabled && saw_timing_summary)
  }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly workflow must build the arm64-only app with visible timing output, compilation caching, and no index store"
  exit 1
fi

if ! awk '
  /^      - name: Upload unsigned nightly app$/ { in_upload=1; next }
  in_upload && /^      - name:/ { in_upload=0 }
  in_upload && /compression-level: 0/ { found=1 }
  END { exit !found }
' "$WORKFLOW_FILE"; then
  echo "FAIL: the precompressed unsigned app artifact must disable a second compression pass"
  exit 1
fi

if ! awk '
  /^  refresh-compilation-cache:/ { job="refresh"; next }
  /^  build-nightly-app:/ { job="build"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  job && /^      - name: Restore Xcode compilation cache/ { in_cache=1; next }
  in_cache && /^      - name:/ { in_cache=0 }
  in_cache && /path: build-universal\/CompilationCache\.noindex/ { saw_path[job]=1 }
  in_cache && /key: xcode-compilation-release-/ { saw_key[job]=1 }
  in_cache && /steps\.compilation-cache-key\.outputs\.toolchain/ { saw_toolchain[job]=1 }
  in_cache && /\(needs\.decide-main\.outputs\.head_sha \|\| needs\.decide\.outputs\.head_sha\)/ { saw_head_sha[job]=1 }
  in_cache && /restore-keys:/ { saw_restore[job]=1 }
  END {
    exit !(saw_path["refresh"] && saw_key["refresh"] && saw_toolchain["refresh"] && saw_head_sha["refresh"] && saw_restore["refresh"] &&
           saw_path["build"] && saw_key["build"] && saw_toolchain["build"] && saw_head_sha["build"] && saw_restore["build"])
  }
' "$WORKFLOW_FILE"; then
  echo "FAIL: cache warming and nightly app builds must both roll the shared Release compilation cache forward by source revision"
  exit 1
fi

if ! grep -Fq 'cron: "17 */6 * * *"' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly workflow must refresh the shared Release cache four times daily"
  exit 1
fi

if ! grep -Fq 'cron: "2,17,32,47 * * * *"' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly workflow must publish main on the 15-minute tick"
  exit 1
fi

if ! awk '
  /^  push:/ { in_push=1; next }
  in_push && /^  [a-zA-Z0-9_-]+:/ { in_push=0 }
  in_push && /^    branches:/ { saw_branches=1 }
  in_push && /^      - main$/ { saw_main=1 }
  END { exit !(saw_branches && !saw_main) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: a push to main must start no Nightly run; the 15-minute tick publishes main"
  exit 1
fi

if ! grep -Fq 'const headSha = context.sha;' "$WORKFLOW_FILE"; then
  echo "FAIL: each Nightly run must build the exact revision that triggered it"
  exit 1
fi

if ! awk '
  /^  decide:/ { in_decide=1; next }
  in_decide && /^  [a-zA-Z0-9_-]+:/ { in_decide=0 }
  in_decide && /cmux-gcp-secret-jit-x64/ { saw_runner_override=1 }
  END { exit !saw_runner_override }
' "$WORKFLOW_FILE"; then
  echo "FAIL: the short nightly decide gate must use the trusted fast-check fallback"
  exit 1
fi

if ! awk '
  /^      - name: Download signing inputs \(parallel\)/ { in_download=1; next }
  in_download && /^      - name:/ { in_download=0 }
  in_download && /id: signing-inputs-parallel/ { saw_id=1 }
  in_download && /download-run-artifact.py/ { downloads++ }
  in_download && /--name cmux-nightly-unsigned-app --out nightly-inputs\/app/ { saw_app_download=1 }
  in_download && /--connections 16 / { saw_app_connections=1 }
  in_download && /timeout-minutes: (1[0-5]|[1-9])$/ { saw_step_cap=1 }
  in_download && /app_ok=/ { saw_app_output=1 }
  in_download && /daemon_ok=/ { saw_daemon_output=1 }
  in_download && /helper_ok=/ { saw_helper_output=1 }
  END { exit !(saw_id && saw_step_cap && downloads == 3 && saw_app_download && saw_app_connections && saw_app_output && saw_daemon_output && saw_helper_output) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly signers must fetch all inputs concurrently and give the large app artifact 16 ranged connections, with the step time capped"
  exit 1
fi

for fallback in \
  "if: steps.signing-inputs-parallel.outputs.app_ok != 'true'" \
  "if: steps.signing-inputs-parallel.outputs.daemon_ok != 'true'" \
  "if: steps.signing-inputs-parallel.outputs.helper_ok != 'true'"; do
  if ! grep -Fq "$fallback" "$WORKFLOW_FILE"; then
    echo "FAIL: nightly signing input fallback is missing: $fallback"
    exit 1
  fi
done

if grep -Fq 'github.rest.repos.getBranch' "$WORKFLOW_FILE"; then
  echo "FAIL: queued Nightly runs must not replace their triggering revision with a newer main HEAD"
  exit 1
fi

if ! awk -v refresh_runner="runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || contains(fromJSON('[\"blacksmith-6vcpu-macos-26\",\"blacksmith-12vcpu-macos-26\"]'), fromJSON(vars.RUNNER_POOLS || '{}').macos_26) && fromJSON(vars.RUNNER_POOLS || '{}').macos_26 || 'blacksmith-6vcpu-macos-26' }}" '
  /^  refresh-compilation-cache:/ { in_refresh=1; next }
  in_refresh && /^  [a-zA-Z0-9_-]+:/ { in_refresh=0 }
  in_refresh && /timeout-minutes: 90/ { saw_cold_build_timeout=1 }
  in_refresh && /if: (\$\{\{ !cancelled\(\) && .* && \()?github\.event_name == '\''schedule'\'' && github\.event\.schedule == '\''17 \*\/6 \* \* \*'\''/ { saw_schedule_gate=1 }
  # Match the whole expression, not a prefix of it. `.*vars\.NAME` also matches
  # the ungated form, so this guard would keep passing if somebody dropped the
  # paid-overflow gate from the lane it exists to pin.
  in_refresh && index($0, refresh_runner) { saw_release_runner=1 }
  in_refresh && /CMUX_CI_XCODE_APP_MACOS_26/ { saw_release_xcode=1 }
  in_refresh && /select-ci-xcode\.sh/ { saw_xcode_selection=1 }
  in_refresh && /^      - name: Restore Xcode compilation cache/ { saw_lookup=1 }
  in_refresh && /uses: (actions\/cache\/restore@|\.\/\.github\/actions\/cache-restore$)/ { saw_restore_action=1 }
  in_refresh && /id: compilation-cache-restore/ { saw_restore_id=1 }
  in_refresh && /^      - name: Save Xcode compilation cache/ { saw_cache=1 }
  in_refresh && /^      - name: Refresh nightly compilation cache \(arm64\)/ { saw_refresh=1 }
  in_refresh && /if: steps\.compilation-cache-restore\.outputs\.cache-hit != '\''true'\''/ { saw_change_gate=1 }
  in_refresh && /-showBuildTimingSummary/ { saw_timing_summary=1 }
  in_refresh && /-quiet/ { saw_quiet=1 }
  END { exit !(saw_cold_build_timeout && saw_schedule_gate && saw_release_runner && saw_release_xcode && saw_xcode_selection && saw_lookup && saw_restore_action && saw_restore_id && saw_cache && saw_refresh && saw_change_gate && saw_timing_summary && !saw_quiet) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: the six-hour schedule must allow 90 minutes for a cold cache build and use the matching runner, Xcode, and visible timing output"
  exit 1
fi

if ! grep -Fq "(needs.decide-main.outputs.should_build || needs.decide.outputs.should_build) == 'true' && (github.event_name != 'schedule' || github.event.schedule == '2,17,32,47 * * * *' || github.event.schedule == '5 8 * * *')" "$WORKFLOW_FILE"; then
  echo "FAIL: manual runs, the 15-minute tick and the daily 08:05 backstop must sign, notarize, and publish Nightly"
  exit 1
fi

if ! awk '
  /^      - name: Checkout build ref/ { in_checkout=1; next }
  in_checkout && /^      - name:/ { in_checkout=0 }
  in_checkout && /ref: \$\{\{ \(needs\.decide-main\.outputs\.head_sha \|\| needs\.decide\.outputs\.head_sha\) \}\}/ { saw_fixed_sha=1 }
  END { exit !saw_fixed_sha }
' "$WORKFLOW_FILE"; then
  echo "FAIL: Nightly must build the fixed source revision selected by the decide job"
  exit 1
fi

if grep -Eq 'current_head_(prebuild|postbuild)|still_current' "$WORKFLOW_FILE"; then
  echo "FAIL: main advancing after dispatch must not skip a fixed Nightly candidate or report false-green publication"
  exit 1
fi

R2_UPLOAD_LINE="$(grep -nF -- '- name: Upload nightly appcasts to R2' "$WORKFLOW_FILE" | cut -d: -f1 || true)"
MARKER_LINE="$(grep -nF -- '- name: Record verified nightly publication' "$WORKFLOW_FILE" | cut -d: -f1 || true)"
TAG_MOVE_LINE="$(grep -nF -- '- name: Move channel release tag to built commit' "$WORKFLOW_FILE" | cut -d: -f1 || true)"
if [ -z "$R2_UPLOAD_LINE" ] || [ -z "$MARKER_LINE" ] || [ -z "$TAG_MOVE_LINE" ] \
  || [ "$MARKER_LINE" -le "$R2_UPLOAD_LINE" ] || [ "$TAG_MOVE_LINE" -le "$MARKER_LINE" ]; then
  echo "FAIL: the nightly publication marker and tag must move only after GitHub and R2 publication succeed"
  exit 1
fi

if ! awk '
  /^  refresh-compilation-cache:/ { job="refresh"; next }
  /^  build-nightly-app:/ { job="build"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  job && /^      - name: Bound Xcode compilation cache size/ { in_bound=1; next }
  in_bound && /^      - name:/ { in_bound=0 }
  in_bound && /max_cache_kib=\$\(\(5 \* 1024 \* 1024\)\)/ { saw_limit[job]=1 }
  in_bound && /rm -rf "\$cache_path"/ { saw_skip_save[job]=1 }
  END { exit !(saw_limit["refresh"] && saw_skip_save["refresh"] && saw_limit["build"] && saw_skip_save["build"]) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: cache warming and nightly app builds must retain caches through 5 GiB and skip larger saves"
  exit 1
fi

CI_WORKFLOW_FILE="$ROOT_DIR/.github/workflows/ci-macos.yml"
# A cache saved from a pull request is readable only by that pull request, and
# each save pushes the main seeds out of a size-capped store. Pull request
# Release builds read the cache warmed from main and never write one.
if ! awk '
  /^  release-build:/ { in_release=1; next }
  in_release && /^  [a-zA-Z0-9_-]+:/ { in_release=0 }
  in_release && /uses: (actions\/cache|\.\/\.github\/actions\/cache-)/ && !/uses: (actions\/cache\/restore@|\.\/\.github\/actions\/cache-restore$)/ { saw_save=1 }
  in_release && /path: build-universal\/CompilationCache\.noindex/ { saw_path=1 }
  in_release && /key: deriveddata-/ { saw_deriveddata=1 }
  in_release && /key: xcode-compilation-release-/ { saw_key=1 }
  in_release && /restore-keys:/ { saw_restore=1 }
  in_release && /COMPILATION_CACHE_ENABLE_CACHING=YES/ { saw_cache_flag=1 }
  in_release && /COMPILATION_CACHE_LIMIT_SIZE=3221225472/ { saw_runtime_limit=1 }
  END { exit !(saw_path && !saw_deriveddata && saw_key && saw_restore && saw_cache_flag && saw_runtime_limit && !saw_save) }
' "$CI_WORKFLOW_FILE"; then
  echo "FAIL: PR release builds must restore the cache warmed from main read-only and must not cache DerivedData"
  exit 1
fi

if ! awk -v helper_runner="runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || github.repository == 'manaflow-ai/cmux' && vars.CI_PR_POOL_OWNED == '1' && (github.event_name == 'push' || github.event_name == 'schedule' || github.event_name == 'workflow_dispatch') && (github.run_attempt == 1 && github.event_name != 'workflow_dispatch' && github.ref == 'refs/heads/main' && vars.CI_SEED_TRUSTED_POOL || vars.CI_BLACKSMITH_MACOS != 'on' && (github.run_attempt <= 2 || github.triggering_actor != 'github-actions[bot]') && (vars.CI_SIDE_LANE_LABELS != '' && fromJSON(vars.CI_SIDE_LANE_LABELS) || vars.CI_SIDE_LANE_RUNNER)) || needs.pick-nightly-app-runner.outputs.cloud || 'blacksmith-6vcpu-macos-26' }}" \
       -v app_runner="runs-on: \${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || (needs.decide-main.outputs.fast_build || needs.decide.outputs.fast_build) != 'true' && github.run_attempt == 1 && (github.event_name == 'push' || github.event_name == 'schedule') && github.ref == 'refs/heads/main' && vars.CI_PR_POOL_OWNED == '1' && vars.CI_SEED_TRUSTED_POOL != '' && vars.CI_NIGHTLY_TRUSTED_RUNNER != '' && needs.pick-nightly-app-runner.outputs.trusted != 'false' && fromJSON(format('[\"{0}\", \"{1}\"]', vars.CI_SEED_TRUSTED_POOL, vars.CI_NIGHTLY_TRUSTED_RUNNER)) || needs.pick-nightly-app-runner.outputs.cloud || 'blacksmith-6vcpu-macos-26' }}" '
  /^  build-nightly-ghostty-cli-helper:/ { job="helper"; next }
  /^  build-nightly-app:/ { job="app"; next }
  /^  prepare-nightly-variant:/ { job="publish"; next }
  /^  build-sign-notarize-nightly:/ { job="publish"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  # The nightly helper takes an owned Mac, then Blacksmith macOS 26 (macOS 15
  # queues stalled the nightly), never a GitHub-hosted Mac. Match the whole expression.
  job == "helper" && index($0, helper_runner) { saw_helper_runner=1 }
  # Nightly ships arm64 only; the universal helper is a stable-release build.
  job == "helper" && /build-ghostty-cli-helper\.sh --target aarch64-macos/ { saw_build=1 }
  job == "helper" && /build-ghostty-cli-helper\.sh --universal/ { saw_universal_build=1 }
  job == "helper" && /lipo .* -verify_arch arm64$/ { saw_arch_assert=1 }
  job == "helper" && /name: cmux-nightly-ghostty-cli-helper/ { saw_helper_artifact=1 }
  job == "app" && index($0, app_runner) { saw_app_runner=1 }
  job == "app" && /CMUX_CI_XCODE_APP_MACOS_26/ { saw_app_xcode=1 }
  job == "app" && /select-ci-xcode\.sh/ { saw_app_selection=1 }
  job == "app" && /name: cmux-nightly-unsigned-app/ { saw_app_artifact=1 }
  job == "app" && /tar -C "\$products" -czf "\$RUNNER_TEMP\/cmux-nightly-unsigned\.tar\.gz" cmux\.app/ { saw_app_only_archive=1 }
  job == "app" && /^      - name: Upload dSYMs to Sentry/ { saw_app_dsym_upload=1 }
  job == "publish" && /build-nightly-ghostty-cli-helper/ { saw_publish_needs_helper=1 }
  job == "publish" && /build-nightly-app/ { saw_publish_needs_app=1 }
  job == "publish" && /CMUX_CI_XCODE_APP_MACOS_26/ { saw_publish_xcode=1 }
  job == "publish" && /select-ci-xcode\.sh/ { saw_publish_selection=1 }
  job == "publish" && /name: cmux-nightly-unsigned-app/ { saw_app_download=1 }
  job == "publish" && /path: nightly-inputs\/app/ { saw_app_download_path=1 }
  job == "publish" && /tar -C "\$products" -xzf nightly-inputs\/app\/cmux-nightly-unsigned\.tar\.gz/ { saw_app_restore=1 }
  job == "publish" && /^      - name: Upload dSYMs to Sentry/ { saw_publish_dsym_upload=1 }
  END { exit !(saw_helper_runner && saw_build && !saw_universal_build && saw_arch_assert && saw_helper_artifact && saw_app_runner && saw_app_xcode && saw_app_selection && saw_app_artifact && saw_app_only_archive && saw_app_dsym_upload && saw_publish_needs_helper && saw_publish_needs_app && saw_publish_xcode && saw_publish_selection && saw_app_download && saw_app_download_path && saw_app_restore && !saw_publish_dsym_upload) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly must build and hand off the arm64 helper and Xcode 26.5 app before publishing"
  exit 1
fi

if ! awk '
  /^  build-nightly-ghostty-cli-helper:/ { job="helper"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  job == "helper" && /uses: actions\/checkout@/ { checkout=1; next }
  job == "helper" && checkout && /submodules: recursive/ { recursive=1 }
  job == "helper" && /scripts\/ci\/init-submodule\.sh ghostty/ { init_line=NR }
  job == "helper" && /name: Install Zig/ { install_line=NR }
  END { exit !(checkout && !recursive && init_line && install_line && init_line < install_line) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly Ghostty helper checkout must use the retrying initializer before Zig consumes Ghostty"
  exit 1
fi

if ! awk '
  /^      - name: Inject universal Ghostty CLI helper/ { in_inject=1; next }
  in_inject && /^      - name:/ { in_inject=0 }
  in_inject && /install -m 755 nightly-inputs\/ghostty\/ghostty "\$DEST"/ { saw_install=1 }
  END { exit !saw_install }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly workflow must inject the verified universal Ghostty helper into the app"
  exit 1
fi

if ! awk '
  /^  build-nightly-app:/ { job="build"; next }
  /^  prepare-nightly-variant:/ { job="publish"; next }
  /^  build-sign-notarize-nightly:/ { job="publish"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  job == "build" && /^      - name: Derive Sparkle public key from private key/ { derived_in_build=1 }
  job == "publish" && /^      - name: Derive Sparkle public key from private key/ { derived_in_publish=1 }
  job == "publish" && /echo "SPARKLE_PUBLIC_KEY=\$DERIVED_PUBLIC_KEY" >> "\$GITHUB_ENV"/ { exported_in_publish=1 }
  END { exit !(!derived_in_build && derived_in_publish && exported_in_publish) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: the publishing job must derive and export the Sparkle public key it consumes"
  exit 1
fi

if ! awk '
  /^  prepare-nightly-variant:/ { job="publish"; next }
  /^  build-sign-notarize-nightly:/ { job="publish"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  job == "publish" && /variant: \$\{\{ fromJSON\(\(needs\.decide-main\.outputs\.variants \|\| needs\.decide\.outputs\.variants\)\) \}\}/ { saw_matrix=1 }
  job == "publish" && /NIGHTLY_VARIANT: \$\{\{ matrix\.variant \}\}/ { saw_variant_env=1 }
  job == "publish" && /^      - name: Thin bundle to the variant architecture/ { in_thin=1; next }
  in_thin && /^      - name:/ { in_thin=0 }
  in_thin && /if: matrix\.variant != '\''universal'\''/ { saw_thin_gate=1 }
  in_thin && /thin-app-bundle\.sh build-universal\/Build\/Products\/Release\/cmux\.app "\$NIGHTLY_VARIANT"/ { saw_thin=1 }
  job == "publish" && /^      - name: Verify nightly binary architectures/ { in_verify=1; next }
  in_verify && /^      - name:/ { in_verify=0 }
  in_verify && /Contents\/MacOS\/cmux"/ { saw_app=1 }
  in_verify && /Contents\/Resources\/bin\/cmux"/ { saw_cli=1 }
  in_verify && /Contents\/Resources\/bin\/ghostty"/ { saw_helper=1 }
  in_verify && /Contents\/Resources\/bin\/cmux-tui"/ { saw_tui=1 }
  in_verify && /\[\[ "\$archs" == \*arm64\* && "\$archs" == \*x86_64\* \]\]/ { saw_universal_assert=1 }
  in_verify && /\[ "\$archs" = "\$NIGHTLY_VARIANT" \]/ { saw_thin_assert=1 }
  in_verify && /Mach-O universal/ { saw_fat_scan=1 }
  END { exit !(saw_matrix && saw_variant_env && saw_thin_gate && saw_thin && saw_app && saw_cli && saw_helper && saw_tui && saw_universal_assert && saw_thin_assert && saw_fat_scan) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly workflow must thin each variant from the universal build and verify every bundled binary matches the variant architecture"
  exit 1
fi

if ! awk '
  /^      - name: Run CLI version memory guard regression/ { guard_line=NR }
  /^      - name: Thin bundle to the variant architecture/ { thin_line=NR }
  END { exit !(guard_line && thin_line && guard_line < thin_line) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: the CLI memory guard must run on the universal bundle before thinning, so x86_64 variants never need Rosetta on the runner"
  exit 1
fi

if ! grep -Fq "bundleId: 'com.cmuxterm.app.nightly'," "$WORKFLOW_FILE" || ! grep -Fq "bundleId: 'com.cmuxterm.app.rc'," "$WORKFLOW_FILE"; then
  echo "FAIL: nightly workflow must publish the unified nightly bundle ID and the rc channel bundle ID"
  exit 1
fi

# Nightly is arm64 only. The x86_64, universal and legacy feeds and the
# x86_64, universal and plain download aliases are frozen at the last build
# that had them, so neither publish path may write them: an Intel Mac reads only
# appcast-x86_64.xml and must never be offered an arm64 build.
for frozen_file in "$WORKFLOW_FILE" "$ROOT_DIR/.github/workflows/auto-resume-nightly-notarization.yml"; do
  for frozen in 'appcast-x86_64.xml' 'appcast-universal.xml' 'nightly-out/appcast.xml' 'cp appcast.xml' \
      'PREFIX}-x86_64.dmg' 'PREFIX}-universal.dmg' 'PREFIX}.dmg' 'x86_64-${NIGHTLY_BUILD}.dmg' 'universal-${NIGHTLY_BUILD}.dmg'; do
    if grep -v '^ *#' "$frozen_file" | grep -v '^ *- Intel and universal' | grep -Fq -- "$frozen"; then
      echo "FAIL: $(basename "$frozen_file") must not publish or assemble the frozen nightly asset $frozen"
      exit 1
    fi
  done
done

if ! grep -Fq './scripts/sparkle_generate_appcast.sh "$NIGHTLY_DMG_IMMUTABLE" "$CHANNEL_RELEASE_TAG" "$NIGHTLY_APPCAST"' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly workflow must generate one appcast per variant"
  exit 1
fi
# The published nightly's Sparkle deltas come later, from auto-resume-nightly-notarization.yml
# (generate-deltas, republish-deltas), so the first appcasts stay full-only.
if awk '
  /^  build-sign-notarize-nightly:/ { job="sign"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  job == "sign" && /SPARKLE_PREVIOUS_ARCHIVES_DIR|SPARKLE_MAXIMUM_DELTAS/ { initial_delta=1 }
  END { exit !initial_delta }
' "$WORKFLOW_FILE"; then
  echo "FAIL: initial appcasts must be full-only; delta generation runs after publication"
  exit 1
fi

if ! awk '
  /^  build-nightly-app:/ { job="app"; next }
  /^  build-sign-notarize-nightly:/ { job="sign"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  job == "app" && /Clear build outputs a persistent runner kept/ { in_clear=1; next }
  in_clear && /^      - name:/ { in_clear=0 }
  in_clear && /clear-dirs\.sh remote-daemon-assets/ { saw_clear=1 }
  job == "app" && /^      - name: Start Release DerivedData empty/ { in_prepare=1; saw_prepare=1; next }
  in_prepare && /^      - name:/ { in_prepare=0 }
  in_prepare && /clear-dirs\.sh build-universal/ { saw_clear_dd=1 }
  in_prepare && /ln -s/ { saw_link=1 }
  job == "app" && /cmux-nightly-\$\{\{ \(needs\.decide-main\.outputs\.channel \|\| needs\.decide\.outputs\.channel\) \}\}-\$\{toolchain_key\}/ { saw_key=1 }
  job == "app" && /^      - name: Restore Xcode compilation cache/ && !saw_clear_dd { restore_first=1 }
  job == "app" && /^      - name: Build nightly app \(Release\)/ { saw_build=1 }
  job == "app" && !saw_build && /ln -s .*build-universal/ { saw_link=1 }
  job == "app" && !saw_build && /persistent Release DerivedData/ { saw_persistent=1 }
  END { exit !(saw_clear && saw_prepare && saw_clear_dd && !restore_first && !saw_link && !saw_key && !saw_persistent) }
' "$WORKFLOW_FILE"; then
  # An incremental build can keep stale autolink and force-load data in
  # objects it did not recompile after an import set changed. The shipped app
  # must start from empty DerivedData; only the content-keyed compilation
  # cache (restored into it) and the Swift package checkouts may be warm.
  echo "FAIL: the shipped nightly build must start from empty Release DerivedData, never a persistent tree"
  exit 1
fi

if ! awk '
  /NIGHTLY_APPCAST="appcast-\$\{NIGHTLY_VARIANT\}\.xml"/ { saw_thin_feed=1 }
  /NIGHTLY_APPCAST="appcast\.xml"/ { saw_legacy_feed=1 }
  /"\$\{CHANNEL_FEED_BASE\}\/\$\{NIGHTLY_APPCAST\}"/ { saw_feed_injection=1 }
  /feedBase: .https:\/\/files\.cmux\.com\/nightly.,/ { saw_nightly_feed_base=1 }
  /feedBase: .https:\/\/files\.cmux\.com\/rc.,/ { saw_rc_feed_base=1 }
  /NIGHTLY_DMG_IMMUTABLE="\$\{CHANNEL_DMG_PREFIX\}-\$\{NIGHTLY_VARIANT\}-\$\{NIGHTLY_BUILD\}\.dmg"/ { saw_immutable_name=1 }
  END { exit !(saw_thin_feed && saw_legacy_feed && saw_feed_injection && saw_nightly_feed_base && saw_rc_feed_base && saw_immutable_name) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: each variant must bake its own feed URL and immutable DMG name"
  exit 1
fi

if ! grep -Fq "const variants = ['arm64'];" "$WORKFLOW_FILE"; then
  echo "FAIL: nightly must build arm64 only; Intel and universal ship from the stable release"
  exit 1
fi
for frozen_matrix in 'variant: [arm64, x86_64, universal]' 'for variant in arm64 x86_64'; do
  if grep -Fq -- "$frozen_matrix" "$ROOT_DIR/.github/workflows/auto-resume-nightly-notarization.yml"; then
    echo "FAIL: the nightly notarization continuation must wait for and publish arm64 only"
    exit 1
  fi
done

if ! grep -Fq 'description: Build one arm64 dogfood DMG without Intel or Sparkle delta work' "$WORKFLOW_FILE"; then
  echo "FAIL: workflow dispatch must expose the fast arm64 dogfood build"
  exit 1
fi

if ! awk '
  /^      - name: Strip unsigned nightly app before transfer/ { strip_line=NR }
  /^      - name: Verify Cloud tunnel engine before transfer/ { verify_line=NR }
  END { exit !(strip_line && verify_line && strip_line < verify_line) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly must reject a stub Cloud tunnel engine before the slow signing and notarization matrix"
  exit 1
fi

# Nightly runs no bundle code in the signing job. verify-signed-nightly, a job
# without secrets, launches the signed app and drives its CLI, and both
# publication paths wait for it (publish-nightly needs it; the notarization
# continuation requires its success). A launch failure is found after the
# Apple submission, never after publication.
if ! awk '
  /^  verify-signed-nightly:/ { job="verify"; next }
  /^  publish-nightly:/ { job="publish"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  job == "verify" && /^    environment:/ { verify_env=1 }
  job == "verify" && /secrets\./ { verify_secret=1 }
  job == "verify" && /^      - name: Smoke launch signed app$/ { smoke=1 }
  job == "verify" && /^ +\.\/scripts\/smoke-signed-app-cli\.sh/ { cli=1 }
  job == "publish" && /needs: .*verify-signed-nightly/ { gated=1 }
  END { exit !(smoke && cli && gated && !verify_env && !verify_secret) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly must launch the signed app and its CLI in a secret-free verify job that gates publication"
  exit 1
fi

if ! python3 - "$WORKFLOW_FILE" <<'PY'
import re
import sys
from pathlib import Path

workflow = open(sys.argv[1], encoding="utf-8").read()

sign_job = re.search(
    r"^  build-sign-notarize-nightly:\n(.*?)(?=^  [A-Za-z0-9_-]+:)",
    workflow,
    re.MULTILINE | re.DOTALL,
).group(1)
assert "setup-bun@" not in sign_job
assert "actions/setup-node@" in sign_job

def step(name):
    match = re.search(
        rf"^      - name: {re.escape(name)}\n(.*?)(?=^      - name:|^  [A-Za-z0-9_-]+:)",
        workflow,
        re.MULTILINE | re.DOTALL,
    )
    assert match, f"missing workflow step: {name}"
    return match.group(1)

helper = step("Start Computer Use helper notarization")
assert "if: (needs.decide-main.outputs.fast_build || needs.decide.outputs.fast_build) != 'true'" in helper

codesign = step("Codesign apps")
assert 'if [ "$NIGHTLY_FAST_BUILD" = "true" ]' in codesign
assert "sign_mode=all" in codesign
assert "sign_mode=all-except-computer-use" in codesign

# Fast dogfood keeps both smokes; they run in the secret-free verify job.
smoke = step("Smoke launch signed app")
cli_smoke = step("Smoke bundled CLI against the signed app")
assert "if:" not in smoke and "if:" not in cli_smoke

notarize = step("Notarize app ticket through final DMG")
assert "if: (needs.decide-main.outputs.fast_build || needs.decide.outputs.fast_build) != 'true'" in notarize
assert "id: notarize-nightly" in notarize

recovery = step("Upload pending notarization recovery artifact")
prepare_recovery = step("Prepare pending notarization recovery artifact")
assert "steps.notarize-nightly.outputs.submission_pending == 'true'" in prepare_recovery
assert "submission_id" in prepare_recovery and "dmg_sha256" in prepare_recovery
assert "always() && steps.prepare-notarization-recovery.outcome == 'success'" in recovery
assert "cmux-nightly-notarization-recovery-staging/*" in recovery
assert "CHANNEL_APP_PATH" in prepare_recovery
assert "NIGHTLY_DMG_RELEASE" in prepare_recovery
assert ".notarization.state" in prepare_recovery
assert ".notarization.log" in prepare_recovery
assert "computer-use-helper" in prepare_recovery
assert "helper_state_path" in prepare_recovery
assert "recovery-staging" in prepare_recovery
assert "cmux-nightly-notarization-recovery-app.tar.gz" in prepare_recovery
assert "if-no-files-found: error" in recovery
assert "compression-level: 0" in recovery
metadata = step("Upload notarization polling metadata")
assert "steps.prepare-notarization-recovery.outcome == 'success'" in metadata
assert "-notarization-metadata-" in metadata
assert "cmux-nightly-notarization-metadata-staging/*" in metadata
assert "tar.gz" not in metadata and "NIGHTLY_DMG_RELEASE }}\n" not in metadata
assert "retention-days: 14" in metadata

notarize_timeout = re.search(
    r"^      - name: Notarize app ticket through final DMG\n(.*?)(?=^      - name:)",
    workflow,
    re.MULTILINE | re.DOTALL,
)
assert notarize_timeout, "missing notarization step"
assert "timeout-minutes: ${{ (needs.decide-main.outputs.should_publish || needs.decide.outputs.should_publish) == 'true' && 90 || 140 }}" in notarize_timeout.group(1)
assert "timeout-minutes: 50" not in notarize_timeout.group(1)
assert "CMUX_NOTARY_SUBMIT_ONLY: ${{ (needs.decide-main.outputs.should_publish || needs.decide.outputs.should_publish) }}" in notarize_timeout.group(1)
assert "CMUX_DEFER_GATEKEEPER_ASSESSMENT: ${{ (needs.decide-main.outputs.should_publish || needs.decide.outputs.should_publish) }}" in notarize_timeout.group(1)
assert "CMUX_NOTARY_WAIT_TIMEOUT" not in notarize_timeout.group(1)

fast_package = step("Package signed fast dogfood DMG")
assert "if: (needs.decide-main.outputs.fast_build || needs.decide.outputs.fast_build) == 'true'" in fast_package
assert 'CMUX_SKIP_NOTARIZATION: "true"' in fast_package
assert "NIGHTLY_DMG_IMMUTABLE" in fast_package

syspolicy = step("Gate distribution with syspolicy_check")
assert "if: (needs.decide-main.outputs.fast_build || needs.decide.outputs.fast_build) != 'true' && (needs.decide-main.outputs.should_publish || needs.decide.outputs.should_publish) != 'true'" in syspolicy

resume = Path(sys.argv[1]).with_name("resume-nightly-notarization.yml").read_text(encoding="utf-8")
assert "workflow_dispatch:" in resume
assert "gh run download \"$artifact_run_id\"" in resume
assert "ARTIFACT_RUN_ID" in resume
assert "Verify trusted source workflow run" in resume
assert "SOURCE_HEAD_SHA" in resume
assert "resolve-notarization-recovery.py" in resume
assert "--extract-app" in resume
# The manual resume continues a recovered DMG through the stapled-app wrapper,
# which calls scripts/ci/resume-nightly-notarization.sh.
assert "scripts/ci/resume-stapled-app-notarization.sh" in resume
resume_script = (Path(sys.argv[1]).parents[2] / "scripts/ci/resume-nightly-notarization.sh").read_text(encoding="utf-8")
assert "verify_computer_use_helper" in resume_script
assert "standalone_helper" in resume_script
assert "notarytool submit" not in resume_script
assert "LOG_STATUS" in resume_script and "LOG_EXIT" in resume_script
assert "run_with_timeout.py" in resume_script
assert "CMUX_NOTARY_LOG_TIMEOUT_SECONDS" in resume_script
assert "SYSPOLICY_TOOL" in resume_script
assert "refusing to staple or publish" in resume_script
resolver = (Path(sys.argv[1]).parents[2] / "scripts/ci/resolve-notarization-recovery.py").read_text(encoding="utf-8")
assert "SHA-256 mismatch" in resolver and "submission_id" in resolver
assert "immutable_path" in resolver and "release_tag" in resolver and "variant" in resolver
auto = Path(sys.argv[1]).with_name("auto-resume-nightly-notarization.yml").read_text(encoding="utf-8")
assert "resume-helper-notarization.sh" in auto
assert "Install recovered DMG packaging tools" in auto
assert "Import signing certificate for recovered DMG" in auto
assert "Prepare outer DMG recovery after bounded wait" in auto
assert "runner.temp" not in auto.split("  wait-and-staple:", 1)[1].split("  poll-outer:", 1)[0]
assert 'outer_state="$RUNNER_TEMP/cmux-outer-dmg-notarization.state"' in auto
assert "poll-outer:" in auto and "staple-outer:" in auto
assert "outer-notarization-metadata-" in auto
assert "fromJSON(needs.poll-outer.outputs.outer_variants)" in auto
generate_deltas = re.search(
    r"^  generate-deltas:\n(.*?)(?=^  republish-deltas:)",
    auto,
    re.MULTILINE | re.DOTALL,
)
assert generate_deltas, "missing continuation delta job"
for key in (
    "NIGHTLY_SPARKLE_KEY: ${{ vars.NIGHTLY_SPARKLE_KEY }}",
    "SHARED_SPARKLE_PRIVATE_KEY: ${{ secrets.SPARKLE_PRIVATE_KEY }}",
    "NIGHTLY_SPARKLE_PRIVATE_KEY: ${{ secrets.NIGHTLY_SPARKLE_PRIVATE_KEY }}",
):
    assert key in generate_deltas.group(1), f"continuation delta job must provide {key}"
assert "workflow_run:" in auto
assert "workflow_dispatch:" in auto
assert "source_run_id:" in auto and "source_run_attempt:" in auto
assert "poll:" in auto
assert "poll-notary-submission.py" in auto
assert "runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-gcp-secret-jit-x64' }}" in auto
assert "sleep 300" in auto
assert "exact recovery artifacts for manual continuation" in auto
assert "needs.poll.outputs.all_accepted == 'true'" in auto
assert "CMUX_OUTER_NOTARY_WAIT_TIMEOUT=25m" in auto
assert "CMUX_STAPLED_APP_NOTARY_WAIT_TIMEOUT=40m" in auto
# A recovered DMG gets the DMG around its stapled app as an outer submission.
assert "./scripts/ci/resume-stapled-app-notarization.sh" in auto
assert "steps.prepare-outer.outputs.prepared == 'true'" in auto
assert "scripts/ci/stage-outer-notarization-recovery.py" in auto and "--require-stapled-app" in auto
assert "stapled-app-notarization-recovery-" in auto
# A pending stapled-app DMG is polled until Accepted or its 6 h fallback.
assert "./scripts/ci/poll-outer-notarizations.sh" in auto
assert "poll-stapled:" in auto and "staple-stapled:" in auto
assert "fromJSON(needs.poll-stapled.outputs.outer_variants)" in auto
assert "needs.staple-stapled.result == 'success'" in auto
assert "--stapled-app-fallback" in auto and "--stapled-app-fallback" in resume
poller = (Path(sys.argv[1]).parents[2] / "scripts/ci/poll-outer-notarizations.sh").read_text(encoding="utf-8")
assert "stapled_submitted_at" in poller and "CMUX_STAPLED_APP_FALLBACK_SECONDS:-21600" in poller
smoke = (Path(sys.argv[1]).parents[2] / "scripts/ci/smoke-dmg.sh").read_text(encoding="utf-8")
assert '"$XCRUN_TOOL" stapler validate "$APP"' in smoke and "--stapled-app-fallback)" in smoke
# The fallback record the wrapper writes is the one the verify jobs read.
assert '"$DMG_IMMUTABLE.stapled-app-fallback"' in (Path(sys.argv[1]).parents[2] / "scripts/ci/resume-stapled-app-notarization.sh").read_text(encoding="utf-8")
assert 'verified/$immutable.stapled-app-fallback' in auto and '"$dmg.stapled-app-fallback"' in resume
assert "scripts/ci/stage-outer-notarization-recovery.py" in resume and "steps.prepare-outer.outputs.prepared == 'true'" in resume
assert "./scripts/ci/resume-stapled-app-notarization.sh" in resume
stapled = (Path(sys.argv[1]).parents[2] / "scripts/ci/resume-stapled-app-notarization.sh").read_text(encoding="utf-8")
assert "CMUX_RESUME_APP_ONLY=true" in stapled and "CMUX_NOTARY_SUBMIT_ONLY=true" in stapled
assert "stapled_app=true" in stapled
assert "STATE_STAPLED_APP" in resume_script and "RESUME_APP_ONLY" in resume_script
assert "wait-and-staple:" in auto
# Nightly is arm64 only; Intel and universal ship from the stable release.
assert "matrix:" in auto and "variant: [arm64]" in auto and "[arm64, x86_64, universal]" not in auto
assert "needs.wait-and-staple.result == 'success'" in auto
assert "CMUX_NOTARY_WAIT_TIMEOUT=2m" in auto
assert "publish-release-assets.py" in auto
assert "--replace-feeds" in auto
assert "resolve-notarization-recovery.py" in auto
assert "Reject stale continuation before publication" in auto
assert "fetch-depth: 0" in auto
assert "cmux-published-build" in auto
assert "final_dmg_sha256" in auto
# nightly-next continues on its own track (tests/test_nightly_resume_tracks.py).
assert 'if branch == "nightly-next":' in auto and "nightly-next-continues-on-its-own-track" in auto
assert "eligible=false" in auto and "source-branch-is-not-published" in auto
assert "published: ${{ steps.publication-result.outputs.published }}" in auto
assert "needs.publish.outputs.published == 'true'" in auto
# The continuation closes only failures its commit includes (scripts/ci/nightly_failure_issue.mjs).
assert "await incident.close({" in auto and "sha: process.env.SOURCE_HEAD_SHA" in auto
assert "if (!(issue.body || '').toLowerCase().includes(process.env.SOURCE_HEAD_SHA.toLowerCase())) continue;" not in auto
assert "--draft=false" in auto
assert "prune_nightly_release_assets.py" in auto
assert "cmux-${{ (needs.decide-main.outputs.channel || needs.decide.outputs.channel) }}-notarization-recovery-" in workflow
assert "reason=no-published-recovery-artifacts" in auto
assert '"should_publish": "${{ (needs.decide-main.outputs.should_publish || needs.decide.outputs.should_publish) }}" == "true"' in workflow
assert "Verify immutable remote daemon assets" in auto
assert "accepted recovery manifests disagree on build number" in auto
assert 'cp "verified/$IMMUTABLE_NAME" "verified/$ALIAS_NAME"' not in auto
assert "duplicate DMG alias" in auto
assert 'cp "$dir/$immutable" "nightly-out/${DMG_PREFIX}-${variant}.dmg"' in auto
assert 'cp "$dir/${DMG_PREFIX}-${variant}.dmg"' not in auto
assert "  generate-deltas:" in auto
assert "  republish-deltas:" in auto
assert "fetch-previous-nightly-dmgs.py" in auto
PY
then
  echo "FAIL: fast dogfood must skip notarization and distribution policy only after retaining signing and smoke"
  exit 1
fi

RELEASE_WORKFLOW_FILE="$ROOT_DIR/.github/workflows/release.yml"
if ! awk '
  /^      - name: Strip release binaries/ { strip_line=NR }
  /^      - name: Verify Cloud tunnel engine before signing/ { verify_line=NR }
  END { exit !(strip_line && verify_line && strip_line < verify_line) }
' "$RELEASE_WORKFLOW_FILE"; then
  echo "FAIL: release must reject a stub Cloud tunnel engine before signing and notarization"
  exit 1
fi

for workflow in "$WORKFLOW_FILE" "$RELEASE_WORKFLOW_FILE"; do
  if ! grep -Fq 'cmux_tui_commit="$(./scripts/ci/resolve-cmux-tui-client-commit.sh' "$workflow"; then
    echo "FAIL: $(basename "$workflow") must resolve the cmux-tui client commit through scripts/ci/resolve-cmux-tui-client-commit.sh"
    exit 1
  fi
  if grep -Fq 'git log -1 --format=%H -- cmux-tui' "$workflow"; then
    echo "FAIL: $(basename "$workflow") must not pick the cmux-tui commit with a bare git log: actions/checkout is depth 1 there, so it always answers HEAD"
    exit 1
  fi
  if ! grep -Fq 'https://files.cmux.com/cmux-tui/${cmux_tui_commit}/manifest.json' "$workflow"; then
    echo "FAIL: $(basename "$workflow") must install the immutable cmux-tui manifest"
    exit 1
  fi
  if ! grep -Fq -- '--expected-commit "$cmux_tui_commit"' "$workflow" ||
     ! grep -Fq -- '--require-capability wireguard-hub' "$workflow"; then
    echo "FAIL: $(basename "$workflow") must reject a stale cmux-tui client without WireGuard hub support"
    exit 1
  fi
done

# The resolver deepens the shallow clone, which took 1.5 to 11 minutes. It runs
# in its own job beside the Xcode compile, never after it in build-nightly-app,
# and every sign variant installs that one commit before thinning.
if ! awk '
  /^  [a-zA-Z0-9_-]+:$/ { job=$1 }
  job == "build-nightly-app:" && /resolve-cmux-tui-client-commit\.sh/ { in_app=1 }
  job == "resolve-nightly-cmux-tui-client:" && /^    needs: \[decide-main, decide\]$/ { resolver_needs=1 }
  job == "resolve-nightly-cmux-tui-client:" && /cmux_tui_commit="\$\(\.\/scripts\/ci\/resolve-cmux-tui-client-commit\.sh --max-fallback 5\)"/ { resolver=1 }
  job == "prepare-nightly-variant:" && /^    needs: .*resolve-nightly-cmux-tui-client/ { sign_needs=1 }
  job == "prepare-nightly-variant:" && /^      - name: Bundle the cmux-tui client$/ { install_line=NR }
  job == "prepare-nightly-variant:" && /^      - name: Thin bundle to the variant architecture$/ { thin_line=NR }
  job == "prepare-nightly-variant:" && /CMUX_TUI_CLIENT_COMMIT: \$\{\{ needs\.resolve-nightly-cmux-tui-client\.outputs\.commit \}\}/ { sign_commit=1 }
  job == "report-nightly-failure:" && /^    needs: .*resolve-nightly-cmux-tui-client/ { reported=1 }
  END { exit !(!in_app && resolver_needs && resolver && sign_needs && sign_commit && install_line && thin_line && install_line < thin_line && reported) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly must resolve the cmux-tui commit beside the compile and install it in every sign variant before thinning"
  exit 1
fi

for workflow in "$WORKFLOW_FILE" "$RELEASE_WORKFLOW_FILE"; do
  if grep -Fq 'signing will use the wg-quick fallback' "$workflow"; then
    echo "FAIL: $(basename "$workflow") must not ship without the Network Extension"
    exit 1
  fi
done

# The sign job installs the cmux-tui client and its SSH payloads after the build
# job's strip, so it must run strip-release-bundle.sh again after that install.
if ! awk '
  /^  [a-zA-Z0-9_-]+:$/ { job=$1 }
  job == "prepare-nightly-variant:" && /\.\/scripts\/install-cmux-tui-client\.sh/ && !install_line { install_line=NR }
  job == "prepare-nightly-variant:" && /\.\/scripts\/strip-release-bundle\.sh "\$app"/ { strip_line=NR }
  job == "prepare-nightly-variant:" && /^      - name: Thin bundle to the variant architecture$/ { thin_line=NR }
  END { exit !(install_line && strip_line && thin_line && install_line < strip_line && strip_line < thin_line) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly sign job must run strip-release-bundle.sh after installing the cmux-tui client and before thinning"
  exit 1
fi

INSTALL_TUI_SCRIPT="$ROOT_DIR/scripts/install-cmux-tui-client.sh"
for expected in '--expected-commit' '--require-capability' 'required cmux-tui capability is missing'; do
  if ! grep -Fq -- "$expected" "$INSTALL_TUI_SCRIPT"; then
    echo "FAIL: cmux-tui installer must enforce $expected"
    exit 1
  fi
done

if ! grep -A8 -F 'cmux_tui_install_args=(' "$ROOT_DIR/scripts/reload.sh" |
   grep -Fq -- '--require-capability wireguard-hub'; then
  echo "FAIL: tagged reloads must reject a cmux-tui client without WireGuard hub support"
  exit 1
fi

if ! awk '
  /^      - name: Codesign app/ { sign_line=NR }
  /^      - name: Smoke launch signed app before notarization/ { smoke_line=NR }
  /^      - name: Notarize app/ { notarize_line=NR }
  END { exit !(sign_line && smoke_line && notarize_line && sign_line < smoke_line && smoke_line < notarize_line) }
' "$RELEASE_WORKFLOW_FILE"; then
  echo "FAIL: release must smoke-launch the signed app before paying the Apple notarization wait"
  exit 1
fi

# release still smokes in its signing job (its split is a separate change);
# it must also drive the signed app through its bundled CLI before notarization.

for workflow in "$RELEASE_WORKFLOW_FILE"; do
  if ! awk '
    /^      - name: Smoke launch signed app before notarization/ { smoke_line=NR }
    /^      - name: Smoke bundled CLI against the signed app/ { cli_line=NR }
    /^ +\.\/scripts\/smoke-signed-app-cli\.sh/ { cli_run=NR }
    /^      - name: Notarize app/ { if (!notarize_line) notarize_line=NR }
    END { exit !(smoke_line && cli_line && cli_run && notarize_line && smoke_line < cli_line && cli_line < cli_run && cli_run < notarize_line) }
  ' "$workflow"; then
    echo "FAIL: $(basename "$workflow") must run the bundled CLI smoke on the signed app after the launch smoke and before notarization"
    exit 1
  fi
done

# PR release builds restore the cache nightly warms from main by this prefix.
# Renaming it on either side, or on a key but not its restore-keys, silently
# turns every PR release build or every nightly restore cold.
XCODE_CACHE_PREFIX='xcode-compilation-release-${{ runner.os }}-${{ runner.arch }}-${{ steps.compilation-cache-key.outputs.toolchain }}-'
for cache_workflow in "$WORKFLOW_FILE" "$CI_WORKFLOW_FILE"; do
  if ! grep -qF -- "$XCODE_CACHE_PREFIX" "$cache_workflow" \
    || grep -F 'xcode-compilation-release-' "$cache_workflow" | grep -vqF -- "$XCODE_CACHE_PREFIX"; then
    echo "FAIL: nightly and PR release builds must share one Xcode compilation cache key prefix"
    exit 1
  fi
done

# A warm build leaves a dead CAS generation behind, so the cache directory
# measures two full builds and used to exceed the bound on every warm run.
# Prune it before measuring, then save explicitly on a miss using the bound
# step's verdict instead of rescanning the directory with hashFiles.
if ! awk '
  /^  refresh-compilation-cache:/ { job="refresh"; next }
  /^  build-nightly-app:/ { job="app"; next }
  /^  [a-zA-Z0-9_-]+:/ { job=""; step="" }
  job && /^      - name: Bound Xcode compilation cache size/ { step="bound"; bound[job]=NR; next }
  job && /^      - name: Save Xcode compilation cache/ { step="save"; save[job]=NR; next }
  job && /^      - name:/ { step="" }
  step == "bound" && /^        id: compilation-cache-bound$/ { bound_id[job]=1 }
  step == "bound" && /python3 scripts\/ci\/prune-xcode-compilation-cache\.py "\$cache_path" \\$/ { prune[job]=NR }
  step == "bound" && prune[job] && NR == prune[job] + 1 && /^ +\|\| echo "::warning::Xcode compilation cache pruning failed/ { prune_nonfatal[job]=1 }
  step == "bound" && /cache_kib=\$\(du -sk "\$cache_path"/ { measure[job]=NR }
  step == "bound" && /echo "save=/ && /GITHUB_OUTPUT/ { verdict[job]=1 }
  step == "save" && /uses: (actions\/cache\/save@|\.\/\.github\/actions\/cache-save$)/ { save_action[job]=1 }
  step == "save" && /^        if: steps\.compilation-cache-restore\.outputs\.cache-hit != '\''true'\'' && steps\.compilation-cache-bound\.outputs\.save == '\''true'\''$/ { save_gate[job]=1 }
  step == "save" && /hashFiles/ { rescan[job]=1 }
  END {
    n = split("refresh app", jobs, " ")
    for (i = 1; i <= n; i++) {
      j = jobs[i]
      if (!(bound[j] && bound_id[j] && prune[j] && prune_nonfatal[j] && measure[j] && prune[j] < measure[j] && verdict[j] && save[j] && save[j] > bound[j] && save_action[j] && save_gate[j] && !rescan[j])) exit 1
    }
    exit 0
  }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly cache saves must prune dead CAS generations (non-fatally) before measuring the bound, then save explicitly on a miss from the bound step verdict"
  exit 1
fi

if ! grep -Fq 'github.event.inputs.fast == '\''true'\'' && '\''fast'\'' || '\''full'\''' "$WORKFLOW_FILE"; then
  echo "FAIL: fast branch builds must not queue behind a full build on the same branch"
  exit 1
fi

for expected in \
  'if: (needs.decide-main.outputs.fast_build || needs.decide.outputs.fast_build) != '\''true'\''' \
  'if: (needs.decide-main.outputs.fast_build || needs.decide.outputs.fast_build) == '\''true'\''' \
  'name: cmux-nightly-fast-${{ (needs.decide-main.outputs.short_sha || needs.decide.outputs.short_sha) }}'; do
  if ! grep -Fq "$expected" "$WORKFLOW_FILE"; then
    echo "FAIL: fast build workflow is missing: $expected"
    exit 1
  fi
done

# The close is auto-resume-nightly-notarization.yml's publish, which publishes the nightly.
if ! awk '
  /^  report-nightly-failure:/ { job="report"; next }
  /^  [a-zA-Z0-9_-]+:/ { job="" }
  # decide-main is left out of the list: when it fails, decide runs in its place and
  # its own failure is the one that reports.
  job == "report" && (/contains\(needs\.\*\.result, .failure.\)/ || (/needs\.decide\.result == .failure./ && /needs\.build-nightly-app\.result == .failure./ && /needs\.verify-signed-nightly\.result == .failure./ && /needs\.publish-nightly\.result == .failure./)) { saw_report_gate=1 }
  job == "report" && /issues: write/ { saw_report_perm=1 }
  job == "report" && /incident\.report\(/ { saw_report_label=1 }
  END { exit !(saw_report_gate && saw_report_perm && saw_report_label) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: a failing main nightly must open a nightly-failure issue"
  exit 1
fi

if ! grep -Fq "const shouldPublish = !seedOnly && (isMainRef || isRcRef) && !buildOnly && !fastBuild;" "$WORKFLOW_FILE" \
  || ! grep -Fq "core.setOutput('should_publish', shouldPublish ? 'true' : 'false');" "$WORKFLOW_FILE"; then
  echo "FAIL: nightly decide step must expose should_publish only for main and rc/ refs that are not measurement or fast runs"
  exit 1
fi

if ! awk '
  /^      - name: Upload branch nightly artifacts/ { in_upload=1; next }
  in_upload && /^      - name:/ { in_upload=0 }
  in_upload && /if: \(needs\.decide-main\.outputs\.should_publish \|\| needs\.decide\.outputs\.should_publish\) != '\''true'\''/ { saw_if=1 }
  in_upload && /uses: actions\/upload-artifact@043fb46d1a93c77aae656e7c1c64a875d1fc6a0a # v7/ { saw_upload=1 }
  in_upload && /\$\{\{ \(needs\.decide-main\.outputs\.dmg_prefix \|\| needs\.decide\.outputs\.dmg_prefix\) \}\}\*\.dmg/ { saw_arm_artifacts=1 }
  in_upload && /appcast\*\.xml/ { saw_appcasts=1 }
  END { exit !(saw_if && saw_upload && saw_arm_artifacts && saw_appcasts) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: non-main nightly runs must upload every nightly DMG and appcast"
  exit 1
fi

if ! awk '
  /^      - name: Move channel release tag to built commit/ { in_move=1; next }
  in_move && /^      - name:/ { in_move=0 }
  in_move && /if: \(needs\.decide-main\.outputs\.should_publish \|\| needs\.decide\.outputs\.should_publish\) == '\''true'\''/ { saw_move_if=1 }
  in_move && /id: move-channel-release-tag/ { saw_move_id=1 }
  in_move && /continue-on-error: true/ { saw_move_best_effort=1 }
  in_move && /GH_TOKEN: \$\{\{ steps\.release-tag-token\.outputs\.token \}\}/ { saw_app_token=1 }
  in_move && index($0, "GITHUB_TOKEN: ''") { saw_github_token_cleared=1 }
  in_move && /scripts\/ci\/update-release-tag\.py/ { saw_api_update=1 }
  END { exit !(saw_move_if && saw_move_id && saw_move_best_effort && saw_app_token && saw_github_token_cleared && saw_api_update) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: moving the channel release tag must use the scoped app token, remain observable when stale, and use the verified API helper"
  exit 1
fi

if ! awk '
  /^      - name: Mint release tag app token/ { in_token=1; next }
  in_token && /^      - name:/ { in_token=0 }
  in_token && /actions\/create-github-app-token@/ { saw_action=1 }
  in_token && /permission-contents: write/ { saw_contents=1 }
  in_token && /permission-workflows: write/ { saw_workflows=1 }
  /^      - name: Record nightly publication marker outcome/ { in_outcome=1; next }
  in_outcome && /^      - name:/ { in_outcome=0 }
  in_outcome && /id: tag-outcome/ { saw_outcome_id=1 }
  in_outcome && /tag_status=updated/ { saw_updated=1 }
  in_outcome && /tag_status=stale/ { saw_stale=1 }
  in_outcome && /Published, tag marker stale/ { saw_summary=1 }
  END { exit !(saw_action && saw_contents && saw_workflows && saw_outcome_id && saw_updated && saw_stale && saw_summary) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly tag publication must mint contents/workflows app permissions and record updated/stale outcomes"
  exit 1
fi

for expected in \
  'cmux-published-sha:' \
  'nightly-publication-marker.py' \
  'release metadata already records the exact' \
  'published, tag marker stale' \
  "needs.publish-nightly.outputs.tag_status == 'stale'"; do
  if ! grep -Fqi "$expected" "$WORKFLOW_FILE"; then
    echo "FAIL: nightly publication recovery contract is missing: $expected"
    exit 1
  fi
done

if ! awk '
  /^      - name: Publish nightly release assets/ { in_publish=1; next }
  in_publish && /^      - name:/ { in_publish=0 }
  in_publish && /if: \(needs\.decide-main\.outputs\.should_publish \|\| needs\.decide\.outputs\.should_publish\) == '\''true'\''/ { saw_publish_if=1 }
  in_publish && /publish-release-assets\.py/ { saw_publisher=1 }
  in_publish && /--immutable .*arm64-.*NIGHTLY_BUILD/ { saw_immutable_arm=1 }
  in_publish && /--immutable .*x86_64-.*NIGHTLY_BUILD/ { saw_immutable_intel=1 }
  in_publish && /--immutable .*universal-.*NIGHTLY_BUILD/ { saw_immutable_universal=1 }
  in_publish && /--alias .*CHANNEL_DMG_PREFIX.*\.dmg/ { alias_count++ }
  in_publish && /--feed nightly-out\/appcast/ { feed_count++ }
  # Nightly is arm64 only: one immutable DMG, one alias, one feed. The x86_64,
  # universal and legacy assets stay frozen at their last build.
  END { exit !(saw_publish_if && saw_publisher && saw_immutable_arm && !saw_immutable_intel && !saw_immutable_universal && alias_count == 1 && feed_count == 1) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: nightly publication must publish the arm64 DMG, alias and feed only, leaving the frozen Intel and universal assets alone"
  exit 1
fi

# A build-only measurement run is the only safe way to time the nightly build
# job from a branch: a full branch dispatch still signs and notarizes under the
# release identity. build_only must stop at the unsigned universal build, so it
# never reaches the helper, signing, notarization, dSYM upload, or publication,
# and cold_cache (skip the compilation cache restore) is only honoured there.
for expected in \
  'description: Measure the unsigned arm64 nightly build only. Never builds the helper, signs, notarizes, uploads dSYMs, or publishes.' \
  'description: Skip the Xcode compilation cache restore so the measurement run is a cache miss. Only honoured with build_only.' \
  "const buildOnly = process.env.BUILD_ONLY === 'true';" \
  "const coldCache = buildOnly && process.env.COLD_CACHE === 'true';" \
  "core.setOutput('build_only', buildOnly ? 'true' : 'false');" \
  "core.setOutput('cold_cache', coldCache ? 'true' : 'false');" \
  'build_only: ${{ steps.decide.outputs.build_only }}' \
  'cold_cache: ${{ steps.decide.outputs.cold_cache }}'; do
  if ! grep -Fq "$expected" "$WORKFLOW_FILE"; then
    echo "FAIL: build-only measurement lane is missing: $expected"
    exit 1
  fi
done

# Each job's complete job-level `if:` is matched verbatim, so the build_only
# exclusion can only ever be a conjunctive clause: an `||` around it would run
# helper, signing, or publish work during a measurement dispatch.
job_if() {
  awk -v job="$1" '
    $0 == "  " job ":" { in_job=1; next }
    in_job && /^  [a-zA-Z0-9_-]+:$/ { in_job=0 }
    in_job && /^    if: / { print; exit }
  ' "$WORKFLOW_FILE"
}
PUBLISH_SCHEDULE="(github.event_name != 'schedule' || github.event.schedule == '2,17,32,47 * * * *' || github.event.schedule == '5 8 * * *')"
if [ "$(job_if build-nightly-app)" != "    if: \"!cancelled() && (needs.decide.result == 'success' || needs.decide-main.result == 'success' && needs.decide-main.outputs.should_build != '') && (needs.decide-main.outputs.should_build || needs.decide.outputs.should_build) == 'true' && $PUBLISH_SCHEDULE\"" ] \
  || [ "$(job_if build-nightly-ghostty-cli-helper)" != "    if: \"!cancelled() && (needs.decide.result == 'success' || needs.decide-main.result == 'success' && needs.decide-main.outputs.should_build != '') && (needs.decide-main.outputs.should_build || needs.decide.outputs.should_build) == 'true' && $PUBLISH_SCHEDULE && (needs.decide-main.outputs.build_only || needs.decide.outputs.build_only) != 'true'\"" ] \
  || [ "$(job_if build-sign-notarize-nightly)" != "    if: \"!cancelled() && (needs.decide.result == 'success' || needs.decide-main.result == 'success' && needs.decide-main.outputs.should_build != '') && needs.build-nightly-app.result == 'success' && needs.prepare-nightly-variant.result == 'success' && (needs.decide-main.outputs.should_build || needs.decide.outputs.should_build) == 'true' && $PUBLISH_SCHEDULE && (needs.decide-main.outputs.build_only || needs.decide.outputs.build_only) != 'true'\"" ] \
  || [ "$(job_if resolve-nightly-cmux-tui-client)" != "    if: \${{ !cancelled() && (needs.decide.result == 'success' || needs.decide-main.result == 'success' && needs.decide-main.outputs.should_build != '') && ((needs.decide-main.outputs.should_build || needs.decide.outputs.should_build) == 'true' && $PUBLISH_SCHEDULE && (needs.decide-main.outputs.build_only || needs.decide.outputs.build_only) != 'true') }}" ] \
  || [ "$(job_if publish-nightly)" != "    if: \${{ !cancelled() && (needs.decide.result == 'success' || needs.decide-main.result == 'success' && needs.decide-main.outputs.should_build != '') && needs.build-nightly-app.result == 'success' && needs.build-sign-notarize-nightly.result == 'success' && needs.verify-signed-nightly.result == 'success' && ((needs.decide-main.outputs.should_build || needs.decide.outputs.should_build) == 'true' && (needs.decide-main.outputs.fast_build || needs.decide.outputs.fast_build) != 'true' && (needs.decide-main.outputs.build_only || needs.decide.outputs.build_only) != 'true' && (needs.decide-main.outputs.should_publish || needs.decide.outputs.should_publish) != 'true' && $PUBLISH_SCHEDULE) }}" ]; then
  echo "FAIL: build_only must be a conjunctive exclusion on the helper, signing, and publication jobs, and must not gate the unsigned app build"
  exit 1
fi

# A measurement run always builds the production universal workload: it must
# not depend on the nightly tag (a build-only dispatch on main would otherwise
# skip when the tag already matches HEAD) and must ignore the fast arm64 path.
# Match the expression, not its declaration keyword, so that rebinding
# shouldBuild later in `decide` does not read as a change to this contract.
for expected in \
  "const alreadyPublished = !buildOnly && !forceBuild && (isMainRef || isRcRef) && publishedSha === headSha;" \
  "shouldBuild = !seedOnly && !alreadyPublished && (buildOnly || !isMainRef || forceBuild || nightlySha !== headSha);" \
  "fastBuild = !buildOnly && process.env.FAST_BUILD === 'true';"; do
  if ! grep -Fq "$expected" "$WORKFLOW_FILE"; then
    echo "FAIL: build_only must always build the universal app: $expected"
    exit 1
  fi
done

if ! awk '
  /^  build-nightly-app:/ { job="app"; next }
  /^  [a-zA-Z0-9_-]+:/ { job=""; step="" }
  job == "app" && /^      - name: Restore Xcode compilation cache/ { step="restore"; next }
  job == "app" && /^      - name: Upload dSYMs to Sentry/ { step="dsym"; next }
  job == "app" && /^      - name: Archive unsigned nightly app/ { step="archive"; next }
  job == "app" && /^      - name: Upload unsigned nightly app/ { step="upload"; next }
  job == "app" && /^      - name:/ { step="" }
  step == "restore" && /^        if: \(needs\.decide-main\.outputs\.cold_cache \|\| needs\.decide\.outputs\.cold_cache\) != '\''true'\''$/ { saw_cold_gate=1 }
  step == "dsym" && /^        if: \(needs\.decide-main\.outputs\.build_only \|\| needs\.decide\.outputs\.build_only\) != '\''true'\''$/ { saw_dsym_gate=1 }
  step == "archive" && /^        if: \(needs\.decide-main\.outputs\.build_only \|\| needs\.decide\.outputs\.build_only\) != '\''true'\''$/ { saw_archive_gate=1 }
  step == "upload" && /^        if: \(needs\.decide-main\.outputs\.build_only \|\| needs\.decide\.outputs\.build_only\) != '\''true'\''$/ { saw_upload_gate=1 }
  END { exit !(saw_cold_gate && saw_dsym_gate && saw_archive_gate && saw_upload_gate) }
' "$WORKFLOW_FILE"; then
  echo "FAIL: build-only must allow a cold cache and skip dSYMs plus unused app archive/upload"
  exit 1
fi

if ! grep -Fq "github.event.inputs.build_only == 'true' && format('nightly-measure-{0}', github.run_id)" "$WORKFLOW_FILE"; then
  echo "FAIL: build-only measurement runs must not share a concurrency group with publishing nightly runs (a newer queued run cancels the pending one)"
  exit 1
fi

# Every push run builds in its own group, so a newer tip never waits behind
# (or is replaced while waiting behind) a running build. Sparkle ordering is
# kept at publication: release-publish-<tag> serializes the writers and the
# publish step refuses a source older than the published one.
if ! grep -Fq "github.event_name == 'push' && format('push-{0}', github.run_id)" "$WORKFLOW_FILE"; then
  echo "FAIL: each nightly push run must build in its own concurrency group"
  exit 1
fi

# Every nightly lane must let an in-flight build finish. GitHub still keeps one
# pending run per group, so a newer push replaces only an older queued run.
if ! grep -Fq "github.event_name == 'schedule' && github.event.schedule == '17 */6 * * *' && 'cache-seed-scheduled'" "$WORKFLOW_FILE"; then
  echo "FAIL: the six-hour cache warmup must have its own replaceable concurrency group"
  exit 1
fi
if ! grep -Fq "inputs.seed_only && 'cache-seed-manual'" "$WORKFLOW_FILE"; then
  echo "FAIL: manually dispatched cache seeds must have a separate concurrency group"
  exit 1
fi
if grep -Fq "&& 'cache-seed'" "$WORKFLOW_FILE"; then
  echo "FAIL: scheduled and manual cache seeds must not share the legacy cache-seed group"
  exit 1
fi
if ! grep -Fq "cancel-in-progress: false" "$WORKFLOW_FILE"; then
  echo "FAIL: nightly runs must never cancel an in-flight build"
  exit 1
fi
if grep -Eq "cancel-in-progress: \$\{\{" "$WORKFLOW_FILE"; then
  echo "FAIL: nightly cancellation must be a literal false policy, not an event expression"
  exit 1
fi

# An oversize cache silently freezes the nightly cache at the last saved entry:
# every later build restores that entry, exceeds the bound again, and never
# saves. Surface the skip as a workflow warning so the freeze is visible.
for cache_workflow in "$WORKFLOW_FILE"; do
  if grep -Fq 'echo "Xcode compilation cache exceeds 5 GiB; skipping cache save"' "$cache_workflow" \
    || ! grep -Fq 'echo "::warning::Xcode compilation cache exceeds 5 GiB; skipping cache save"' "$cache_workflow"; then
    echo "FAIL: $(basename "$cache_workflow") must report an oversize compilation cache as a workflow warning"
    exit 1
  fi
done

echo "PASS: nightly workflow builds arm64 once and leaves the frozen Intel and universal tracks alone"
