#!/usr/bin/env bash
# Fails when engine/ still reaches or names the upstream project it was copied from.
#
#   scripts/check-engine-no-upstream.sh [engine-dir]
#
# Patterns (PLAN.md, "Naming table"): upstream domains (t3.codes, t3.tools, t3.chat,
# ping.gg), the upstream GitHub owner (pingdotgg), the upstream package scope (@t3tools),
# env prefix (T3CODE_), URL scheme (t3code://), and any analytics project key (phc_...)
# other than cmux's own. The MIT notice files (engine/LICENSE, engine/UPSTREAM.md) are the
# only files allowed to name upstream. Vendored third-party patches (engine/patches/) and the rename tool
# (engine/scripts/port-upstream/, which must name what it renames) are not scanned.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENGINE="${1:-$ROOT/engine}"
[[ -d "$ENGINE" ]] || { echo "check-engine-no-upstream: no $ENGINE" >&2; exit 2; }
command -v rg >/dev/null || { echo "check-engine-no-upstream: ripgrep (rg) is required" >&2; exit 2; }

CMUX_KEY='phc_opOVu7oFzR9wD3I6ZahFGOV2h3mqGpl5EHyQvmHciDP'
PATTERN='t3\.codes|t3\.tools|t3\.chat\b|ping\.gg|pingdotgg|@t3tools|T3CODE_|t3code://|phc_[A-Za-z0-9]{20,}'

EXCLUDES=(
  --glob '!LICENSE'
  --glob '!UPSTREAM.md'
  --glob '!patches/**'
  --glob '!scripts/port-upstream/**'
  --glob '!node_modules/**'
  --glob '!**/node_modules/**'
  --glob '!**/dist/**'
  --glob '!out/**'
)

hits="$(cd "$ENGINE" && rg -n --hidden --pcre2 "${EXCLUDES[@]}" "$PATTERN" . \
  | rg -v --fixed-strings "$CMUX_KEY" || true)"
# A line can carry cmux's key and an upstream URL; rescan those lines without the key.
keyed="$(cd "$ENGINE" && rg -n --hidden --pcre2 "${EXCLUDES[@]}" --fixed-strings "$CMUX_KEY" . || true)"
if [[ -n "$keyed" ]]; then
  more="$(printf '%s\n' "$keyed" | sed "s/$CMUX_KEY//g" | rg --pcre2 "$PATTERN" || true)"
  [[ -n "$more" ]] && hits="$(printf '%s\n%s' "$hits" "$more")"
fi

if [[ -n "${hits//[$'\n ']/}" ]]; then
  echo "check-engine-no-upstream: engine/ still names or reaches upstream:" >&2
  printf '%s\n' "$hits" | sed '/^$/d' >&2
  echo "check-engine-no-upstream: $(printf '%s\n' "$hits" | sed '/^$/d' | wc -l | tr -d ' ') hit(s)" >&2
  exit 1
fi
echo "check-engine-no-upstream: ok ($ENGINE)"
