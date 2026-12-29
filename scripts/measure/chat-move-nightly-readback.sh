#!/usr/bin/env bash
# A chat moved between Local, Cloud and AutoCloud by the CLI, every direction, in a published cmux NEXT
# NIGHTLY, on a fleet Mac. The NIGHTLY DMG is copied into a side instance (its own bundle id, data, daemon
# and config folder; the Mac's own apps are untouched), signed in with the step's own agent session
# (cmux-ci run --sign-in agent; cloud-mvp-nightly-readback.py prepare puts its refresh token in the copy's
# own token store file, never argv, environment or logs), with the Settings > Machines enrollment and placement
# gates on, plus experiments.cloudToggle for the full journey, in the copy's own settings only. The
# scripts/measure/chat-move-nightly-readback.py driver then drives the copy's
# bundled `cmux` CLI: one chat on a small git folder, moved L->C, C->A, A->L, L->A, A->C, C->L with
# `cmux chat move SESSION --on PLACE --json`, each move timed to the point where the same move answers
# `already` (the chat's row reads that place), and one move by the chat's own agent (`cmux chat move --on
# cloud` from its shell).
#   cmux-ci run --class exclusive --display --pin-strict --sign-in agent \
#     --script scripts/measure/chat-move-nightly-readback.sh --ref <sha> \
#     [--arg=build=VERSION | --arg=dmg=URL] \
#     --artifact .build/chat-move-nightly-readback/report.tgz --timeout 2400
#   build=VERSION  a NIGHTLY's build number (CFBundleVersion, e.g. 4612541169301): its DMG on files-next.cmux.com
#   dmg=URL        any NIGHTLY DMG (default: the newest in the NEXT feed)
#   local-only=1   the rig's own check, signed out (no --sign-in): make, launch, start the chat, read it local
# Leo, 2026-11-25 (ask-af0e3bf355): "cli stuff/agents being able to toggle to and from and whatever
# autocloud and such".
# Prints CMV PASS/FAIL lines with ms, then the receipt (CHAT_MOVE_READBACK {json}); report.tgz holds
# result.json and every answer. Exit 0 when every move passed, 1 on a product failure, 3 when the rig could
# not run it (no session, no download, no daemon). The copy and its sign-in are removed at the end.
set -uo pipefail
if [[ -f "$(dirname "${BASH_SOURCE[0]}")/nightly-dmg-cache.sh" ]]; then
  # shellcheck source=scripts/measure/nightly-dmg-cache.sh
  . "$(dirname "${BASH_SOURCE[0]}")/nightly-dmg-cache.sh"
fi
cd "$(dirname "$0")/../.." || exit 3
root="$PWD"
out="$root/.build/chat-move-nightly-readback"
rm -rf "$out" && mkdir -p "$out"
dmg="" build="" local_only=""
for arg in "$@"; do
  case "$arg" in
    dmg=https://*) dmg="${arg#dmg=}" ;;
    build=*) build="${arg#build=}" ;;
    local-only=1) local_only=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
if [[ -n "$build" ]]; then
  [[ "$build" =~ ^[0-9]+$ ]] || { echo "build=VERSION takes a NIGHTLY build number" >&2; exit 2; }
  dmg="https://files-next.cmux.com/nightly-next/cmux-nightly-next-macos-arm64-$build.dmg"
fi
if [[ -z "$dmg" ]]; then
  dmg="$(curl -fsSL --retry 3 --retry-all-errors https://files-next.cmux.com/nightly-next/appcast-arm64.xml \
    | grep -oE 'url="https://[^"]+-macos-arm64-[0-9]+\.dmg"' | head -1 | cut -d'"' -f2)"
fi
[[ "$dmg" == https://* ]] || { echo "no nightly DMG in the feed" >&2; exit 3; }
echo "CMV host macOS $(sw_vers -productVersion) dmg $dmg"
# A move to the Cloud needs the account: signed out, the run is the rig's (exit 3), not the product's.
[[ -n "$local_only" || -n "${CMUX_CI_SIGNIN_FILE:-}" ]] || { echo "CMV FAIL rig: no CMUX_CI_SIGNIN_FILE (send the step with --sign-in agent)"; exit 3; }

work="$(mktemp -d "${TMPDIR:-/tmp}/chat-move-readback.XXXXXX")" || exit 3
mkdir -p "$work/side" "$work/chat" || exit 3
CMUX_SIDE_ROOT="$(cd "$work/side" && pwd -P)" || exit 3
export CMUX_SIDE_ROOT
# LaunchServices and the fleet shell can use different homes. Give the copy and its CLI the same state root.
CMUX_NEXT_STATE_ROOT="$CMUX_SIDE_ROOT/state"
mkdir -m 700 "$CMUX_NEXT_STATE_ROOT" || exit 3
export CMUX_NEXT_STATE_ROOT
side="$root/scripts/cmux-next/side-instance.sh"
name="chatmove"
cleanup() {
  "$side" stop "$name" --force >/dev/null 2>&1 || true
  "$side" remove "$name" --force >/dev/null 2>&1 || true
  [[ -n "${mnt:-}" ]] && hdiutil detach "$mnt" >/dev/null 2>&1
  [[ -n "${codex_stub_pid:-}" ]] && kill "$codex_stub_pid" >/dev/null 2>&1
  rm -rf "$work"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if declare -F measure_download_nightly_dmg >/dev/null 2>&1; then
  measure_download_nightly_dmg "$dmg" "$work/nightly.dmg" cmux-chat-move-nightly/1 "CMV" || { echo "CMV FAIL rig: download failed"; exit 3; }
else
  curl -fsSL --proto '=https' --retry 3 --retry-all-errors -o "$work/nightly.dmg" "$dmg" || { echo "CMV FAIL rig: download failed"; exit 3; }
fi
mnt="$work/mnt"; mkdir -p "$mnt" "$work/app"
hdiutil attach -nobrowse -readonly -mountpoint "$mnt" "$work/nightly.dmg" >/dev/null || exit 3
ditto "$(find "$mnt" -maxdepth 1 -name '*.app' | head -1)" "$work/app/cmux NIGHTLY.app"
hdiutil detach "$mnt" >/dev/null; mnt=""
"$side" make "$name" --from "$work/app/cmux NIGHTLY.app" --label "cmux chat move" --neutral-shell \
  --bundle-env "CMUX_NEXT_STATE_ROOT=$CMUX_NEXT_STATE_ROOT" >&2 || exit 3
app="$("$side" path "$name")"
config="$CMUX_SIDE_ROOT/$name/config"

# The small folder the chat works in: one file, a git repo, nothing of the Mac's own.
folder="$work/chat/chat-move-demo"
mkdir -p "$folder"
printf '# chat move demo\n\nA small folder for the Local/Cloud/Auto read-back.\n' >"$folder/README.md"
git -C "$folder" init -q && git -C "$folder" add -A \
  && git -C "$folder" -c user.name=readback -c user.email=readback@example.invalid commit -qm init

# Settings and sign-in before the first launch, in the copy's own config and token store only.
python3 scripts/measure/cloud-mvp-nightly-readback.py prepare --app "$app" --config "$config" --out "$out" \
  | sed 's/^CMR /CMV /'
[[ ${PIPESTATUS[0]} -eq 0 ]] || exit 3
[[ -n "$local_only" || -s "$out/token-store-path" ]] || { echo "CMV FAIL rig: the copy was not signed in"; exit 3; }

# Why the copy's daemon could not sign a Cloud call (run 46341796753: the copy held a token, yet `place --on cloud`
# failed auto.unreachable in 44 ms and report.tgz kept no daemon log). The daemon mints its token with
# `cmux --json auth token` (acpmux auto_session/laptop/sign_in.rs: CMUX_BIN, else CMUX_BUNDLED_CLI_PATH, else PATH)
# and drops the CLI's stderr; here the same CLI is run with the daemon's own environment (read off its process, or
# the copy's CLI env when no daemon runs yet), its exit and stderr kept, every token redacted. The copy's acpmux
# home and app logs go into report.tgz, redacted, and the daemon's sign-in lines print as `CMV signin:`.
redact() {
  sed -E -e 's/eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*/<jwt>/g' \
    -e 's/("?(access_token|refresh_token|id_token|token|credential|secret|password)"?[[:space:]]*[:=][[:space:]]*"?)[^"[:space:],}]+/\1<redacted>/Ig' \
    -e 's/([Bb]earer )[A-Za-z0-9._~+\/=-]+/\1<redacted>/g'
}
daemon_pid() {
  local pid
  for pid in $(ps -axo pid=,command= | awk -v p="$app/" 'index($0, p) && /acpmux/ { print $1 }'); do echo "$pid"; return; done
}
signin_diag() { # WHEN
  local when="$1" d="$out/signin-$1" pid cli envfile rc src
  mkdir -p "$d"
  pid="$(daemon_pid)"
  cli="$app/Contents/Resources/bin/cmux"
  envfile="$d/daemon.env"
  if [[ -n "$pid" ]]; then
    echo "daemon pid $pid: $(ps -o command= -ww -p "$pid" 2>/dev/null | head -c 400)" >"$d/daemon.cmd"
    # The daemon's own environment (`ps -E` appends it to the command line; values may hold spaces, so a word
    # starts a new KEY=VALUE only where KEY= follows a space), then its CLI pick, run with exactly that env.
    python3 -I - "$pid" "$d" "$app/Contents/Resources/bin/cmux" <<'PY'
import os, re, shutil, subprocess, sys
pid, d, bundled = sys.argv[1:4]
cmd = subprocess.run(["ps", "-o", "command=", "-ww", "-p", pid], capture_output=True, text=True).stdout.strip()
full = subprocess.run(["ps", "-o", "command=", "-ww", "-E", "-p", pid], capture_output=True, text=True).stdout.strip()
tail = full[len(cmd):] if full.startswith(cmd) else ""
env = {}
for part in re.split(r" (?=[A-Za-z_][A-Za-z0-9_]*=)", tail.strip()):
    if "=" in part:
        k, v = part.split("=", 1)
        env[k] = v
src = f"daemon env (pid {pid}, {len(env)} vars)"
if not env:
    src = f"daemon env unreadable (pid {pid}); copy's bundled CLI with this env"
    env = dict(os.environ)
cli = env.get("CMUX_BIN") or (env.get("CMUX_BUNDLED_CLI_PATH") if os.path.isfile(env.get("CMUX_BUNDLED_CLI_PATH", "")) else None) \
    or shutil.which("cmux", path=env.get("PATH")) or "cmux"
with open(os.path.join(d, "daemon.env"), "w") as f:
    for k in sorted(env):
        f.write(f"{k}={env[k]}\n")
try:
    r = subprocess.run([cli, "--json", "auth", "token"], env=env, cwd="/", stdin=subprocess.DEVNULL,
                       capture_output=True, timeout=35)
    rc, so, se = r.returncode, r.stdout, r.stderr
except subprocess.TimeoutExpired:
    rc, so, se = 124, b"", b"timed out after 35 s"
except OSError as e:
    rc, so, se = 127, b"", str(e).encode()
open(os.path.join(d, "auth-token.out"), "wb").write(so)
open(os.path.join(d, "auth-token.err"), "wb").write(se)
open(os.path.join(d, "meta"), "w").write(f"{rc}\n{cli}\n{src}\n")
PY
    rc="$(sed -n 1p "$d/meta")"; cli="$(sed -n 2p "$d/meta")"; src="$(sed -n 3p "$d/meta")"
  else
    (eval "$("$side" cli-env "$name")"; cd / && perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 35 "$cli" --json auth token) \
      >"$d/auth-token.out" 2>"$d/auth-token.err"; rc=$?
    src="copy cli-env (no daemon running yet)"
  fi
  # The daemon's own log (its ACPMUX_HOME) and the egress audit file it was given, redacted, into report.tgz.
  local ah ea
  ah="$(sed -n 's/^ACPMUX_HOME=//p' "$envfile" 2>/dev/null | head -1)"
  ea="$(sed -n 's/^CMUX_EGRESS_AUDIT=//p' "$envfile" 2>/dev/null | head -1)"
  for f in "$ah"/daemon.log* "$ah"/*.log "$ea"; do
    [[ -n "$f" && -f "$f" ]] || continue
    tail -c 4000000 "$f" | redact >"$d/daemon-home_$(basename "$f")"
  done
  redact <"$d/auth-token.out" >"$d/auth-token.out.r"; mv "$d/auth-token.out.r" "$d/auth-token.out"
  redact <"$d/auth-token.err" >"$d/auth-token.err.r"; mv "$d/auth-token.err.r" "$d/auth-token.err"
  [[ -f "$envfile" ]] && { redact <"$envfile" | grep -vE '^(CMUX_CI_SIGNIN_FILE|.*(TOKEN|SECRET|KEY|PASS)[A-Z_]*)=' >"$envfile.r"; mv "$envfile.r" "$envfile"; }
  local origin has
  origin="$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1])).get("api_origin",""))' "$d/auth-token.out" 2>/dev/null)"
  has="$(grep -q '"access_token"' "$d/auth-token.out" && echo yes || echo no)"
  echo "CMV signin: $when auth token via $src cli=$cli exit=$rc access_token=$has api_origin=${origin:-none} stderr=$(head -c 300 "$d/auth-token.err" | tr '\n' ' ')" | tee -a "$out/run.log"
  # The copy's acpmux homes and app logs, redacted.
  local f rel
  for f in "$HOME"/.acpmux/daemon.log* "$HOME"/.acpmux/builds/*side-"$name"*/*.log* "$HOME"/.acpmux/builds/*side-"$name"*/panics.jsonl \
    "$CMUX_SIDE_ROOT/$name"/*.log; do
    [[ -f "$f" ]] || continue
    rel="$(echo "${f#"$HOME"/}" | tr '/' '_')"
    tail -c 4000000 "$f" | redact >"$d/$rel"
  done
  grep -hE 'registering did not go through|sign-in token|signed in|no Auto mode|sign the request|did not answer the sign-in|auth token|auto\.unreachable|cmux Cloud API did not answer' \
    "$d"/*.log* "$d"/*panics* 2>/dev/null | tail -n 12 | while IFS= read -r line; do
    echo "CMV signin: $when log: ${line:0:400}" | tee -a "$out/run.log"
  done
  return 0
}

eval "$("$side" env "$name")"
# The copy's CLI identity: its control socket and build key, with the runner's acpmux names unset (run 46212427562:
# the CLI asked a daemon no one started).
eval "$("$side" cli-env "$name")" || exit 3
# The chat's agent, installed for the copy before its app starts (as cloud-move-matrix.sh does): a fleet Mac's runner
# user has no Claude Code or Codex, so the copy started its chat on Chief and every move to Cloud answered "Cloud v2
# does not run chief" (cmux-bridge acpmux.ts moves only an agent family it runs). Codex is cmux's managed runtime
# (pinned release, SHA-256 checked), answering from the model stub on this Mac, never a real model or login.
# Leo, 2026-12-08: always stub the model in CI.
cli="$app/Contents/Resources/bin/cmux" harness=""
if "$cli" acp harness install codex --json >"$out/harness-install-codex.log" 2>&1; then
  codex_bin="$(tail -n 1 "$out/harness-install-codex.log" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("path") or "")' 2>/dev/null || true)"
else
  codex_bin=""; echo "CMV harness install codex refused: $(tail -n 1 "$out/harness-install-codex.log")"
fi
if [[ -x "$codex_bin" ]]; then
  # A move reads and restores the Codex transcript under $HOME/.codex/sessions (cloud-ts move-git.ts), so the stub's
  # Codex goes there unless that HOME holds a real login or config (a person's Mac), which it never touches.
  # codex-stub-home.py pick-home: an earlier run's stub sign-in there is reused, a real one never touched.
  codex_home="$(python3 -I scripts/measure/codex-stub-home.py pick-home "$HOME" "$work")" || codex_home="$work/codex-home"
  codex_home_arg=()
  if stub="$(python3 -I scripts/measure/codex-stub-home.py local "$codex_home" "$out" 2>"$out/codex-stub.err")"; then
    codex_stub_pid="${stub##* }"; codex_home_arg=(--home "$codex_home")
    echo "CMV codex stub: $stub (home $codex_home)"
  else
    echo "CMV codex stub refused: $(tail -n 1 "$out/codex-stub.err")"
  fi
  # The installed program is the codex CLI, which acpmux bridges as `codex app-server` (cloud-move-matrix.sh).
  if "$cli" acp harness add codex --example codex --command "$codex_bin" --arg app-server ${codex_home_arg[@]+"${codex_home_arg[@]}"} --force >"$out/codex-profile.log" 2>&1; then
    harness=codex; echo "CMV harness codex: $codex_bin"
  else
    echo "CMV codex profile refused: $(tail -n 1 "$out/codex-profile.log")"
  fi
fi

archive_report() {
  tar -czf "$out/report.tgz" -C "$out" --exclude report.tgz --exclude token-store-path . 2>/dev/null || true
}

# The local Codex login only serves this Mac. Import the synthetic Cloud connection into the side copy before
# its daemon starts, as the move matrix does. Run 48554944849 signed in to cmux but failed its first move without it.
prepare_cloud_codex() {
  if [[ "$harness" != codex || -z "${codex_stub_pid:-}" ]]; then
    echo "CMV FAIL rig: the local Codex stub is unavailable" | tee "$out/run.log"
    return 1
  fi
  local login_home="${ACPMUX_HOME:-}" account_home
  # cli-env supplies ACPMUX_HOME when the fleet step's HOME differs from the app's account home.
  if [[ -z "$login_home" && -n "${CMUX_BUNDLE_ID:-}" ]]; then
    if account_home="$(python3 -I -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')" && [[ -d "$account_home" ]]; then
      login_home="$account_home/.acpmux/builds/$CMUX_BUNDLE_ID"
    fi
  fi
  if ACPMUX_HOME="$login_home" python3 -I scripts/measure/codex-stub-home.py cloud-login "$app" 2>&1 \
    | redact >"$out/codex-cloud-login.log"; then
    echo "CMV codex Cloud fixture imported"
  else
    echo "CMV FAIL rig: $(tail -n 1 "$out/codex-cloud-login.log")" | tee "$out/run.log"
    return 1
  fi
}
if [[ -z "$local_only" ]] && ! prepare_cloud_codex; then
  archive_report
  exit 3
fi
"$side" launch "$name" -- --skip-onboarding >&2 || exit 3
# Fail fast when the bundled CLI can't reach the copy's daemon. Exit 2 is the step's environment (rig); exit 1, the
# copy's own app or acpmux, goes on so the readback names it as the product's.
ready=0; "$side" agents-ready "$name" --timeout 120 2>&1 | tee "$out/agents-ready.log" >&2 || ready=${PIPESTATUS[0]}
if [[ "$ready" == 2 ]]; then
  echo "CMV FAIL rig: the copy's CLI dials a daemon the copy did not start: $(tail -n 1 "$out/agents-ready.log")" | tee "$out/run.log"
  status=3
else
  signin_diag before
  python3 scripts/measure/chat-move-nightly-readback.py --app "$app" --folder "$folder" --dmg "$dmg" --out "$out" \
    --control-socket "$("$side" socket "$name")" ${local_only:+--local-only} ${harness:+--harness "$harness"} \
    2>&1 | tee "$out/run.log"
  status=${PIPESTATUS[0]}
  # A turn the CI host's Claude route refused (no free account: run 47746637205, "The selected Claude model route is
  # unavailable", chat.turn_failed) says nothing about the move: retry once after a backoff, then report it as the rig's
  # (exit 3, "infra: model route"), never as a product red.
  if [[ $status -ne 0 ]] && grep -q 'selected Claude model route is unavailable' "$out/run.log"; then
    echo "CMV retry: the Claude model route was unavailable; once more after 90 s" | tee -a "$out/run.log"
    sleep 90
    cp "$out/run.log" "$out/run-first-try.log"
    python3 scripts/measure/chat-move-nightly-readback.py --app "$app" --folder "$folder" --dmg "$dmg" --out "$out" \
      --control-socket "$("$side" socket "$name")" ${local_only:+--local-only} ${harness:+--harness "$harness"} \
      2>&1 | tee "$out/run.log"
    status=${PIPESTATUS[0]}
    if [[ $status -ne 0 ]] && grep -q 'selected Claude model route is unavailable' "$out/run.log"; then
      echo "CMV FAIL infra: model route (the CI host's Claude route had no account twice; no product result)" | tee -a "$out/run.log"
      status=3
    fi
  fi
  [[ $status -eq 0 ]] || signin_diag after
fi
# The copy's own output: why its daemon or a chat did not start (side-instance.sh logs).
if [[ "$status" != 0 ]]; then
  while IFS= read -r log; do [[ -f "$log" ]] && tail -n 400 "$log" >"$out/$(basename "$log")"; done < <("$side" logs "$name")
fi
# The zstd level each link class learned across these moves (cmux#65737): the copy's acpmux keeps it
# in its own home (~/.acpmux/builds/<side bundle>), and the next move over that class starts there.
learned=0
for store in "$HOME"/.acpmux/builds/*.side-"$name"-*/move-levels.json; do
  [[ -s "$store" ]] || continue
  learned=1
  cp "$store" "$out/move-levels.json"
  python3 -I - "$store" <<'PY' | tee -a "$out/run.log"
import json, sys
store = json.load(open(sys.argv[1]))
for cls, e in sorted((store.get("classes") or {}).items()):
    print(f"CMV learned zstd {e.get('level')} on {cls} (link {e.get('linkBytesPerSec', 0) / 1e6:.2f} MB/s, "
          f"cpu {e.get('cpu', 0):.2f}, {e.get('copies', 1)} copies)")
PY
done
[[ $learned == 1 ]] || echo "CMV learned none: no move-levels.json in the copy's acpmux home" | tee -a "$out/run.log"
archive_report
echo "CMV exit=$status"
exit "$status"
