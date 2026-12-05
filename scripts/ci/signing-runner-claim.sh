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
# GLAEDA_JOB_CLAIM and CMUX_FLEET_DIR, default /Users/Shared/cmux-build-fleet;
# CMUX_CLAIM_OS overrides `uname -s` for tests)
set -euo pipefail

FLEET_DIR="${CMUX_FLEET_DIR:-/Users/Shared/cmux-build-fleet}"
SECURITY_TOOL="${CMUX_SECURITY_TOOL:-security}"
KEYCHAIN_DIR="${CMUX_KEYCHAIN_DIR:-$HOME/Library/Keychains}"
# The keychain names the workflows give signing-keychain.sh create.
STALE_KEYCHAINS=(build.keychain cmux-next-dev-daily.keychain)

owned=""
case "${RUNNER_NAME:-}" in
  *-glaeda|*-glaeda-*) owned="runner ${RUNNER_NAME} is a glaeda runner" ;;
esac
# The fleet directory marks an owned Mac only on macOS: a Linux runner can have the
# same path and never holds a signing keychain, so it does not need the claim.
if [ -z "$owned" ] && [ "${CMUX_CLAIM_OS:-$(uname -s)}" = Darwin ] && [ -d "$FLEET_DIR" ]; then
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
for name in "${STALE_KEYCHAINS[@]}"; do
  if [ -e "$KEYCHAIN_DIR/$name-db" ] || [ -e "$KEYCHAIN_DIR/$name" ]; then
    "$SECURITY_TOOL" delete-keychain "$name" >/dev/null 2>&1 || rm -f "$KEYCHAIN_DIR/$name-db" "$KEYCHAIN_DIR/$name"
    echo "Signing runner: removed the signing keychain $name an earlier job left on this Mac."
  fi
done
echo "Signing runner: ${RUNNER_NAME:-this runner} holds the whole mini (GLAEDA_JOB_CLAIM=exclusive); no other job runs here until this one ends."
