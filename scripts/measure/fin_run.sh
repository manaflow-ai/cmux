#!/usr/bin/env bash
# proof only: fin_run.sh build ARM TARGET OUT | mem ROOT SEED | long ROOT ARM | speed ROOT ROUNDS
set -uo pipefail
cd "$(git rev-parse --show-toplevel)"; T="${RUNNER_TEMP:-/tmp}"; ulimit -n 65536 || true
echo "TABLE $(uname -m) kernel=$(uname -r) cpu=$(nproc) $(free -g | sed -n 2p)"
arms=(glibc fixed); [ "$1" = build ] || chmod +x "$2"/*/*
harness() { python3 scripts/measure/alloc_patch.py harness && sed -i 's/random.Random(self.count \* 1000 + number)/random.Random(self.count * 1000 + number + 1000003 * int(os.environ.get("RUN_SEED", "0")))/' scripts/measure/infinite-items.py && grep -c RUN_SEED scripts/measure/infinite-items.py || exit 1; }
case "$1" in
build)
  export CARGO_PROFILE_RELEASE_LTO=false CARGO_PROFILE_RELEASE_CODEGEN_UNITS=16 CARGO_INCREMENTAL=0
  [ "$2" = today ] && sed -i 's/, features = \["override"\]//' cmux-tui/crates/cmux-tui/Cargo.toml cmux-tui/crates/cmux-tui-lib/Cargo.toml
  sed -i "s/musl_target=x86_64-unknown-linux-musl/musl_target=$3/" scripts/measure/infinite-items-linux.sh; git diff --stat
  m=musl=1; [ "$2" = glibc ] && m=musl=0
  case "$2" in mi|je) python3 scripts/measure/alloc_patch.py "$2" || exit 1; sed -i "s/ --locked//" scripts/measure/infinite-items-linux.sh; git diff --stat;; esac
  scripts/measure/infinite-items-linux.sh build-only $m > "$T/b.log" 2>&1 || { tail -80 "$T/b.log"; exit 1; }
  b="$(sed -n 's/^INFINITE-BUILD .*bin=//p' "$T/b.log" | tail -1)"; mkdir -p "$4/$2"; cp "$b/acpmux" "$b/cmux-tui" "$b/cmux-tui-host" "$4/$2/"
  echo "TABLE malloc $2: $(nm "$4/$2/cmux-tui" | grep -wE "malloc|mi_malloc|_rjem_malloc|mallocx" | tr '\n' ' ')"; readelf -lW "$4/$2/cmux-tui" | grep -w TLS | sed "s/^/TABLE tls $2 /"
  strip "$4/$2"/* 2>/dev/null || true; for f in acpmux cmux-tui cmux-tui-host; do echo "TABLE size $2 $f $(stat -c %s "$4/$2/$f")"; done ;;
smoke)
  for a in "$2"/*; do n=$(basename "$a"); echo "SMOKE $n host with mimalloc: $(MIMALLOC_SHOW_STATS=1 "$a/cmux-tui-host" --version 2>&1 | grep -c "subproc\|mimalloc")"
    s=$SECONDS; "$a/cmux-tui" __one-allocator 2>&1 | sed "s/^/SMOKE $n /"; r=0; cmux-tui/scripts/smoke-remote-release.sh "$a/cmux-tui" > "$T/s" 2>&1 || r=$?; tail -3 "$T/s" | sed "s/^/SMOKE $n /"; echo "SMOKE $n exit=$r seconds=$((SECONDS-s))"; done ;;
mem)
  harness; export RUN_SEED="$3"
  for spec in $ARMS; do IFS='=' read -r a d e <<< "$spec"
    ( export SMAPS="$SMAPS_DIR/$a"; mkdir -p "$SMAPS"; case "$d" in je) export MALLOC_CONF="$e";; mi) export MEASURE_MI="$e";; esac
      python3 scripts/measure/infinite-items.py --acpmux "$2/fixed/acpmux" --tui "$2/$d/cmux-tui" --counts 50,200 --days 10 > "$T/$a.log" 2>&1; grep -E "SELF-|INFINITE-ERRORS|Traceback|mb_per_item" "$T/$a.log" | sed "s/^/MEM $a r$3 /" > "$T/$a.out" ) & done; wait; cat "$T"/*.out ;;
speedv)
  python3 scripts/measure/alloc_speed.py "$2" "$3" $ARMS 2>"$T/err" || tail -30 "$T/err" ;;
long)
  harness; export RUN_SEED=1; python3 scripts/measure/infinite-items.py --acpmux "$2/$3/acpmux" --tui "$2/$3/cmux-tui" --counts 100 --days 40 > "$T/l.log" 2>&1; grep -E "SELF-|INFINITE-ERRORS|Traceback|mb_per_item" "$T/l.log" | sed "s/^/MEM $3 r40 /" ;;
speed) python3 scripts/measure/alloc_speed.py "$2" "$3" "${arms[@]}" 2>"$T/err" || tail -30 "$T/err" ;;
esac
