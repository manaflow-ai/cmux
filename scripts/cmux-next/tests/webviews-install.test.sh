#!/usr/bin/env bash
# webviews_install (scripts/cmux-next/lib/webviews-install.sh) reinstalls with
# --force when bun.lock or package.json changed since node_modules was last
# installed, or when node_modules predates the key (a warm slot's checkout), and
# installs plainly otherwise. The callers that build from webviews/ use it.
# A fake bun logs its arguments.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../../.." && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
fail() { printf 'webviews-install: %s\n' "$@" >&2; exit 1; }
mkdir -p "$TMP/bin" "$TMP/web"
cat > "$TMP/bin/bun" <<'BUN'
#!/bin/sh
mkdir -p node_modules
echo "$*" >> "$BUN_LOG"
BUN
chmod 755 "$TMP/bin/bun"
export PATH="$TMP/bin:$PATH" BUN_LOG="$TMP/bun.log"
: > "$BUN_LOG"
echo 'lock one' > "$TMP/web/bun.lock"; echo '{}' > "$TMP/web/package.json"
# shellcheck source=scripts/cmux-next/lib/webviews-install.sh
. "$ROOT/scripts/cmux-next/lib/webviews-install.sh"
last() { tail -1 "$BUN_LOG"; }

webviews_install "$TMP/web"
[[ "$(last)" == "install --frozen-lockfile" ]] || fail "a first install was not plain: $(last)"
webviews_install "$TMP/web"
[[ "$(last)" == "install --frozen-lockfile" ]] || fail "an unchanged lockfile forced a reinstall: $(last)"
echo 'lock two' > "$TMP/web/bun.lock"
webviews_install "$TMP/web"
[[ "$(last)" == "install --frozen-lockfile --force" ]] || fail "a changed bun.lock did not force a reinstall: $(last)"
webviews_install "$TMP/web"
[[ "$(last)" == "install --frozen-lockfile" ]] || fail "the install after a forced one forced again: $(last)"
echo '{"dependencies":{"fflate":"1"}}' > "$TMP/web/package.json"
webviews_install "$TMP/web"
[[ "$(last)" == "install --frozen-lockfile --force" ]] || fail "a changed package.json did not force a reinstall: $(last)"
# A node_modules installed before the key existed (every warm slot today).
rm "$TMP/web/node_modules/.cmux-install-key"
(cd "$TMP/web" && webviews_install)
[[ "$(last)" == "install --frozen-lockfile --force" ]] || fail "a node_modules with no key was trusted: $(last)"
# A failed install writes no key, so the next run forces again.
printf '#!/bin/sh\necho "$*" >> "$BUN_LOG"\nexit 1\n' > "$TMP/bin/bun"
echo 'lock three' > "$TMP/web/bun.lock"
if webviews_install "$TMP/web"; then fail "a failed install succeeded"; fi
grep -qx 'lock three' "$TMP/web/bun.lock"
[[ "$(cat "$TMP/web/node_modules/.cmux-install-key")" != "$(cat "$TMP/web/bun.lock" "$TMP/web/package.json" | cksum | cut -d' ' -f1-2)" ]] \
  || fail "a failed install wrote the key"

# Every script that installs webviews/ before a build goes through it.
for script in scripts/cmux-next/build-web-bundles.sh scripts/cmux-next/build-optchat-inspector-web.sh scripts/build-webviews-app.sh; do
  grep -q 'webviews_install' "$ROOT/$script" || fail "$script installs webviews/ without webviews_install"
  ! grep -Eq '^[^#]*\[ -d node_modules \] \|\| bun install' "$ROOT/$script" || fail "$script trusts any node_modules"
done
echo "webviews-install: ok"
