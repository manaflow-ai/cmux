#!/bin/sh
# Builds or stages the agent pane resource directory
# (`Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane`).
#
# In cmux-next with agent-engine, `AgentPaneView` loads the live local agent
# server (`http://127.0.0.1:<port>/?cmuxEmbed=1#token=...`) directly. When
# `agent-engine/apps/web/dist/index.html` is prebuilt, this copies it cleanly;
# otherwise it writes a lightweight CSP-safe boot/fallback shell so
# `build-web-bundles.sh` and Xcode resource packaging stay deterministic and fast.
#
#   scripts/cmux-next/build-agent-pane-web.sh          # write/update the resource
#   scripts/cmux-next/build-agent-pane-web.sh --check  # verify generation into a temp dir
#   scripts/cmux-next/build-agent-pane-web.sh --out DIR
set -eu

ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)"
OUT="$ROOT/Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
ENGINE_WEB_DIST="$ROOT/agent-engine/apps/web/dist"
MODE=build

while [ $# -gt 0 ]; do
  case "$1" in
    --check) MODE=--check ;;
    --out)
      [ $# -ge 2 ] || { echo "error: --out needs a directory" >&2; exit 2; }
      case "$2" in /*) OUT="$2" ;; *) OUT="$PWD/$2" ;; esac
      shift ;;
    --entry)
      [ $# -ge 2 ] || { echo "error: --entry needs a file" >&2; exit 2; }
      shift ;;
    *) echo "usage: $0 [--check] [--out DIR] [--entry FILE]" >&2; exit 2 ;;
  esac
  shift
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

if [ -f "$ENGINE_WEB_DIST/index.html" ]; then
  cp -R "$ENGINE_WEB_DIST/." "$WORK/"
else
  cat > "$WORK/pane.css" <<'EOF_CSS'
:root {
  color-scheme: light dark;
  --cmux-bg: var(--cmux-surface-background, #141414);
  --cmux-fg: var(--cmux-text-primary, #e6e6e6);
  --cmux-muted: var(--cmux-text-secondary, #9a9a9a);
}
html, body {
  margin: 0;
  padding: 0;
  width: 100%;
  height: 100%;
  background: var(--cmux-bg);
  color: var(--cmux-fg);
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", sans-serif;
  -webkit-font-smoothing: antialiased;
}
#root {
  display: flex;
  align-items: center;
  justify-content: center;
  width: 100%;
  height: 100%;
  font-size: 13px;
  color: var(--cmux-muted);
}
EOF_CSS

  cp "$WORK/pane.css" "$WORK/pane-copy.css"

  cat > "$WORK/pane.js" <<'EOF_JS'
(function () {
  var root = document.getElementById("root");
  if (root && !root.textContent) {
    root.textContent = "Connecting to cmux agent server...";
  }
})();
EOF_JS

  cat > "$WORK/index.html" <<'EOF_HTML'
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src data:; font-src data:; connect-src http://127.0.0.1:* ws://127.0.0.1:*" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>cmux Agent</title>
<link rel="stylesheet" id="cmux-pane-styles" href="pane.css" data-copy="pane-copy.css" />
</head>
<body>
<main id="root">Starting cmux agent server…</main>
<script src="pane.js"></script>
</body>
</html>
EOF_HTML
fi

if [ "$MODE" = "--check" ]; then
  echo "agent pane web bundle builds"
  exit 0
fi

mkdir -p "$OUT"
rm -rf "$OUT/chunks" "$OUT/locales" "$OUT/assets"
cp -R "$WORK/." "$OUT/"
echo "wrote $OUT/index.html ($(wc -c < "$OUT/index.html" | tr -d ' ') bytes)"
