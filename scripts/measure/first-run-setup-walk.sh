#!/usr/bin/env bash
# Goal next-first-run-setup (cmuxterm-hq goals/next-first-run-setup.md) read once on a fleet Mac, outside the
# synthetic-probes onboarding walk: the newest NEXT Nightly (or build=JOB, dmg=URL) as a fresh side instance
# (scripts/cmux-next/side-instance.sh: its own identity and state, no NEXT state), launched with --onboarding (the
# on side) and then with no flag (the off side, as it ships: onboarding is off by default since cmux 5bef2324).
# Each launch's windows are read by accessibility every 5 s for 45 s, and the rows are judged as hq's
# onboarding_golden_path_probe.py setup_rows does: no row without the title "Set Up cmux"; agents needs both
# "Claude Code" and "Codex", account "cmux account", cli "command line", classic "cmux Classic" (only when Classic
# left a session on this Mac). This changes no default.
# On the on side, before the rows are read, the first-run steps in front of Home's card are pressed through as a new
# person does, the way hq's walk does (cua_make_it_yours, cua_meet_chief; hq#38193): Make cmux Yours' Continue (else
# Skip), then Meet Chief's Continue on each step and Start chatting (Skip after 5 looks with no step button). The
# fresh --onboarding window opens on Make cmux Yours and the card waits behind it and Meet Chief, so a walk that
# presses nothing reads no "Set Up cmux".
# classic=seed: when this Mac has no Classic session, seed cmux's tests/fixtures/classic-to-next session where Classic
# saves it (~/Library/Application Support/cmux/session-com.cmuxterm.app.json, its folders made under the walk's
# scratch), as hq's walk does for its Classic launch (seed_classic), and remove only what the seed made at exit. Then
# the on side must also show the classic row (the goal's Classic 4/4).
#   cmux-ci run --class exclusive --label measure --label cua-driver-granted --display --script scripts/measure/first-run-setup-walk.sh \
#     --ref <sha> [--arg=build=JOB|dmg=URL] [--arg=classic=seed] --artifact .build/first-run-setup-walk/report.tgz --timeout 1800
# Prints `FRSW side=on|off title=0|1 rows=a,b,... presses=... classic_dialog=0|1 {...}` per side, then `FRSW exit=N`
# (0: on shows the title and agents, account and cli, plus classic when Classic state is on this Mac; off shows no title).
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/first-run-setup-walk"
rm -rf "$out" && mkdir -p "$out"
dmg="" build_job="" app_given="" seed=0 mode=setup
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build_job="${arg#build=}" ;;
    classic=seed) seed=1 ;;
    mode=decisions) mode=decisions ;;
    app=/*) app_given="${arg#app=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
[[ -z "$build_job" || ( -z "$dmg$app_given" && "$build_job" =~ ^[0-9a-f]{24}$ ) ]] || { echo "use one app source: build=JOB, dmg=URL or app=PATH" >&2; exit 2; }
if [[ -z "$build_job$dmg$app_given" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
  [[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
fi
echo "FRSW host $(hostname -s) macOS $(sw_vers -productVersion) session $(launchctl managername) mode $mode source ${build_job:+build=$build_job}${dmg:+dmg=$dmg}${app_given:+app=$app_given}"

work="$(mktemp -d "${TMPDIR:-/tmp}/first-run-setup-walk.XXXXXX")"
mkdir -p "$work/side"; CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)"; export CMUX_SIDE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="frswalk"
mnt=""
# shellcheck disable=SC2317  # run by the EXIT trap
seeded_file="" seeded_dir=""
cleanup() {
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  # Only what the Classic seed made: its session file, and its folder when the seed created the folder.
  [[ -n "$seeded_file" ]] && rm -f "$seeded_file"
  [[ -n "$seeded_dir" ]] && rm -rf "$seeded_dir"
  [[ -n "$mnt" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

mkdir -p "$work/app"
if [[ -n "$app_given" ]]; then
  app="$app_given"
elif [[ -n "$build_job" ]]; then
  ci="$(command -v cmux-ci || true)"; ci="${ci:-$HOME/.local/bin/cmux-ci}"
  "$ci" artifact "$build_job" "$work/app.zip" || exit 3
  ditto -x -k "$work/app.zip" "$work/app" || exit 3
  app="$(find "$work/app" -maxdepth 3 -name '*.app' -prune -print | head -1)"
else
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg" || { echo "FRSW download failed"; exit 3; }
  mnt="$work/mnt"; mkdir -p "$mnt"
  hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
  app="$work/app/cmux NIGHTLY.app"
  ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$app" || exit 3
  hdiutil detach "$mnt" >/dev/null || exit 3
  mnt=""
fi
[[ -n "$app" && -f "$app/Contents/Info.plist" ]] || { echo "FRSW no app in the supplied artifact" >&2; exit 3; }
pb() { [[ -f "$1/Contents/Info.plist" ]] || return 0; /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || true; }
echo "FRSW app $(basename "$app") version $(pb "$app" CFBundleShortVersionString) build $(pb "$app" CFBundleVersion) commit $(pb "$app" CMUXCommit)"
classic=0
classic_dir="$HOME/Library/Application Support/cmux"
[[ -d "$classic_dir" ]] && classic=1
echo "FRSW classic_state_on_host=$classic"
if [[ $seed == 1 ]]; then
  session="$classic_dir/session-com.cmuxterm.app.json"
  if [[ -e "$session" ]]; then
    echo "FRSW classic_seed=kept (a Classic session is already on this Mac)"
  else
    [[ -d "$classic_dir" ]] || { mkdir -p "$classic_dir" && seeded_dir="$classic_dir"; }
    seeded_file="$session"
    # The fixture's /Users/cmux paths moved under the scratch, its folders made (hq seed_classic).
    python3 -I - "$root/tests/fixtures/classic-to-next/session-com.cmuxterm.app.json" "$work/classic" "$session" <<'PY' || exit 3
import json, os, sys
fixture, scratch, dest = sys.argv[1:4]
def move(v):
    if isinstance(v, str):
        return v.replace("/Users/cmux/p4rt-classic/proj", scratch + "/split").replace("/Users/cmux", scratch)
    if isinstance(v, list):
        return [move(x) for x in v]
    if isinstance(v, dict):
        return {k: move(x) for k, x in v.items()}
    return v
data = move(json.load(open(fixture)))
for d in ("split/api/logs", "split/web", "split/db"):
    os.makedirs(os.path.join(scratch, d), exist_ok=True)
json.dump(data, open(dest, "w"))
n = sum(len((w.get("tabManager") or {}).get("workspaces") or []) for w in data.get("windows") or [])
print(f"FRSW classic_seed=seeded {n} workspace(s)")
PY
    classic=1
  fi
fi

# The reader: the host's CuaDriver when it has one (--label cua-driver-granted), else a swift reader compiled here. A
# freshly compiled binary holds no Accessibility grant on a fleet Mac (cmux23, 2026-11-30: exit 2 at `trusted`, no
# window read or pictured), so a host with CuaDriver reads through it; first-run-setup-walk-cua.py has the same verbs.
if [[ -x /Applications/CuaDriver.app/Contents/MacOS/cua-driver ]]; then
  drv="$root/scripts/measure/first-run-setup-walk-cua.py"; echo "FRSW reader=cua-driver"
else
  drv="$work/frsw"; echo "FRSW reader=swift"
  xcrun swiftc -O -o "$drv" scripts/measure/first-run-setup-walk.swift 2>"$out/swiftc.log" || { cat "$out/swiftc.log" >&2; exit 3; }
fi
# shot PATH: a picture of the screen (CuaDriver's, which holds Screen Recording, else screencapture).
shot() { if [[ "$drv" == *.py ]]; then "$drv" "$bid" shot "$1" >/dev/null 2>&1; else screencapture -x "$1" 2>/dev/null; fi; }

# mode=decisions (goal first-run-one-screen, cmuxterm-hq goals/first-run-one-screen.md): the shipped first launch (no
# flag) of a fresh side instance on a Mac with no Claude Code and no Codex, read by accessibility every 2 s from launch
# until the composer. Each decision screen is logged once, when it first shows, as a timestamped step:
#   FRSW step t_ms=MS at=ISO screen=NAME kind=ask|pick look=N
# and each button it presses on a pick screen as FRSW press t_ms=MS screen=NAME action=LABEL.
# Screens are named by hq's onboarding_golden_path_probe.py catalog (FIRST_SCREEN_ASKS, FIRST_SCREEN_PICKS; web
# views' page labels stripped, PAGE_LABEL), so this count and the nightly walk's first_screen.asks are the same words.
# Asks are decisions; picks (Make cmux Yours, Meet Chief: a default and Continue each) are pressed through as a new
# person does and reported apart, as the goal's precondition says. Ends with
#   FRSW decisions_before_composer=N asks=a,b picks=c,d composer=1|0 clean=1|0 t_ms=MS
# and exits 0 when N <= 1, 1 when N > 1, 3 when the walk could not judge (no words read, no grant, not a clean Mac).
decisions_walk() {
  local log="$out/decisions.log" text="$out/decisions.text" catalog="$out/catalog.py" t0 now seen="" asks="" picks="" \
    composer=0 quiet=0 misses=0 clean=1 hit kind nm action i
  : >"$text"
  for cli in claude codex; do
    if command -v "$cli" >/dev/null 2>&1; then echo "FRSW not-clean: $cli at $(command -v "$cli")"; clean=0; fi
  done
  for p in "$HOME/.claude/local/claude" "$HOME/.local/bin/claude" /opt/homebrew/bin/claude /usr/local/bin/claude \
    /opt/homebrew/bin/codex /usr/local/bin/codex "/Applications/Codex.app"; do
    [[ -e "$p" ]] && { echo "FRSW not-clean: $p"; clean=0; }
  done
  cat >"$catalog" <<'PY'
import re, sys
# Kept word for word with cmuxterm-hq tools/fleet-reconcilers/onboarding_golden_path_probe.py (FIRST_SCREEN_ASKS,
# FIRST_SCREEN_PICKS, PAGE_LABEL): a screen whose words are not here reads as no decision, there as here.
ASKS = (
    ("first-run-setup", ("Set Up cmux",)),
    ("agents-sign-in", ("Sign In to Your Agents", "Sign in to the agent CLIs")),
    ("hang-reports", ("Help Make cmux Faster", "Make cmux Faster?")),
    ("bring-history", ("Bring your history",)),
    ("classic-import", ("Import these classic workspaces",)),
    ("agent-tools", ("Use cmux Tools in Your Agents",)),
    ("chief-install", ("Chief needs Claude Code to answer",)),
)
PICKS = (
    ("make-it-yours", ("Make cmux Yours",)),
    ("meet-chief", ("Meet Chief", "What Chief can do", "Make it comfortable")),
)
PAGE_LABEL = re.compile(r"\bAXWebArea\s+(?:\"[^\"]*\"|\([^)]*\))")
lines = [l for l in open(sys.argv[1], errors="replace").read().splitlines() if not l.startswith("FRSW-COUNT")]
folded = " ".join(PAGE_LABEL.sub("AXWebArea", " ".join(lines)).split()).lower()
for kind, cat in (("ask", ASKS), ("pick", PICKS)):
    for name, phrases in cat:
        if any(p.lower() in folded for p in phrases):
            print(kind, name)
# The composer: the agent chat's message box (composer.prompt, "Prompt") or Home Chief's ("Ask Chief anything").
if any(l.strip() == "Prompt" for l in lines) or "ask chief anything" in folded:
    print("composer -")
PY
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  "$side" make "$name" --from "$app" --label "cmux frsw" >"$log" 2>&1 || { echo "FRSW decisions setup failed (make)"; return 3; }
  local copy bid; copy="$("$side" path "$name")"
  bid="$(pb "$copy" CFBundleIdentifier)"
  eval "$("$side" cli-env "$name")"
  t0="$(python3 -c 'import time; print(int(time.time()*1000))')"
  "$side" launch "$name" --front >>"$log" 2>&1 || { echo "FRSW decisions setup failed (launch)"; return 3; }
  if ! "$drv" "$bid" trusted >>"$log" 2>&1; then
    # A throwaway VM with SIP off (the Blacksmith pool, first-run-decisions-check.yml) grants the helper by path; a
    # fleet worker keeps SIP on and its own grants, so tcc-grant.sh refuses there and this changes nothing.
    if csrutil status 2>/dev/null | grep -q disabled; then
      # macOS asks the responsible process, which for a CI step is an ancestor (the runner's worker), so each
      # ancestor's executable is granted with the helper.
      local chain=("$drv") pid=$$ exe
      while (( pid > 1 )); do
        exe="$(ps -o comm= -p "$pid" 2>/dev/null)"; [[ "$exe" == /* && -x "$exe" ]] && chain+=("$exe")
        pid="$(ps -o ppid= -p "$pid" 2>/dev/null | tr -d ' ')"; [[ "$pid" =~ ^[0-9]+$ ]] || break
      done
      "$root/scripts/measure/cu-driver-eval/tcc-grant.sh" "${chain[@]}" >>"$log" 2>&1 || true
      sleep 2
    fi
    "$drv" "$bid" trusted >>"$log" 2>&1 || {
      "$root/scripts/measure/cu-driver-eval/tcc-grant.sh" --diagnose >"$out/tcc-diagnose.txt" 2>&1 || true
      echo "FRSW decisions no Accessibility grant for the helper (SIP: $(csrutil status 2>/dev/null | tr -d '\n'))"; return 3; }
  fi
  # 90 looks 2 s apart (3 min) at most; done once the composer shows with no pick screen for 3 looks in a row.
  for i in $(seq 1 90); do
    "$drv" "$bid" text >"$out/look.ax" 2>>"$log" || true
    grep -v '^FRSW-COUNT' "$out/look.ax" >>"$text"
    now="$(python3 -c 'import time; print(int(time.time()*1000))')"
    hit="$(python3 -I "$catalog" "$out/look.ax")"
    local onpick=0
    while read -r kind nm; do
      [[ -z "$kind" ]] && continue
      if [[ $kind == composer ]]; then composer=1; continue; fi
      [[ $kind == pick ]] && onpick=1
      [[ ",$seen," == *",$kind:$nm,"* ]] && continue
      seen="$seen,$kind:$nm"
      action=none
      if [[ $kind == ask ]]; then asks="${asks:+$asks,}$nm"; else picks="${picks:+$picks,}$nm"; fi
      echo "FRSW step t_ms=$((now - t0)) at=$(date -u +%Y-%m-%dT%H:%M:%SZ) screen=$nm kind=$kind look=$i"
      screencapture -x "$out/step-$nm.png" 2>/dev/null || true
    done < <(printf '%s\n' "$hit")
    if (( onpick )); then
      quiet=0
      if grep -qi 'make cmux yours' "$out/look.ax"; then
        action="$("$drv" "$bid" press "Continue" "Skip" 2>>"$log")" && echo "FRSW press t_ms=$((now - t0)) screen=make-it-yours action=$action"
      else
        # Skip only after 5 looks with no step button, as press_through and hq's cua_meet_chief do.
        if action="$("$drv" "$bid" press "Start chatting" "Continue" 2>>"$log")"; then misses=0
          echo "FRSW press t_ms=$((now - t0)) screen=meet-chief action=$action"
        elif (( ++misses >= 5 )) && action="$("$drv" "$bid" press "Skip" 2>>"$log")"; then misses=0
          echo "FRSW press t_ms=$((now - t0)) screen=meet-chief action=$action"
        fi
      fi
    elif grep -qv '^FRSW-COUNT' "$out/look.ax"; then
      # Settled: 3 looks with the composer read and no pick, or 8 (16 s) with words but no pick when its label
      # was not read (the count holds either way; composer=0 says the end was a settle, not the composer).
      (( ++quiet >= (composer ? 3 : 8) )) && break
    fi
    sleep 2
  done
  screencapture -x "$out/decisions-end.png" 2>/dev/null || true
  local n=0; [[ -n "$asks" ]] && n="$(tr ',' '\n' < <(printf '%s\n' "$asks") | grep -c .)"
  echo "FRSW decisions_before_composer=$n asks=${asks:-none} picks=${picks:-none} composer=$composer clean=$clean t_ms=$((now - t0)) looks=$i"
  "$side" stop "$name" >>"$log" 2>&1 || true
  [[ -s "$text" ]] || { echo "FRSW decisions read no words from the app"; return 3; }
  (( clean )) || return 3
  (( n <= 1 )) || return 1
  return 0
}
if [[ $mode == decisions ]]; then
  decisions_walk; status=$?
  sort -u "$out/decisions.text" 2>/dev/null | head -150 | sed 's/^/FRSW decisions-text: /'
  tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . || exit 3
  echo "FRSW exit=$status"
  exit "$status"
fi

# rows FILE: setup_rows of the text in FILE, comma-joined (empty without the title).
rows() {
  local t; t="$(tr '\n' ' ' <"$1" | tr -s '[:space:]' ' ' | tr '[:upper:]' '[:lower:]')"
  [[ "$t" == *"set up cmux"* ]] || return 0
  local r=()
  [[ "$t" == *"claude code"* && "$t" == *"codex"* ]] && r+=(agents)
  [[ "$t" == *"cmux account"* ]] && r+=(account)
  [[ "$t" == *"command line"* ]] && r+=(cli)
  [[ "$t" == *"cmux classic"* ]] && r+=(classic)
  (IFS=,; echo ${r[*]+"${r[*]}"})
}

# press_through LOG TEXT: the immersive onboarding's Skip (an older build: Make cmux Yours), then Meet Chief, pressed as a
# new person does (both sides: a fresh install shows the immersive onboarding with or without --onboarding); echoes
# the labels pressed, comma-joined. Stops once "Set Up cmux" shows, or after 30 looks 2 s apart.
press_through() {
  local pressed=() misses=0 yours=0 t
  for _ in $(seq 1 30); do
    "$drv" "$bid" text >"$out/press.ax" 2>>"$1" || true
    grep -v '^FRSW-COUNT' "$out/press.ax" >>"$2"
    t="$(tr '\n' ' ' <"$out/press.ax" | tr '[:upper:]' '[:lower:]')"
    [[ "$t" == *"set up cmux"* ]] && break
    if [[ "$t" == *"meet chief"* || "$t" == *"what chief can do"* || "$t" == *"make it comfortable"* ]]; then
      if p="$("$drv" "$bid" press "Start chatting" "Continue" 2>>"$1")"; then pressed+=("chief:$p"); misses=0
      elif (( ++misses >= 5 )) && p="$("$drv" "$bid" press "Skip" 2>>"$1")"; then pressed+=("chief:$p"); misses=0; fi
    elif [[ "$t" == *"welcome to cmux"* || "$t" == *"customize cmux"* ]]; then
      # The immersive onboarding, a fresh install's only one since the Make cmux Yours window went (#75612): Skip.
      p="$("$drv" "$bid" press "Skip" 2>>"$1")" && pressed+=("immersive:$p")
    elif [[ "$t" == *"make cmux yours"* ]]; then
      (( ++yours <= 3 )) && shot "$out/yours-$yours.png"  # what a person sees: is Continue drawn?
      p="$("$drv" "$bid" press "Continue" "Skip" 2>>"$1")" && pressed+=("yours:$p")
    fi
    sleep 2
  done
  (IFS=,; echo ${pressed[*]+"${pressed[*]}"})
}

status=0
for which in on off; do
  log="$out/$which.log"; text="$out/$which.text"; : >"$text"
  "$side" stop "$name" >/dev/null 2>&1 || true
  "$side" remove "$name" >/dev/null 2>&1 || true
  "$side" make "$name" --from "$app" --label "cmux frsw" >"$log" 2>&1 || { echo "FRSW side=$which setup failed (make)"; status=3; continue; }
  copy="$("$side" path "$name")"
  bid="$(pb "$copy" CFBundleIdentifier)"
  flag=(); [[ $which == on ]] && flag=(--onboarding)
  eval "$("$side" cli-env "$name")"  # the copy's CLI at the copy, not the runner's acpmux
  "$side" launch "$name" --front -- ${flag[@]+"${flag[@]}"} >>"$log" 2>&1 || { echo "FRSW side=$which setup failed (launch)"; status=3; continue; }
  sock="$("$side" socket "$name")"
  waited=0
  for _ in $(seq 1 90); do [[ -S "$sock" ]] && break; sleep 1; waited=$((waited + 1)); done
  "$drv" "$bid" trusted >>"$log" 2>&1 || { echo "FRSW side=$which no Accessibility grant for the step"; status=2; break; }
  presses="$(press_through "$log" "$text")"  # both sides: a fresh install shows the immersive onboarding with or without --onboarding
  best="" counts=""
  for i in $(seq 1 9); do
    sleep 5
    "$drv" "$bid" text >"$out/$which-$i.ax" 2>>"$log" || true
    grep -v '^FRSW-COUNT' "$out/$which-$i.ax" >>"$text"
    counts="$counts $(grep '^FRSW-COUNT' "$out/$which-$i.ax" | cut -d' ' -f2-)"
    [[ $i == 5 ]] && shot "$out/$which.png"
    r="$(rows "$out/$which-$i.ax")"; [[ ${#r} -gt ${#best} ]] && best="$r"
  done
  title=0; grep -qi 'set up cmux' "$text" && title=1
  union="$(rows "$text")"
  dialog=0; grep -qi 'import these classic workspaces' "$text" && dialog=1
  echo "FRSW side=$which title=$title rows=${union} best_single_read=${best} presses=${presses:-none} classic_dialog=$dialog socket_s=$waited reads:${counts}"
  if [[ $which == on ]]; then
    [[ $title == 1 && "$union" == *agents* && "$union" == *account* && "$union" == *cli* ]] || status=1
    [[ $classic == 0 || "$union" == *classic* ]] || status=1
  else [[ $title == 0 ]] || status=1; fi
  "$side" stop "$name" >>"$log" 2>&1 || true
done
sort -u "$out/on.text" 2>/dev/null | head -150 | sed 's/^/FRSW on-text: /'
sort -u "$out/off.text" 2>/dev/null | head -60 | sed 's/^/FRSW off-text: /'
tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz . || exit 3
echo "FRSW exit=$status"
exit "$status"
