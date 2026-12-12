#!/usr/bin/env bash
# Fleet Mac step: accounts lifecycle steps 6-8 on the newest published cmux NEXT NIGHTLY (scripts/ci/accounts_team_walk.py).
#   cmux-ci run --class isolated --display --script scripts/ci/accounts-team-walk.sh --ref SHA
# Screenshots and report.json land in CMUX_CI_ARTIFACT_DIR (`cmux-ci artifact STEP`).
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
out=${CMUX_CI_ARTIFACT_DIR:-$(mktemp -d)}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
feed=https://files-next.cmux.com/nightly-next/appcast-arm64.xml
url=$(curl -fsSL --max-time 60 "$feed" | grep -oE 'url="[^"]+\.dmg"' | head -1 | cut -d'"' -f2)
[[ -n "$url" ]] || { echo "accounts-team-walk: no DMG in $feed" >&2; exit 3; }
echo "accounts-team-walk: NIGHTLY $url"
curl -fsSL --max-time 600 -o "$work/nightly.dmg" "$url"
echo "$url" > "$out/nightly-url.txt"
python3 "$root/scripts/ci/accounts_team_walk.py" --dmg "$work/nightly.dmg" --out "$out"
