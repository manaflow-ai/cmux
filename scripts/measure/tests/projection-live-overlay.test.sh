#!/usr/bin/env bash
# The fleet entry point runs the promoted probe and records both source commits.
set -euo pipefail
root=$(cd "$(dirname "$0")/../../.." && pwd)
source "$root/scripts/cmux-next/tests/lib/git-fixture.sh"
tmp=$(mktemp -d)
git_fixture_trap_exit 'rm -rf "$tmp"'
export GIT_CONFIG_GLOBAL="$tmp/gitconfig"

remote="$tmp/public"
app="$tmp/app-source"
mkdir -p "$remote/scripts/ci" "$app/scripts/ci" "$app/scripts/measure" "$tmp/bin"
git_fixture_init "$remote"
git_fixture_init "$app"
git -C "$remote" symbolic-ref HEAD refs/heads/ci-infra/stable
git config --global "url.file://$remote.insteadOf" https://github.com/manaflow-ai/cmux.git

sha=1234567890abcdef1234567890abcdef12345678
printf '%s\n' "$sha" >"$remote/.cmux-infra-sha"
printf 'print("promoted probe")\n' >"$remote/scripts/ci/projection_check.py"
git -C "$remote" add .
git -C "$remote" -c user.name=Test -c user.email=test@example.com commit -qm overlay
overlay=$(git -C "$remote" rev-parse HEAD)

cp "$root/scripts/measure/projection.sh" "$app/scripts/measure/"
cp "$root/scripts/ci/timeout.sh" "$app/scripts/ci/"
printf 'print("working probe")\n' >"$app/scripts/ci/projection_check.py"
git -C "$app" add .
git -C "$app" -c user.name=Test -c user.email=test@example.com commit -qm source
head=$(git -C "$app" rev-parse HEAD)

for tool in curl sysctl sw_vers launchctl; do
  printf '#!/bin/sh\nexit 0\n' >"$tmp/bin/$tool"
  chmod +x "$tmp/bin/$tool"
done
export PATH="$tmp/bin:$PATH"
script="$app/scripts/measure/projection.sh"

env -u CMUX_CI_STEP_KEY bash "$script" dmg=https://example.com/test.dmg >"$tmp/local.log"
grep -Fxq 'working probe' "$tmp/local.log"

CMUX_CI_STEP_KEY=test bash "$script" dmg=https://example.com/test.dmg >"$tmp/step.log"
grep -Fxq 'promoted probe' "$tmp/step.log"
tar -xOzf "$app/.build/projection/report.tgz" ./overlay.txt |
  grep -Fxq "L10 source=$head ci_overlay=$overlay ci_infra=$sha"

printf 'invalid\n' >"$remote/.cmux-infra-sha"
git -C "$remote" add .cmux-infra-sha
git -C "$remote" -c user.name=Test -c user.email=test@example.com commit -qm invalid
rc=0
CMUX_CI_STEP_KEY=test bash "$script" dmg=https://example.com/test.dmg >"$tmp/invalid.log" 2>&1 || rc=$?
[[ "$rc" == 3 ]]
grep -Fq 'could not load the projection probe from ci-infra/stable' "$tmp/invalid.log"
! grep -Fxq 'promoted probe' "$tmp/invalid.log"
echo 'projection live overlay: ok'
