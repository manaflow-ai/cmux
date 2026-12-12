#!/usr/bin/env bash
# Fresh-Chief eval: a new person's Chief (clean home, default grant, no memory) walks the
# first-run steps; prints a pass-rate table. Runs anywhere cargo runs (minis, CI, cron).
# Usage: scripts-fresh-chief-eval.sh   (exit 1 when any step fails)
# The model half (what a new user asks a default Chief, issue 73987): evals/run.sh --only firstrun-
set -u
cd "$(dirname "$0")"
out=$(cargo test --test fresh_chief_placement --test fresh_chief_first_run --test default_chief_keeps_existing 2>&1)
cargo_rc=$?
# Hosted (Cloud) Chief case, a655: a spawned child gets a workspace link (needs backend deps; skipped without).
api=../../../backend/apps/api
if [ -d "$api/node_modules" ] || [ -d ../../../backend/node_modules ]; then
  hosted=$(cd "$api" && bun x vitest run test/chief-brain-spawn-workspace.test.ts --reporter=verbose 2>&1)
  out="$out
$(echo "$hosted" | sed -nE 's/^ *[✓√] .*> (.*) [0-9]+ms$/test hosted: \1 ... ok/p; s/^ *[×✗] .*> (.*) [0-9]+ms$/test hosted: \1 ... FAILED/p')"
fi
echo "$out" | grep -E "^test " | sed -E 's/^test //; s/ \.\.\. / | /'
pass=$(echo "$out" | grep -cE "^test .* ok$")
fail=$(echo "$out" | grep -cE "^test .* FAILED$")
echo "pass-rate: $pass/$((pass+fail))"
# Zero tests counted means cargo never ran them (a build or toolchain error): print why,
# instead of a bare 0/0 that names no cause.
if [ $((pass+fail)) -eq 0 ]; then
  echo "fresh-chief-eval: no test ran (cargo exit $cargo_rc); cargo said:" >&2
  echo "$out" | tail -n 60 >&2
fi
[ "$fail" -eq 0 ] && [ "$pass" -gt 0 ]
