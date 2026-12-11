#!/usr/bin/env bash
# Save-to-see for a Swift UI edit, before and after live code became the tagged DEV build's default
# (docs/cmux-next/live-code.md, "On by default in DEV"), on one fleet Mac in one run. Leo (2026-12-08):
# "what even causes us to need to rebuild the whole app JUST for swift/its ui anyways."
#   after   reload.sh --tag uets-live --launch (the live code build, adopted): N saves of an AppKit view
#           (Home) and a SwiftUI view (the Todo page), each timed from the save to its color on screen,
#           and whether the app kept its process, workspaces and tabs. The display is recorded meanwhile.
#   before  reload.sh --tag uets-plain --no-live-code --launch: each save then the same reload
#           (incremental rebuild and relaunch), timed the same way.
# OUT gets result.json (rounds, p50/p95 per arm and view, the watcher's phases), the window snapshots,
# both build logs and video/ (the live saves).
#   scripts/measure/ui-edit-to-see.sh OUT [--rounds N] [--before-rounds N]
#   cmux-ci run --class exclusive --display --measurement --script scripts/measure/ui-edit-to-see.sh \
#     --ref SHA --arg OUT --artifact OUT
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/out-dir.sh"  # measure_out_dir: never an empty OUT
out="$(measure_out_dir ui-edit-to-see.sh "${1:-}")" || exit 2; shift || true
cd "$(dirname "${BASH_SOURCE[0]}")/../.."
for sub in ghostty ghostty-next; do
  [ -e "$sub/.git" ] || git submodule update --init --depth 1 "$sub"
done
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  rm -rf GhosttyKit.xcframework
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh
fi
# The SwiftUI fixture: a background whose color each save changes (a value, so the view's type stays and
# the patch applies). Both builds compile it; the driver puts the file back when it ends.
todo=Packages/macOS/CmuxNext/Sources/CmuxNextApp/Checklist/WorkspaceTodoPageView.swift
grep -q '\.background(Color\.clear)' "$todo" || python3 - "$todo" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
anchor = ".frame(maxWidth: 640, maxHeight: .infinity, alignment: .topLeading)"
assert text.count(anchor) == 1, "ui-edit-to-see: the Todo page's frame line moved"
open(path, "w").write(text.replace(anchor, anchor + "\n        .background(Color.clear)", 1))
PY
mkdir -p "$out/video"
rec_pid=""
cleanup() { [[ -n "$rec_pid" ]] && kill -TERM "$rec_pid" 2>/dev/null && wait "$rec_pid" 2>/dev/null; git checkout -- "$todo" 2>/dev/null || true; }
trap cleanup EXIT
rec_ready="$(python3 scripts/measure/launch_reveal_record.py preflight 2>&1)" || { echo "ui-edit-to-see: no recorder ($rec_ready); timing only" >&2; rec_ready=""; }
set +e
python3 scripts/measure/ui-edit-to-see.py --out "$out" "$@" 2>&1 | while IFS= read -r line; do
  printf '%s\n' "$line"
  if [[ "$line" == RECORD-START && -n "$rec_ready" ]]; then
    python3 scripts/measure/launch_reveal_record.py record "$out/video" 300 >"$out/rec.log" 2>&1 &
    echo $! >"$out/rec.pid"
  elif [[ "$line" == RECORD-STOP && -f "$out/rec.pid" ]]; then
    kill -TERM "$(cat "$out/rec.pid")" 2>/dev/null || true
  fi
done
status=${PIPESTATUS[0]}
set -e
[[ -f "$out/rec.pid" ]] && { rec_pid="$(cat "$out/rec.pid")"; sleep 3; }
video="$(sed -n 's/^VIDEO //p' "$out/rec.log" 2>/dev/null | tail -1)"
if [[ -n "$video" && -s "$video" ]]; then
  [[ "$video" == "$out"/* ]] || cp "$video" "$out/video/"
  echo "ui-edit-to-see: video $(basename "$video")"
fi
exit "$status"
