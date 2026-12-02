#!/bin/bash
set -eo pipefail
(cd cmux-tui && cargo test -p cmux-cloud-start-core machine_chip 2>&1 | grep -E "^test |test result|error" | tail -20)
(cd cmux-next-ios/rust && cargo test -p cmux-mobile-link-ffi machine_chip 2>&1 | grep -E "^test |test result|error" | tail -20)
