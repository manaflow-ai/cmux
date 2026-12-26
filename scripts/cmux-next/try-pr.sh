#!/usr/bin/env bash
# Try a pull request in cmux NEXT without waiting for a dev build when it does not need one
# (docs/cmux-next/hot-reload.md, "Try a pull request"). Fetches the PR's head with git (no GitHub
# API), sorts its change with live_apply.py, then takes the cheapest path:
#
#   no-app      nothing in the app changes: says so and stops
#   web-live    patches the PR's web UI in: web-overlay.sh follow PR, no build
#   strings     string catalogs only: as web-live (the web pages' strings come from the catalogs);
#               Swift shows its source strings and its translations wait for the next build
#   daemon      swaps the PR's daemon into the app, terminals kept (hot-apply.py apply --branch):
#               the cmux binary CI published for the PR head's cmux-tui tree, else the one in the
#               PR's fleet dev build; its web UI, if any, is patched in as for web-live
#   swift-live, rebuild
#               says why it needs a new binary; a free warm slot (scripts/cmux-next/loop: a fleet Mac's
#               checkout with a warm Debug build) builds it incrementally and that app opens; else, or with
#               --cold, the fleet dev build (cmux-ci build cmux, the same build the HQ request gives,
#               tagged pr-N), waited for and opened
#   ios-only    the Mac app does not change
#
#   try-pr.sh PR [--here] [--from APP] [--front|--shown] [--no-build] [--cold] [--dry-run] [--port N] [--fork]
#                [--live-code LOG] [--dev-backend]
#   try-pr.sh PR --stop             quit and remove the PR's side instance and its dev server
#
# By default the PR opens in a side instance, "cmux PR #N" (side-instance.sh pr-N): a copy of APP
# (default /Applications/cmux NEXT.app; a nightly or a DEV build) with its own data, socket,
# daemon, settings and web overlay, so your app and its sessions are not touched. Like every cmux
# build on the Mac, it shares two folders: agent-home (the folder a chat with no folder runs in)
# and Chat Uploads. A rebuild opens the PR's own build
# there instead of the copy. --here patches the running app instead (the web overlay of your
# cmux-next.json), and for a rebuild only prints where the build is. --no-build stops at the
# verdict when the PR needs a build. The side instance opens parked (side-instance.sh launch: on a display no person
# looks at, never activating, so an agent's try on a person's Mac draws nothing on their screens); --shown opens it
# on the person's screens behind their windows, --front in front. --dry-run prints the
# verdict and the commands it would run. --port and --fork go to web-overlay.sh follow; a side
# instance's dev server takes the first free port from 20000 + N % 10000 (and keeps it) unless --port
# names one.
#
# The dev build you open is built for you, so it targets production (cmux.com, production sign-in), where
# your own account signs in (cmux-ci build cmux --production). --dev-backend builds it with the offline dev
# backend instead, as agents' builds and a build taken only for its daemon always are.
#
# --live-code LOG: APP is a live code build (docs/cmux-next/live-code.md) and LOG its reload.sh log.
# A swift-live PR whose changes are edits to existing Swift files of the CmuxNext modules is then applied with
# no build: the PR's diff goes onto APP's commit (CMUXCommit; a build stamped CMUXCommitDirty, or with
# none, is refused) in a scratch worktree, is sorted again
# there, and scripts/live-code/patch.py compiles those files against the build into the copy's
# live-code/ folder, which the running copy loads (with --here, your app's live folder, Labs > Live
# Code). Anything else takes the dev build, saying why. The verdict is a hint (live_apply.py), so
# the copy's live-code.log says what it applied or refused.
#
# A daemon PR swaps only the daemon: the copy (or, with --here, APP) keeps its own Swift and web, and
# its daemon hands off to the PR's build the way `cmux live start --rust` does, with every terminal
# kept. It is refused for the dev build when APP has Rust the PR's branch lacks (APP was built after
# the PR branched and cmux-tui changed since), when the PR changes Rust the app links (FFI), or when
# CMUXCommit does not resolve. An APP built before the PR's base takes the daemon too: the Swift, resources
# and web merged into the base since are named as left out (they wait for the next nightly), and the PR's own
# web, which may lean on that Swift, takes the dev build instead. `scripts/cmux-next/hot-apply.py rollback` (state in the copy's
# hot-apply/ folder, with --here the default one) puts APP's own daemon back.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
usage() { awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }

pr="${1:-}"; [[ "$pr" =~ ^[0-9]+$ ]] || usage 1; shift
cold="" dry="" here="" front="" nobuild="" stop="" port="" from="/Applications/cmux NEXT.app" follow=() live_log="" dev_backend=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --here) here=1; shift ;;
    --front) front=--front; shift ;;
    --shown) front=--shown; shift ;;
    --no-build) nobuild=1; shift ;;
    --dev-backend) dev_backend=1; shift ;;
    --build) shift ;;  # the default now; kept so older commands still run
    --cold) cold=1; shift ;;  # the fleet build, with no warm slot first
    --stop) stop=1; shift ;;
    --from) [[ $# -ge 2 ]] || usage 1; from="${2%/}"; shift 2 ;;
    --port) [[ $# -ge 2 ]] || usage 1; port="$2"; shift 2 ;;
    --fork) follow+=(--fork); shift ;;
    --live-code) [[ $# -ge 2 ]] || usage 1; live_log="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) usage 1 ;;
  esac
done

side="$ROOT/scripts/cmux-next/side-instance.sh"
# SIDE_INSTANCE_PLISTBUDDY: a stand-in for tests, as in side-instance.sh.
buddy="${SIDE_INSTANCE_PLISTBUDDY:-/usr/libexec/PlistBuddy}"
name="pr-$pr"
# What the PR goes into, as messages name it.
target_name="cmux PR #$pr"; [[ -z "$here" ]] || target_name="your app"
# Runs a command, or prints it under --dry-run.
run() {
  if [[ -n "$dry" ]]; then printf 'would run:'; printf ' %q' "$@"; echo; else "$@"; fi
}
# The side instance's environment for web-overlay.sh, in this shell.
side_env() { if [[ -z "$dry" ]] || "$side" path "$name" >/dev/null 2>&1; then eval "$("$side" env "$name")"; fi; }

# One physical root for this script and side-instance.sh (which resolves it the same way), so the
# marker, pid and build paths both use agree.
side_root="${CMUX_SIDE_ROOT:-$HOME/Library/Application Support/cmux-side}"
mkdir -p "$side_root"; side_root="$(cd "$side_root" && pwd -P)"; export CMUX_SIDE_ROOT="$side_root"
if [[ -n "$stop" ]]; then
  if "$side" path "$name" >/dev/null 2>&1; then
    side_env
    run "$ROOT/scripts/cmux-next/web-overlay.sh" server off
    run "$side" remove "$name"
  else
    echo "no side instance for #$pr"
  fi
  # Its port reservations go too (by the PR each names: remove has deleted its saved port).
  for held in "$side_root/ports/"*; do
    if [[ -d "$held" && "$(cat "$held/pr" 2>/dev/null)" == "$pr" ]]; then run rm -rf "$held"; fi
  done
  # The fleet builds this script downloaded for the PR go too.
  for build in "$side_root/builds/pr-$pr-"*; do
    if [[ -d "$build" ]]; then run rm -rf "$build"; fi
  done
  exit 0
fi

base_ref="${CMUX_TRY_PR_BASE:-feat-cmux-next}"
# Into a ref of the PR's own, not FETCH_HEAD: tries of several PRs started together in one checkout each rewrite
# FETCH_HEAD, and one read another's head (2026-12-08: #77011's try queued #77041's head).
git -C "$ROOT" fetch --no-recurse-submodules -q origin "+refs/pull/$pr/head:refs/try-pr/$pr" \
  "+refs/heads/$base_ref:refs/remotes/origin/$base_ref"
head="$(git -C "$ROOT" rev-parse "refs/try-pr/$pr")"
base="$(git -C "$ROOT" merge-base "$head" "origin/$base_ref")"

result="$(python3 "$ROOT/scripts/cmux-next/live_apply.py" --repo "$ROOT" --json "$base" "$head")"
verdict="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["verdict"])' < <(printf '%s\n' "$result"))"
echo "#$pr at $head: $verdict"
python3 -c '
import json, sys
for reason, paths in sorted(json.load(sys.stdin)["reasons"].items()):
    print("  " + reason + ": " + ", ".join(paths[:5]) + (" …" if len(paths) > 5 else ""))
' < <(printf '%s\n' "$result")

# The verdict above sorts the PR against its own base. A web-live verdict must also hold for the app
# it patches: the PR's web UI can lean on Swift that came into the base after APP was built, and
# that Swift is not in APP. So the change is sorted again from APP's commit (CMUXCommit) when APP is
# older than the PR's base; anything but web UI from there means the PR's Swift side is not in that
# build, and the live apply is refused for the dev build. An APP at or after the PR's base has all
# the Swift the PR was written against.
if [[ ( "$verdict" == web-live || "$verdict" == strings ) && -f "$from/Contents/Info.plist" ]]; then
  recorded="$("$buddy" -c 'Print :CMUXCommit' "$from/Contents/Info.plist" 2>/dev/null || true)"
  # Only a hex commit id is looked up: an empty or other value never resolves as a ref name.
  app_commit=""
  if [[ "$recorded" =~ ^[0-9a-f]{7,40}$ ]]; then
    app_commit="$(git -C "$ROOT" rev-parse --verify -q "${recorded}^{commit}" 2>/dev/null || true)"
  fi
  # A reload build stamps CMUXCommitDirty when tracked files had local edits. Those are not in the
  # commit and may change or remove Swift the PR leans on, so no sort from the commit vouches for it.
  dirty="$("$buddy" -c 'Print :CMUXCommitDirty' "$from/Contents/Info.plist" 2>/dev/null || true)"
  if [[ -n "$app_commit" && "$dirty" == true ]]; then
    echo "$verdict, but $from was built at ${app_commit:0:12} with local edits, so whether it has the PR's Swift side is unknown: the dev build instead (rebuild it from a clean checkout to apply web PRs live)"
    verdict=rebuild
  elif [[ -z "$app_commit" ]]; then
    echo "$verdict, but $from's commit '${recorded}' is not in this checkout, so whether it has the PR's Swift side is unknown: the dev build instead (git fetch first, or --from another app)"
    verdict=rebuild
  elif git -C "$ROOT" merge-base --is-ancestor "$base" "$app_commit"; then
    :
  elif git -C "$ROOT" merge-base --is-ancestor "$app_commit" "$base"; then
    against="$(python3 "$ROOT/scripts/cmux-next/live_apply.py" --repo "$ROOT" --json "$app_commit" "$head")"
    again="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["verdict"])' < <(printf '%s\n' "$against"))"
    if [[ "$again" != web-live && "$again" != strings && "$again" != no-app ]]; then
      echo "$verdict against its base, but $from was built at ${app_commit:0:12}, before it: from there the change is $again, so the PR's Swift side is not in that build. No live apply: the dev build instead"
      python3 -c '
import json, sys
for kind, paths in sorted(json.load(sys.stdin)["files"].items()):
    if kind not in ("web-live", "strings", "no-app"):
        print("  " + kind + ": " + ", ".join(paths[:5]) + (" …" if len(paths) > 5 else ""))
' < <(printf '%s\n' "$against")
      verdict=rebuild
    fi
  else
    echo "$verdict, but $from was built at ${app_commit:0:12}, on another line than the PR's base: whether it has the PR's Swift side is unknown, so the dev build instead"
    verdict=rebuild
  fi
fi

# Makes the side instance from APP (again when it was made from another app, APP updated since, or
# it was made with another --live-code).
make_side() {
  local app="$1" live="${2:-}" marker="$side_root/$name/.side-instance" made="" version="" was=""
  if [[ -f "$marker" ]]; then
    made="$(sed -n 's/^from=//p' "$marker")"
    version="$(sed -n 's/^version=//p' "$marker")"
    was="$(sed -n 's/^live=//p' "$marker")"
  fi
  if [[ "$made" != "$app" || "$was" != "$live" || "$version" != "$("$buddy" -c 'Print :CFBundleVersion' "$app/Contents/Info.plist" 2>/dev/null || true)" ]]; then
    if [[ -n "$made" ]]; then run "$side" stop "$name"; fi
    run "$side" make "$name" --from "$app" --label "cmux PR #$pr" ${live:+--live-code}
  fi
}
# Makes it as make_side does, then opens it.
open_side() {
  make_side "$@"
  run "$side" launch "$name" ${front:+"$front"}
}

# Waits up to SECONDS for LOG to gain a line matching PATTERN after byte OFFSET; prints the line.
await_line() {
  local log="$1" offset="$2" pattern="$3" seconds="$4" line
  for _ in $(seq 1 $((seconds * 5))); do
    line="$(tail -c +$((offset + 1)) "$log" 2>/dev/null | grep -m1 -E "$pattern" || true)"
    if [[ -n "$line" ]]; then echo "$line"; return 0; fi
    /bin/sleep 0.2
  done
  return 1
}

# The PR applied as a live code patch to a live code build (--live-code). Returns 1, saying why,
# when it cannot be; the caller then takes the dev build.
live_swift() {
  local recorded commit src made changed bad tree_id apply_id again live_dir log offset patch line
  [[ -f "$live_log" ]] || { echo "live code: no reload log at $live_log"; return 1; }
  # The build's commit as reload.sh, the fleet and the nightly stamp it, and whether tracked files had
  # local changes then: those changes are not in the commit, so a patch onto it would be built
  # against other code than the app runs.
  recorded="$("$buddy" -c 'Print :CMUXCommit' "$from/Contents/Info.plist" 2>/dev/null || true)"
  [[ -n "$recorded" ]] || { echo "live code: $from records no commit (CMUXCommit): build it again with a reload.sh that stamps one"; return 1; }
  if [[ "$("$buddy" -c 'Print :CMUXCommitDirty' "$from/Contents/Info.plist" 2>/dev/null || true)" == true ]]; then
    echo "live code: $from had local changes when it was built (CMUXCommitDirty), so its code is not ${recorded:0:12}'s"; return 1
  fi
  commit="$(git -C "$ROOT" rev-parse --verify -q "${recorded:-none}^{commit}" 2>/dev/null || true)"
  [[ -n "$commit" ]] || { echo "live code: $from's commit '${recorded}' is not in this checkout (a dirty build, or git fetch first)"; return 1; }
  if [[ -n "$dry" ]]; then
    echo "would apply #$pr's diff onto $commit, compile its Swift with scripts/live-code/patch.py --log $live_log and load it in $target_name"
    return 0
  fi
  made="$(mktemp -d "${TMPDIR:-/tmp}/try-pr-live.XXXXXX")"; src="$made/src"
  # The build's commit with the PR's change on it: what the patch is compiled from.
  drop() { trap - EXIT INT TERM; git -C "$ROOT" worktree remove --force "$src" 2>/dev/null || true; rm -rf "$made"; }
  # Gone on every way out, Ctrl-C and a kill included. (live_swift runs as an if condition, so set -e
  # is off in it: each step's failure is checked.)
  trap drop EXIT
  trap 'drop; exit 130' INT TERM
  if ! git -C "$ROOT" worktree add -q --detach "$src" "$commit"; then
    drop; echo "live code: no scratch worktree of $commit"; return 1
  fi
  if ! git -C "$ROOT" diff --binary "$base" "$head" | git -C "$src" apply --3way -q 2>/dev/null; then
    drop; echo "live code: #$pr does not apply cleanly on the build's commit $commit"; return 1
  fi
  if ! git -C "$src" add -A || ! changed="$(git -C "$src" diff --cached --name-status "$commit")"; then
    drop; echo "live code: the PR's change could not be read in the scratch worktree"; return 1
  fi
  # Every CmuxNext module (plus MessagesLabHome) is patchable in a live code build
  # (scripts/live-code/lib/xcodebuild-args.sh), including newly added Swift files;
  # patch.py compiles each file with its own module's command.
  bad="$(awk -F'\t' '($1 != "M" && $1 != "A") || ($2 !~ /^Packages\/macOS\/CmuxNext\/Sources\/CmuxNext[A-Za-z0-9_]*\/.*\.swift$/ && $2 !~ /^Packages\/Shared\/CmuxMessagesLab\/Sources\/MessagesLabHome\/.*\.swift$/) { print $NF }' < <(printf '%s\n' "$changed"))"
  if [[ -n "$bad" ]]; then
    drop; echo "live code takes only edits or new Swift files in the CmuxNext modules; not: $(tr '\n' ' ' < <(printf '%s\n' "$bad"))"; return 1
  fi
  # Sorted again against the build's own commit (the PR's base may be newer or older).
  if ! tree_id="$(git -C "$src" write-tree)" ||
    ! apply_id="$(git -C "$src" -c user.name=try-pr -c user.email=try-pr@localhost commit-tree "$tree_id" -p "$commit" -m "try-pr #$pr on $commit")" ||
    ! again="$(python3 "$ROOT/scripts/cmux-next/live_apply.py" --repo "$ROOT" --json "$commit" "$apply_id" | python3 -c 'import json,sys; print(json.load(sys.stdin)["verdict"])')"; then
    drop; echo "live code: the change could not be sorted on the build's commit"; return 1
  fi
  if [[ "$again" != swift-live ]]; then drop; echo "live code: on the build's commit the change is $again"; return 1; fi
  local files=() file
  while IFS=$'\t' read -r _ file; do files+=("$file"); done < <(printf '%s\n' "$changed")
  if [[ -n "$here" ]]; then
    live_dir="${CMUX_LIVE_CODE_DIR:-$HOME/Library/Caches/cmux-next/live-code}"
  else
    live_dir="$side_root/$name/live-code"
    log="$live_dir/live-code.log"; offset="$(stat -c %s "$log" 2>/dev/null || stat -f %z "$log" 2>/dev/null || echo 0)"
    line="$(open_side "$from" 1)"; echo "$line"
    # A patch written before the watcher starts is never loaded.
    if [[ "$line" != *"already runs"* ]] && ! await_line "$log" "$offset" 'live code: (watching|cannot watch)' 60 | grep -q watching; then
      drop; echo "live code: cmux PR #$pr did not start watching $live_dir (is $from a live code Debug or bench build?)"; return 1
    fi
  fi
  log="$live_dir/live-code.log"; offset="$(stat -c %s "$log" 2>/dev/null || stat -f %z "$log" 2>/dev/null || echo 0)"
  if ! patch="$(python3 "$ROOT/scripts/live-code/patch.py" --log "$live_log" --live "$live_dir" --tree "$src" "${files[@]}")"; then
    drop; echo "live code: the patch did not compile against the build"; return 1
  fi
  drop
  echo "$patch"
  patch="$(sed -n 's/.*\/\(patch-[0-9]*-[0-9]*\.dylib\) .*/\1/p' < <(printf '%s\n' "$patch"))"
  # CMUX_TRY_PR_LIVE_WAIT: seconds to wait for the app's answer (tests shorten it).
  local wait="${CMUX_TRY_PR_LIVE_WAIT:-30}"
  if line="$(await_line "$log" "$offset" "(applied ${patch}|${patch} refused)" "$wait")"; then
    echo "$line"; [[ "$line" == *applied* ]] || return 1
  else
    # Gone before the dev build is taken, so a watcher that starts late never loads it after all.
    rm -f "$live_dir/$patch"
    echo "live code: no word from the app on $patch in $wait s, so it was removed ($([[ -n "$here" ]] && echo "is Labs > Live Code on in your live code build?" || echo "$log"))"; return 1
  fi
}

# The PR's web UI served to the side instance (or, with --here, your app) from a dev server that
# follows the PR, so later pushes hot-reload.
web_live() {
  if [[ -z "$here" ]]; then
    [[ -n "$dry" || -d "$from" ]] || { echo "no app at $from to copy (--from APP names another)" >&2; exit 1; }
    open_side "$from"
    side_env
    # The side instance keeps the port it was given; a new one takes the first free port from
    # 20000 + N % 10000, so two PRs never share a dev server.
    saved="$side_root/$name/port"
    if [[ -z "$port" && -f "$saved" ]]; then port="$(cat "$saved")"; fi
    if [[ -z "$port" ]]; then
      port=$((20000 + pr % 10000))
      # A port is this PR's once it holds the port's reservation (an atomic mkdir under the side
      # root, naming the PR), so two tries started together never pick the same free port.
      while :; do
        held="$side_root/ports/$port"
        if ! nc -z 127.0.0.1 "$port" 2>/dev/null; then
          if [[ -n "$dry" ]]; then break; fi
          mkdir -p "$side_root/ports"
          if mkdir "$held" 2>/dev/null; then echo "$pr" >"$held/pr"; break; fi
          if [[ "$(cat "$held/pr" 2>/dev/null)" == "$pr" ]]; then break; fi
        fi
        port=$((port + 1))
      done
    fi
    if [[ -z "$dry" ]]; then echo "$port" >"$saved"; fi
  fi
  run "$ROOT/scripts/cmux-next/web-overlay.sh" follow "$pr" ${port:+--port "$port"} ${follow[@]+"${follow[@]}"}
}

# The PR's daemon swapped into the side instance's copy of APP (with --here, into APP), terminals
# kept: hot-apply.py apply --branch, with BINARY when given, else the binary CI published for the
# PR head's cmux-tui tree. Returns 1, saying why, when it cannot (a web part that fails puts the
# daemon back first); 2 when the tree is not published and no BINARY was given (the caller builds it
# on the fleet); 3 when the daemon went in but the side instance did not open.
live_rust() {
  local binary="${1:-}" hot="${CMUX_TRY_PR_HOT_APPLY:-$ROOT/scripts/cmux-next/hot-apply.py}" planned code=0 target
  planned="$(python3 "$hot" plan "$head" --branch --app "$from" --repo "$ROOT")" || code=$?
  if [[ $code -ne 0 && $code -ne 3 ]] || [[ -z "$planned" ]]; then echo "daemon swap: no plan for $from (hot-apply exit $code)"; return 1; fi
  # Refused unless the Rust part applies and the daemon fits APP. The PR is daemon-only against its own
  # base, so Swift, resources and string catalogs in the plan's `left` came into the base after APP was
  # built: the daemon runs beside APP's own (the ABI checks, Rust the app links and the FFI pin, stay
  # refusals) and they are named as left out, not taken for a dev build. The PR's own web is served from
  # the branch, unless Swift is left out (that web may lean on it: the dev build then); base web the PR
  # does not change is left out with the Swift. Bundled helpers keep APP's build, as with a merged commit.
  local why sorted
  sorted="$(PR_RESULT="$result" python3 -c '
import json, os, sys
plan = json.load(sys.stdin)
pr_web = bool(json.loads(os.environ["PR_RESULT"]).get("files", {}).get("web-live"))
ok = ("web (not published for a branch)", "bundled helpers (cmux-mobile-host, ...)")
app_side = ("swift-live", "rebuild", "strings")
left = {k: v for k, v in plan["left"].items() if k not in ok and k not in app_side}
out = {k: v for k, v in plan["left"].items() if k in app_side}
web = bool(plan["left"].get("web (not published for a branch)"))
if "rust" not in plan["parts"]:
    left.setdefault("no daemon change from the app", [plan["base"]])
if out and web:
    if pr_web:
        left["web UI on Swift this app lacks"] = plan["left"]["web (not published for a branch)"]
    else:
        out["web"] = plan["left"]["web (not published for a branch)"]
    web = False
lines = lambda d: [k + ": " + ", ".join(v[:5]) + (" …" if len(v) > 5 else "") for k, v in sorted(d.items())]
print(json.dumps({"why": lines(left), "left_out": lines(out), "web": web}))
' < <(printf '%s\n' "$planned"))"
  why="$(python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)["why"]))' < <(printf '%s\n' "$sorted"))"
  if [[ -n "$why" ]]; then echo "daemon swap refused for $from:"; sed 's/^/  /' < <(printf '%s\n' "$why"); return 1; fi
  local left_out
  left_out="$(python3 -c 'import json,sys; print("\n".join(json.load(sys.stdin)["left_out"]))' < <(printf '%s\n' "$sorted"))"
  if [[ -z "$binary" && "$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("published", False))' < <(printf '%s\n' "$planned"))" != True ]]; then
    echo "the PR head's daemon is not published yet (CI publishes a same-repo PR's cmux-tui tree after its push)"
    return 2
  fi
  # A daemon PR that also changes web UI: patched in after the daemon (below).
  local web=""
  if [[ "$(python3 -c 'import json,sys; print(json.load(sys.stdin)["web"])' < <(printf '%s\n' "$sorted"))" == True ]]; then
    web=1
  fi
  if [[ -n "$here" ]]; then
    target="$from"
  else
    make_side "$from"
    target="$([[ -n "$dry" ]] && echo "<cmux PR #$pr>" || "$side" path "$name")"
    # The copy's own receipts, so `hot-apply.py rollback` of your app is not this copy's.
    export CMUX_HOT_APPLY_STATE_DIR="$side_root/$name/hot-apply"
  fi
  run python3 "$hot" apply "$head" --branch --parts rust --app "$target" --repo "$ROOT" ${binary:+--binary "$binary"} || {
    echo "daemon swap: hot-apply did not apply or check it (its receipt above says why; nothing was left changed)"; return 1
  }
  echo "daemon swapped: $target_name runs #$pr's daemon, terminals kept${here:+ (scripts/cmux-next/hot-apply.py rollback puts yours back)}"
  if [[ -n "$left_out" ]]; then
    # The app is behind the PR's base: it runs the PR's daemon, not the whole PR.
    echo "daemon only; Swift left out (merged into the base after ${from##*/} was built, it waits for the next nightly):"
    sed 's/^/  /' < <(printf '%s\n' "$left_out")
  fi
  # live_rust runs as a condition, so set -e is off in it: each step's failure is checked.
  if [[ -z "$here" ]] && ! run "$side" launch "$name" ${front:+"$front"}; then
    echo "daemon swap: cmux PR #$pr did not open (side-instance.sh launch failed; try-pr.sh $pr --stop removes it)"; return 3
  fi
  # A daemon PR that also changes web UI: that part is patched in too, or the daemon goes back, so
  # the app never runs the PR's daemon under its own older web.
  if [[ -n "$web" ]]; then
    echo "its web UI is patched in too, and hot-reloads"
    if ! web_live; then
      echo "daemon swap: the PR's web UI did not go in, so the daemon goes back"
      run python3 "$hot" rollback --app "$target" ||
        echo "daemon swap: the rollback did not finish; scripts/cmux-next/hot-apply.py rollback --app \"$target\" tries again"
      return 1
    fi
  fi
}

case "$verdict" in
  no-app)
    echo "nothing in the app changes (CI, tests, docs, tools): nothing to try"
    ;;
  ios-only)
    echo "only the iPhone app changes: nothing to try in the Mac app"
    ;;
  web-live)
    echo "web only: no build, the PR's web UI is patched in and hot-reloads"
    web_live
    ;;
  strings)
    echo "string catalogs only: no build, the copy serves the PR's web pages (their strings come from the catalogs) and Swift shows its source strings; Swift's translations wait for the next build"
    web_live
    ;;
  daemon|swift-live|rebuild)
    case "$verdict" in
      daemon) echo "the daemon or CLI changes: the PR's daemon is swapped in, no app build" ;;
      swift-live) echo "Swift changes only inside function bodies, or new Swift files: live code in a live code build (--live-code LOG), else a dev build" ;;
      rebuild) echo "the app needs a new binary: a dev build" ;;
    esac
    rust_code=""
    if [[ "$verdict" == daemon ]]; then
      rust_code=0; live_rust || rust_code=$?
      if [[ $rust_code -eq 0 ]]; then exit 0; fi
      if [[ $rust_code -eq 3 ]]; then exit 1; fi
      if [[ $rust_code -eq 2 ]]; then echo "so the fleet dev build, whose daemon is swapped in"; else echo "so a dev build"; fi
    fi
    if [[ "$verdict" == swift-live && -n "$live_log" ]]; then
      if live_swift; then exit 0; fi
      echo "so a dev build"
    fi
    if [[ -n "$nobuild" ]]; then
      echo "run again without --no-build to build it on the fleet and open it (cmux PR #$pr)"
      exit 0
    fi
    # A warm slot first (Leo, 2026-12-08: "we replace the commands that you run. It should just be routed directly
    # over"; and, of #77011 building on the fleet: why not on the Mac it is tried on?). A slot is a fleet Mac's
    # persistent checkout with a warm Debug build (scripts/cmux-next/loop); `loop push BRANCH` rebuilds only what
    # changed, where a fleet build of the same PR starts cold.
    # The slot's app is copied beside this script's builds and opened like a fleet build. Any loop failure (exit 3:
    # needs a clean build; no slot; a failed build) takes the fleet build below, as before. --cold or
    # CMUX_TRY_PR_WARM=0 skips the slot; CMUX_TRY_PR_LOOP names another loop (tests). A build taken only for its
    # daemon (rust_code 2) stays on the fleet.
    loop="${CMUX_TRY_PR_LOOP:-$ROOT/scripts/cmux-next/loop}"
    if [[ -z "$cold" && "${CMUX_TRY_PR_WARM:-1}" != 0 && "$rust_code" != 2 && -x "$loop" ]]; then
      # remote_refs (lib/origin-net.sh) tells "origin did not answer" from "no branch has this head" (a fork).
      # shellcheck source=lib/origin-net.sh
      source "$ROOT/scripts/cmux-next/lib/origin-net.sh"
      branch="" origin_silent=""
      if heads="$(ORIGIN_NET_TRIES="${ORIGIN_NET_TRIES:-2}" remote_refs "$ROOT" origin "refs/heads/*")"; then
        branch="$(printf '%s\n' "$heads" | awk -v h="$head" '$1 == h { sub("refs/heads/", "", $2); print $2; exit }')"
      else
        origin_silent=1
      fi
      if [[ -n "$dry" ]]; then
        run "$loop" push "${branch:-BRANCH}" --json
        echo "would open the warm slot's app as cmux PR #$pr, else take the fleet build below"
      elif [[ -n "$origin_silent" ]]; then
        echo "fast path: origin did not answer its branch list, so no warm slot: the fleet build"
      elif [[ -z "$branch" ]]; then
        echo "fast path: #$pr's head is on no branch of origin (a fork), so no warm slot: the fleet build"
      else
        warm_started=$SECONDS warm_code=0
        warm_json="$("$loop" push "$branch" --json)" || warm_code=$?
        # push answers {"host", "slot", "sha", "rung", "ok", "total_s", ...}; the slot's app path is in its status.
        warm="$(python3 -c '
import json, subprocess, sys
d = json.loads(sys.stdin.read() or "{}")
if not (d.get("ok") and d.get("sha") == sys.argv[1] and d.get("host")):
    sys.exit(0)
st = json.loads(subprocess.run([sys.argv[2], "status", d["host"], "--json"], capture_output=True, text=True,
                               timeout=60).stdout or "{}")
app = next((s.get("app_path") or s.get("app") for s in st.get("slots", []) if s.get("host") == d["host"]
            and str(s.get("slot")) == str(d.get("slot", "a")) and s.get("built_sha") == sys.argv[1]), "")
if app:
    print("%s\t%s\t%s\t%s" % (d["host"], app, d.get("rung", "?"), d.get("total_s", "?")))
' "$head" "$loop" < <(printf "%s\n" "$warm_json") 2>/dev/null || true)"
        if [[ $warm_code -eq 0 && -n "$warm" ]]; then
          IFS=$'\t' read -r warm_host warm_app warm_rung warm_s < <(printf "%s\n" "$warm")
          out="$side_root/builds/pr-$pr-${head:0:12}-warm"
          mkdir -p "$out"
          # The slot's own Mac: a local copy (APFS clone). Another Mac: app_delta (only the files this Mac lacks,
          # zstd, over the LAN when both are on it), else rsync over ssh.
          delta="${CMUX_APP_DELTA:-$HOME/.local/share/ws-sync/deploy/tools/app_delta.py}"
          if [[ "$warm_host" == "$(hostname -s)" || "$warm_host" == localhost ]]; then
            fetched="$(rm -rf "$out/${warm_app##*/}"; cp -cR "$warm_app" "$out/" 2>/dev/null || cp -R "$warm_app" "$out/"; echo ok)"
          elif [[ -x "$delta" ]] && "$delta" pull "$warm_host:$warm_app" "$out/${warm_app##*/}" >&2; then
            fetched=ok
          else
            fetched="$(rsync -a --delete -e "ssh -o BatchMode=yes" "$warm_host:$warm_app" "$out/" >&2 && echo ok)"
          fi
          app="$out/${warm_app##*/}"
          if [[ "$fetched" == ok && -d "$app" ]]; then
            echo "fast path: warm slot on $warm_host built #$pr ($warm_rung, ${warm_s} s); here in $((SECONDS - warm_started)) s, no fleet build (--cold takes one)"
            if [[ -n "$here" ]]; then echo "built: $app"; else open_side "$app"; fi
            exit 0
          fi
          echo "fast path: the warm slot built #$pr but its app did not come back from $warm_host: the fleet build"
        else
          echo "fast path: no warm slot took #$pr (loop exit $warm_code): the fleet build"
        fi
      fi
    fi
    ci="${CMUX_CI:-$HOME/.local/bin/cmux-ci}"
    [[ -n "$dry" || -x "$ci" ]] || { echo "no cmux-ci client at $ci (CMUX_CI names another)" >&2; exit 1; }
    # A later push with the same tag and workspace supersedes a queued build of an older head.
    build=(build cmux --ref "$head" --tag "pr-$pr" --workspace "try-pr:$pr:$(id -un)")
    # A build a person opens targets production, where their own account signs in (Leo: "why is the stuff so
    # weird to log in to dev builds?"). An agent's build, a build taken only for its daemon, and --dev-backend
    # keep the offline dev backend (and the Linux pool: production builds run on the Mac fleet).
    agent=""; if [[ -n "${CLAUDECODE:-}" || -n "$(compgen -e | grep '^CODEX_' || true)" ]]; then agent=1; fi
    if [[ -z "$dev_backend" && -z "$agent" && "$rust_code" != 2 ]]; then
      build+=(--production)
      echo "backend: production (cmux.com, your own account signs in); --dev-backend for the dev backend"
    else
      build+=(--backend-mode local)
      echo "backend: local dev backend (offline: no Cloud or sign-in)"
    fi
    # Build ahead (cmuxterm-hq build_ahead.go): the fleet may already have built this head's tree
    # (a prebuild, or anyone's equal build under another tag). Take it: the side instance opens
    # whatever .app the job holds. An older client without --any-tag still matches tag pr-N.
    build_help="$([[ -n "$dry" ]] || "$ci" build --help 2>/dev/null || true)"
    if [[ -n "$dry" || "$build_help" == *--any-tag* ]]; then build+=(--any-tag); fi
    if [[ -n "$dry" ]]; then run "$ci" "${build[@]}"; if [[ "$rust_code" == 2 ]]; then echo "would wait for it and swap its bin/cmux into $target_name"; elif [[ -n "$here" ]]; then echo "would wait for it and print where it is"; else echo "would wait for it and open it as cmux PR #$pr"; fi; exit 0; fi
    job="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' < <(printf '%s\n' "$("$ci" "${build[@]}")"))"
    echo "fleet job $job"
    # Done already means a build of this tree was ready: no build waited on.
    state="$("$ci" status "$job" 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin).get("state", ""))' 2>/dev/null || true)"
    if [[ "$state" == done ]]; then echo "built ahead: job $job already holds this tree's app"; fi
    "$ci" wait "$job" >&2 || { echo "job $job is not done; \`try-pr.sh $pr\` again picks up the same build" >&2; exit 1; }
    out="$side_root/builds/pr-$pr-${head:0:12}"
    if [[ ! -d "$out/bundle" ]]; then
      # Into a scratch folder first, so an interrupted download is never taken for a build.
      rm -rf "$out.partial"; mkdir -p "$out.partial"
      # The per-file bundle, else the zip (artifact --bundle exits 3 when the store has no bundle).
      if "$ci" artifact "$job" "$out.partial/bundle" --bundle >&2; then :
      else
        code=$?
        [[ $code -eq 3 ]] || { echo "downloading job $job's app failed (cmux-ci artifact exit $code)" >&2; exit 1; }
        "$ci" artifact "$job" "$out.partial/app.zip" >&2
        mkdir -p "$out.partial/bundle" && ditto -x -k "$out.partial/app.zip" "$out.partial/bundle"
        rm -f "$out.partial/app.zip"
      fi
      rm -rf "$out"; mv "$out.partial" "$out"
    fi
    app="$(find "$out/bundle" -maxdepth 2 -name '*.app' -type d | head -1)"
    [[ -n "$app" ]] || { echo "job $job returned no app bundle" >&2; exit 1; }
    # The tree was not published: the dev build's daemon is the PR's, swapped into your app's copy.
    if [[ "$rust_code" == 2 && -x "$app/Contents/Resources/bin/cmux" ]]; then
      code=0; live_rust "$app/Contents/Resources/bin/cmux" || code=$?
      if [[ $code -eq 0 ]]; then exit 0; fi
      if [[ $code -eq 3 ]]; then exit 1; fi
      echo "so the dev build itself"
    fi
    if [[ -z "$here" ]] && "$side" path "$name" >/dev/null 2>&1; then
      # A web-live try of an earlier head left a dev server and web-dev.json pointing at it, which
      # would serve that head's web code over the build's own: both go before the build opens.
      side_env
      run "$ROOT/scripts/cmux-next/web-overlay.sh" server off
      run "$ROOT/scripts/cmux-next/web-overlay.sh" off
    fi
    if [[ -n "$here" ]]; then
      echo "built: $app (dev-build-try $pr installs and opens it as cmux DEV try)"
    else
      open_side "$app"
    fi
    ;;
esac
