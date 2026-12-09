#!/usr/bin/env bash
# The first step of every signing job that can run on an owned Mac.
#
# A signing job puts the Developer ID certificate in a per-job temporary
# keychain (scripts/ci/signing-keychain.sh). On an ephemeral runner (Blacksmith,
# GitHub-hosted) nothing else ever runs on the machine. On an owned Mac
# (a glaeda runner on a fleet mini) the job must hold the whole mini:
# glaeda's job-started hook gives the signing jobs the exclusive class (every
# capacity unit and both fast tokens) and writes GLAEDA_JOB_CLAIM=exclusive to
# $GITHUB_ENV. This step fails the job, before any secret is read, on an owned
# Mac without that claim, and removes a signing keychain a killed job on that
# Mac left behind. Which glaeda hook version admitted the job is not checked:
# a new hook release never fails a signing job.
#
# Usage: signing-runner-claim.sh   (no arguments; reads RUNNER_NAME,
# GLAEDA_JOB_CLAIM and CMUX_FLEET_DIR, default /Users/Shared/cmux-build-fleet)
set -euo pipefail

FLEET_DIR="${CMUX_FLEET_DIR:-/Users/Shared/cmux-build-fleet}"
SECURITY_TOOL="${CMUX_SECURITY_TOOL:-security}"
KEYCHAIN_DIR="${CMUX_KEYCHAIN_DIR:-$HOME/Library/Keychains}"
# shellcheck source=lib/signing-runtime-guard.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/signing-runtime-guard.sh"

owned=""
case "${RUNNER_NAME:-}" in
  *-glaeda|*-glaeda-*) owned="runner ${RUNNER_NAME} is a glaeda runner" ;;
esac
# An owned Mac is a macOS host. A Linux runner can also have $FLEET_DIR (git mirror, recipes) and is
# ephemeral for signing: run 47526535868's republish-nightly-deltas failed here on one (2026-12-05).
if [ -z "$owned" ] && [ -d "$FLEET_DIR" ] && [ "${RUNNER_OS:-$(uname -s | sed 's/^Darwin$/macOS/')}" = macOS ]; then
  owned="$FLEET_DIR exists"
fi

if [ -z "$owned" ]; then
  echo "Signing runner: ${RUNNER_NAME:-this runner} is ephemeral; no claim needed."
  exit 0
fi

# "reserved" is nightly-next-one's class (glaeda#3258): its own capacity units, while the compile-only guest runs beside it.
if [ "${GLAEDA_JOB_CLAIM:-}" != "exclusive" ] && [ "${GLAEDA_JOB_CLAIM:-}" != "reserved" ]; then
  echo "::error title=Signing runner::This owned Mac ($owned) did not give the job the whole mini (GLAEDA_JOB_CLAIM='${GLAEDA_JOB_CLAIM:-}'). A signing job never runs beside another job; this run's Blacksmith job signs instead."
  exit 1
fi
# A leftover is this runner's own keychain (its earlier job is over: a runner runs one job at a time), or a shared
# legacy name older than any signing job runs. Another live job's keychain is never touched (run 48218940652).
own="$(cmux_signing_keychain_name)"
for name in "$own" "${CMUX_LEGACY_SIGNING_KEYCHAINS[@]}"; do
  [ -e "$KEYCHAIN_DIR/$name-db" ] || [ -e "$KEYCHAIN_DIR/$name" ] || continue
  if [ "$name" != "$own" ] && ! cmux_signing_keychain_is_old "$KEYCHAIN_DIR" "$name"; then
    echo "Signing runner: kept $name: it is recent, so another job on this Mac may hold it."
    continue
  fi
  "$SECURITY_TOOL" delete-keychain "$name" >/dev/null 2>&1 || rm -f "$KEYCHAIN_DIR/$name-db" "$KEYCHAIN_DIR/$name"
  echo "Signing runner: removed the signing keychain $name an earlier job left on this Mac."
done
echo "Signing runner: ${RUNNER_NAME:-this runner} holds the whole mini (GLAEDA_JOB_CLAIM=exclusive); no other job runs here until this one ends."
