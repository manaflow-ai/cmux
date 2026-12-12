#!/usr/bin/env bash
# cargo-giant-lock.sh with CARGO_GROUPS_GIANT_SLOTS: at most N giants compile at once, and 1 keeps the old one-at-a-time.
set -euo pipefail
command -v flock >/dev/null || { echo "SKIP: no flock"; exit 0; }
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
lock="$here/../cargo-giant-lock.sh"
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
# A fake giant rustc: counts itself in, holds 1 s, records the most seen at once, counts itself out.
cat > "$tmp/rustc" <<'R'
#!/usr/bin/env bash
d="$1"
( flock 9; n=$(( $(cat "$d/n") + 1 )); echo "$n" > "$d/n"; (( n > $(cat "$d/peak") )) && echo "$n" > "$d/peak" ) 9>"$d/c"
sleep 1
( flock 9; echo $(( $(cat "$d/n") - 1 )) > "$d/n" ) 9>"$d/c"
R
chmod +x "$tmp/rustc"
peak_for() { # SLOTS: run 4 giants at once, print the most that compiled together
  local d="$tmp/run$1"; mkdir -p "$d"; echo 0 > "$d/n"; echo 0 > "$d/peak"
  for _ in 1 2 3 4; do
    CARGO_GROUPS_GIANTS=acpmux CARGO_GROUPS_GIANT_LOCK="$d/giant.lock" CARGO_GROUPS_GIANT_SLOTS="$1" CARGO_GROUPS_INNER_WRAPPER= \
      bash "$lock" "$tmp/rustc" "$d" --crate-name acpmux 2>/dev/null &
  done
  wait; cat "$d/peak"
}
p=$(peak_for 1); [[ "$p" == 1 ]] || { echo "FAIL: 1 slot let $p giants compile at once"; exit 1; }
p=$(peak_for 2); [[ "$p" == 2 ]] || { echo "FAIL: 2 slots let $p giants compile at once, want 2"; exit 1; }
p=$(peak_for x); [[ "$p" == 1 ]] || { echo "FAIL: a bad slot count let $p giants at once, want 1"; exit 1; }
echo "ok: giant lock slots"
