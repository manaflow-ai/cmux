#!/usr/bin/env bash
# Let XCTest drive the app host without an authentication prompt. Shared by
# the app-host unit-test shards and compile admission's changed-suites run.
set -euo pipefail
if ! command -v automationmodetool >/dev/null 2>&1; then
  echo "::warning::automationmodetool is unavailable; XCTest will use its default automation-mode setup"
  exit 0
fi
# Probe the command itself, never `sudo -n true`: sudoers can allow /usr/bin/true without a password and not this,
# and then the real call fails the job ("sudo: a password is required").
if ! sudo -n automationmodetool enable-automationmode-without-authentication 2>/dev/null; then
  echo "::warning::Passwordless sudo for automationmodetool unavailable; XCTest will use its default automation-mode setup"
fi
