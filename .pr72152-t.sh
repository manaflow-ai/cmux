#!/usr/bin/env bash
set -euo pipefail
cd cmux-tui
echo "== cmux-host agent_scope"; cargo test -p cmux-host --lib agent_scope 2>&1 | grep -E "^test result|FAILED|panicked|error(\[|:)" 
echo "== acpmux cli"; ACPMUX_TEST_SHARD=cli cargo test -p acpmux --lib -- worktree_add ci_wait 2>&1 | grep -E "^test result|FAILED|panicked|error(\[|:)"
echo "== acpmux rest"; ACPMUX_TEST_SHARD=rest cargo test -p acpmux --lib -- acpmux_mcp::tests 2>&1 | grep -E "^test result|FAILED|panicked|error(\[|:)"
echo "== cmux-tui engine verbs"; cargo test -p cmux-tui --bin cmux top_level_engine_verbs 2>&1 | grep -E "^test result|FAILED|panicked|error(\[|:)|running" || cargo test -p cmux-tui top_level_engine_verbs 2>&1 | grep -E "^test result|FAILED|panicked|error(\[|:)"
