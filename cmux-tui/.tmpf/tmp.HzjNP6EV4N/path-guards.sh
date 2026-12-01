safe_parents() {
  parent=$1
  while [ "$parent" != "${parent%/*}" ]; do
    parent=${parent%/*}
    [ ! -L "$parent" ] || return 1
  done
}
matches_expected() {
  oid=$(GIT_INDEX_FILE="$s/expected" git rev-parse --verify ":$1" 2>/dev/null) || return 1
  entry=$(GIT_INDEX_FILE="$s/expected" git ls-files --stage -- "$1") || return 1
  mode=${entry%% *}
  git cat-file blob "$oid" >"$s/compare-blob" 2>/dev/null || return 1
  if [ -L "$1" ]; then
    [ "$mode" = 120000 ] &&
      [ "$(readlink -- "$1"; printf .)" = "$(cat "$s/compare-blob"; printf '\n.')" ]
  else
    case "$mode" in
      100644) [ ! -x "$1" ] || return 1;;
      100755) [ -x "$1" ] || return 1;;
      *) return 1;;
    esac
    [ -f "$1" ] && cmp -s -- "$s/compare-blob" "$1"
  fi
}
matches_before() {
  parent=$1
  while [ "$parent" != "${parent%/*}" ]; do
    parent=${parent%/*}
    [ ! -L "$s/before/$parent" ] || return 1
  done
  if [ -L "$1" ]; then
    [ -L "$s/before/$1" ] &&
      [ "$(readlink -- "$1"; printf .)" = "$(readlink -- "$s/before/$1"; printf .)" ]
  else
    [ ! -L "$s/before/$1" ] && [ -f "$s/before/$1" ] &&
      cmp -s -- "$s/before/$1" "$1"
  fi
}
