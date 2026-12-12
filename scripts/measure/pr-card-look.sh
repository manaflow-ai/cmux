#!/usr/bin/env bash
# Fleet entry for the GitHub pull request link's hover card in agent chat: builds a tagged cmux-next app
# (bench config: Release optimization with the debug.* control commands kept) at this checkout, then
# runs the pr-card tours (scripts/cmux-next/media/tours/pr-card-*.json): a chat whose reply links a pull
# request, the pointer on the link, the card shot in light, dark and over a picture with glass, and the
# card's and page root's attributes as the page reads them.
#   cmux-ci run --display --label measure --script scripts/measure/pr-card-look.sh --ref <sha> \
#     --artifact artifacts/pr-card-look.tgz
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
git submodule update --init --depth 1 ghostty ghostty-next >/dev/null
tag="prcard"
out="$PWD/artifacts/pr-card-look"
rm -rf -- "$out"
mkdir -p "$out"
CMUX_DEV_BACKEND_MODE=local ./scripts/reload.sh --tag "$tag" --config bench 2>&1 | tee "$out/reload.log"
app="$(sed -n '/^App path:/{n;s/^ *//;p;}' "$out/reload.log" | tail -n 1)"
if [[ -z "$app" || ! -d "$app" ]]; then
  echo "pr-card-look: the tagged reload printed no app path" >&2
  grep -E "error:|BUILD FAILED" "$out/reload.log" | head -n 60 >&2 || true
  exit 1
fi
status=0
python3 scripts/cmux-next/media/tour.py --app "$app" --out "$out" \
  scripts/cmux-next/media/tours/pr-card-theme.json scripts/cmux-next/media/tours/pr-card-glass.json || status=$?
python3 scripts/cmux-next/media/tour.py --stop "$app" || true
tar -czf artifacts/pr-card-look.tgz -C artifacts pr-card-look
exit "$status"
