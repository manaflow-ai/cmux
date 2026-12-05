#!/usr/bin/env bash
# Shared by the Xcode bundle phase and final-client metadata refresh. This
# writes only the alias and its metadata; it never changes companion binaries.

cmux_write_acpmux_alias() {
  local dest_dir="${1:?usage: cmux_write_acpmux_alias <bin-dir> <fallback-commit> [ref-file]}"
  local fallback_commit="${2-}" ref_file="${3:-}" source_kind commit
  mkdir -p "$dest_dir"
  rm -rf "$dest_dir/acpmux"
  ln -s cmux "$dest_dir/acpmux"

  source_kind="$(awk -F= '$1 == "source" { print $2; exit }' "$dest_dir/cmux-tui.version" 2>/dev/null || true)"
  commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$dest_dir/cmux-tui.version" 2>/dev/null || true)"
  [[ -n "$source_kind" ]] || source_kind="alias"
  [[ -n "$commit" ]] || commit="$fallback_commit"
  if [[ -n "$ref_file" && -f "$ref_file" ]]; then
    commit="$(awk -F= '$1 == "commit" { print $2; exit }' "$ref_file" 2>/dev/null || true)"
    source_kind="$(awk -F= '$1 == "source" { print $2; exit }' "$ref_file" 2>/dev/null || true)"
    [[ -n "$source_kind" ]] || source_kind="alias"
  fi
  cat > "$dest_dir/acpmux.version" <<EOF_VERSION
commit=$commit
source=$source_kind
mode=alias-to-cmux
EOF_VERSION
  echo "bundled acpmux as relative alias to bin/cmux (${commit:-unknown})"
}
