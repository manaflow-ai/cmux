#!/usr/bin/env bash
# projection-serve-heap: what a projected folder's server (`cmux-tui link project serve`, one per projected Cloud
# chat, alive for as long as the chat's machine is) holds on the Mac, at its peak while it lists the folder and for
# the rest of its life (cmux#74045: at a 3.6 million file folder each server held 2.2 GB and peaked at 5 GB; seven of
# them held 13.5 GB on one Mac). Builds cmux-tui at each commit asked, serves a generated folder of FILES files to a
# stand-in machine (projection-serve-heap/machine.py: it takes the manifests and reads nothing) and reads the
# server's memory once the whole folder is sent.
#   cmux-bench projection-serve-heap [--arg files=500000] [--arg base=SHA]
#   cmux-ci run --class light --script scripts/measure/projection-serve-heap.sh --ref SHA \
#     --arg files=500000 [--arg base=SHA] [--arg head=SHA]
#   files  files in the folder (default 500000), 100 per folder, at paths as long as a web app's
#   base   the commit of the "before" arm (fetched; none: no before arm)
#   head   the commit of the "after" arm (default the step's own)
# One line per arm: PROJHEAP {"arm", "sha", "files", "entries", "peak_mb", "held_mb", "full_ms"}: peak_mb is the
# server's peak (macOS phys_footprint_peak, Linux VmHWM), held_mb what it holds once serving (phys_footprint, VmRSS).
set -euo pipefail

files=500000 base="" head=""
for word in "$@"; do
  case "$word" in
    files=*) files="${word#files=}" ;;
    base=*) base="${word#base=}" ;;
    head=*) head="${word#head=}" ;;
    *) echo "projection-serve-heap: unknown argument $word" >&2; exit 2 ;;
  esac
done
[[ "$files" =~ ^[1-9][0-9]{2,7}$ ]] || { echo "projection-serve-heap: files must be 100-99999999" >&2; exit 2; }
for sha in "$base" "$head"; do
  [[ -z "$sha" || "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "projection-serve-heap: a commit is a full SHA" >&2; exit 2; }
done
repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
here="$repo/scripts/measure/projection-serve-heap"
head="${head:-$(git -C "$repo" rev-parse HEAD)}"

root="$(mktemp -d "${TMPDIR:-/tmp}/projheap.XXXXXX")"
root="$(cd "$root" && pwd -P)"
# A Unix socket's path is short (104 bytes on macOS): its own folder under /tmp, not under TMPDIR.
sockets="$(mktemp -d /tmp/projheap.XXXXXX)"
machine_pid="" server_pid=""
cleanup() {
  set +e
  [ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null
  [ -z "$machine_pid" ] || kill "$machine_pid" 2>/dev/null
  wait 2>/dev/null
  rm -rf "$root" "$sockets"
}
trap cleanup EXIT

# The folder: FILES files of one byte, 100 to a folder.
python3 - "$root/folder" "$files" <<'PY'
import os, sys
top, files = sys.argv[1], int(sys.argv[2])
for n in range(files):
    folder, file = divmod(n, 100)
    at = os.path.join(top, f"packages/module_{folder // 50:04d}/src/components/feature_{folder % 50:03d}")
    if file == 0:
        os.makedirs(at, exist_ok=True)
    with open(os.path.join(at, f"component_file_number_{file:04d}.tsx"), "w") as out:
        out.write("x")
PY

source "$repo/scripts/measure/fetch-commit.sh"
target="$repo/.build/projection-serve-heap-target"

build() { # SHA: prints the built cmux-tui's path
  local sha="$1" src="$root/src-$1"
  if [ "$sha" != "$(git -C "$repo" rev-parse HEAD)" ]; then
    measure_fetch_commit "$repo" "$sha" >&2 || exit 1
  fi
  mkdir -p "$src"
  git -C "$repo" archive "$sha" cmux-tui | tar -x -C "$src"
  (cd "$src/cmux-tui" && CARGO_TARGET_DIR="$target" cargo build --release --locked -p cmux-tui --bin cmux-tui \
    >"$root/cargo-$sha.log" 2>&1) || { tail -40 "$root/cargo-$sha.log" >&2; exit 1; }
  cp "$target/release/cmux-tui" "$root/cmux-tui-$sha"
  echo "$root/cmux-tui-$sha"
}

memory() { # PID: "peak_mb held_mb"
  if [ "$(uname -s)" = Darwin ]; then
    footprint -p "$1" 2>/dev/null | awk '
      /phys_footprint_peak:/ { peak = $2; pu = $3 } /phys_footprint:/ { held = $2; hu = $3 }
      function mb(v, u) { return u == "GB" ? v * 1024 : (u == "KB" ? v / 1024 : v) }
      END { printf "%d %d\n", mb(peak, pu), mb(held, hu) }'
  else
    awk '/VmHWM/ { peak = $2 } /VmRSS/ { held = $2 } END { printf "%d %d\n", peak / 1024, held / 1024 }' \
      "/proc/$1/status"
  fi
}

arm() { # NAME SHA
  local name="$1" sha="$2" bin run socket waited peak held
  bin="$(build "$sha")"
  run="$root/run-$name"
  mkdir -p "$run/home"
  socket="$sockets/$name.sock"
  python3 "$here/machine.py" "$socket" "$run/machine.log" &
  machine_pid=$!
  waited=0
  until [ -S "$socket" ]; do
    sleep 0.1
    waited=$((waited + 1))
    [ "$waited" -lt 100 ] || { echo "projection-serve-heap: the stand-in machine never listened" >&2; exit 1; }
  done
  HOME="$run/home" XDG_STATE_HOME="$run/home/.local/state" CMUX_PROJECT_HOT=0 \
    "$bin" link project serve --head-first --socket "$socket" --at "/home/cmux/work/chats/heap-$name" \
    "$root/folder" >"$run/out" 2>"$run/err" &
  server_pid=$!
  waited=0
  until grep -q "whole folder" "$run/err" 2>/dev/null; do
    kill -0 "$server_pid" 2>/dev/null || { cat "$run/err" >&2; exit 1; }
    sleep 0.2
    waited=$((waited + 1))
    [ "$waited" -lt 9000 ] || { echo "projection-serve-heap: the whole folder never went" >&2; exit 1; }
  done
  # The server goes on to serve: what it holds from then on is what each projected chat costs.
  sleep 5
  read -r peak held < <(memory "$server_pid")
  kill "$server_pid" "$machine_pid" 2>/dev/null || true
  wait "$server_pid" "$machine_pid" 2>/dev/null || true
  server_pid="" machine_pid=""
  python3 - "$name" "$sha" "$files" "$peak" "$held" "$run/err" <<'PY'
import json, re, sys
name, sha, files, peak, held, err = sys.argv[1:]
whole = next((json.loads(m.group(1)) for line in open(err, encoding="utf-8", errors="replace")
              for m in [re.search(r"whole folder (\{.*\})", line)] if m), {})
print("PROJHEAP " + json.dumps({"arm": name, "sha": sha, "files": int(files), "entries": whole.get("entries"),
                                "peak_mb": int(peak), "held_mb": int(held), "full_ms": whole.get("full_ms")}))
PY
}

[ -z "$base" ] || arm before "$base"
arm after "$head"
echo "PROJHEAP-HOST $(uname -s) $(uname -m) $(sysctl -n hw.model 2>/dev/null || hostname)"
