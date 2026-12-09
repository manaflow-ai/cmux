set -u
OUT="${FAST_CHECKS_OUT:-$PWD/out}"; mkdir -p "$OUT"
cd webviews
SPEC="$PWD/.capture-77509/spec.json"; CAP="$PWD/scripts/gallery/capture-states.mjs"
echo "== after: $(git log -1 --format=%H%n%s | head -3)"
CMUX_CAPTURE_BUILD=1 bun "$CAP" "$SPEC" "$OUT/after" || echo "after capture exit $?"
cd ..
git fetch -q --depth=1 origin 59e32795f3a724f360b7b6e689020b005c8933a1 || git fetch -q origin feat-cmux-next
git worktree add -f "$PWD/../before-77509" 59e32795f3a724f360b7b6e689020b005c8933a1 || exit 3
cd ../before-77509/webviews
(bun install --frozen-lockfile || bun install) >/dev/null 2>&1 || echo "bun install failed"
CMUX_CAPTURE_BUILD=1 bun scripts/gallery/capture-states.mjs "$SPEC" "$OUT/before" || echo "before capture exit $?"
ls -R "$OUT" | head -50
test -n "$(ls "$OUT"/after/*/*.png "$OUT"/before/*/*.png 2>/dev/null)"
