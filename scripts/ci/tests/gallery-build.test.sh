#!/usr/bin/env bash
# gallery-build.sh builds the gallery into CMUX_GALLERY_OUT_DIR, keeps it when the pages build fails, and fails when
# the gallery build writes no index.html. A fake bun and a fake checkout stand in.
set -euo pipefail
if [[ $OSTYPE == darwin* ]] && ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 501)); then BASH_COMPAT=50; fi

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*"; exit 1; }

co="$tmp/co"
mkdir -p "$co/scripts/ci" "$co/scripts/cmux-next" "$co/webviews" "$tmp/bin"
cp "$here/../gallery-build.sh" "$co/scripts/ci/gallery-build.sh"
# shellcheck disable=SC2016 # the fake's own $* and $LOG
printf '#!/usr/bin/env bash\necho "install $*" >> "$LOG"\n' > "$co/scripts/ci/bun-install.sh"
cat > "$tmp/bin/bun" <<'B'
#!/usr/bin/env bash
echo "bun $* out=${CMUX_GALLERY_OUT_DIR:-} best=${CMUX_STRINGS_BEST_EFFORT:-}" >> "$LOG"
[ "${FAKE_NO_INDEX:-}" = 1 ] || echo '<html>gallery</html>' > "$CMUX_GALLERY_OUT_DIR/index.html"
B
chmod +x "$tmp/bin/bun"
cat > "$co/scripts/cmux-next/build-pages-web.sh" <<'P'
#!/bin/sh
[ "${FAKE_PAGES_FAIL:-}" = 1 ] && exit 3
mkdir -p "$2/home-channels" && echo page > "$2/home-channels/index.html"
P
export LOG="$tmp/log" CMUX_GALLERY_BUN="$tmp/bin/bun"

# 1. Gallery and pages land in the out dir.
: > "$LOG"
CMUX_GALLERY_OUT_DIR="$tmp/out" bash "$co/scripts/ci/gallery-build.sh" >/dev/null 2>&1 || fail "a good build failed"
[ -f "$tmp/out/index.html" ] && [ -f "$tmp/out/home-channels/index.html" ] || fail "missing gallery or page: $(ls -R "$tmp/out")"
grep -q "bun run gallery:build out=$tmp/out best=1" "$LOG" || fail "gallery:build not run with the out dir: $(cat "$LOG")"
grep -q "install --frozen-lockfile" "$LOG" || fail "no frozen install: $(cat "$LOG")"

# 2. A stale file from an earlier build is gone; a failed pages build keeps the gallery.
echo stale > "$tmp/out/stale.html"
FAKE_PAGES_FAIL=1 CMUX_GALLERY_OUT_DIR="$tmp/out" bash "$co/scripts/ci/gallery-build.sh" >/dev/null 2>&1 || fail "a failed pages build failed the step"
[ -f "$tmp/out/index.html" ] && [ ! -e "$tmp/out/stale.html" ] || fail "stale file kept or gallery lost"

# 3. No index.html: the step fails.
if FAKE_NO_INDEX=1 CMUX_GALLERY_OUT_DIR="$tmp/out" bash "$co/scripts/ci/gallery-build.sh" >/dev/null 2>&1; then
  fail "a build with no index.html passed"
fi
echo "ok: gallery-build.sh"
