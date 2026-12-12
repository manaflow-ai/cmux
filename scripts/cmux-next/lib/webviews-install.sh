# shellcheck shell=sh
# webviews_install [DIR]: `bun install --frozen-lockfile` in DIR (default: the
# current folder), forced (--force) when DIR's bun.lock or package.json differs
# from the one node_modules was last installed from. A plain install over an
# older node_modules can leave it stale: a warm slot's Debug build then built
# the memory inspector page with old packages ("generated file is stale", and a
# warning for fflate at webviews/package.json:100) while a fresh install was
# current. The key is written into node_modules, so a deleted node_modules or a
# checkout that never ran this installs from scratch.
webviews_install() {
  _wi_dir="${1:-.}"
  _wi_key="$(cat "$_wi_dir/bun.lock" "$_wi_dir/package.json" 2>/dev/null | cksum | cut -d' ' -f1-2)"
  _wi_stamp="$_wi_dir/node_modules/.cmux-install-key"
  if [ -d "$_wi_dir/node_modules" ] && [ "$(cat "$_wi_stamp" 2>/dev/null)" != "$_wi_key" ]; then
    (cd "$_wi_dir" && bun install --frozen-lockfile --force) || return 1
  else
    (cd "$_wi_dir" && bun install --frozen-lockfile) || return 1
  fi
  printf '%s\n' "$_wi_key" > "$_wi_stamp"
}
