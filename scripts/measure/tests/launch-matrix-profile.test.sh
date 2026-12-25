#!/usr/bin/env bash
# Exercise the argument boundary before the console wrapper starts a real app.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$here/../launch-matrix.sh"

PROBE="/a path/probe"
APP="/an app/Example.app"
CUA="/a path/cua"
LM_SOCK_DIR="/socket dir"
dir="/Library/Application Support/Example [1]/* profiles"
console() {
  local arg i=0
  for arg in "$@"; do
    if [[ "$arg" != "${expected[i]-}" ]]; then
      printf 'Argument %s: expected <%s>, got <%s>\n' "$i" "${expected[i]-}" "$arg" >&2
      return 1
    fi
    i=$((i+1))
  done
  [[ "$i" == "${#expected[@]}" ]]
}

KIND=home
home_args=("env=HOME=$dir/h" "env=CFFIXED_USER_HOME=$dir/h" "env=TMPDIR=$dir/t/"
           "env=CMUX_NEXT_SOCKET_PATH=$LM_SOCK_DIR/app.sock" env=CMUX_NEXT_SOCKET_MODE=allowAll)
expected=("$PROBE" growth "$APP" growth 1 "${home_args[@]}")
profile_probe growth "$APP" growth 1 "$dir"
expected=(/usr/bin/env "LM_CUA=$CUA" "LM_MARKS_FIFO=$dir/marks.fifo" "$PROBE" run "$APP" prime 10 "${home_args[@]}")
profile_probe run "$APP" prime 10 "$dir"

KIND=chromium
urls=("file://$dir/pages/1.html" "file://$dir/pages/2.html")
expected=(/usr/bin/env "LM_CUA=$CUA" LM_MARKS_FIFO= "$PROBE" run "$APP" seed 20 --
          "--user-data-dir=$dir/data" --no-first-run --no-default-browser-check --password-store=basic
          --use-mock-keychain "${urls[@]}")
profile_probe run "$APP" seed 20 "$dir" "${urls[@]}"
expected=("$PROBE" growth "$APP" growth 60 -- "--user-data-dir=$dir/data" --no-first-run
          --no-default-browser-check --password-store=basic --use-mock-keychain --restore-last-session)
RESTORE=1 profile_probe growth "$APP" growth 60 "$dir"

KIND=none
expected=("$PROBE" growth "$APP" growth 1)
profile_probe growth "$APP" growth 1 "$dir"
echo "launch-matrix profiles: ok"
