#!/usr/bin/env bash
# Exercise the paired helper arms without macOS. A failed treatment must not produce an app timing.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/measure/firstexec-study.sh
source "$here/../firstexec-study.sh"

OUT="$(mktemp -d)"
trap 'rm -rf -- "$OUT"' EXIT
NAME="Example.app"
small="Example Helper (Alerts)"
large="Example Helper"
for helper in "$small" "$large"; do
  bin="$OUT/masters/devid/$NAME/Contents/Frameworks/$helper.app/Contents/MacOS/$helper"
  mkdir -p "$(dirname "$bin")"
  printf '%s\n' "$helper" >"$bin"
  chmod +x "$bin"
done
printf '%s\n' 'larger helper' >>"$bin"

ditto() { cp -R "$1" "$2"; }
sync() { :; }
checkers_quiet() { :; }
fresh_keychain() { :; }
checker_cpu() { echo 'syspolicyd=0'; }
load1() { echo 1; }
stat() { wc -c <"$3"; }
ps() { :; }
console() {
  printf '%s\n' "$2" >>"$OUT/modes"
  case "$2" in
    spawn|stub)
      [[ "$(basename "$3")" == "$small" ]] || return 1
      if [[ "$2" == spawn ]]; then
        echo 'LP-RUN {"mode":"spawn","spawn_ms":8}'
      elif [[ -n "$stub_row" ]]; then
        printf 'LP-RUN %s\n' "$stub_row"
      fi
      ;;
    exec) echo 'LP-RUN {"mode":"exec","main_start":2000}' ;;
    *) return 1 ;;
  esac
}

[[ ",$DEFAULT_ARMS," != *,helper-exec,* ]]
stub_row='{"mode":"stub","exit_status":255,"wall_ms":20}'
run_arm helper 1
run_arm helper-exec 1
[[ "$(cat "$OUT/modes")" == $'spawn\nexec\nexec\nstub\nexec\nexec' ]]
for stub_row in '{"mode":"stub","exit_status":1}' '{"mode":"stub","exit_signal":9}' '{"mode":"stub","timed_out":true}' ''; do
  if run_arm helper-exec 2; then
    echo "accepted an incomplete helper treatment: $stub_row" >&2
    exit 1
  fi
  [[ ! -e "$OUT/copy-helper-exec-2" && ! -e "$OUT/home-helper-exec-2" ]]
done
python3 -I - "$OUT/runs.jsonl" <<'PY'
import json
import sys

with open(sys.argv[1]) as receipt:
    rows = [json.loads(line) for line in receipt]
assert [r["role"] for r in rows[:6]] == ["helper", "first", "second"] * 2, rows
assert rows[3]["exit_status"] == 255 and "error" not in rows[3], rows
assert len(rows[6:]) == 4 and all(r["role"] == "helper" and r["error"] for r in rows[6:]), rows
PY
echo "firstexec helper: ok"
