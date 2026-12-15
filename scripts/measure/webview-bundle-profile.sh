#!/usr/bin/env bash
# webview-bundle-profile.sh: where the cmux-next web bundle build (scripts/cmux-next/build-web-bundles.sh, the step
# every DEV, nightly and release build runs) spends its time, on one CI fleet host.
#
# It times, end to end: a clean build (no node_modules, a fresh bun install cache, no outputs, no stamp), a no-op
# rebuild (the stamp matches), and a rebuild after a one-line edit of a leaf .tsx of the agent pane. Then the stages
# alone: bun install (cold cache, warm cache, no-op), gen-strings, gen-github-refs-wasm, the source key, the App
# Store package sync, the inspector check, each builder alone (with every bun command it runs, through a PATH shim),
# the builders side by side, the type check and the router check (CI only, not in the DEV path). Variants: the
# React Compiler on Oxc instead of Babel, and the on-disk compiler cache (CMUX_VITE_TRANSFORM_CACHE) cold and after
# the same one-line edit. The bundlers' own output goes to $FAST_CHECKS_OUT: esbuild metafiles (--report-dir) and
# a Vite CPU profile (vp build --profile).
#
# Prints one `WEBVIEW-BUILD <phase> <seconds>` line per phase (and `WEBVIEW-BUILD-FAIL <phase> <exit>` for a phase
# that failed). WBP_ONLY=xtrace runs only the agent pane and pages builders under bash -x, with the shell's time by
# command (`xtrace.*.word.*`). WBP_ONLY=e2e stops after the end-to-end phases (clean, no-op, leaf edit, revert),
# the before/after of a build change; CMUX_VITE_TRANSFORM_CACHE=off passes through to them. Builds only: run it on the CI fleet, never on a lane host or a laptop:
#
#   cmux-ci test --not-tests --timeout 3600 --artifact /tmp/wbp -- bash scripts/measure/webview-bundle-profile.sh
#
# It changes the checkout it runs in (removes webviews' ignored files, edits and restores one source file).
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT="${FAST_CHECKS_OUT:-${TMPDIR:-/tmp}/wbp}"
mkdir -p "$OUT/logs"
SCR="$(mktemp -d "${TMPDIR:-/tmp}/wbp.XXXXXX")"
# build-web-bundles.sh keeps the React Compiler's output under XDG_CACHE_HOME: a fresh one per run, so a clean
# build starts with no compiler cache from an earlier run on this host.
export XDG_CACHE_HOME="$SCR/xdg-cache"
LEAF=""
cleanup() {
  [ -n "$LEAF" ] && git -C "$ROOT" checkout -q -- "$LEAF" 2>/dev/null
  rm -rf "$SCR"
}
trap cleanup EXIT
cd "$ROOT" || exit 1
. "$ROOT/scripts/lib/bun-options.sh"
. "$ROOT/scripts/cmux-next/lib/webviews-install.sh"

now() { perl -MTime::HiRes=time -e 'printf "%.3f", time'; }
RESULTS="$OUT/results.tsv"
: > "$RESULTS"
emit() { # emit PHASE SECONDS
  printf 'WEBVIEW-BUILD %s %s\n' "$1" "$2"
  printf '%s\t%s\n' "$1" "$2" >> "$RESULTS"
}
# phase NAME COMMAND...: runs COMMAND with its output in logs/NAME.log and prints its wall time.
phase() {
  local name="$1" t0 st; shift
  t0="$(now)"
  "$@" > "$OUT/logs/$name.log" 2>&1
  st=$?
  emit "$name" "$(perl -e 'printf "%.2f", $ARGV[1] - $ARGV[0]' "$t0" "$(now)")"
  [ "$st" = 0 ] || { printf 'WEBVIEW-BUILD-FAIL %s %s\n' "$name" "$st"; tail -20 "$OUT/logs/$name.log" | sed 's/^/  | /'; }
  return "$st"
}
# builder_lines PREFIX LOG: build-web-bundles.sh prints "== NAME (SECONDS s, exit N)" per builder.
builder_lines() {
  perl -ne 'print "$1 $2\n" if /^== (\S+) \(([\d.]+) s, exit \d+\)/' "$2" | while read -r b s; do emit "$1.builder.$b" "$s"; done
}

{
  echo "host $(hostname -s)"
  echo "os $(uname -sr) $(uname -m)"
  if [ "$(uname)" = Darwin ]; then
    echo "cpu $(sysctl -n machdep.cpu.brand_string) cores=$(sysctl -n hw.ncpu) perf=$(sysctl -n hw.perflevel0.logicalcpu 2>/dev/null) mem_gb=$(( $(sysctl -n hw.memsize) / 1073741824 ))"
  else
    echo "cpu $(nproc) cores mem_gb=$(( $(awk '/MemTotal/{print $2}' /proc/meminfo) / 1048576 ))"
  fi
  echo "load $(uptime | sed 's/.*load average[s]*: //')"
  echo "bun $(command -v bun) $(bun --version 2>&1)"
  echo "node $(command -v node) $(node --version 2>&1)"
  echo "head $(git rev-parse HEAD)"
} | tee "$OUT/host.txt"

# The bun shim: logs every bun command (wall time, nesting depth, arguments) to $WBP_CMDLOG.
REAL_BUN="$(command -v bun)"
mkdir -p "$SCR/shim"
cat > "$SCR/shim/bun" <<EOF
#!/bin/bash
t0=\$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
d=\${WBP_DEPTH:-0}
WBP_DEPTH=\$((d + 1)) "$REAL_BUN" "\$@"
st=\$?
t1=\$(perl -MTime::HiRes=time -e 'printf "%.3f", time')
[ -n "\${WBP_CMDLOG:-}" ] && printf '%s\t%s\t%s\t%s\n' "\$(perl -e 'printf "%.2f", \$ARGV[1] - \$ARGV[0]' "\$t0" "\$t1")" "\$d" "\$PWD" "\$*" >> "\$WBP_CMDLOG"
exit \$st
EOF
chmod +x "$SCR/shim/bun"
with_shim() { # with_shim LOG COMMAND...
  local log="$1"; shift
  PATH="$SCR/shim:$PATH" WBP_CMDLOG="$log" "$@"
}
# cmd_lines PREFIX LOG: one line per top-level bun command of a shim log, named by its script.
cmd_lines() {
  perl -F'\t' -lane '
    next unless $F[1] == 0;
    my @a = split / /, $F[3];
    my $n = ($a[0] eq "run" || $a[0] eq "x") ? "$a[0]-$a[1]" : $a[0];
    my $dir = ($n =~ m{([^/]+)/[^/]+$}) ? $1 : "";
    $n =~ s{.*/}{}; $n =~ s{\.m?[jt]sx?$}{}; $n =~ s/[^A-Za-z0-9_.:-]/_/g;
    $n = "$dir-bundle" if $n eq "bundle" && $dir;
    $n .= "." . (split m{/}, $a[1])[-1] if ($n eq "agent-pane-bundle" || $n eq "build") && @a > 1;
    $n =~ s{\.m?[jt]sx?$}{};
    printf "%s %s\n", $n, $F[0];' "$2" | while read -r n s; do emit "$1.cmd.$n" "$s"; done
}

PANE="Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane"
PAGES="Packages/macOS/CmuxNext/Sources/CmuxNextPages/Resources/pages"
ACTIVITY="Packages/macOS/CmuxNext/Sources/CmuxNextAgentActivity/Resources/agent-activity"
APP="Resources/markdown-viewer/webviews-app"
make_clean() {
  rm -f "$ROOT/.web-bundles.key"
  git -C "$ROOT" clean -fdqX -- webviews "$PANE" "$PAGES" "$ACTIVITY" "$APP"
  export BUN_INSTALL_CACHE_DIR="$SCR/bun-cache.$1"
  rm -rf "$BUN_INSTALL_CACHE_DIR"
}
# The leaf: the smallest non-test .tsx of the agent pane's components that nothing in the pane only re-exports.
LEAF="$(cd "$ROOT" && git ls-files 'webviews/src/agent-session/acpmux/*.tsx' | grep -vE '\.(test|stories|spec)\.tsx$' \
  | while read -r f; do printf '%s %s\n' "$(wc -c < "$f")" "$f"; done | sort -n | awk '$1 > 400 {print $2; exit}')"
echo "leaf $LEAF" | tee -a "$OUT/host.txt"
edit_leaf() { printf '// webview-bundle-profile edit %s\n' "$(now)" >> "$ROOT/$LEAF"; }
BWB="$ROOT/scripts/cmux-next/build-web-bundles.sh"

# The Cloud v2 bridge has its own key; built once here so the clean build below times the web bundles only.
phase prewarm.cloud_bridge "$ROOT/scripts/cmux-next/build-cloud-v2-bridge.sh"

# xtrace_builder NAME SCRIPT ARGS...: runs one builder under bash -x with a timestamp per traced command, and sums the
# wall time after each command by its first word (the shell's own work between bun commands: perl, cp, loops).
xtrace_builder() {
  local name="$1"; shift
  # PS4 set inside the shell: bash ignores an inherited PS4 when it runs as root (CI containers).
  phase "xtrace.$name" bash -c 'PS4="+ \${EPOCHREALTIME:-0} "; set -x; . "$0" "$@"' "$@"
  perl -ne 'next unless /^\++ ([\d.]+) (\S+)/ && $1 > 0; push @t, [$1, $2]; END {
      for my $i (0 .. $#t - 1) { my $w = $t[$i][1]; $w =~ s{.*/}{}; $s{$w} += $t[$i + 1][0] - $t[$i][0]; $n{$w}++ }
      printf "%s %.2f %d\n", $_, $s{$_}, $n{$_} for (sort { $s{$b} <=> $s{$a} } keys %s)[0 .. 11] }' "$OUT/logs/xtrace.$name.log" \
    | while read -r w sec n; do [ -n "$w" ] && emit "xtrace.$name.word.$w(x$n)" "$sec"; done
}
if [ "${WBP_ONLY:-}" = xtrace ]; then
  make_clean xtrace
  (cd "$ROOT/webviews" && webviews_install . >/dev/null && bun scripts/pages/gen-strings.mjs >/dev/null)
  CMUX_WEB_BUNDLES_PREPARED=1 xtrace_builder agent-pane "$ROOT/scripts/cmux-next/build-agent-pane-web.sh" --out "$SCR/xtrace/agent-pane"
  CMUX_WEB_BUNDLES_PREPARED=1 xtrace_builder pages "$ROOT/scripts/cmux-next/build-pages-web.sh" --out "$SCR/xtrace/pages"
  exit 0
fi

# 1. End to end, as a DEV build runs it.
make_clean e2e
phase e2e.clean "$BWB" && builder_lines e2e.clean "$OUT/logs/e2e.clean.log"
phase e2e.noop "$BWB"
phase e2e.noop2 "$BWB"
edit_leaf
phase e2e.edit_leaf "$BWB" && builder_lines e2e.edit_leaf "$OUT/logs/e2e.edit_leaf.log"
git -C "$ROOT" checkout -q -- "$LEAF"
phase e2e.revert_leaf "$BWB"
[ "${WBP_ONLY:-}" = e2e ] && exit 0

# 2. The stages alone.
phase noop.key_stamp python3 "$ROOT/scripts/cmux-next/web-bundle-key.py" "$ROOT" --stamp
phase noop.store_sync "$ROOT/scripts/cmux-next/sync-app-runtime.sh" --store
phase noop.bridge_verify "$ROOT/scripts/cmux-next/build-cloud-v2-bridge.sh" --verify
phase noop.inspector_check "$ROOT/scripts/cmux-next/build-optchat-inspector-web.sh" --check
make_clean stage
phase stage.bun_install_cold_cache webviews_install "$ROOT/webviews"
rm -rf "$ROOT/webviews/node_modules"
phase stage.bun_install_warm_cache webviews_install "$ROOT/webviews"
phase stage.bun_install_noop webviews_install "$ROOT/webviews"
(cd "$ROOT/webviews" && phase stage.gen_strings bun scripts/pages/gen-strings.mjs)
(cd "$ROOT/webviews" && phase stage.gen_strings_again bun scripts/pages/gen-strings.mjs)
(cd "$ROOT/webviews" && phase stage.gen_github_refs_wasm bun scripts/gen-github-refs-wasm.mjs)
(cd "$ROOT/webviews" && phase stage.gen_github_refs_wasm_again bun scripts/gen-github-refs-wasm.mjs)
export CMUX_WEB_BUNDLES_PREPARED=1
for b in agent-pane pages agent-activity webviews-app; do
  case "$b" in
    agent-pane) cmd=("$ROOT/scripts/cmux-next/build-agent-pane-web.sh") ;;
    pages) cmd=("$ROOT/scripts/cmux-next/build-pages-web.sh") ;;
    agent-activity) cmd=("$ROOT/scripts/cmux-next/build-agent-activity-web.sh") ;;
    webviews-app) cmd=("$ROOT/scripts/build-webviews-app.sh" --skip-checks) ;;
  esac
  : > "$OUT/logs/cmds.$b.tsv"
  phase "alone.$b" with_shim "$OUT/logs/cmds.$b.tsv" "${cmd[@]}" --out "$SCR/alone/$b" && cmd_lines "alone.$b" "$OUT/logs/cmds.$b.tsv"
done
unset CMUX_WEB_BUNDLES_PREPARED
phase stage.builders_parallel_force "$BWB" --force && builder_lines stage.force "$OUT/logs/stage.builders_parallel_force.log"
(cd "$ROOT/webviews" && phase ci_only.typecheck bun run typecheck)
(cd "$ROOT/webviews" && phase ci_only.verify_tanstack_router bun run verify:tanstack-router)

# 3. Variants (out-root builds: the same work, written to a scratch tree).
phase variant.babel_out_root "$BWB" --out-root "$SCR/v-babel" && builder_lines variant.babel "$OUT/logs/variant.babel_out_root.log"
CMUX_REACT_COMPILER=oxc phase variant.oxc_out_root "$BWB" --out-root "$SCR/v-oxc" && builder_lines variant.oxc "$OUT/logs/variant.oxc_out_root.log"
export CMUX_VITE_TRANSFORM_CACHE="$SCR/transforms"
phase variant.tcache_cold "$BWB" --force && builder_lines variant.tcache_cold "$OUT/logs/variant.tcache_cold.log"
edit_leaf
phase variant.tcache_edit_leaf "$BWB" && builder_lines variant.tcache_edit_leaf "$OUT/logs/variant.tcache_edit_leaf.log"
git -C "$ROOT" checkout -q -- "$LEAF"
unset CMUX_VITE_TRANSFORM_CACHE

# 4. The bundlers' own output: esbuild metafiles of every builder, and Vite's CPU profile of the webviews app.
phase profile.report_dir "$BWB" --out-root "$SCR/v-report" --report-dir "$OUT/metafiles"
(
  cd "$ROOT/webviews" || exit 1
  rm -f ./*.cpuprofile
  CMUX_WEBVIEWS_OUT_DIR="$SCR/v-profile" phase profile.vite_build_profile bun run vp build --profile
  for f in ./*.cpuprofile; do [ -f "$f" ] && mv "$f" "$OUT/vite-$(basename "$f")"; done
)
(cd "$ROOT/webviews" && CMUX_WEBVIEWS_OUT_DIR="$SCR/v-debug" DEBUG="vite:*,rolldown:*" phase profile.vite_build_debug bun run vp build --debug)
ls -la "$OUT" "$OUT/metafiles" 2>/dev/null | sed 's/^/  /'
echo "results: $RESULTS"
