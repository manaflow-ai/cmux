#!/usr/bin/env bash
# cpu-duress: cmux NIGHTLY against Claude Code with N live chats streaming (default 25), CPU and RSS per process
# kind. Leo, 2026-11-29 ~02:15Z: "why is cmux still loading so high. we benched vs claude code. so keep optimizing
# against that". Method: scripts/cmux-next/cpu-duress.py (a local stand-in model streams every reply; no account,
# no network model). It launches the app, so it needs a fleet Mac with a console user, never a person's Mac:
#   cmux-ci run --class exclusive --display --script scripts/measure/cpu-duress.sh --ref SHA \
#     --artifact artifacts/cpu-duress/report.json [--arg=chats=25] [--arg=arms=claude-code,cmux] [--arg=window=90]
#     [--arg=rate=20] [--arg=turn=40] [--arg=idle=30] [--arg=warm=30] [--arg=profile=10]
#     [--arg=load_arms=none,normal,nice10,background] [--arg=load_per_core=4]
# load_arms: the cmux arm's chats again under host CPU load (`yes` spinners plain, nice 10, taskpolicy -b), each arm
# with the visible chat's frame p95 and the renderer's CPU % (cpu-duress.py's docstring).
# The NIGHTLY is the nightly-next appcast's newest DMG (scripts/perf-bench/fetch_browsers.py cmux-nightly); Claude
# Code is its own installer's latest release into a home under .build (rivals.sh's way), else the host's.
# Output: CPU-DURESS lines and REPORT.md in the log, artifacts/cpu-duress/{report.json,REPORT.md}.
set -euo pipefail
args=()
for arg in "$@"; do
  case "$arg" in
    chats=* | arms=* | window=* | rate=* | turn=* | idle=* | warm=* | profile=* | load_arms=* | load_per_core=*)
      name="${arg%%=*}"; args+=("--${name//_/-}" "${arg#*=}") ;;
    *) echo "cpu-duress.sh: unknown argument $arg" >&2; exit 2 ;;
  esac
done
cd "$(git rev-parse --show-toplevel)"
out="artifacts/cpu-duress"
work=".build/cpu-duress"
chmod -R u+w "$out" "$work" 2>/dev/null || true
rm -rf "$out" "$work"
mkdir -p "$out" "$work"
echo "CPU-DURESS-MACHINE host=$(scutil --get ComputerName 2>/dev/null || hostname) sha=$(git rev-parse HEAD) chip=\"$(sysctl -n machdep.cpu.brand_string)\" macos=$(sw_vers -productVersion) load=\"$(uptime | sed 's/.*load averages*: //')\""
app=""
while IFS= read -r line; do
  case "$line" in cmux-nightly=*) app="${line#cmux-nightly=}" ;; esac
done < <(python3 scripts/perf-bench/fetch_browsers.py cmux-nightly)
[ -n "$app" ] || { echo "cpu-duress.sh: no cmux NIGHTLY from fetch_browsers.py" >&2; exit 1; }
cchome="$PWD/.build/rivals-cli/home"
mkdir -p "$cchome"
cc="$cchome/.local/bin/claude"
if ! curl -fsSL --max-time 120 https://claude.ai/install.sh | HOME="$cchome" bash >"$out/claude-code-install.log" 2>&1; then
  echo "cpu-duress.sh: Claude Code install failed (see $out/claude-code-install.log)" >&2
fi
[ -x "$cc" ] || cc="$(command -v claude || true)"
[ -n "$cc" ] || { echo "cpu-duress.sh: no Claude Code CLI" >&2; exit 1; }
# The shared cache can lose the bundle between fetch and launch (cmux17, 2026-11-30 19:58Z, step ea56bf27: fetched
# and verified, then no Contents/Info.plist a minute later, every arm failed): fetch once more before giving up.
if [ ! -f "$app/Contents/Info.plist" ]; then
  echo "cpu-duress.sh: $app lost its Info.plist after fetch; fetching again" >&2
  app=""
  while IFS= read -r line; do
    case "$line" in cmux-nightly=*) app="${line#cmux-nightly=}" ;; esac
  done < <(python3 scripts/perf-bench/fetch_browsers.py cmux-nightly)
  [ -n "$app" ] && [ -f "$app/Contents/Info.plist" ] || { echo "cpu-duress.sh: no whole cmux NIGHTLY bundle after a second fetch" >&2; exit 1; }
fi
echo "CPU-DURESS-APPS cmux=$app claude-code=$cc version=\"$("$cc" --version 2>/dev/null | head -1)\""
status=0
python3 scripts/cmux-next/cpu-duress.py --out "$work" --app "$app" --claude "$cc" ${args[@]+"${args[@]}"} || status=$?
cp "$work/report.json" "$work/REPORT.md" "$out/" 2>/dev/null || true
[ -d "$work/profile" ] && cp -R "$work/profile" "$out/" || true
chmod -R u+w "$work" 2>/dev/null || true
exit "$status"
