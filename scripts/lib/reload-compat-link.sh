#!/usr/bin/env bash
# Keep the tagged DerivedData compatibility link in the shared /tmp without
# replacing an entry another account owns. A fleet Mac can run several
# accounts at once, so a stale /tmp/cmux-<tag> must never make reload.sh fail
# while trying to remove it.

cmux_reload_compat_link() {
  local link="$1" target="$2" temp_dir temp_link
  [[ "$link" != "$target" ]] || return 0

  # Only replace a link this account owns. In particular, do not recurse into
  # or unlink a foreign directory, regular file, or symlink.
  if [[ -e "$link" || -L "$link" ]]; then
    if [[ ! -L "$link" ]] || ! cmux_reload_compat_link_owned "$link"; then
      echo "==> $link is not owned by this account; keeping it" >&2
      return 0
    fi
  fi

  # Put the temporary link beside its destination so the final rename is
  # atomic. mktemp provides exclusive creation even though /tmp is shared.
  temp_dir="$(mktemp -d "$(dirname "$link")/.cmux-compat-link.XXXXXX")" || {
    echo "==> could not stage the compatibility link at $link; keeping the existing entry" >&2
    return 0
  }
  temp_link="$temp_dir/link"
  if ! ln -s "$target" "$temp_link"; then
    rmdir "$temp_dir" 2>/dev/null || true
    echo "==> could not stage the compatibility link at $link; keeping the existing entry" >&2
    return 0
  fi

  # Recheck after staging. A concurrent reload may have installed a foreign
  # entry while this one was being prepared.
  if [[ -e "$link" || -L "$link" ]] && { [[ ! -L "$link" ]] || ! cmux_reload_compat_link_owned "$link"; }; then
    rm -f "$temp_link" 2>/dev/null || true
    rmdir "$temp_dir" 2>/dev/null || true
    echo "==> $link is not owned by this account; keeping it" >&2
    return 0
  fi

  # Perl's rename replaces a symlink itself, rather than following a symlink
  # to a directory as some mv implementations do. It also keeps the operation
  # a single directory-entry replacement after the ownership check.
  if ! perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$temp_link" "$link"; then
    rm -f "$temp_link" 2>/dev/null || true
    rmdir "$temp_dir" 2>/dev/null || true
    echo "==> could not replace the compatibility link at $link; keeping the existing entry" >&2
    return 0
  fi
  rmdir "$temp_dir" 2>/dev/null || true
}

cmux_reload_compat_link_owned() {
  local owner
  owner="$(perl -e 'my @stat = lstat($ARGV[0]); exit 1 unless @stat; print $stat[4]' "$1" 2>/dev/null)" || return 1
  [[ "$owner" == "$(id -u)" ]]
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  set -euo pipefail
  [[ $# -eq 2 ]] || { echo "usage: $0 LINK TARGET" >&2; exit 2; }
  cmux_reload_compat_link "$1" "$2"
fi
