#!/usr/bin/env bash
# nightly.yml build-nightly-app: "Fetch the Chromium engine". Moved out of the workflow to keep nightly.yml under
# its size budget (tests/test_workflow_file_size.py); the step's env: still sets every input.
#
# The step's notes, moved from nightly.yml:
# Fills the ensure-cef cache with the pinned Chromium engine (cef-manifest.json) from private R2 with the
# read-only key (CMUX_CEF_READ_TOKEN's release as fallback); only this background fetch gets the key. No
# source: the app builds without the engine ("Report the embedded Chromium engine" flags it). "Finish
# fetching the Chromium engine" joins it before the Release build and fails where it failed.
# A universal build needs both engine slices. The remote browser host
# (Contents/Helpers, phone tabs) comes from R2 too; missing, the phase warns; a digest mismatch fails.
# The pinned cmux Remote (cmux-remote-dev.pin.json) is required in Release (embed-cmux-remote-dev.sh, #43516),
# but the Release build step has no R2 key and its copy in the controller store is readable only by the lane
# that staged it, so every nightly failed with "cmux-remote-dev.pin.json unavailable: no CMUX_CEF_R2_* read
# credentials" (2026-11-16, runs 43836933442 and 43846986617). This fetch puts it in the same cache
# (cef-cache-root.sh/cua-helper-v2) the build reads first; a failure here still fails the build there.
#
# The cache root is this job's own folder (RUNNER_TEMP/cef-cache), not the host's: glaeda-disk --pressure
# reclaims ~/Library/Caches/cmux/cef/<version> on a full mini, and on 2026-11-28 it did so between this
# fetch (12:04) and the Release build's embed phase (12:09) of run 46142021653. That phase has no R2 key
# or token, so it built without the engine and "Verify third-party notices" failed the nightly (WebRTC
# needs CEF's CREDITS.html.gz). The host cache seeds the job's folder as APFS clones (no extra disk), so
# nothing is fetched twice; GITHUB_ENV hands the root to every later step (app-build-release.sh keeps a
# set CMUX_CEF_CACHE_DIR) and the folder goes with the job.
host_root="$(env -u CMUX_CEF_CACHE_DIR scripts/cmux-next/cef-cache-root.sh)"
job_root="${RUNNER_TEMP:?}/cef-cache"
mkdir -p "$job_root"
if [[ -d "$host_root" ]]; then
  for entry in "$host_root"/*; do
    [[ -e "$entry" && ! -e "$job_root/${entry##*/}" ]] || continue
    cp -cRp "$entry" "$job_root/" 2>/dev/null || cp -Rp "$entry" "$job_root/" ||
      { rm -rf "${job_root:?}/${entry##*/}"; echo "warning: could not seed $entry; fetching it again" >&2; }
  done
fi
export CMUX_CEF_CACHE_DIR="$job_root"
echo "CMUX_CEF_CACHE_DIR=$job_root" >> "${GITHUB_ENV:?}"
echo "CEF cache for this job: $job_root (seeded from $host_root)"
python3 scripts/ci/background_build.py start --state "$RUNNER_TEMP/nightly-helper-builds" chromium-engine -- \
  bash -c 'set -eo pipefail
    # The join prints the entire log at once. Time each provider from its download
    # announcement to fallback or exit (including verification and unpack on success).
    # Only stderr passes through here. A change in wording can only affect timing.
    log_providers() {
      local line provider="" next since=0
      while IFS= read -r line || [[ -n "$line" ]]; do
        printf "%s\n" "$line"
        case "$line" in
          "==> downloading "*" from the controller artifact store") next=controller ;;
          "==> downloading "*" from R2 "*) next=r2 ;;
          "==> downloading "*" from GitHub "*) next=github ;;
          *) continue ;;
        esac
        if [[ -n "$provider" ]]; then
          echo "CEF slice=$1 attempt=$2 provider=$provider seconds=$((SECONDS - since))"
        fi
        provider="$next"
        since=$SECONDS
      done
      if [[ -n "$provider" ]]; then
        echo "CEF slice=$1 attempt=$2 provider=$provider seconds=$((SECONDS - since))"
      fi
    }

    # A transient R2/GitHub failure (run 48419910609: curl 28 then 56, then the release fallback) made --optional
    # print nothing and exit 0, the build embedded no engine, and the notices gate failed 20 minutes later. Retry
    # each slice; with a source configured (the R2 key or a token) a slice still missing fails here, at once.
    fetch_cef() {
      local slice="$1" out="" n started=$SECONDS
      shift
      for n in 1 2 3 4; do
        # Keep the path on stdout and propagate ensure-cef failures through the pipe.
        if out="$( { scripts/cmux-next/ensure-cef.sh --optional "$@" 2>&1 >&3 | log_providers "$slice" "$n" >&2; } 3>&1 )" &&
          [[ -n "$out" ]]; then
          echo "CEF slice=$slice total_seconds=$((SECONDS - started)) attempts=$n"
          return 0
        fi
        echo "warning: CEF $slice fetch attempt $n gave no engine; retrying" >&2
        sleep $((n * ${CMUX_CEF_RETRY_UNIT:-15}))
      done
      echo "CEF slice=$slice total_seconds=$((SECONDS - started)) attempts=4 unavailable"
      if [[ -n "${CMUX_CEF_R2_ACCESS_KEY_ID:-}${GH_TOKEN:-}" ]]; then
        echo "error: CEF slice $slice is unavailable after 4 tries with a source configured; failing now, not at the notices check" >&2
        return 1
      fi
    }
    fetch_cef arm64
    # app-build-release.sh sets ARCHS=arm64 only for this exact compile setting.
    # Keep both slices on every other route, including RC reuse and ambiguous inputs.
    if [[ "${GITHUB_JOB:-}" == nightly-next-one && "${GITHUB_REF:-}" == refs/heads/nightly-next &&
          "${TRACK:-}" == nightly-next && "${NIGHTLY_TRACK:-}" == nightly-next &&
          "${NIGHTLY_COMPILE_ARCHS:-}" == arm64 && "${NIGHTLY_VARIANT:-}" == arm64 ]]; then
      echo "CEF: arm64-only Nightly, skipping the x86_64 engine"
    else
      fetch_cef x86_64 --arch x86_64
    fi
    if [[ -x scripts/cmux-next/ensure-remote-browser-host.sh ]]; then
      CMUX_RB_HOST_NO_STORE=1 scripts/cmux-next/ensure-remote-browser-host.sh --optional >/dev/null
    fi
    if [[ -f scripts/cmux-next/cmux-remote-dev.pin.json ]]; then
      CMUX_CUA_ASSET_NO_STORE=1 scripts/cmux-next/ensure-signed-pinned-asset.sh scripts/cmux-next/cmux-remote-dev.pin.json --optional >/dev/null
    fi'
