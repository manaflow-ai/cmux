set -u
OUT="${FAST_CHECKS_OUT:-$PWD/out}"; mkdir -p "$OUT"
ROOT="$PWD"; CAPD="$ROOT/webviews/.capture-77510"
CAPD_COPY=$(mktemp -d); cp -R "$CAPD"/. "$CAPD_COPY"/
command -v google-chrome chromium chromium-browser 2>/dev/null; ldconfig -p 2>/dev/null | grep -c "libnss3\|libatk-1\|libgbm" || true
(cd webviews && (bunx playwright install chromium 2>&1 | tail -3)) || true
echo "== snapshot: $(git log -1 --format='%H %s')"
python3 "$CAPD_COPY/regen-schema-text.py" schemas/settings/settings-schema.json || exit 4
cd webviews
CMUX_CAPTURE_BUILD=1 bun scripts/gallery/capture-states.mjs "$CAPD_COPY/spec.json" "$OUT/after" || echo "after capture exit $?"
cd "$ROOT"
git checkout -- schemas/settings/settings-schema.json
git apply --binary "$CAPD_COPY/to-before.patch" || { echo "patch to before failed"; exit 3; }
grep -c 'Bypass permissions' webviews/src/agent-session/acpmux/PermissionCard.gallery.tsx
cd webviews
CMUX_CAPTURE_BUILD=1 bun scripts/gallery/capture-states.mjs "$CAPD_COPY/spec.json" "$OUT/before" || echo "before capture exit $?"
ls -R "$OUT" | head -60
test -n "$(ls "$OUT"/after/*/*.png "$OUT"/before/*/*.png 2>/dev/null)"
