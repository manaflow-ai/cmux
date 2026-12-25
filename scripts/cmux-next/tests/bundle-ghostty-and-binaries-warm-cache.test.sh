#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Warm-build caching for bundle-ghostty-resources.sh, bundle-optchat-chief.sh,
# and bundle-mobile-host.sh: verifies unchanged reruns skip rsync/copy work
# (proven against read-only outputs and inode checks), keep cache keys outside
# the app bundle, rewrite Xcode phase stamps, invalidate on every source or
# output change, and fail closed (clearing stale outputs) on skip/error.
# Runs on Linux and macOS.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
TMP="$(mktemp -d)"
cleanup() {
  chmod -R u+w "$TMP" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

fail() { printf 'FAIL: %s\n%s\n' "$1" "${2:-}" >&2; exit 1; }
inode_of() { python3 -I -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$1"; }

make_macho() {
  local path="$1" tag="$2"
  printf '\xcf\xfa\xed\xfe\x0c\x00\x00\x01\x00\x00\x00\x00\x02\x00\x00\x00' > "$path"
  printf '%s' "$tag" >> "$path"
  head -c 4080 /dev/zero >> "$path"
  chmod 755 "$path"
}

# ---------------------------------------------------------------------------
# 1. bundle-ghostty-resources.sh: cold sync, read-only warm hit, invalidation
# ---------------------------------------------------------------------------
gh="$TMP/ghostty"
mkdir -p "$gh/src/Resources/ghostty/themes"          "$gh/src/Resources/ghostty/terminfo/78"          "$gh/src/Resources/cmux-themes"          "$gh/src/Resources/terminfo-overlay/78"          "$gh/src/Resources/shell-integration"          "$gh/src/Resources/cmux-cli-path"          "$gh/src/ghostty-next/src/shell-integration"          "$gh/build/cmux.app/Contents/Resources"          "$gh/temp"

printf 'theme-v1\n' > "$gh/src/Resources/ghostty/themes/Default Theme"
printf 'cmux-theme-v1\n' > "$gh/src/Resources/cmux-themes/Cmux Dark"
printf 'base-ti\n' > "$gh/src/Resources/ghostty/terminfo/78/xterm-ghostty"
printf 'overlay-ti-v1\n' > "$gh/src/Resources/terminfo-overlay/78/xterm-256color"
printf 'ghostty-si-v1\n' > "$gh/src/ghostty-next/src/shell-integration/zsh"
printf 'cmux-si-v1\n' > "$gh/src/Resources/shell-integration/init.zsh"
printf 'cli-path-v1\n' > "$gh/src/Resources/cmux-cli-path/cmux"

gh_res="$gh/build/cmux.app/Contents/Resources"
gh_stamp="$gh/temp/bundle-ghostty-resources.stamp"
gh_key="$gh/temp/bundle-ghostty-resources.input-key"

run_ghostty() {
  env -i PATH=/usr/bin:/bin HOME="$gh" TMPDIR="$gh"     SRCROOT="$gh/src" TARGET_BUILD_DIR="$gh/build" TARGET_TEMP_DIR="$gh/temp"     UNLOCALIZED_RESOURCES_FOLDER_PATH="cmux.app/Contents/Resources"     /bin/bash "$ROOT/scripts/cmux-next/bundle-ghostty-resources.sh" 2>&1
}

out="$(run_ghostty)"
[[ "$out" == *"bundled Ghostty resources into"* ]] || fail "ghostty cold run did not bundle" "$out"
[[ -f "$gh_stamp" && -f "$gh_key" ]] || fail "ghostty stamp or key missing"
[[ ! -e "$gh_res/bundle-ghostty-resources.input-key" ]] || fail "ghostty input key leaked into app bundle"
[[ "$(cat "$gh_res/ghostty/themes/Cmux Dark")" == "cmux-theme-v1" ]] || fail "cmux-theme not copied"
[[ "$(cat "$gh_res/terminfo/78/xterm-256color")" == "overlay-ti-v1" ]] || fail "terminfo-overlay not copied"

# Warm unchanged rerun: make output tree read-only so any rsync/rm/write fails.
rm -f "$gh_stamp"
chmod -R a-w "$gh_res"
out="$(run_ghostty)"
[[ "$out" == *"Ghostty resources: unchanged"* ]] || fail "ghostty warm run did not hit cache" "$out"
[[ -f "$gh_stamp" ]] || fail "ghostty warm run did not rewrite Xcode stamp"
chmod -R u+w "$gh_res"

# Editing a cmux-theme invalidates cache and updates output.
printf 'cmux-theme-v2\n' > "$gh/src/Resources/cmux-themes/Cmux Dark"
out="$(run_ghostty)"
[[ "$out" == *"bundled Ghostty resources into"* ]] || fail "cmux-theme edit did not invalidate cache" "$out"
[[ "$(cat "$gh_res/ghostty/themes/Cmux Dark")" == "cmux-theme-v2" ]] || fail "cmux-theme v2 not synced"

# Editing terminfo-overlay invalidates cache and updates output.
printf 'overlay-ti-v2\n' > "$gh/src/Resources/terminfo-overlay/78/xterm-256color"
out="$(run_ghostty)"
[[ "$out" == *"bundled Ghostty resources into"* ]] || fail "terminfo-overlay edit did not invalidate cache" "$out"
[[ "$(cat "$gh_res/terminfo/78/xterm-256color")" == "overlay-ti-v2" ]] || fail "terminfo-overlay v2 not synced"

# Replacing an output directory with a flat file invalidates output_sig and restores the directory.
rm -rf "$gh_res/cmux-cli-path"
printf 'flat-placeholder' > "$gh_res/cmux-cli-path"
out="$(run_ghostty)"
[[ "$out" == *"bundled Ghostty resources into"* && -d "$gh_res/cmux-cli-path" && -f "$gh_res/cmux-cli-path/cmux" ]]   || fail "flat-file tampering did not invalidate and restore cmux-cli-path" "$out"

# Empty source subdir works cleanly (no xargs empty-input failure on macOS or Linux).
rm -f "$gh/src/Resources/cmux-cli-path/cmux"
out="$(run_ghostty)"
[[ "$out" == *"bundled Ghostty resources into"* && ! -e "$gh_res/cmux-cli-path/cmux" ]]   || fail "empty source subdir failed to sync" "$out"
chmod -R a-w "$gh_res"
out="$(run_ghostty)"
[[ "$out" == *"Ghostty resources: unchanged"* ]] || fail "empty source subdir warm hit failed" "$out"
chmod -R u+w "$gh_res"

echo "ok bundle-ghostty-resources.sh warm cache"

# ---------------------------------------------------------------------------
# 2. bundle-optchat-chief.sh: warm reuse (chief + codex), invalidation, clear
# ---------------------------------------------------------------------------
ch="$TMP/chief"
mkdir -p "$ch/repo/scripts/cmux-next" "$ch/codex" "$ch/build/cmux.app/Contents/Resources" "$ch/temp"
cp "$ROOT/scripts/cmux-next/bundle-optchat-chief.sh" "$ch/repo/scripts/cmux-next/"
printf '#!/usr/bin/env bash\necho %q\n' "$ch/codex" > "$ch/repo/scripts/cmux-next/fetch-chief-codex.sh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$ch/repo/scripts/cmux-next/build-optchat-chief.sh"
chmod 755 "$ch/repo/scripts/cmux-next/"*.sh

make_macho "$ch/optchat-chief" "chief-v1"
printf 'ref-v1\n' > "$ch/optchat-chief.ref"
for b in codex codex-code-mode-host codex-responses-api-proxy; do
  make_macho "$ch/codex/$b" "$b-v1"
done

ch_bin="$ch/build/cmux.app/Contents/Resources/bin"
ch_dest="$ch_bin/optchat-chief"
ch_stamp="$ch/temp/bundle-optchat-chief.stamp"

run_chief() {
  env -i PATH=/usr/bin:/bin HOME="$ch" TMPDIR="$ch" CONFIGURATION="${CFG:-Debug}"     SRCROOT="$ch/repo" TARGET_BUILD_DIR="$ch/build" TARGET_TEMP_DIR="$ch/temp"     UNLOCALIZED_RESOURCES_FOLDER_PATH="cmux.app/Contents/Resources"     CMUX_NEXT_OPTCHAT_CHIEF_BIN="${CHIEF_BIN-$ch/optchat-chief}"     /bin/bash "$ch/repo/scripts/cmux-next/bundle-optchat-chief.sh" 2>&1
}

out="$(run_chief)"
[[ "$out" == *"bundled optchat-chief from"* && "$out" == *"bundled the Chief's codex from"* ]]   || fail "chief cold run did not bundle both chief and codex" "$out"
[[ -f "$ch_stamp" && -x "$ch_dest" && "$(cat "$ch_dest.version")" == "ref-v1" ]]   || fail "chief cold outputs missing" "$out"
chief_ino="$(inode_of "$ch_dest")"
codex_ino="$(inode_of "$ch_bin/chief-codex/codex")"

# Warm unchanged rerun against read-only bin dir: skips copies, preserves inodes, rewrites stamp.
rm -f "$ch_stamp"
chmod -R a-w "$ch_bin"
out="$(run_chief)"
[[ "$out" == *"optchat-chief: unchanged"* && "$out" == *"Chief's codex: unchanged"* ]]   || fail "chief warm run did not skip copies" "$out"
[[ -f "$ch_stamp" ]] || fail "chief warm run did not rewrite stamp"
[[ "$(inode_of "$ch_dest")" == "$chief_ino" && "$(inode_of "$ch_bin/chief-codex/codex")" == "$codex_ino" ]]   || fail "chief warm run replaced inodes"
chmod -R u+w "$ch_bin"

# Stray file in chief-codex is removed without re-copying unchanged codex binaries.
printf 'stale' > "$ch_bin/chief-codex/stray-file"
out="$(run_chief)"
[[ ! -e "$ch_bin/chief-codex/stray-file" && "$(inode_of "$ch_bin/chief-codex/codex")" == "$codex_ino" ]]   || fail "stray file cleanup failed or unnecessarily replaced codex" "$out"

# Updating chief binary + one codex binary + removing .ref updates only what changed.
make_macho "$ch/optchat-chief" "chief-v2"
rm -f "$ch/optchat-chief.ref"
make_macho "$ch/codex/codex" "codex-v2"
host_ino="$(inode_of "$ch_bin/chief-codex/codex-code-mode-host")"
out="$(run_chief)"
[[ "$out" == *"bundled optchat-chief from"* && "$out" == *"bundled the Chief's codex from"* ]]   || fail "chief/codex update did not re-bundle" "$out"
[[ ! -e "$ch_dest.version" ]] || fail "stale optchat-chief.version was not removed"
[[ "$(inode_of "$ch_bin/chief-codex/codex-code-mode-host")" == "$host_ino" ]]   || fail "unchanged sibling codex binary was needlessly replaced"

# Release build with binary removes chief-codex; Release without binary clears optchat-chief too.
out="$(CFG=Release run_chief)"
[[ -x "$ch_dest" && ! -e "$ch_bin/chief-codex" ]] || fail "Release with bin kept chief-codex" "$out"
out="$(CFG=Release CHIEF_BIN="" run_chief)"
[[ ! -e "$ch_dest" && ! -e "$ch_dest.version" && ! -e "$ch_bin/chief-codex" ]]   || fail "Release without bin failed to clear outputs" "$out"

echo "ok bundle-optchat-chief.sh warm cache"

# ---------------------------------------------------------------------------
# 3. bundle-mobile-host.sh: warm reuse, invalidation, fail-closed clear
# ---------------------------------------------------------------------------
mh="$TMP/mobile"
mkdir -p "$mh/repo/scripts/cmux-next" "$mh/build/cmux.app/Contents/Resources" "$mh/temp"
cp "$ROOT/scripts/cmux-next/bundle-mobile-host.sh" "$mh/repo/scripts/cmux-next/"
printf '#!/usr/bin/env bash\nexit 1\n' > "$mh/repo/scripts/cmux-next/build-mobile-host.sh"
chmod 755 "$mh/repo/scripts/cmux-next/"*.sh

make_macho "$mh/cmux-mobile-host" "mobile-v1"
printf 'mref-v1\n' > "$mh/cmux-mobile-host.ref"

mh_bin="$mh/build/cmux.app/Contents/Resources/bin"
mh_dest="$mh_bin/cmux-mobile-host"
mh_stamp="$mh/temp/bundle-mobile-host.stamp"

run_mobile() {
  env -i PATH=/usr/bin:/bin HOME="$mh" TMPDIR="$mh" CONFIGURATION="${CFG:-Debug}"     SRCROOT="$mh/repo" TARGET_BUILD_DIR="$mh/build" TARGET_TEMP_DIR="$mh/temp"     UNLOCALIZED_RESOURCES_FOLDER_PATH="cmux.app/Contents/Resources"     CMUX_NEXT_MOBILE_HOST_BIN="${MOBILE_BIN-$mh/cmux-mobile-host}"     /bin/bash "$mh/repo/scripts/cmux-next/bundle-mobile-host.sh" 2>&1
}

out="$(run_mobile)"
[[ "$out" == *"bundled cmux-mobile-host from"* && -x "$mh_dest" && "$(cat "$mh_dest.version")" == "mref-v1" ]]   || fail "mobile cold run failed" "$out"
mh_ino="$(inode_of "$mh_dest")"

# Warm unchanged rerun against read-only bin dir: skips copy, preserves inode, rewrites stamp.
rm -f "$mh_stamp"
chmod -R a-w "$mh_bin"
out="$(run_mobile)"
[[ "$out" == *"cmux-mobile-host: unchanged"* && -f "$mh_stamp" && "$(inode_of "$mh_dest")" == "$mh_ino" ]]   || fail "mobile warm run did not skip copy or preserve inode" "$out"
chmod -R u+w "$mh_bin"

# Updated binary + changed .ref updates cleanly.
make_macho "$mh/cmux-mobile-host" "mobile-v2"
printf 'mref-v2\n' > "$mh/cmux-mobile-host.ref"
out="$(run_mobile)"
[[ "$out" == *"bundled cmux-mobile-host from"* && "$(cat "$mh_dest.version")" == "mref-v2" ]]   || fail "mobile update failed" "$out"

# Release without binary clears outputs cleanly.
out="$(CFG=Release MOBILE_BIN="" run_mobile)"
[[ ! -e "$mh_dest" && ! -e "$mh_dest.version" ]] || fail "mobile Release skip did not clear outputs" "$out"

echo "ok bundle-mobile-host.sh warm cache"
echo "PASS: bundle-ghostty-resources.sh, bundle-optchat-chief.sh, and bundle-mobile-host.sh warm caches"
