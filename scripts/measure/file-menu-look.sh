#!/usr/bin/env bash
# Measures nothing: a look at the File menu of a tagged cmux-next app built at a commit (cmux#73684's "Move to
# Cloud" and "Bring Back Local" entries). For each arm (head=SHA, optionally base=SHA) it builds the app at the
# commit (app-at-commit.sh), launches it, reads action.list on the control socket (cloudMove, cloudBringBack,
# cloudNew: shortcut and main_menu), opens the File menu through System Events and takes a desktop screenshot.
#   cmux-ci run --class exclusive --display --label measure --script scripts/measure/file-menu-look.sh --ref <sha> \
#     --arg=head=<sha> [--arg=base=<sha>] --artifact .build/file-menu-look/out.tgz --timeout 5400
# Leo, 2026-12-03: "Make sure we have the proper entry routes and they're all blazingly fast and reliable".
# Output: .build/file-menu-look/{head,base}-{file-menu.png,actions.json,menu-items.txt}; out.tgz of them.
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"
root="$PWD"
. scripts/measure/app-at-commit.sh
head="" base=""
for a in "$@"; do
  case "$a" in head=*) head="${a#head=}" ;; base=*) base="${a#base=}" ;; *) echo "unknown arg $a" >&2; exit 2 ;; esac
done
[[ -n "$head" ]] || { echo "head=SHA needed" >&2; exit 2; }
for sub in ghostty ghostty-next; do [ -e "$sub/.git" ] || git submodule update --init --depth 1 "$sub"; done
if [ ! -f GhosttyKit.xcframework/Info.plist ]; then
  rm -rf GhosttyKit.xcframework
  if [ -z "${GHOSTTYKIT_ARCHIVE_CACHE_DIR:-}" ] && [ -n "${CI_SHARED_CACHE_DIR:-}" ]; then
    export GHOSTTYKIT_ARCHIVE_CACHE_DIR="$CI_SHARED_CACHE_DIR/ghosttykit-archives"
  fi
  ./scripts/download-prebuilt-ghosttykit.sh
fi
final="$root/.build/file-menu-look"; rm -rf "$final"; mkdir -p "$final"
scratch="$(mktemp -d)"
trap 'measure_remove_scratch "$scratch"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
account_home="$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | awk '{print $2}')"
for d in "$account_home/.bun/bin" "$account_home/.local/node/bin"; do [ -d "$d" ] && export PATH="$d:$PATH"; done
RUNNER_TEMP="$scratch" GITHUB_PATH="$scratch/bun-path" ./scripts/cmux-next/private-bun.sh
PATH="$(tail -n 1 "$scratch/bun-path"):$PATH"; export PATH

arm() { # NAME SHA TAG
  local name="$1" sha="$2" tag="$3" app sock pid i
  app="$(measure_app_at_commit "$sha" "$tag" "$scratch/at-$name")"
  [[ -n "$app" && -d "$app" ]] || { echo "FML $name: build printed no app"; grep -E "error:|BUILD FAILED" "$scratch/at-$name.reload.log" | head -40; return 1; }
  sock="/tmp/cmux-debug-$tag.sock"; rm -f "$sock"
  mkdir -p "$scratch/cfg-$name"; : >"$scratch/cfg-$name/ghostty"; echo '{}' >"$scratch/cfg-$name/cmux.json"
  local bin; bin="$(ls "$app"/Contents/MacOS/* | grep -v '\.dylib$' | head -1)"
  env -i HOME="$HOME" USER="${USER:-}" TMPDIR="${TMPDIR:-/tmp}" PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    CMUX_NEXT_SOCKET_MODE=automation CMUX_NEXT_CONFIG_FILE="$scratch/cfg-$name/cmux.json" \
    CMUX_NEXT_GHOSTTY_CONFIG="$scratch/cfg-$name/ghostty" CMUX_NEXT_TEST_WINDOW_FRAME="40,60,1400,900" \
    "$bin" >"$final/$name-app.log" 2>&1 &
  pid=$!
  for i in $(seq 1 120); do [[ -S "$sock" ]] && break; sleep 1; done
  [[ -S "$sock" ]] || { echo "FML $name: no socket"; kill $pid; return 1; }
  sleep 8
  python3 -I - "$sock" "$final/$name-actions.json" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(30); s.connect(sys.argv[1])
s.sendall((json.dumps({"id": 1, "method": "action.list", "params": {}}) + "\n").encode())
b = b""
while not b.endswith(b"\n"):
    c = s.recv(1 << 20)
    if not c: break
    b += c
r = json.loads(b); res = r.get("result", r)
json.dump(res, open(sys.argv[2], "w"), indent=1)
items = res.get("actions", res) if isinstance(res, dict) else res
for a in items:
    n = a.get("name") or a.get("id") or ""
    if n in ("cloudMove", "cloudBringBack", "cloudNew", "newCloudWorkspace") or "loud" in n:
        print("FML action", json.dumps(a, sort_keys=True))
PY
  osascript -e "tell application \"System Events\" to set frontmost of (first process whose unix id is $pid) to true" 2>&1 | sed "s/^/FML $name frontmost: /"
  sleep 1
  osascript <<OSA 2>&1 | tee "$final/$name-menu-items.txt" | sed "s/^/FML $name menu: /"
tell application "System Events"
  tell (first process whose unix id is $pid)
    click menu bar item "File" of menu bar 1
    delay 1
    set out to {}
    repeat with mi in (menu items of menu 1 of menu bar item "File" of menu bar 1)
      set out to out & (name of mi as text)
    end repeat
    return out
  end tell
end tell
OSA
  sleep 1
  screencapture -x "$final/$name-file-menu.png"
  osascript -e 'tell application "System Events" to key code 53' >/dev/null 2>&1
  kill "$pid" 2>/dev/null; sleep 2; kill -9 "$pid" 2>/dev/null; rm -f "$sock"
}
arm head "$head" fmhead; rc=$?
[[ -n "$base" ]] && arm base "$base" fmbase
tar -czf "$final/out.tgz" -C "$final" . 2>/dev/null
ls -la "$final"
exit $rc
