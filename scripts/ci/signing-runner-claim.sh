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
# GLAEDA_JOB_CLAIM, CMUX_FLEET_DIR (default /Users/Shared/cmux-build-fleet) and
# CMUX_RUNNER_OS (default `uname -s`))
set -euo pipefail

FLEET_DIR="${CMUX_FLEET_DIR:-/Users/Shared/cmux-build-fleet}"
SECURITY_TOOL="${CMUX_SECURITY_TOOL:-security}"
KEYCHAIN_DIR="${CMUX_KEYCHAIN_DIR:-$HOME/Library/Keychains}"
# The keychain names the workflows give signing-keychain.sh create.
STALE_KEYCHAINS=(build.keychain cmux-next-dev-daily.keychain)

owned=""
# A Linux just-in-time runner (one job, then gone) holds no signing keychain and shares no Mac:
# a stray $FLEET_DIR on its host must not read as an owned Mac (it failed every promote job).
if [ "${RUNNER_OS:-}" = Linux ]; then
  case "${RUNNER_NAME:-}" in
    *-el-w*) echo "Signing runner: ${RUNNER_NAME} is a Linux just-in-time runner; no claim needed."; exit 0 ;;
  esac
fi
case "${RUNNER_NAME:-}" in
  *-glaeda|*-glaeda-*) owned="runner ${RUNNER_NAME} is a glaeda runner" ;;
esac
# The fleet directory marks an owned Mac only on macOS: the owned Linux CI boxes
# (ovh, hetzner, cherry) carry /Users/Shared/cmux-build-fleet for the fleet's
# recipes since 2026-12-04, and their elastic runners hold no signing keychain.
RUNNER_OS_NAME="${CMUX_RUNNER_OS:-$(uname -s)}"
if [ -z "$owned" ] && [ "$RUNNER_OS_NAME" = Darwin ] && [ -d "$FLEET_DIR" ]; then
  owned="$FLEET_DIR exists"
fi

if [ -z "$owned" ]; then
  echo "Signing runner: ${RUNNER_NAME:-this runner} is ephemeral; no claim needed."
  exit 0
fi

if [ "${GLAEDA_JOB_CLAIM:-}" != "exclusive" ]; then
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
