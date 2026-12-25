#!/usr/bin/env bash
# Xcode "Bundle optchat-chief" phase for cmux-next: copies the OptChat Chief
# brain host into Contents/Resources/bin/optchat-chief, from
# CMUX_NEXT_OPTCHAT_CHIEF_BIN or the commit-addressed cache that
# build-optchat-chief.sh fills on CI and fleet builds. It never runs Cargo.
#
# A build without the binary is still a valid build: Home works and the Chief
# does not answer. Debug builds take the commit-addressed cache. A Release
# build carries it only when CMUX_NEXT_OPTCHAT_CHIEF_BIN names the binary: the
# nightly-next build sets it (its sign step signs every Mach-O in Resources/bin
# with the app's Developer ID and hardened runtime); release and RC builds do
# not, and the app starts it only on DEV and NIGHTLY (HomeBrainHost.swift).
# CMUX_NEXT_REQUIRE_OPTCHAT_CHIEF=1 (fleet reloads, nightly-next) turns a
# missing binary into an error.
set -euo pipefail

repo_root="${SRCROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
dest_dir="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/bin"
dest="$dest_dir/optchat-chief"
stamp="${TARGET_TEMP_DIR:-$TARGET_BUILD_DIR}/bundle-optchat-chief.stamp"
on_exit() {
  status=$?
  if (( status == 0 )); then
    mkdir -p "$(dirname "$stamp")"
    printf 'completed\n' > "$stamp"
  fi
  exit "$status"
}
trap on_exit EXIT
rm -f "$stamp"
clear_outputs() {
  rm -f "$dest" "$dest.version"
  rm -rf "$dest_dir/chief-codex"
}

src="${CMUX_NEXT_OPTCHAT_CHIEF_BIN:-}"
if [[ "${CONFIGURATION:-Debug}" == Release* && -z "$src" ]]; then
  clear_outputs
  echo "optchat-chief: not bundled in this ${CONFIGURATION} build (CMUX_NEXT_OPTCHAT_CHIEF_BIN is unset)"
  exit 0
fi
if [[ -z "$src" ]]; then
  src="$({ "$repo_root/scripts/cmux-next/build-optchat-chief.sh" --cached-only --print-path; } 2>/dev/null || true)"
fi
if [[ -z "$src" || ! -f "$src" ]]; then
  clear_outputs
  if [[ "${CMUX_NEXT_REQUIRE_OPTCHAT_CHIEF:-}" == 1 ]]; then
    echo "error: no optchat-chief binary for this build; run scripts/cmux-next/build-optchat-chief.sh on CI or the fleet" >&2
    exit 1
  fi
  echo "warning: optchat-chief not bundled (no cached build for this commit); the Home Chief will not answer" >&2
  exit 0
fi
/usr/bin/file -b "$src" | grep -q 'Mach-O' || { clear_outputs; echo "error: optchat-chief source is not a Mach-O executable: $src" >&2; exit 1; }
if command -v lipo >/dev/null 2>&1 && [[ -n "${ARCHS:-}" ]]; then
  actual="$(lipo -archs "$src")"
  for expected in $ARCHS; do
    [[ " $actual " == *" $expected "* ]] || { clear_outputs; echo "error: optchat-chief has '$actual', the app needs '$ARCHS'" >&2; exit 1; }
  done
fi
mkdir -p "$dest_dir"
if [[ -x "$dest" && ! -L "$dest" ]] && cmp -s "$src" "$dest"; then
  echo "optchat-chief: unchanged ($src)"
else
  # Remove first: overwriting a Mach-O in place invalidates its signature and
  # the kernel SIGKILLs the next launch.
  rm -f "$dest"
  cp "$src" "$dest"
  chmod 755 "$dest"
  echo "bundled optchat-chief from $src"
fi
if [[ -f "$src.ref" ]]; then
  if [[ ! -f "$dest.version" || -L "$dest.version" ]] || ! cmp -s "$src.ref" "$dest.version"; then
    rm -f "$dest.version"
    cp -f "$src.ref" "$dest.version"
  fi
else
  rm -f "$dest.version"
fi

# The Chief's codex (the cmux codex fork) beside it, in its own directory so
# it never shadows the user's `codex` on a PATH that holds Resources/bin.
# DEV builds only for now: a Release (nightly) build needs the helper signing
# to reach bin/chief-codex/ first, and shipping the private fork in a public
# release is a separate step. A missing copy is a warning: the Chief then
# runs the PATH codex.
if [[ "${CONFIGURATION:-Debug}" != Release* ]]; then
  if codex_dir="$("$repo_root/scripts/cmux-next/fetch-chief-codex.sh" 2>&1)" && [[ -d "$codex_dir" ]]; then
    if [[ -L "$dest_dir/chief-codex" || ( -e "$dest_dir/chief-codex" && ! -d "$dest_dir/chief-codex" ) ]]; then
      rm -rf "$dest_dir/chief-codex"
    fi
    mkdir -p "$dest_dir/chief-codex"
    for existing in "$dest_dir/chief-codex"/* "$dest_dir/chief-codex"/.*; do
      [[ -e "$existing" || -L "$existing" ]] || continue
      base="$(basename "$existing")"
      case "$base" in
        .|..|codex|codex-code-mode-host|codex-responses-api-proxy) ;;
        *) rm -rf "$existing" ;;
      esac
    done
    codex_updated=0
    for b in codex codex-code-mode-host codex-responses-api-proxy; do
      if [[ ! -f "$codex_dir/$b" ]]; then
        rm -rf "$dest_dir/chief-codex"
        echo "error: missing Chief codex binary: $codex_dir/$b" >&2
        exit 1
      fi
      target="$dest_dir/chief-codex/$b"
      if ! { [[ -x "$target" && ! -L "$target" ]] && cmp -s "$codex_dir/$b" "$target"; }; then
        rm -f "$target"
        cp "$codex_dir/$b" "$target"
        chmod 755 "$target"
        codex_updated=1
      fi
    done
    if (( codex_updated )); then
      echo "bundled the Chief's codex from $codex_dir"
    else
      echo "Chief's codex: unchanged ($codex_dir)"
    fi
  else
    rm -rf "$dest_dir/chief-codex"
    echo "warning: the Chief's codex is not bundled ($codex_dir); codex Chief sessions run the PATH codex" >&2
  fi
else
  rm -rf "$dest_dir/chief-codex"
fi
