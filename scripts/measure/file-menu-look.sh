#!/usr/bin/env bash
# Read the Move to Cloud and Bring Back Local File-menu entries and action.list
# from a tagged NEXT app at head=SHA and, optionally, base=SHA.
#   cmux-ci run --class light --display --script scripts/measure/file-menu-look.sh --ref <merged-script-sha> \
#     --arg=head=<sha> [--arg=base=<sha>] --artifact .build/file-menu-look/out.tgz --timeout 5400
# The default reads the menu in the background through cmux Computer Use.
# On a dedicated, approved GUI display, pass display=ID to also open and
# photograph the native menu. Run `cmux computer-use displays` for the ID.
# Output: head/base action records and menu items, plus PNGs when requested.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"
root="$PWD"
head="" base="" display=""
for arg in "$@"; do
  case "$arg" in
    head=*) head="${arg#head=}" ;;
    base=*) base="${arg#base=}" ;;
    display=*) display="${arg#display=}" ;;
    *) echo "file-menu-look: unknown argument $arg" >&2; exit 2 ;;
  esac
done
if [[ ! "$head" =~ ^[a-f0-9]{40}$ || ( -n "$base" && ! "$base" =~ ^[a-f0-9]{40}$ ) ]]; then
  echo "file-menu-look: pass a full commit SHA as head= and optionally base=" >&2
  exit 2
fi

. scripts/measure/app-at-commit.sh
cu_cli="$(command -v cmux)" || { echo "file-menu-look: cmux with Computer Use is required" >&2; exit 1; }
command -v jq >/dev/null
scratch="$(mktemp -d)"
trap 'measure_remove_scratch "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
evidence="$scratch/evidence"
mkdir "$evidence"
export CMUX_COMPUTER_USE_SESSION="file-menu-$$"
unset CMUX_SOCKET_PATH CMUX_NEXT_SOCKET_PATH

cu_call() {
  local result
  if ! result="$("$cu_cli" --json computer-use call "$1" --args "$2")"; then
    printf '%s\n' "$result" >&2
    return 1
  fi
  printf '%s' "$result" | jq -e '.result // .'
}

file_target() {
  local window="$1" file
  file="$(cu_call get_ui_tree "$(jq -nc --arg window "$window" '{window_id:$window,format:"json",full:true}')" |
    jq -er '.root | [.. | objects | select(.role == "menu_bar_item" and .name == "File") | .id] |
      if length == 1 then .[0] else error("expected exactly one File menu") end')"
  jq -nc --arg window "$window" --arg file "$file" '{window_id:$window,element_id:$file}'
}

capture_menu() {
  local window="$1" photo="$2" args dismiss
  args="$(file_target "$window")"
  args="$(printf '%s' "$args" | jq -c '. + {delivery:"foreground",observe:false}')"
  dismiss="$(jq -nc --arg window "$window" '{window_id:$window,delivery:"foreground",keys:"Escape",observe:false}')"
  cu_call click "$args" >/dev/null
  local status=0
  "$cu_cli" computer-use screenshot --display "$display" --out "$photo" || status=$?
  cu_call press_key "$dismiss" >/dev/null
  return "$status"
}

arm() (
  name="$1" sha="$2" tag="file-menu-$1-$$"
  app="$(measure_app_at_commit "$sha" "$tag" "$scratch/at-$name" \
    --build-only --keep-app "$scratch/$name.app")"
  plist="$app/Contents/Info.plist"
  bundle="$(plutil -extract CFBundleIdentifier raw -o - "$plist")"
  bin="$(plutil -extract CFBundleExecutable raw -o - "$plist")"
  sock="/tmp/cmux-debug-$tag.sock"
  cfg="$scratch/cfg-$name"
  mkdir "$cfg"
  : >"$cfg/ghostty"
  echo '{}' >"$cfg/cmux.json"
  env -i HOME="$HOME" USER="${USER:-}" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    CMUX_NEXT_SOCKET_PATH="$sock" CMUX_NEXT_SOCKET_MODE=automation CMUX_NEXT_CONFIG_FILE="$cfg/cmux.json" \
    CMUX_NEXT_GHOSTTY_CONFIG="$cfg/ghostty" CMUX_NEXT_TEST_WINDOW_FRAME="40,60,1400,900" \
    "$app/Contents/MacOS/$bin" >"$scratch/$name-app.log" 2>&1 &
  pid=$!
  trap 'kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -f "$sock"' EXIT
  for ((i=0; i<120; i++)); do
    [[ -S "$sock" ]] && break
    if ! kill -0 "$pid" 2>/dev/null; then break; fi
    sleep 1
  done
  [[ -S "$sock" ]] || { echo "file-menu-look: $name app did not open its control socket" >&2; exit 1; }

  python3 -I - "$sock" "$evidence/$name-actions.json" <<'PY'
import json
import socket
import sys

with socket.socket(socket.AF_UNIX) as sock:
    sock.settimeout(30)
    sock.connect(sys.argv[1])
    sock.sendall(b'{"id":1,"method":"action.list","params":{}}\n')
    with sock.makefile() as response:
        result = json.loads(response.readline())
result = result["result"]
names = {"cloudMove", "cloudBringBack", "cloudNew", "newCloudWorkspace"}
actions = [action for action in result["actions"] if (action.get("name") or action.get("id")) in names]
with open(sys.argv[2], "w", encoding="utf-8") as output:
    json.dump(actions, output, indent=2)
    output.write("\n")
PY

  app_filter="$(jq -nc --arg bundle "$bundle" '{app_id:$bundle}')"
  window=""
  for ((i=0; i<20; i++)); do
    windows="$(cu_call list_windows "$app_filter")"
    window="$(printf '%s' "$windows" | jq -r --argjson pid "$pid" '[.windows[] | select(.pid == $pid and .on_screen)] |
      if length == 1 then .[0].window_id elif length == 0 then empty else error("expected one app window") end')"
    [[ -n "$window" ]] && break
    sleep 1
  done
  [[ -n "$window" ]] || { echo "file-menu-look: no on-screen window for $bundle" >&2; exit 1; }

  args="$(file_target "$window")"
  cu_call click "$(printf '%s' "$args" | jq -c '. + {delivery:"background"}')" | jq -er 'select(.menu.state == "menu_bar" and .menu.title == "File") | .tree' \
    >"$evidence/$name-menu-items.txt"
  if [[ -n "$display" ]]; then
    capture_menu "$window" "$evidence/$name-file-menu.png"
  fi
)

arm head "$head"
if [[ -n "$base" ]]; then arm base "$base"; fi
final="$root/.build/file-menu-look"
mkdir -p "$final"
tar -czf "$final/out.tgz" -C "$evidence" .
tar -tzf "$final/out.tgz"
