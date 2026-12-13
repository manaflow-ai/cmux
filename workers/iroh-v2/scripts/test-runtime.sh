#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."

# Each suite owns workerd processes and persistent test storage. Separate Bun
# processes prevent a disposed Miniflare runtime from affecting the next suite.
# Each test starts workerd and runs Durable Object storage on disk; on a loaded
# CI host one test can pass Bun's 5 s default even though nothing is wrong. That
# timeout disposed of the Miniflare runtime while the test still ran, so every
# later test in the file failed with "Attempted to use poisoned stub" (run
# 47480181511, 3 fails from one slow test). 60 s matches the explicit timeouts
# already used by the account and control suites.
for test_file in e2e/*.test.ts; do
  bun test --timeout 60000 "$test_file"
done
