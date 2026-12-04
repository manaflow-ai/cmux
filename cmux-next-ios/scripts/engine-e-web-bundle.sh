#!/bin/sh
# Chat engine E (CmuxMobileKit/Sources/CmuxMobileAgentChat/Engines/E) shows the Mac's agent chat page
# (webviews/src/agent-session/acpmux) in a WKWebView. This puts that page into the app as agent-pane/ (beside
# the app's other resources), so it always ships inside the app and is never loaded from a server.
#
# The app target's build runs it (project.yml, Debug and Demo only; Release, TestFlight and App Store builds
# ship no page and the switch shows the current engine). The page comes from, in order:
#   1. this Mac's cache for the checkout's web bundle key (scripts/cmux-next/web-bundle-key.py --source),
#   2. the bundles CI published for that key (scripts/cmux-next/fetch-web-bundles.sh),
#   3. a build here (scripts/cmux-next/build-agent-pane-web.sh, bun from webviews/package.json's pin).
# None of them working is not a failed build: the app builds without the page and engine E falls back to the
# current engine (EngineEEntry), with a warning in the build log.
#
#   engine-e-web-bundle.sh            # in an Xcode build (TARGET_BUILD_DIR, UNLOCALIZED_RESOURCES_FOLDER_PATH)
#   engine-e-web-bundle.sh --out DIR  # write DIR/agent-pane (a check without Xcode)
set -u
ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
OUT=""
if [ "${1:-}" = "--out" ] && [ -n "${2:-}" ]; then
  OUT="$2"
else
  case "${CONFIGURATION:-}" in
    Debug | Demo) ;;
    *) exit 0 ;;
  esac
  OUT="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}"
fi
warn() { echo "warning: chat engine E: $*" >&2; }

# Fleet hosts keep their tools outside a step's HOME (cmux-next-ios-sim.sh appends the same).
PATH="$HOME/.bun/bin:$PATH:/opt/homebrew/bin:/usr/local/bin"
for pinned in /Users/Shared/cmux-build-fleet/tools/bun-*/bin /Users/Shared/cmux-build-fleet/tools/bun-*; do
  [ -x "$pinned/bun" ] && PATH="$pinned:$PATH"
done
export PATH

KEY="$(python3 -I "$ROOT/scripts/cmux-next/web-bundle-key.py" "$ROOT" --source 2>/dev/null)" || KEY=""
[ -n "$KEY" ] || { warn "no web bundle key for this checkout; the app ships without the chat page"; exit 0; }
CACHE="${CMUX_ENGINE_E_CACHE:-$HOME/Library/Caches/cmux-engine-e}/$KEY"
PAGE="$CACHE/agent-pane"

if [ ! -f "$PAGE/index.html" ]; then
  mkdir -p "$CACHE"
  WORK="$(mktemp -d "$CACHE/.work.XXXXXX")"
  trap 'rm -rf "$WORK"' EXIT
  if "$ROOT/scripts/cmux-next/fetch-web-bundles.sh" --key "$KEY" --out "$WORK/fetched" >/dev/null 2>&1 &&
    [ -f "$WORK/fetched/Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/index.html" ]; then
    mv "$WORK/fetched/Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane" "$WORK/agent-pane"
  elif command -v bun >/dev/null 2>&1 && "$ROOT/scripts/check-webviews-bun-version.sh" --quiet; then
    if ! "$ROOT/scripts/cmux-next/build-agent-pane-web.sh" --out "$WORK/agent-pane" >"$WORK/build.log" 2>&1; then
      tail -20 "$WORK/build.log" >&2
      warn "the chat page did not build; the app ships without it"
      exit 0
    fi
  else
    warn "no published bundle for key $KEY and no bun $(sed -n 's/.*"bun@\([0-9.]*\)".*/\1/p' "$ROOT/webviews/package.json" | head -1)+ here; the app ships without the chat page"
    exit 0
  fi
  [ -f "$WORK/agent-pane/index.html" ] || { warn "the chat page has no index.html; the app ships without it"; exit 0; }
  rm -rf "$PAGE"
  mv "$WORK/agent-pane" "$PAGE"
fi

mkdir -p "$OUT"
rm -rf "$OUT/agent-pane"
cp -R "$PAGE" "$OUT/agent-pane"
echo "chat engine E: agent-pane/ ($(du -sk "$OUT/agent-pane" | cut -f1) KB, key ${KEY%"${KEY#????????????}"}) in $OUT"
