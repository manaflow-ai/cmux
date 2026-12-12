#!/usr/bin/env bash
# Restore the rolling name locally before existing signature and digest gates.
set -euo pipefail
mode="${1:?check or restore}"
dir="${2:?artifact directory}"
prefix="${3:?DMG prefix}"
variant="${4:?variant}"
build="${5:?build number}"
[[ "$prefix" =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]*$ && "$build" =~ ^[0-9]+$ ]] || exit 2
case "$variant" in arm64|x86_64|universal) ;; *) exit 2 ;; esac
[ -d "$dir" ] && [ ! -L "$dir" ] || exit 2
canonical="$dir/$prefix-$variant-$build.dmg"
alias="$dir/$prefix-$variant.dmg"
regular() { [ -f "$1" ] && [ ! -L "$1" ]; }
case "$mode" in
  check)
    regular "$alias" && regular "$canonical" && cmp -s "$alias" "$canonical" || {
      echo "RC DMG aliases are missing or differ" >&2; exit 1;
    }
    printf 'exclude=!%s\n' "${alias#./}" >> "${GITHUB_OUTPUT:?missing output path}"
    ;;
  restore)
    if [ -e "$alias" ] || [ -L "$alias" ]; then
      regular "$alias" || exit 1
      exit 0  # Legacy artifact: leave both files for the existing verifier.
    fi
    regular "$canonical" || { echo "Missing exact RC DMG: $canonical" >&2; exit 1; }
    ln "$canonical" "$alias"
    ;;
  *) exit 2 ;;
esac
