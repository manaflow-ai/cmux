#!/usr/bin/env bash
# A side instance of cmux NEXT: a copy of an installed app with its own bundle id, so it runs next to
# that app with its own data, socket, daemon, settings and web overlay, never touching the original's.
# try-pr.sh opens pull requests in one by default (docs/cmux-next/hot-reload.md, "Try a pull request").
#
#   side-instance.sh make NAME [--from APP] [--label TEXT] [--live-code] [--neutral-shell] [--swap BUILD]
#                         [--customize] [--keep-icon] [--fresh] [--bundle-env KEY=VALUE] [--with-data] [--with-data]
#                                   copy APP (default /Applications/cmux NEXT.app, refused when built
#                                   over 7 days ago; --from takes any build) as NAME; remade
#                                   from another app, it clears the state of the identity it replaces.
#                                   --customize: its customize folder is NAME/customize (CMUX_CUSTOMIZE_DIR
#                                   in its LSEnvironment), not the account's ~/.config/cmux-next/customize, so a
#                                   measurement's extension saves never reach the Mac's own cmux
#                                   --live-code: a live code build's copy watches live-code/ for
#                                   Swift patches (docs/cmux-next/live-code.md)
#                                   --neutral-shell: its terminals show a `$ ` prompt, never the
#                                   account's `user@host` (hot-verify.py's looks, whose shots and
#                                   video a privacy check reads)
#                                   --swap BUILD: the copy runs BUILD's executable and resource bundles
#                                   (swap-binary.sh build REF BUILD: a commit's Swift built as the
#                                   nightly builds it), sealed like any copy, so it launches cold
#                                   --with-data: the new copy starts with APP's own data (its chats, settings,
#                                   sign-in, web storage): each data root of APP's identity is cloned to the
#                                   copy's (see clone)
#                                   Every copy shows the SIM icon (side-icon/AppIcon-Side.icns: a dark tile
#                                   with an amber SIM band) so it is never taken for the real app in the Dock or
#                                   the app switcher; --keep-icon keeps the original's icon (a look of the icon)
#                                   --bundle-env KEY=VALUE: set an app launch environment value in the copy's
#                                   LSEnvironment before its ad hoc seal (the bundle value wins over `open --env`)
#                                   --fresh: a from-zero Mac for the copy, so onboarding shows what a new person
#                                   sees (Leo, 2026-12-07: "my things are already configured / how do we get a
#                                   from-zero state of stuff"). Each make is a new bundle id (no TCC grant, no
#                                   defaults, no sign-in carried, nothing kept by remove --keep-sign-in); the copy
#                                   carries its own Screen Sharing helper under a new id too, so Accessibility and
#                                   Screen Recording read the copy's grants, never the installed NIGHTLY helper's;
#                                   and it runs with HOME=NAME/home (an empty home with its own login keychain),
#                                   so no ~/.claude, ~/.codex or settings of the account is read or touched: a Sign
#                                   In in the copy lands in NAME/home. The agent CLIs installed on this Mac stay
#                                   found: PATH is the account's login-shell PATH (fresh_path), as the model picker
#                                   and Settings find them (Leo, 2026-12-08, of a from-zero copy: "i saw "install"
#                                   for claude and codex and it was a bit weird since they were already installed"). Its app data, TCC rows and helper go with remove. Opened from
#                                   Finder or the Dock it keeps that HOME too (its LSEnvironment; measured with
#                                   `env -i open`); only `launch` makes its keychain anew after a restart.
#   side-instance.sh launch NAME [--parked|--shown|--front] [--env KEY=VALUE] [-- ARGS...]
#                                   open it and record its pid. Where its windows go (CMUX_SIDE_PLACEMENT
#                                   parked|shown|front sets the default; parked when unset):
#                                   --parked  on a virtual display no person looks at (park-display.m, held
#                                             until the copy stops), never activating the app or taking focus
#                                             (CMUX_NEXT_NO_ACTIVATE=1, CMUX_NEXT_TEST_WINDOW_SCREEN=its index).
#                                             Window shots and window recordings still see them. Falls back to
#                                             --shown, and says so, when the display cannot be made (no clang,
#                                             no console session, a headless Mac whose virtual display
#                                             AppKit never lists: tried once per boot, CMUX_SIDE_PARK_RETRY=1)
#                                   --shown   on the person's screens, behind their app (`open -g`, as every
#                                             launch was before parked: measurements and fleet display
#                                             recordings keep it with CMUX_SIDE_PLACEMENT=shown)
#                                   --front   in front, active: for a person who asked to look at it
#                                   A parked copy draws its background windows (CMUX_NEXT_CEF_UNTHROTTLE_BACKGROUND=1);
#                                   --shown keeps Chromium's background throttles unless CMUX_SIDE_UNTHROTTLE=1
#                                   Leo, 2026-11-22: "when you guys are testing stuff on [a test Mac], if you're
#                                   trying to capture or whatever, ideally you guys are in some sort of
#                                   background"
#                                   Where `mac-budget` is on PATH (Leo's laptop), an agent's launch first waits for
#                                   room in the Mac's memory budget (SIDE_INSTANCE_BUDGET_WAIT_S, default 1800)
#                                   and is recorded with its owner and a deadline for the budget's reaper
#   side-instance.sh seed-chat NAME [--fixture NAME|PATH] [--id ID]
#                                   put one recorded chat (a sanitized chat-sim fixture) in the copy's acpmux home,
#                                   so a slot with no signed-in account still shows a transcript (slot_chat_seed.py)
#   side-instance.sh stop NAME [--force]
#                                   quit it: the pid launch recorded, then what still runs from the copy
#                                   (its terminal daemon and helpers outlive the app otherwise). Refused while
#                                   macOS still asks to sign in for the copy: the question stays on screen when
#                                   the app ends. Answer it (Cancel is enough), or pass --force; a script passes
#                                   --force, and a fleet step (CMUX_CI_STEP_KEY) needs none. The copy's
#                                   terminal holder keeps running, so its terminals are there at the next launch
#   side-instance.sh env NAME       the exports that point web-overlay.sh at it (eval "$(... env NAME)"), and
#                                   the copy's bundled CLI at the copy: CMUX_SOCKET_PATH (its control socket) and
#                                   CMUX_BUNDLE_ID and CMUX_TAG (its build key, so the CLI derives the copy's
#                                   ~/.acpmux/builds home), with the caller's acpmux names unset (FOREIGN_CLI_KEYS). Eval it
#                                   before driving the copy's `cmux`, from bash or a Python child
#   side-instance.sh cli-env NAME   only those CLI exports and unsets (eval "$(... cli-env NAME)")
#   side-instance.sh cli NAME -- ARGS...
#                                   run the copy's bundled `cmux` with that environment
#   side-instance.sh windows NAME [--json]
#                                   every window the copy has (debug.window_list): id, kind, visible, size, title; sheets,
#                                   Settings, the palette and popovers included (Computer Use lists only the main window)
#   side-instance.sh shot NAME --out F.png [--title T | --kind K | --id N] [--all]
#                                   the app draws one of its own windows into F.png (debug.window_snapshot: webviews and
#                                   sheets included, no Screen Recording grant, parked copies too). No selector: the key
#                                   window, with a sheet or card over it winning. --all: OUT-<id>.png for every match
#   side-instance.sh open-settings NAME [--setting KEY] [--out F.png]
#                                   open Settings (at the pane that holds KEY, e.g. tabs.newTabTemplate) through the
#                                   `openSettings` action, not Cmd-comma, which Computer Use blocks; with --out, then
#                                   wait for the window and shot it
#   side-instance.sh open-palette NAME [--out F.png]
#                                   the same for the command palette (`commandPalette` action)
#   side-instance.sh agents-ready NAME [--timeout S]
#                                   fail fast unless the copy's bundled CLI, under cli-env, reaches the copy's acpmux: the
#                                   app answers `agent.acpmux` and that daemon lists models (`app health`), and the
#                                   daemon the CLI itself dials answers (`acp daemon status`). Waits up to S seconds
#                                   (default 120) for a just-launched copy's daemon. Exit 1: the copy's app or its
#                                   acpmux failed (the product's); exit 2: the app's acpmux answers but the CLI dials
#                                   another daemon (the caller's environment); each names the failed check
#   side-instance.sh path NAME      the copy's .app
#   side-instance.sh socket NAME    the copy's control socket (CMUX_NEXT_SOCKET_PATH in its LSEnvironment), for
#                                   `cmux --app-socket` and hot-verify.py: NAME/control.sock, or
#                                   cmux-side-<hash>.sock in the per-user TMPDIR when that is too long for a Unix socket
#   side-instance.sh logs NAME      the files launch sends the copy's stdout and stderr to (one per line):
#                                   hot-verify.py reads their ends when the copy's socket never answers
#   side-instance.sh history NAME [--json]
#                                   the builds NAME ran, newest first: 0 is the copy in place, 1 the one before
#                                   it... (commit, build time, when it was replaced). A remake keeps the copy it
#                                   replaces under NAME/history (APFS clones cost no space until a file changes),
#                                   the newest CMUX_SIDE_KEEP (default 5); CMUX_SIDE_KEEP=0 keeps none
#   side-instance.sh rollback NAME [N | COMMIT]
#                                   put build N of `history` (default 1, the one before) or the newest one of
#                                   COMMIT (a hex prefix) back in place: two renames, no copy, no seal, with
#                                   NAME's data, settings and sign-in; a running copy is stopped and relaunched
#                                   where it was. The build it replaces becomes 1, so a second rollback goes back
#                                   (Leo, 2026-12-10: "you can roll back and clone and whatever the thing really
#                                   quickly. we want it to feel as ergonomic as an electron app")
#   side-instance.sh clone NAME [NEW] [--label TEXT] [--launch [--parked|--shown|--front]]
#                                   fork NAME as NEW with its data: the copy and every data root of its
#                                   identity cloned (APFS clonefile), under NEW's own bundle id, socket and
#                                   folders, so NEW starts where NAME was (its chats, settings, sign-in) and
#                                   the two never share state again. A running NAME is copied as it is on
#                                   disk (crash-consistent). NAME may also be any installed app:
#                                   `make NEW --from APP --with-data` does the same for, say, cmux NEXT DEV.
#                                   About a second: a warm spare (`spare NAME`, made in the background after each
#                                   make, rollback and clone of NAME: RFD 0168's warm sibling) is already copied and
#                                   sealed, so clone only names it NEW (default: the spare's own name, NAME-fN) and
#                                   clones the data. With no spare, or a NEW other than its name, the copy and its
#                                   seal run now (about 7 s for a Debug build, the seal most of it).
#                                   Spares are kept for a copy made with --spare (a warm DEV slot's, loop.py);
#                                   CMUX_SIDE_SPARE=0 turns them off
#   side-instance.sh spare NAME     make NAME's warm spare now (what make, rollback and clone start in the background)
#   side-instance.sh list           the side instances and whether each runs
#                                   Copies NAME-fN that a killed one left half made, and nobody uses, go then too
#   side-instance.sh leftovers NAME
#                                   list those half-made copies, one path per line; removes nothing
#   side-instance.sh remove NAME [--keep-sign-in] [--force]
#                                   stop it (as stop does), end its terminal holder, then delete the folder make wrote and the state the copy
#                                   kept under its build key (App Support, ~/.acpmux, ~/.cmux/chief:
#                                   the bundle id plus --<CMUX_TAG>, BuildIdentity.key) and its bundle
#                                   id (its preferences, caches and web data). --keep-sign-in sets the
#                                   copy's own Cloud session aside (its credentials.json token stores),
#                                   and the next make of NAME puts it back when it makes the same
#                                   identity (the same bundle id): `cmux app try .` remakes its copy each
#                                   try, and the person signs a copy in once, not every try. It ends by
#                                   saying what is left of the copy, and fails when a process is
#
# NAME is lower case letters, digits and dashes (try-pr.sh uses pr-N). The copy is
# $CMUX_SIDE_ROOT/NAME (default ~/Library/Application Support/cmux-side/NAME) and holds:
#   <label>.app     the copy: bundle id <original>.side-NAME-<hash of the root> (a nightly stays a
#                   nightly, so its web overlay works), named LABEL (default "cmux NAME"), updates
#                   off (no feed, no key), no document types or login items, one URL scheme of its
#                   own for sign-in callbacks (cmux links stay with the original), re-sealed ad hoc
#                   with its unrestricted entitlements (no Keychain group)
#   config/         its cmux-next.json and web-dev.json (CMUX_NEXT_CONFIG_FILE in its LSEnvironment), its
#                   customize/ folder (CMUX_CUSTOMIZE_DIR: local/customize, the folder its daemon watches), and
#                   its debug-tunables.json (CMUX_NEXT_DEBUG_TUNABLES_FILE) with Live web reload on, so it
#                   loads its web overlay (every build reads web-dev.json, under any bundle id).
#   web-overlay/    its web overlay (CMUX_WEB_OVERLAY_DIR), web-slot/ its dev server state
#   live-code/      with --live-code, the folder its live code watcher reads (CMUX_LIVE_CODE_DIR)
# A side instance starts signed out with fresh settings; its own sign-in survives a remake through
# remove --keep-sign-in (as `cmux app try .` remakes it), never another build's. Like every cmux build on the Mac, it shares
# two folders with the others: ~/Library/Application Support/cmux/agent-home (the folder a chat
# with no folder runs in) and its Chat Uploads; everything else it keeps under its own bundle id.
set -euo pipefail
if [[ $OSTYPE == darwin* ]] && ((BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 501)); then BASH_COMPAT=50; fi  # macOS heredoc pipe hang: tests/test_bash_heredoc_pipe_guard.py

usage() { awk 'NR > 1 && !/^#/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"; exit "${1:-0}"; }
die() { echo "side-instance: $*" >&2; exit 1; }
# PATH as the app names it: Swift's standardizedFileURL drops the leading /private of a path that exists
# (/private/tmp/x is /tmp/x), and the app sends its settings file to the daemon in that form. A copy whose
# CMUX_NEXT_CONFIG_FILE kept /private started its daemon's settings owner on /private/tmp/... while the app
# named /tmp/...: every write was refused as another file, so settings.set answered "settings are not
# available" with the daemon connected and a ui-proof look under /private/tmp took no themed shot. The root
# itself stays physical (the pid checks compare executable paths); only the paths the app reads take this form.
app_path() {
  local p=$1
  if [[ "$p" == /private/* && -e "${p#/private}" && "${p#/private}" -ef "$p" ]]; then printf '%s' "${p#/private}"
  else printf '%s' "$p"; fi
}

root="${CMUX_SIDE_ROOT:-$HOME/Library/Application Support/cmux-side}"
# Not under a folder macOS guards with a privacy prompt (Documents, Desktop, Downloads): the copy reads
# its config from the root at launch, macOS holds that read until someone answers a Documents-folder
# prompt (TCC kTCCServiceSystemPolicyDocumentsFolder) nobody sees for a copy, and the app hangs before
# its socket exists. Checked on the path as given, before anything touches it.
for guarded in Documents Desktop Downloads; do
  case "$root/" in
    "$HOME/$guarded/"*) die "CMUX_SIDE_ROOT $root is under ~/$guarded, which macOS guards with a privacy prompt: the copy's launch would wait on that prompt (TCC kTCCServiceSystemPolicyDocumentsFolder) and hang. Use a root outside ~/Documents, ~/Desktop and ~/Downloads (the default is ~/Library/Application Support/cmux-side)" ;;
  esac
done
# The physical path (/tmp and /var are links to /private/...): a process started through
# Launch Services reports its executable by its physical path, and the pid checks compare paths.
mkdir -p "$root"; root="$(cd "$root" && pwd -P)"
# SIDE_INSTANCE_PLISTBUDDY: a stand-in for tests (tests/test_side_instance_remake_clears_old_identity.py).
buddy="${SIDE_INSTANCE_PLISTBUDDY:-/usr/libexec/PlistBuddy}"
# shellcheck source=lib/adhoc-seal.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/adhoc-seal.sh"
# shellcheck source=lib/tailnet-guard.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/tailnet-guard.sh"

traces="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/side_instance_traces.py"

cmd="${1:-}"; [[ -n "$cmd" ]] || usage 1; shift
[[ "$cmd" == -h || "$cmd" == --help ]] && usage
name=""
if [[ "$cmd" != list ]]; then
  name="${1:-}"; [[ "$name" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || die "NAME must be lower case letters, digits and dashes"
  shift
fi
# A warm slot whose app sits on another volume (an AWS Mac's /Volumes/ephemeral0) keeps its copy under the slot's own
# side root (loop.py side_root: ~/Library/Caches/cmux-warm/slot-X/side-root), and a call without CMUX_SIDE_ROOT
# answered "no side instance warm-b" (2026-12-16). With no root given and no copy of that name in the default root,
# a slot's side root that holds it is the root.
if [[ -z "${CMUX_SIDE_ROOT:-}" && -n "$name" && ! -e "$root/$name/.side-instance" ]]; then
  for slot_root in "$HOME"/Library/Caches/cmux-warm/slot-*/side-root; do
    if [[ -f "$slot_root/$name/.side-instance" ]]; then root="$(cd "$slot_root" && pwd -P)"; break; fi
  done
fi
dir="$root/$name"
marker="$dir/.side-instance"

# The copy's .app, from the marker make wrote.
app_of() {
  [[ -f "$marker" ]] || die "no side instance $name (side-instance.sh make $name)"
  half_made && die "$name is half made (a make that did not finish); side-instance.sh make $name again"
  sed -n 's/^app=//p' "$marker"
}
# make writes the marker with state=making before its first step can fail, and the whole marker as its last step: a make
# that died or was killed in between (a re-seal that did not verify, a look's timeout) is remade over, not refused.
half_made() { grep -qx 'state=making' "$marker" 2>/dev/null; }
# What a make creates before its marker is whole. A folder holding only these, and no marker, is a make from before the
# state=making marker that died part way: hv-fleet on a fleet Mac refused every look in 1 s for hours that way
# (cmux#46348's look, 2026-11-29: "hv-fleet exists and is not a side instance"). `capture` is a look's capture home
# (hot-verify's, under the instance folder), which a look can make before make writes the marker: a fleet Mac's hv-fleet
# held only capture/home from 2026-12-02 and refused every look there (cmux#77492's, 2026-12-08).
only_make_layout() {
  local entry
  for entry in "$dir"/* "$dir"/.[!.]*; do
    [[ -e "$entry" ]] || continue
    case "$(basename "$entry")" in
      config|web-overlay|web-slot|live-code|customize|shell-home|home|capture|history|*.app) ;;
      *) return 1 ;;
    esac
  done
}
pid_of() { [[ -f "$dir/pid" ]] && cat "$dir/pid" || true; }
# The caller's acpmux and sign-in names, never the copy's: with the runner's ACPMUX_SOCKET and no CMUX_SOCKET_PATH,
# the copy's CLI asked a daemon nobody started (chat-move readback runs 46212427562 and 46217165940: "cannot start the
# chat: no acpmux daemon at /tmp/acpmux-501/<hash>.sock"). cmux#66509 fixed that one script; every copy needs it.
FOREIGN_CLI_KEYS=(ACPMUX_HOME ACPMUX_SOCKET ACPMUX_SESSION_ID CMUX_CI_SIGNIN_FILE)
socket_of() { sed -n 's/^socket=//p' "$marker"; }
# The app's acpmux home when this shell's HOME is not the account's and the copy is not --fresh (a fleet step: its HOME
# is its work folder, which `open` hands the app). Swift keeps the app's acpmux under the account's home, while the
# copy's session daemon and its CLI derive theirs from HOME, so their agent-message pump and `cmux agent inbox` looked
# for an acpmux socket nobody listens on and every `chat send` stayed queued (cloud-move-matrix run 48451245315: "no
# acpmux daemon at /tmp/acpmux-502/...sock", the reply to a send never came). Empty otherwise.
step_acpmux_home() {
  local bundle="$1" account home
  [[ -n "$bundle" ]] || return 0
  if grep -qx 'fresh=1' "$marker" 2>/dev/null; then return 0; fi
  account="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')" || return 0
  home="$(cd "$HOME" 2>/dev/null && pwd -P)" || return 0
  if [[ -z "$account" || "$home" == "$(cd "$account" 2>/dev/null && pwd -P)" ]]; then return 0; fi
  printf '%s\n' "$account/.acpmux/builds/$bundle"
}
cli_env() {
  local copy sock bundle step_home
  copy="$(app_of)"; sock="$(socket_of)"
  bundle="$("$buddy" -c "Print :CFBundleIdentifier" "$copy/Contents/Info.plist" 2>/dev/null || true)"
  printf 'unset %s\n' "${FOREIGN_CLI_KEYS[*]}"
  step_home="$(step_acpmux_home "$bundle")"
  if [[ -n "$step_home" ]]; then printf 'export ACPMUX_HOME=%q\n' "$step_home"; fi
  [[ -n "$bundle" ]] && printf 'export CMUX_BUNDLE_ID=%q\n' "$bundle"
  [[ -n "$sock" ]] && printf 'export CMUX_SOCKET_PATH=%q\n' "$sock"
  # The copy's build key, so its CLI derives the copy's ~/.acpmux/builds home.
  local tag
  tag="$("$buddy" -c "Print :LSEnvironment:CMUX_TAG" "$copy/Contents/Info.plist" 2>/dev/null || true)"
  if [[ -n "$tag" ]]; then printf 'export CMUX_TAG=%q\n' "$tag"; else echo "unset CMUX_TAG"; fi
  # A --neutral-shell copy is under capture (a look, a readback): its CLI says so too, so a prompt it sends names no
  # machine (acpmux cli/sender.rs under_capture) and the transcript shows no "via CLI on <worker>" in the shots.
  local capture
  capture="$("$buddy" -c "Print :LSEnvironment:CMUX_CAPTURE_SHELL_HOME" "$copy/Contents/Info.plist" 2>/dev/null || true)"
  if [[ -n "$capture" ]]; then printf 'export CMUX_CAPTURE_SHELL_HOME=%q\n' "$capture"; else echo "unset CMUX_CAPTURE_SHELL_HOME"; fi
  # --fresh: the copy's daemons run with HOME=NAME/home (their sockets are scoped by it), while the app keeps its
  # acpmux home under the account's (Swift reads the account's home, never HOME): the CLI gets both.
  if grep -qx 'fresh=1' "$marker"; then
    local account key
    account="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
    key="$(sed -n 's/^key=//p' "$marker")"
    printf 'export HOME=%q ACPMUX_HOME=%q\n' "$dir/home" "$account/.acpmux/builds/$key"
  fi
  return 0
}
# True when the recorded pid is still that copy's process.
# A fleet step's own keychain. A step runs with its own empty HOME (build-fleet buildEnv: HOME=<job>/home), where the
# Security framework finds no keychain preferences and no login keychain, so the copy's first login-Keychain write
# (the Cloud install key's Secure Enclave blob, MacInstallStore.enclave) asks SecurityAgent to create one, a dialog
# nobody answers, and LoginKeychain's no-UI call answers -25308 instead: the copy never mints its install token and
# every Cloud call fails "credential.mint_failed" (cloud-mvp readback run 46230376495, 2026-11-29). Pair e2e met the
# same gap and fixed it in its own rig only (cmux_next_pair_e2e.py RigKeychain); here every side copy's launch gets
# one. Only in a fleet step (CMUX_CI_STEP_KEY) whose HOME is not the account's, and only when that HOME has no
# default keychain: a person's keychains, and a step HOME that has one, are never touched. The keychain is
# HOME/Library/Keychains/cmux-step.keychain-db, unlocked with no lock timeout, its random password only in argv; it
# goes with the step HOME. Never name it login.keychain-db: there `security create-keychain -p PW` succeeds and the
# next `unlock-keychain -p PW` of it answers 51 ("passphrase ... not correct"), while any other name unlocks with the
# same password. Every launch then said "the step's keychain could not be unlocked", the copy ran with a locked
# default keychain, and Chromium's start (cef_initialize, on the main thread) waited forever in AuthenticationServices'
# isDeviceConfiguredForPasskeys call (a sample of the hung copy): the control socket never answered and the extension
# rows (background_events, status, menus, newtab, sidebar_list) failed as "timed out, unreachable" for whichever
# NIGHTLY the step ran. SIDE_INSTANCE_STEP_KEYCHAIN=0 turns it off; SIDE_INSTANCE_SECURITY stands in for tests.
step_keychain() {
  [[ "${SIDE_INSTANCE_STEP_KEYCHAIN:-1}" != 0 && -n "${CMUX_CI_STEP_KEY:-}" ]] || return 0
  local sec="${SIDE_INSTANCE_SECURITY:-/usr/bin/security}" account home kc pw out
  [[ -x "$sec" ]] || return 0
  account="$(python3 -c 'import os, pwd; print(os.path.realpath(pwd.getpwuid(os.getuid()).pw_dir))')" || return 0
  home="$(cd "$HOME" 2>/dev/null && pwd -P)" || return 0
  [[ "$home" != "$account" ]] || return 0
  # The default it names, when it names one that exists (`security` prints it quoted and indented).
  out="$("$sec" default-keychain -d user 2>/dev/null | tr -d '"' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')" || out=""
  [[ -n "$out" && -f "$out" ]] && return 0
  mkdir -p "$HOME/Library/Preferences" "$HOME/Library/Keychains" && chmod 700 "$HOME/Library/Preferences" "$HOME/Library/Keychains"
  kc="$HOME/Library/Keychains/cmux-step.keychain-db"
  pw="$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')"
  [[ -f "$kc" ]] || "$sec" create-keychain -p "$pw" "$kc" >/dev/null 2>&1 \
    || { echo "side-instance: $name: the step's keychain could not be made; Keychain writes of the copy will fail" >&2; return 0; }
  # A keychain left by an earlier launch of this step keeps its own password: unlock fails, and it is made anew.
  if ! "$sec" unlock-keychain -p "$pw" "$kc" >/dev/null 2>&1; then
    "$sec" delete-keychain "$kc" >/dev/null 2>&1 || true
    "$sec" create-keychain -p "$pw" "$kc" >/dev/null 2>&1 && "$sec" unlock-keychain -p "$pw" "$kc" >/dev/null 2>&1 \
      || { echo "side-instance: $name: the step's keychain could not be unlocked" >&2; return 0; }
  fi
  "$sec" set-keychain-settings "$kc" >/dev/null 2>&1 || true
  "$sec" list-keychains -d user -s "$kc" >/dev/null 2>&1 && "$sec" default-keychain -d user -s "$kc" >/dev/null 2>&1 \
    || { echo "side-instance: $name: the step's keychain could not be made the default" >&2; return 0; }
  echo "$name: the step's own login keychain (its HOME had none): $kc"
}
app_executable() {
  local app="$1" executable
  executable="$("$buddy" -c "Print :CFBundleExecutable" "$app/Contents/Info.plist" 2>/dev/null)" || return 1
  [[ -n "$executable" ]] || return 1
  printf '%s/Contents/MacOS/%s\n' "$app" "$executable"
}
running() {
  local pid app expected exe
  pid="$(pid_of)"; [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  app="$(app_of)" || return 1
  expected="$(app_executable "$app")" || return 1
  exe="$(ps -o comm= -p "$pid" 2>/dev/null || true)"
  [[ "$exe" == "$expected" ]]
}
# Every process running from the copy: the app, its terminal daemon and its helpers.
# Reads app= itself: app_of refuses a half-made copy, and an empty path would match every process.
# Compare the executable path from its beginning, not a substring of another bundle's path.
copy_pids() {
  local app
  app="$(sed -n 's/^app=//p' "$marker" 2>/dev/null)"
  [[ -n "$app" ]] || return 0
  ps -axo pid=,comm= | CMUX_COPY_PREFIX="$app/" awk '{
    pid = $1
    sub(/^[[:space:]]*[0-9]+[[:space:]]+/, "")
    if (pid ~ /^[0-9]+$/ && index($0, ENVIRON["CMUX_COPY_PREFIX"]) == 1) print pid
  }'
}
pids_alive() {
  local p
  for p in "$@"; do
    if kill -0 "$p" 2>/dev/null; then return 0; fi
  done
  return 1
}
# PlistBuddy takes the rest of a Set or Add command as the value, spaces and # included (checked
# with "cmux PR #35" and an Application Support path), so VALUE needs no quoting.
plist_set() { # FILE KEY VALUE: set a string key, adding it when missing
  "$buddy" -c "Set :$2 $3" "$1" 2>/dev/null || "$buddy" -c "Add :$2 string $3" "$1"
}

# BUNDLE KEY: delete the state one identity of the copy kept. The app's own roots go by its build key
# (an older marker has none, so the bare id is tried too), the system's by the bundle id.
clear_state() {
  local bundle="$1" key="${2:-$1}" helper="${3:-}" path
  [[ "$bundle" == *.side-"$name"-* && "$key" == "$bundle"* ]] || die "unexpected bundle id $bundle or key $key"
  defaults delete "$bundle" >/dev/null 2>&1 || true
  # The copy's own privacy rows (TCC: Full Disk Access, Automation, Screen Recording...), and those of its own
  # Screen Sharing helper (--fresh): ids only this copy ever had, so no other app's grant is touched.
  tcc_reset "$bundle"
  # The copy's own staged Screen Sharing helper: a side build stages the helper it carries in its own
  # folder, cmux-next/helper/<helper id>/<its bundle id>/ (cmux_signed_bundle::build_helper_folder).
  for path in "$HOME/Library/Application Support/cmux-next/helper/"*/"$bundle"; do
    if [[ -d "$path" && ! -L "$path" ]]; then rm -rf "${path:?}"; fi
  done
  if [[ -n "$helper" ]]; then
    [[ "$helper" == com.cmuxterm.app.side-"$name"-*.screen-sharing ]] || die "unexpected helper id $helper"
    tcc_reset "$helper"
    path="$HOME/Library/Application Support/cmux-next/helper/$helper"
    if [[ -e "$path" ]]; then rm -rf "${path:?}"; fi
  fi
  # Under HOME and, when HOME is not the account's (a fleet step), the account's home as well: the app's Foundation
  # home follows CFFIXED_USER_HOME, never HOME, so a copy launched from a step keeps its data (and a token store a
  # driver staged for it) under the account's home.
  local base homes=("$HOME") account
  account="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || true)"
  if [[ -n "$account" && "$(cd "$account" 2>/dev/null && pwd -P)" != "$(cd "$HOME" 2>/dev/null && pwd -P)" ]]; then
    homes+=("$account")
  fi
  # The terminal holder of the copy first: it runs under launchd, from no path of the copy, and ignores TERM. The small
  # files are listed before the Chief folders go, whose names some of them carry.
  python3 -I "$traces" end "$bundle" || true
  local small
  small="$(python3 -I "$traces" paths "$bundle" "$key" "${homes[@]}" "$dir/home")" || small=""
  for base in "${homes[@]}"; do
    while IFS= read -r path; do
      if [[ -e "$path" ]]; then rm -rf "$path"; fi
    done < <(HOME="$base"; identity_roots "$bundle" "$key"; identity_chief_extra "$bundle" "$key")
  done
  while IFS= read -r path; do
    if [[ "$path" == /* && ( -e "$path" || -L "$path" ) ]]; then rm -rf "$path"; fi
  done < <(printf '%s\n' "$small")
  cleared+=("$bundle" "$key")
}
# What is there now of every identity clear_state cleared in this run, one per line; waits up to 3 s for the last writes.
cleared=()
cleared_left() {
  local i found account
  account="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || true)"
  for _ in 1 2 3 4; do
    found="$(for ((i = 0; i < ${#cleared[@]}; i += 2)); do
      python3 -I "$traces" left "${cleared[i]}" "${cleared[i + 1]}" "$HOME" "${account:-$HOME}" || echo "count failed for ${cleared[i]}"
    done | sort -u)"
    [[ -n "$found" ]] || return 0
    /bin/sleep 1
  done
  printf '%s\n' "$found"
}
# FORCE: macOS still asking to sign in for the copy (side_instance_traces.py prompt) refuses a person's stop: the question
# outlives the app. A forced one and a fleet step's (CMUX_CI_STEP_KEY) have nobody to answer it: they say it and go on.
# The recorded pid is asked about also when the app is gone. Not knowable (no log access) is said and does not refuse.
refuse_open_prompt() {
  local pid since rc=0 wait=60 force="$1"
  if [[ -n "$force" || -n "${CMUX_CI_STEP_KEY:-}" ]]; then force=1 wait=15; fi
  pid="$(pid_of)"; [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 0
  since="$(python3 -c 'import os, sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$dir/pid")" || return 0
  python3 -I "$traces" prompt "$pid" "$since" "$wait" || rc=$?
  if [[ "$rc" == 1 && -n "$force" ]]; then
    echo "side-instance: $name: macOS still asks to sign in for it; that question can stay on the screen now that the copy ends" >&2
  elif [[ "$rc" == 1 ]]; then
    die "macOS still asks to sign in for $name, and that question stays on screen when the copy ends. Answer it (Cancel is enough) and run this again, or pass --force"
  elif [[ "$rc" != 0 ]]; then
    echo "side-instance: $name: could not tell whether macOS still asks to sign in for it; look at the screen for a question" >&2
  fi
}

# BUNDLE KEY: every data root one identity of a copy keeps, one per line, in a fixed order (two identities' lists
# pair up line by line: clone_state reads them so). clear_state deletes them and clone_state clones them, so a root
# added here is both cleared and carried. cmux/builds: the same roots of a build from before NEXT's own folder.
identity_roots() {
  local bundle="$1" key="$2"
  printf '%s\n' "$HOME/Library/Application Support/cmux-next/builds/$key" "$HOME/.acpmux/builds/$key" \
    "$HOME/Library/Application Support/cmux/builds/$key" "$HOME/.cmux/chief/$key" \
    "$HOME/Library/Application Support/cmux-next/builds/$bundle" "$HOME/.acpmux/builds/$bundle" \
    "$HOME/Library/Application Support/cmux/builds/$bundle" "$HOME/.cmux/chief/$bundle" \
    "$HOME/Library/Preferences/$bundle.plist" "$HOME/Library/Caches/$bundle" "$HOME/Library/HTTPStorages/$bundle" \
    "$HOME/Library/WebKit/$bundle" "$HOME/Library/Saved Application State/$bundle.savedState" \
    "$HOME/Library/Application Support/$bundle" "$HOME/Library/Application Support/cmux-next/$bundle" \
    "$HOME/Library/Application Support/cmux/$bundle"
}
# BUNDLE KEY: the chief folders of each workspace (~/.cmux/chief/<key>@<suffix>) that exist, one per line.
identity_chief_extra() {
  local path
  for path in "$HOME/.cmux/chief/$2@"* "$HOME/.cmux/chief/$1@"*; do
    if [[ -e "$path" ]]; then printf '%s\n' "$path"; fi
  done
}

# SRC_BUNDLE SRC_KEY BUNDLE KEY: clone every data root of one identity (an app's chats, settings, sign-in, web
# storage) to another's: APFS clonefile, so about a second and no space until a file changes (RFD 0168: forking is
# the primitive). Sockets and pid files stay behind: they belong to the source's processes. Preferences go through
# cfprefsd (`defaults export | import`), which holds newer values than the file while the source runs.
clone_state() {
  local sb="$1" sk="$2" b="$3" k="$4" s d n=0 i prefs
  local -a from=() to=()
  while IFS= read -r s; do from+=("$s"); done < <(identity_roots "$sb" "$sk")
  while IFS= read -r d; do to+=("$d"); done < <(identity_roots "$b" "$k")
  while IFS= read -r s; do
    from+=("$s")
    case "$s" in
      "$HOME/.cmux/chief/$sk@"*) to+=("$HOME/.cmux/chief/$k@${s#"$HOME/.cmux/chief/$sk@"}") ;;
      *) to+=("$HOME/.cmux/chief/$b@${s#"$HOME/.cmux/chief/$sb@"}") ;;
    esac
  done < <(identity_chief_extra "$sb" "$sk")
  for i in "${!from[@]}"; do
    s="${from[$i]}" d="${to[$i]}"
    [[ -e "$s" && ! -e "$d" ]] || continue
    mkdir -p "$(dirname "$d")"
    if [[ "$s" == "$HOME/Library/Preferences/$sb.plist" ]]; then
      prefs="$(defaults export "$sb" - 2>/dev/null || true)"
      if [[ -n "$prefs" ]] && printf '%s' "$prefs" | defaults import "$b" - 2>/dev/null; then n=$((n + 1)); continue; fi
    fi
    # A socket is not copied (cp says so and fails): what else it copied stays, and it is cleaned below.
    cp -cR "$s" "$d" 2>/dev/null || true
    [[ -e "$d" ]] || cp -R "$s" "$d" 2>/dev/null || true
    if [[ -d "$d" ]]; then find "$d" \( -type s -o -name '*.pid' -o -name '*.sock' \) -delete 2>/dev/null || true; fi
    if [[ -e "$d" ]]; then n=$((n + 1)); fi
  done
  echo "$name: cloned $n data root(s) of $sb"
}

# APP KEY...: the first of KEYs APP's Info.plist holds, or nothing.
build_fact() {
  local app="$1" k v; shift
  # A missing plist makes Print answer "File Doesn't Exist, Will Create" on stdout (guardrails plist-missing-file).
  [[ -f "$app/Contents/Info.plist" ]] || return 0
  for k in "$@"; do
    v="$("$buddy" -c "Print :$k" "$app/Contents/Info.plist" 2>/dev/null || true)"
    if [[ -n "$v" ]]; then printf '%s\n' "$v"; return 0; fi
  done
  return 0
}
build_commit() { build_fact "$1" CMUXCommit CMUXGitCommit CMUXBuildCommit; }
build_time() {
  local t; t="$(build_fact "$1" CMUXBuildTime CMUXBuildDate)"
  if [[ -z "$t" ]]; then t="$(stat -f %Sm -t %Y-%m-%dT%H:%M:%S "$1/Contents/Info.plist" 2>/dev/null || true)"; fi
  printf '%s\n' "$t"
}

# History: a remake keeps the copy it replaces (Leo, 2026-12-10: "you can roll back and clone and whatever the thing
# really quickly. we want it to feel as ergonomic as an electron app"). NAME/history/<seq>/app is the copy, sealed
# and launchable, and NAME/history/<seq>/side-instance its marker; the folder is named `app`, not *.app, so Launch
# Services never registers it (it would answer the copy's URL scheme). Newest first.
history_list() {
  [[ -d "$dir/history" ]] || return 0
  find "$dir/history" -mindepth 1 -maxdepth 1 -type d -name '[0-9]*' | sort -r
}
# APP MARKER_TEXT: move APP into the history as its newest entry (a rename: no copy, no space).
history_put() {
  local app="$1" meta="$2" keep="${CMUX_SIDE_KEEP:-5}" seq entry
  [[ -n "$app" && -d "$app" ]] || return 0
  [[ "$keep" =~ ^[0-9]+$ ]] || die "CMUX_SIDE_KEEP is a count of builds, not $keep"
  if (( keep == 0 )); then rm -rf "$app"; return 0; fi
  mkdir -p "$dir/history"
  seq=$(( $(cat "$dir/history/.seq" 2>/dev/null || echo 0) + 1 ))
  echo "$seq" >"$dir/history/.seq"
  entry="$dir/history/$(printf %06d "$seq")"
  mkdir "$entry"
  mv "$app" "$entry/app"
  { printf '%s\n' "$meta" | grep -v -E '^(state|replaced)=' || true; echo "replaced=$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } >"$entry/side-instance"
}
# Keep the newest CMUX_SIDE_KEEP entries. A dropped entry's identity, when neither the copy in place nor a kept entry
# has it, has its state cleared as remove would.
history_prune() {
  local keep="${CMUX_SIDE_KEEP:-5}" n=0 e b k h live
  [[ -d "$dir/history" ]] || return 0
  live="$(sed -n 's/^bundle=//p' "$marker")"
  while IFS= read -r e; do
    n=$((n + 1))
    (( n > keep )) || continue
    b="$(sed -n 's/^bundle=//p' "$e/side-instance" 2>/dev/null)"
    k="$(sed -n 's/^key=//p' "$e/side-instance" 2>/dev/null)" h="$(sed -n 's/^helper=//p' "$e/side-instance" 2>/dev/null)"
    rm -rf "$e"
    if [[ -n "$b" && "$b" != "$live" ]] && ! grep -qx "bundle=$b" "$dir/history"/[0-9]*/side-instance 2>/dev/null; then
      clear_state "$b" "$k" "$h"
    fi
  done < <(history_list)
}
# The key the app names its state roots by (BuildIdentity.key, CmuxNextCompat): BUNDLE, plus --<tag> when the bundle
# ships a CMUX_TAG (cmux NEXT ships cmux-next) other than the tag its id ends in.
identity_key() {
  python3 - "$1" "$2" <<'PY'
import re, sys
bundle, shipped = sys.argv[1:]
def slug(raw):
    s = re.sub(r"[^a-z0-9]+", "-", raw.lower()).strip("-")
    return s or None
suffix = None
for prefix in ("com.cmuxterm.app.nightly", "com.cmuxterm.app.staging", "com.cmuxterm.app.debug", "com.cmuxterm.app.rc", "com.cmuxterm.app"):
    if bundle == prefix: break
    if bundle.startswith(prefix + "."): suffix = bundle[len(prefix) + 1:]; break
tag, own = slug(shipped), suffix and slug(suffix)
print(bundle + ("--" + tag if tag and tag != own else ""))
PY
}
now_s() { perl -MTime::HiRes=time -e 'printf "%.2f", time'; }

# The warm spare of NAME: a copy of NAME's build, sealed under its own name and identity, waiting for `clone`. Its
# marker names the build it copied by inode (`spare_of=`): a rollback or remake puts another folder in place, and the
# spare of the old one is never handed out. One per NAME, under the next free NAME-fN.
spare_dir() {
  local m
  for m in "$root"/*/.side-instance; do
    [[ -f "$m" ]] || continue
    if grep -qx "spare_for=$name" "$m" 2>/dev/null; then dirname "$m"; return 0; fi
  done
  return 0
}
# The inode, one line (BSD and GNU stat differ: python's is the same everywhere).
app_inode() { python3 -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$1" 2>/dev/null || true; }
# Wait (up to 120 s) for NAME's spare that the background is making, so `clone` and `spare` never pick the same
# NAME-fN as it: a clone right after a rebuild takes that spare when it is done, no slower than its own copy and seal.
spare_wait() {
  local pid; pid="$(cat "$dir/spare.pid" 2>/dev/null || true)"
  [[ -n "$pid" && "$pid" != "$$" ]] || return 0
  local end=$((SECONDS + 120))
  while kill -0 "$pid" 2>/dev/null && (( SECONDS < end )); do /bin/sleep 0.2; done
}
# Start NAME's spare in the background (nice, its own log), unless one is current or spares are off.
spare_soon() {
  [[ "${CMUX_SIDE_SPARE:-1}" != 0 ]] && grep -qx 'spare=1' "$marker" 2>/dev/null || return 0
  local self pid; self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")"
  # One at a time: a spare still being made is left to finish (a stale one is never handed out, and the next
  # make, rollback or clone starts a current one).
  pid="$(cat "$dir/spare.pid" 2>/dev/null || true)"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then return 0; fi
  # In a session of its own: a job that ends seconds after its rebuild took its process group, and the spare being
  # sealed in it, down with it, at every rebuild (130 of 130 copies on one warm slot by 2026-12-25).
  # Popen returns once the child has its own session, so the pid is never there while a kill of the job still reaches it.
  python3 -c 'import os, subprocess, sys
d = sys.argv[1]
p = subprocess.Popen(sys.argv[2:], stdin=subprocess.DEVNULL, stdout=open(d + "/spare.log", "w"), stderr=subprocess.STDOUT,
                     start_new_session=True)
with open(d + "/spare.pid.new", "w") as f: f.write("%d\n" % p.pid)
os.replace(d + "/spare.pid.new", d + "/spare.pid")' "$dir" nohup nice -n 10 "$self" spare "$name" || true
}
# The half-made copies NAME-fN that nobody uses, one path per line: what a `spare` or `clone` killed part way leaves (the
# app's files and nothing else). The next one takes the next free number, so before 2026-12-25 every killed one stayed: 165
# folders on one build Mac. Only a folder of which all of this is true:
#   - it is named NAME-f<number>, is a real folder, and its marker says state=making, names no identity it replaced
#     (bundle=, key=) and an app inside this very folder: no make of it ever finished, so it never ran and holds no data;
#   - it holds only what make puts there first (LEFTOVER_ENTRIES);
#   - its maker is gone: the process the marker names, or, with none named (an older make), the marker is an hour old;
#   - no process names the folder in its command, and none has a file in it open. No answer from ps or lsof: none is listed.
# And what a sweep that was itself killed left, NAME-f<number>.gone-<its pid> (no copy can have that name): the sweep is
# gone, and the last two rules hold. Its marker may be deleted already, so none is asked for.
LEFTOVER_ENTRIES=' .side-instance entitlements.plist config web-overlay web-slot live-code '
spare_leftovers() {
  local d m e base number maker used real found=()
  for d in "$root/$name"-f*; do
    number="${d#"$root/$name"-f}"
    [[ "$number" =~ ^[0-9]+(\.gone-[0-9]+)?$ && -d "$d" && ! -L "$d" ]] || continue
    for e in "$d"/* "$d"/.[!.]*; do
      base="${e##*/}"
      [[ ( ! -e "$e" && ! -L "$e" ) || "$LEFTOVER_ENTRIES" == *" $base "* || ( "$base" == *.app && -d "$e" ) ]] || continue 2
    done
    if [[ "$number" == *.gone-* ]]; then
      kill -0 "${number##*.gone-}" 2>/dev/null || found+=("$d")
      continue
    fi
    m="$d/.side-instance"
    grep -qx 'state=making' "$m" 2>/dev/null || continue
    if grep -qE '^(bundle|key)=.' "$m"; then continue; fi
    e="$(sed -n 's/^app=//p' "$m")"
    [[ "$e" == "$d"/*.app && "${e#"$d"/}" != */* ]] || continue
    maker="$(sed -n 's/^maker=//p' "$m")"
    if [[ -n "$maker" ]]; then
      if kill -0 "$maker" 2>/dev/null; then continue; fi
    elif [[ -z "$(find "$m" -mmin +60 2>/dev/null)" ]]; then continue
    fi
    found+=("$d")
  done
  (( ${#found[@]} > 0 )) || return 0
  # lsof prints real paths, a command the one it was given: both are looked for.
  real="$(cd "$root" && pwd -P)"
  used="$({ ps -axwwo command= 2>/dev/null; echo; lsof -nP -Fn 2>/dev/null; } | python3 -c 'import re, sys
copy = re.compile("(?:%s)/(%s-f[0-9]+(?:[.]gone-[0-9]+)?)" % ("|".join(map(re.escape, sys.argv[1:3])), re.escape(sys.argv[3])))
commands, _, files = sys.stdin.buffer.read().decode("utf-8", "replace").partition("\n\n")
if commands.strip() and files.strip():
    print("answered")
    print("\n".join(sorted(set(copy.findall(commands + "\n" + files)))))' "$root" "$real" "$name")" || return 0
  [[ "$used" == answered* ]] || return 0
  for d in "${found[@]}"; do
    grep -qxF "${d##*/}" < <(printf '%s\n' "$used") || echo "$d"
  done
}
# Remove them. Each is looked at again right before it goes (another spare may have taken the number since the list: its
# marker names a live maker, or is newer than the list) and moved aside first, so a folder half deleted never carries the
# name of a copy.
# A Mac where nothing may go yet has a file SWEEP_SKIP, one line `YYYY-MM-DD why`: nothing is removed there while it is there, whatever
# is in it, and every sweep says so. `leftovers` still lists. The date and the reason are for whoever may take it away.
SWEEP_SKIP="$HOME/.config/cmux-side/sweep-skip"
spare_sweep() {
  local d maker n=0 began why
  if [[ -e "$SWEEP_SKIP" || -L "$SWEEP_SKIP" ]]; then
    why="$(head -n 1 "$SWEEP_SKIP" 2>/dev/null || true)"
    [[ "$why" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ +[^\ ] ]] || why="no date and reason in it"
    echo "$name: half-made copies stay on this Mac, $SWEEP_SKIP: $why"
    return 0
  fi
  began="$(mktemp "${TMPDIR:-/tmp}/cmux-spare-sweep.XXXXXX")" || return 0
  while IFS= read -r d; do
    if [[ "$d" == *.gone-* ]]; then rm -rf "${d:?}"; n=$((n + 1)); continue; fi
    maker="$(sed -n 's/^maker=//p' "$d/.side-instance" 2>/dev/null || true)"
    if [[ -n "$maker" ]] && kill -0 "$maker" 2>/dev/null; then continue; fi
    if [[ "$d/.side-instance" -nt "$began" ]] || ! grep -qx 'state=making' "$d/.side-instance" 2>/dev/null; then continue; fi
    if mv "$d" "$d.gone-$$" 2>/dev/null; then rm -rf "$d.gone-$$"; n=$((n + 1)); fi
  done < <(spare_leftovers)
  rm -f "$began"
  if (( n > 0 )); then echo "$name: removed $n half-made copies nobody uses"; fi
}

# BUNDLE: drop every privacy row of BUNDLE (`tccutil reset All`, no admin needed; a no-op for an id macOS never saw).
# SIDE_INSTANCE_TCCUTIL: a stand-in for tests.
tcc_reset() {
  local tcc="${SIDE_INSTANCE_TCCUTIL:-/usr/bin/tccutil}"
  [[ -n "$1" && -x "$tcc" ]] || return 0
  "$tcc" reset All "$1" >/dev/null 2>&1 || true
}

# --fresh: the account's login-shell PATH (its ~/.local/bin, Homebrew, the npm global bin), so a from-zero copy
# resets config and sign-ins but never hides the agent CLIs this Mac has: the copy's acpmux finds them as the
# model picker does. Read from the account's own login shell with the account's HOME; the usual install folders
# follow it, then the system's. SIDE_INSTANCE_FRESH_PATH stands in (tests).
fresh_path() {
  if [[ -n "${SIDE_INSTANCE_FRESH_PATH:-}" ]]; then printf '%s' "$SIDE_INSTANCE_FRESH_PATH"; return 0; fi
  local account shell login=""
  account="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')"
  shell="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_shell)')"
  [[ -x "$shell" ]] || shell=/bin/zsh
  login="$(HOME="$account" perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 10 "$shell" -ilc 'printf "\n__CMUX_PATH__%s\n" "$PATH"' </dev/null 2>/dev/null \
    | sed -n 's/^__CMUX_PATH__//p' | tail -1)" || login=""
  printf '%s' "${login:+$login:}$account/.local/bin:$account/.npm-global/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
}

# --fresh: HOME's own login keychain (HOME/Library/Keychains/login.keychain-db, the default the Security framework
# takes for a HOME with no keychain preferences), so the copy's Keychain writes (its Cloud install key, an agent
# CLI's sign-in) land there, never in the account's. Made unlocked with no lock timeout; a keychain from an earlier
# boot is locked and its password is not kept, so it is made anew: the copy's Keychain items last one boot.
# Nothing is written to the account's keychain list or preferences. SIDE_INSTANCE_SECURITY: a stand-in for tests.
fresh_keychain() {
  local home="$1" sec="${SIDE_INSTANCE_SECURITY:-/usr/bin/security}" kc boot stamp
  [[ -n "$home" && -x "$sec" ]] || return 0
  kc="$home/Library/Keychains/login.keychain-db" stamp="$home/Library/Keychains/.side-boot"
  boot="$(park_boot_id)"
  if [[ -f "$kc" && -n "$boot" && "$(cat "$stamp" 2>/dev/null)" == "$boot" ]]; then return 0; fi
  mkdir -p "$home/Library/Keychains" && chmod 700 "$home/Library" "$home/Library/Keychains"
  if [[ -e "$kc" ]]; then rm -f "${kc:?}"; fi
  HOME="$home" "$sec" create-keychain -p "$(python3 -c 'import secrets; print(secrets.token_urlsafe(24))')" "$kc" >/dev/null 2>&1 \
    || { echo "side-instance: $name: its own keychain could not be made; the copy's Keychain writes will fail" >&2; return 0; }
  HOME="$home" "$sec" set-keychain-settings "$kc" >/dev/null 2>&1 || true
  printf '%s\n' "$boot" >"$stamp"
}

# --fresh: the copy's own Screen Sharing helper, the app that holds Computer Use's Accessibility and Screen Recording
# grants (MacScreenHelper.computerUse, computer_use_host/macos.rs find_helper). A build that carries none runs
# Computer Use in /Applications/cmux NIGHTLY.app's helper (MacScreenHelper.installedApps), and a NIGHTLY copy carries
# NIGHTLY's own (same id, same signature): either way the copy showed the NIGHTLY helper's grants as Done. APP's
# helper (else the installed one the app would use) goes in as "LABEL Helper.app" under HELPER_ID, sealed ad hoc.
# With none anywhere, CMUX_NEXT_SCREEN_HELPER_APP names a missing helper: the copy then says it has no Computer Use
# rather than reading another app's grants.
fresh_helper() {
  local app="$1" from="$2" label="$3" helper_id="$4" lib="$1/Contents/Library" src="" cand dest ent
  for cand in "$lib"/*" Helper.app" "$lib"/*" Screen Sharing.app" \
    "/Applications/cmux NIGHTLY.app/Contents/Library/"*" Helper.app" "/Applications/cmux.app/Contents/Library/"*" Helper.app"; do
    if [[ -x "$cand/Contents/MacOS/cmux-screen-sharing" ]]; then src="$cand"; break; fi
  done
  if [[ -z "$src" ]]; then
    echo "$name: no Screen Sharing helper in $from or the installed apps: the copy has no Computer Use" >&2
    plist_set "$app/Contents/Info.plist" LSEnvironment:CMUX_NEXT_SCREEN_HELPER_APP "$lib/none.app"
    return 0
  fi
  mkdir -p "$lib"
  dest="$lib/$label Helper.app"
  cp -cR "$src" "$dest.tmp" 2>/dev/null || { rm -rf "${dest:?}.tmp"; cp -R "$src" "$dest.tmp"; }
  # Every helper bundle the original carried: the app takes the first by name.
  for cand in "$lib"/*" Helper.app" "$lib"/*" Screen Sharing.app"; do
    if [[ -x "$cand/Contents/MacOS/cmux-screen-sharing" ]]; then rm -rf "${cand:?}"; fi
  done
  mv "$dest.tmp" "$dest"
  plist_set "$dest/Contents/Info.plist" CFBundleIdentifier "$helper_id"
  plist_set "$dest/Contents/Info.plist" CFBundleName "$label Helper"
  plist_set "$dest/Contents/Info.plist" CFBundleDisplayName "$label Helper"
  xattr -cr "$dest" 2>/dev/null || true
  ent="$(mktemp "${TMPDIR:-/tmp}/cmux-side-helper-ent.XXXXXX")"
  cmux_adhoc_unrestricted_entitlements "$dest" >"$ent"
  codesign --force --sign - --timestamp=none --entitlements "$ent" "$dest" >/dev/null 2>&1 || true
  rm -f "${ent:?}"
  codesign --verify --strict "$dest" >/dev/null 2>&1 || die "$name: its own Screen Sharing helper does not verify after its ad hoc seal"
  if [[ -d "$lib/cmux Remote.app" || -d "$lib/cmux Remote (dev).app" ]]; then
    echo "$name: this build embeds cmux Remote, whose Computer Use grants stay its own fixed id's, not the copy's" >&2
  fi
  echo "$name: its own Screen Sharing helper: $dest ($helper_id, from $src)"
}

# A copy's own Cloud session set aside by `remove NAME --keep-sign-in` until the next make of NAME: outside
# $dir, which remove deletes. Only the copy's own file token stores (an ad hoc copy has no Keychain group,
# so the app keeps its session there: CmuxAuthRuntime FallbackTokenStore), never another build's: a copy
# never reuses the NIGHTLY's session (skills/cmux-dev-workflow/references/dev-build-spaces.md).
kept="$root/.kept-sign-in/$name"
# BUNDLE: set the identity's credentials.json files (and the copy's config/cmux-next.json, e.g. Cloud
# toggle and AutoCloud settings) aside in $kept, with the bundle id they belong to.
keep_sign_in() {
  local bundle="$1" base rel file kept_any=""
  [[ "$bundle" == *.side-"$name"-* ]] || die "unexpected bundle id $bundle"
  rm -rf "$kept"
  for base in "$HOME/Library/Application Support/cmux-next/$bundle" "$HOME/Library/Application Support/cmux/$bundle"; do
    [[ -d "$base" ]] || continue
    while IFS= read -r -d '' file; do
      rel="${file#"$HOME/"}"
      (umask 077; mkdir -p "$kept/files/$(dirname "$rel")")
      cp -p "$file" "$kept/files/$rel"
      kept_any=1
    done < <(find "$base" -name credentials.json -type f -print0)
  done
  if [[ -f "$dir/config/cmux-next.json" ]]; then
    (umask 077; mkdir -p "$kept/config")
    cp -p "$dir/config/cmux-next.json" "$kept/config/cmux-next.json"
    kept_any=1
  fi
  if [[ -n "$kept_any" ]]; then
    chmod 700 "$root/.kept-sign-in" "$kept"
    printf '%s\n' "$bundle" >"$kept/bundle"
    if [[ -d "$kept/files" ]]; then
      echo "$name: kept its sign-in for its next make"
    else
      echo "$name: kept its settings for its next make"
    fi
  fi
}
# BUNDLE: put a kept session (and config/cmux-next.json) back when it belongs to BUNDLE; never to another identity.
restore_sign_in() {
  local bundle="$1" file rel
  [[ -f "$kept/bundle" ]] || { rm -rf "$kept"; return 0; }
  if [[ "$(cat "$kept/bundle")" == "$bundle" ]]; then
    if [[ -d "$kept/files" ]]; then
      while IFS= read -r -d '' file; do
        rel="${file#"$kept/files/"}"
        (umask 077; mkdir -p "$HOME/$(dirname "$rel")")
        cp -p "$file" "$HOME/$rel"
      done < <(find "$kept/files" -type f -print0)
      echo "$name: signed in as before (its own session, kept from its last copy)"
    fi
    if [[ -f "$kept/config/cmux-next.json" ]]; then
      mkdir -p "$dir/config"
      cp -p "$kept/config/cmux-next.json" "$dir/config/cmux-next.json"
      echo "$name: kept its settings from its last copy"
    fi
  fi
  rm -rf "$kept"
}

# The park display (park-display.m): a virtual display no person looks at, which a parked copy's windows open on.
# Built once per source into the root (an ad hoc signed .app, so `open` starts it in the console session even
# from ssh), held until the copy's pid file goes or its pid ends. SIDE_INSTANCE_PARK_APP: a stand-in for tests.
park_app() {
  if [[ -n "${SIDE_INSTANCE_PARK_APP:-}" ]]; then echo "$SIDE_INSTANCE_PARK_APP"; return 0; fi
  local src key out
  src="$(dirname "${BASH_SOURCE[0]}")/park-display.m"
  [[ -f "$src" ]] || { echo "side-instance: $src is missing" >&2; return 1; }
  key="$(shasum "$src" | cut -c1-12)"
  out="$root/.park-display/$key/park-display.app"
  if [[ ! -x "$out/Contents/MacOS/park-display" ]]; then
    command -v clang >/dev/null 2>&1 || { echo "side-instance: no clang to build the park display" >&2; return 1; }
    rm -rf "$root/.park-display"
    mkdir -p "$out/Contents/MacOS"
    clang -fobjc-arc -O2 -framework AppKit -framework CoreGraphics "$src" -o "$out/Contents/MacOS/park-display" 2>"$root/.park-display/build.log" \
      || { echo "side-instance: building the park display failed ($root/.park-display/build.log)" >&2; return 1; }
    cat >"$out/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>park-display</string>
<key>CFBundleIdentifier</key><string>com.cmuxterm.side-instance.park-display</string>
<key>CFBundleName</key><string>cmux park display</string>
<key>LSBackgroundOnly</key><true/>
</dict></plist>
PLIST
    codesign -s - -f "$out" >/dev/null 2>&1 || true
  fi
  echo "$out"
}
# This boot's id: a park display that failed is not tried again until the Mac restarts. SIDE_INSTANCE_BOOT_ID: tests.
park_boot_id() {
  [[ -n "${SIDE_INSTANCE_BOOT_ID:-}" ]] && { echo "$SIDE_INSTANCE_BOOT_ID"; return; }
  sysctl -n kern.boottime 2>/dev/null | sed -n 's/.*sec = \([0-9]*\).*/\1/p' || true
}
# Starts the park display for $name; prints its NSScreen index. Its pid goes to $dir/park.pid.
# A park display that cannot be made on this Mac (a headless CI Mac whose virtual display AppKit never lists) costs one
# try per boot and park-display.m source, not every launch: the failure is remembered in $root/.park-display/failed,
# and a launch waits only while the helper still runs. Before, each launch on such a Mac waited the full 15 s and
# a measured `cmux app try` side phase went from 8 s to 25.9 s (retry 0.8 s to 17.3 s; cmuxterm-hq
# goals/team-dev-build-is-swap.md). CMUX_SIDE_PARK_RETRY=1 tries again (a display plugged in since).
park_start() {
  local park ready="$dir/park.ready" pid="" memo="$root/.park-display/failed" boot tries
  park="$(park_app)" || return 1
  boot="$(park_boot_id)"
  if [[ -z "${CMUX_SIDE_PARK_RETRY:-}" && -n "$boot" && -f "$memo" && "$(cat "$memo")" == "$park $boot" ]]; then
    echo "side-instance: the park display failed on this Mac since it started (CMUX_SIDE_PARK_RETRY=1 tries again)" >&2
    return 1
  fi
  rm -f "$ready" "$dir/park.log"
  open -g -n --stderr "$dir/park.log" "$park" --args --pid-file "$dir/pid" --ready-file "$ready" \
    || { echo "side-instance: open $park failed" >&2; return 1; }
  # Up to 15 s for the ready line; after the first second, an exited helper ends the wait (park-display.m gives up
  # after 10 s and says why in its log).
  for tries in $(seq 1 150); do
    [[ -s "$ready" ]] && break
    if (( tries > 10 )) && ! pgrep -f "$park/Contents/MacOS/park-display --pid-file $dir/pid" >/dev/null 2>&1; then
      [[ -s "$ready" ]] && break
      echo "side-instance: the park display exited without a screen after $((tries / 10)) s" >&2
      break
    fi
    /bin/sleep 0.1
  done
  if [[ ! -s "$ready" ]]; then
    echo "side-instance: the park display was not ready: $(tail -c 300 "$dir/park.log" 2>/dev/null)" >&2
    # No kill by name: park-display ends itself when it cannot get a screen (10 s, park-display.m), and the
    # memo below stops later starts from opening another until the Mac restarts.
    [[ -n "$boot" ]] && { mkdir -p "$root/.park-display"; echo "$park $boot" >"$memo"; }
    return 1
  fi
  rm -f "$memo"
  pid="$(pgrep -n -f "$park/Contents/MacOS/park-display --pid-file $dir/pid" || true)"
  [[ -n "$pid" ]] && echo "$pid" >"$dir/park.pid"
  sed -n 's/^ready .*screen=\([0-9][0-9]*\).*/\1/p' "$ready"
}
# side_log EVENT [KEY=VALUE...]: one JSON line in ROOT/instances.jsonl (append-only), so how many copies ran at once
# is measured from what happened: launch (with its pid and placement) and stop.
side_log() {
  python3 -I - "$root/instances.jsonl" "$1" "$name" "${@:2}" <<'PY' 2>/dev/null || true
import json, os, sys, time
path, event, name = sys.argv[1:4]
rec = {"ts": int(time.time()), "instance": name, "event": event, "owner": next((os.environ[k] for k in ("CMUX_AGENT_ID", "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "USER") if os.environ.get(k)), "")}
for kv in sys.argv[4:]:
    k, _, v = kv.partition("=")
    rec[k] = v
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
try: os.write(fd, (json.dumps(rec, sort_keys=True) + "\n").encode())
finally: os.close(fd)
PY
}

# side_manifest PID: ROOT/NAME/side-copy.json, what launched the copy: the checkout it serves, the agent session that
# launched it, its pid and its dev server port, so a cleanup pass can quit a copy whose checkout is gone and whose
# session has ended: without it, copies with no web-slot/dev-server.tree ran for hours after their checkouts were
# removed. The checkout is CMUX_SIDE_CHECKOUT, else the
# try_repo `cmux app try` recorded in hot-verify.json, else the git top level of the caller's folder.
side_manifest() {
  local checkout="${CMUX_SIDE_CHECKOUT:-}"
  [[ -n "$checkout" ]] || checkout="$(python3 -I -c 'import json,sys
try: print(json.load(open(sys.argv[1])).get("try_repo") or "")
except Exception: print("")' "$dir/hot-verify.json" 2>/dev/null || true)"
  [[ -n "$checkout" ]] || checkout="$(git rev-parse --show-toplevel 2>/dev/null || true)"
  python3 -I - "$dir/side-copy.json" "$name" "$1" "$checkout" "$dir/web-slot/dev-server.tree" <<'PY' 2>/dev/null || true
import json, os, sys, time
path, name, pid, checkout, tree = sys.argv[1:6]
session = next((os.environ[k] for k in ("CMUX_AGENT_ID", "ACPMUX_SESSION_ID", "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID")
                if os.environ.get(k)), "")
port = None
try:
    t, _, p = open(tree, encoding="utf-8").read().strip().rpartition(":")
    port = int(p) if p.isdigit() else None
    checkout = checkout or t
except OSError:
    pass
doc = {"schema": 1, "instance": name, "pid": int(pid), "checkout": os.path.realpath(checkout) if checkout else "",
       "session": session, "port": port, "launched_at": int(time.time())}
tmp = path + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(json.dumps(doc, sort_keys=True) + "\n")
os.replace(tmp, path)
PY
}

# Ends this copy's park display: the pid park_start recorded, only while it is still a park display.
park_stop() {
  local pid
  [[ -f "$dir/park.pid" ]] || return 0
  pid="$(cat "$dir/park.pid")"
  if [[ -n "$pid" ]] && ps -o command= -p "$pid" 2>/dev/null | grep -q 'park-display --pid-file'; then
    kill -TERM "$pid" 2>/dev/null || true
  fi
  rm -f "$dir/park.pid" "$dir/park.ready"
}

case "$cmd" in
  make)
    # SIDE_INSTANCE_DEFAULT_APP: a stand-in for tests (tests/test_side_instance_stale_default.py).
    from="${SIDE_INSTANCE_DEFAULT_APP:-/Applications/cmux NEXT.app}" label="cmux $name" live="" neutral="" swap="" own_customize="" keep_icon="" fresh="" with_data="" keep_spare="" bundle_env=()
    chosen=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --from) [[ $# -ge 2 ]] || usage 1; from="${2%/}"; chosen=1; shift 2 ;;
        --label) [[ $# -ge 2 ]] || usage 1; label="$2"; shift 2 ;;
        --live-code) live=1; shift ;;
        --neutral-shell) neutral=1; shift ;;
        --customize) own_customize=1; shift ;;
        --keep-icon) keep_icon=1; shift ;;
        --fresh) fresh=1; shift ;;
        --with-data) with_data=1; shift ;;
        --spare) keep_spare=1; shift ;;
        --swap) [[ $# -ge 2 ]] || usage 1; swap="$2"; shift 2 ;;
        --bundle-env)
          [[ $# -ge 2 && "$2" =~ ^[A-Z_][A-Z_0-9]*= ]] || die "--bundle-env needs KEY=VALUE"
          bundle_env+=("$2"); shift 2 ;;
        *) usage 1 ;;
      esac
    done
    # --from HOST:/path/App.app: a build on another Mac (a warm slot's, a fleet Mac's), copied here first. Only the
    # files this Mac lacks cross when cmux-infra's app_delta.py is here (content-addressed against the NIGHTLY and
    # other copies, zstd, the office LAN: a 1.6 GB debug app went from 207 s with tar over ssh to 9-30 s); else rsync.
    if [[ "$from" =~ ^[A-Za-z0-9._-]+:/ ]]; then
      fetched="$root/builds/remote-$(printf '%s' "$from" | shasum | cut -c1-12)"
      delta="${CMUX_APP_DELTA:-$HOME/.local/share/ws-sync/deploy/tools/app_delta.py}"
      mkdir -p "$fetched"
      if [[ -f "$delta" ]] && python3 "$delta" pull "$from" "$fetched/${from##*/}" >&2; then :
      else rsync -a --delete -e "ssh -o BatchMode=yes" "$from" "$fetched/" || die "could not copy $from here"
      fi
      from="$fetched/${from##*/}"
      chosen=1
    fi
    [[ -f "$from/Contents/Info.plist" ]] || die "no app at $from"
    [[ -z "$fresh" || -z "$with_data" ]] || die "--fresh starts from zero and --with-data from the app's data: one of them"
    # The default app is whatever someone once installed: a fleet Mac's /Applications/cmux NEXT.app was a Safari
    # download of a 2026-10-28 build that nothing updates, and each copy of it read inside ~/Downloads at launch
    # (before the LAUNCH-NO-TCC-PROMPTS fixes of 2026-10-30, #28820), so every new side instance put macOS's
    # Downloads prompt on an unattended screen (cmux20, 2026-11-18). Named with --from, any build is copied (an
    # older one is how a before look is taken).
    if [[ -z "$chosen" && -n "$(find "$from/Contents/Info.plist" -mtime +7 2>/dev/null)" ]]; then
      die "$from was built over 7 days ago, and a copy runs that old code; install a current build there, or name the app with --from (/Applications/cmux NIGHTLY.app, or an older one on purpose)"
    fi
    [[ "$label" =~ ^[A-Za-z0-9\ \#._-]+$ ]] || die "the label takes letters, digits, spaces and # . _ -"
    old_bundle="" old_key="" old_helper=""
    if [[ -f "$marker" ]]; then
      # Its daemon and helpers outlive the app and use the state a new identity clears.
      if running || [[ -n "$(copy_pids)" ]]; then die "$name is running; side-instance.sh stop $name first"; fi
      # The identity this make replaces: a copy remade from another app (a nightly, then a rebuild's
      # DEV build) gets another bundle id or key, and the old one's state would be left behind.
      old_bundle="$(sed -n 's/^bundle=//p' "$marker")" old_key="$(sed -n 's/^key=//p' "$marker")" old_helper="$(sed -n 's/^helper=//p' "$marker")"
      # Kept, not deleted: `rollback` puts it back in seconds (history_put; CMUX_SIDE_KEEP=0 deletes it as before).
      old="$(sed -n 's/^app=//p' "$marker")"
      if [[ -n "$old" && -d "$old" ]]; then
        if half_made; then rm -rf "$old"; else history_put "$old" "$(cat "$marker")"; fi
      fi
    elif [[ -e "$dir" ]] && only_make_layout; then
      for old in "$dir"/*.app; do [[ -d "$old" ]] && rm -rf "$old"; done
      echo "$name: remaking a make that did not finish (no marker, only make's own folders)"
    elif [[ -e "$dir" ]]; then
      # Not make's: moved aside whole, never deleted and never a refusal, so a leftover of another tool costs a look
      # nothing and loses nothing (side-instance.sh list does not read it; delete it once it is not wanted).
      aside="$dir.stale-$(date +%Y%m%dT%H%M%S)-$$"
      mv "$dir" "$aside" || die "$dir exists and is not a side instance, and moving it aside to $aside failed"
      echo "$name: $dir was not a side instance; moved aside to $aside"
    fi
    mkdir -p "$dir/config" "$dir/web-overlay" "$dir/web-slot"
    # clone: the source copy's own settings, customize folder and web overlay come along (its web-dev.json does not:
    # it points at the source's dev server, which the clone must not share).
    if [[ -n "${SIDE_INSTANCE_CLONE_DIR:-}" && -d "$SIDE_INSTANCE_CLONE_DIR" ]]; then
      for part in config/cmux-next.json config/debug-tunables.json config/customize customize web-overlay; do
        if [[ -e "$SIDE_INSTANCE_CLONE_DIR/$part" ]]; then
          rm -rf "${dir:?}/$part"; mkdir -p "$(dirname "$dir/$part")"
          cp -cR "$SIDE_INSTANCE_CLONE_DIR/$part" "$dir/$part" 2>/dev/null || cp -R "$SIDE_INSTANCE_CLONE_DIR/$part" "$dir/$part"
        fi
      done
    fi
    app="$dir/$label.app"
    # bundle= and key= name the identity whose state is on disk until this make finishes: the one it replaces, which a
    # make over this half-made one still clears.
    printf 'app=%s\nstate=making\nmaker=%s\nbundle=%s\nkey=%s\nhelper=%s\n' "$app" "$$" "$old_bundle" "$old_key" "$old_helper" >"$dir/.side-instance"
    # Phase times for the result line (a fork or remake that is slow says where).
    t_make="$(now_s)"
    # A clone on APFS: no extra space until a file changes.
    cp -cR "$from" "$app" 2>/dev/null || { rm -rf "$app"; cp -R "$from" "$app"; }
    t_copy="$(now_s)"
    plist="$app/Contents/Info.plist"
    original="$("$buddy" -c "Print :CFBundleIdentifier" "$plist")"
    # --with-data: the identity whose data the copy starts from (the app's own, before this make renames it).
    src_bundle="$original" src_key=""
    if [[ -n "$with_data" ]]; then
      src_key="$(identity_key "$original" "$("$buddy" -c "Print :LSEnvironment:CMUX_TAG" "$plist" 2>/dev/null || true)")"
    fi
    # A copy of a side copy (a clone, a spare) is named from the app that copy came from, not nested
    # (X.side-a-HASH.side-b-HASH).
    if [[ "$original" =~ ^(.+)\.side-[a-z0-9-]+-[0-9a-f]{6}(-f[0-9a-f]{6})?$ ]]; then original="${BASH_REMATCH[1]}"; fi
    # The root's hash keeps two roots' NAMEs (a measurement's and yours) apart: their data roots
    # follow the bundle id.
    root_hash="$(printf %s "$root" | shasum | cut -c1-6)"
    bundle="$original.side-$name-$root_hash"
    helper_id=""
    if [[ -n "$fresh" ]]; then
      # A new id per make: macOS keys TCC grants and defaults by it, and the app its data roots, so nothing an
      # earlier make was granted or saved reaches this one.
      nonce="$(python3 -c 'import secrets; print(secrets.token_hex(3))')"
      bundle="$bundle-f$nonce"
      helper_id="com.cmuxterm.app.side-$name-$root_hash-f$nonce.screen-sharing"
    fi
    scheme="cmux-side-$name-$root_hash"
    plist_set "$plist" CFBundleIdentifier "$bundle"
    plist_set "$plist" CrProductDirName "$bundle/Chromium"
    plist_set "$plist" CFBundleName "$label"
    plist_set "$plist" CFBundleDisplayName "$label"
    # No updates: the updater stays off without a feed key, so the copy never turns back into the
    # original by updating over itself.
    for key in SUFeedURL SUPublicEDKey CFBundleURLTypes CFBundleDocumentTypes; do
      "$buddy" -c "Delete :$key" "$plist" 2>/dev/null || true
    done
    # Sign-in calls back on a scheme only this copy opens.
    "$buddy" -c "Add :CFBundleURLTypes array" -c "Add :CFBundleURLTypes:0 dict" \
      -c "Add :CFBundleURLTypes:0:CFBundleURLName string $bundle" \
      -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes array" \
      -c "Add :CFBundleURLTypes:0:CFBundleURLSchemes:0 string $scheme" "$plist"
    # Its login items would carry the original's labels.
    rm -rf "$app/Contents/Library/LaunchAgents" "$app/Contents/Library/LaunchDaemons"
    "$buddy" -c "Print :LSEnvironment" "$plist" >/dev/null 2>&1 || "$buddy" -c "Add :LSEnvironment dict" "$plist"
    plist_set "$plist" LSEnvironment:CMUX_NEXT_CONFIG_FILE "$(app_path "$dir")/config/cmux-next.json"
    # Its own customize folder (local/customize: the folder its daemon watches, where `cmux customize`
    # and `cmux ext` write): without it every copy on the Mac shares ~/.config/cmux-next/customize, so one
    # copy's extension shows in another's sidebar and a save reloads both.
    mkdir -p "$dir/config/customize"
    plist_set "$plist" LSEnvironment:CMUX_CUSTOMIZE_DIR "$dir/config/customize"
    plist_set "$plist" LSEnvironment:CMUX_AUTH_CALLBACK_SCHEME "$scheme"
    # A control socket at a path this script names (LaunchIdentity reads CMUX_NEXT_SOCKET_PATH), so a driver
    # (hot-verify.py, `cmux --app-socket`) finds the copy without reading its process's open files.
    # A Unix socket path is at most 104 bytes on macOS (LC_ALL=C: ${#} counts bytes). Past that, the user's own
    # temp folder (launchd's per-user TMPDIR, mode 0700), never shared /tmp where another user could plant it.
    sock="$dir/control.sock"
    _old_lc="${LC_ALL-}"; LC_ALL=C; _sock_bytes=${#sock}; if [[ -n "$_old_lc" ]]; then LC_ALL="$_old_lc"; else unset LC_ALL; fi; if (( _sock_bytes > 100 )); then
      private="${TMPDIR:-$(getconf DARWIN_USER_TEMP_DIR 2>/dev/null || true)}"
      [[ -n "$private" && -d "$private" ]] || die "no per-user temp folder (TMPDIR) for $name's control socket"
      sock="${private%/}/cmux-side-$(printf %s "$dir" | shasum | cut -c1-12).sock"
      _old_lc="${LC_ALL-}"; LC_ALL=C; _sock_bytes=${#sock}; if [[ -n "$_old_lc" ]]; then LC_ALL="$_old_lc"; else unset LC_ALL; fi; (( _sock_bytes <= 103 )) || die "$name's control socket path is too long: $sock"
    fi
    plist_set "$plist" LSEnvironment:CMUX_NEXT_SOCKET_PATH "$sock"
    # Chromium's mock keychain (CEFSwitches): the copy has no Keychain group, so the real one only asks for the
    # login keychain's password ("cmux NAME wants to use the ... keychain") on a host where it is locked, a fleet
    # mini's, and the dialog covers every shot.
    plist_set "$plist" LSEnvironment:CMUX_MOCK_KEYCHAIN 1
    # Live web reload (Debug Settings, webDev.override) on in its own tunables file, kept with any
    # other tunable set there; without it the app ignores web-dev.json and shows the bundled pages.
    python3 - "$dir/config/debug-tunables.json" <<'PY'
import json, os, sys
p = sys.argv[1]
try: data = json.load(open(p)) if os.path.exists(p) else {}
except ValueError: data = {}
if not isinstance(data, dict) or not isinstance(data.get("values"), dict): data = {"version": 1, "values": {}}
data.setdefault("version", 1); data["values"]["webDev.override"] = True
json.dump(data, open(p, "w"), indent=2)
PY
    plist_set "$plist" LSEnvironment:CMUX_NEXT_DEBUG_TUNABLES_FILE "$dir/config/debug-tunables.json"
    # A live code build's watcher reads this folder (a patch already there when it starts is never
    # loaded); any other build ignores it.
    if [[ -n "$live" ]]; then
      mkdir -p "$dir/live-code"
      plist_set "$plist" LSEnvironment:CMUX_LIVE_CODE_DIR "$dir/live-code"
    fi
    # Its own customize folder (the daemon reads CMUX_CUSTOMIZE_DIR, cmux-tui-core apps/catalog.rs).
    if [[ -n "$own_customize" ]]; then
      mkdir -p "$dir/customize"
      plist_set "$plist" LSEnvironment:CMUX_CUSTOMIZE_DIR "$dir/customize"
    fi
    # A neutral shell: zsh's default prompt `%n@%m %1~ %#` reads "cmux@cmux23 ~ %" on a fleet mini, and a
    # look's privacy check withholds every shot and the video that shows it. The app points its terminals'
    # zsh at the folder CMUX_CAPTURE_SHELL_HOME names (ZDOTDIR, AppEnvironment.terminalEnvironment), the same
    # hook PR capture slots use (cmuxterm-hq build-fleet/capture-host); the files read no other file.
    rm -rf "$dir/shell-home"
    if [[ -n "$neutral" ]]; then
      mkdir -p "$dir/shell-home"
      printf '%s\n' "# side-instance.sh --neutral-shell: present so zsh never reads the account's ~/.zshenv." \
        >"$dir/shell-home/.zshenv"
      printf '%s\n' "# side-instance.sh --neutral-shell: a prompt with no account or host name." \
        "PROMPT='\$ '" "PS1='\$ '" "RPROMPT=''" "RPS1=''" >"$dir/shell-home/.zshrc"
      plist_set "$plist" LSEnvironment:CMUX_CAPTURE_SHELL_HOME "$dir/shell-home"
    fi
    if [[ -n "$fresh" ]]; then
      rm -rf "${dir:?}/home"
      mkdir -p "$dir/home" && chmod 700 "$dir/home"
      plist_set "$plist" LSEnvironment:HOME "$dir/home"
      plist_set "$plist" LSEnvironment:PATH "$(fresh_path)"
      fresh_keychain "$dir/home"
      fresh_helper "$app" "$from" "$label" "$helper_id"
    fi
    # Its own icon (Leo, 2026-11-22: "for our 'fake shell offline simulator of the app' type things, maybe we ought
    # to give them different icons?"): the original's icon lives in Assets.car under CFBundleIconName, which macOS
    # prefers, so that key goes and CFBundleIconFile names the SIM icns copied into Resources. The seal below covers it.
    if [[ -z "$keep_icon" ]]; then
      icon="$(dirname "${BASH_SOURCE[0]}")/side-icon/AppIcon-Side.icns"
      if [[ -f "$icon" ]]; then
        mkdir -p "$app/Contents/Resources"
        cp "$icon" "$app/Contents/Resources/AppIcon-Side.icns"
        "$buddy" -c "Delete :CFBundleIconName" "$plist" 2>/dev/null || true
        plist_set "$plist" CFBundleIconFile AppIcon-Side
      else
        echo "side-instance: no SIM icon at $icon, so $name keeps the original's icon" >&2
      fi
    fi
    # --swap: another build's executable and resource bundles in place of the copy's (swap-binary.sh place), before
    # the seal, which covers them too.
    if [[ -n "$swap" ]]; then
      "$(dirname "${BASH_SOURCE[0]}")/swap-binary.sh" place "$app" "$swap" || die "the swap into $name failed"
    fi
    if [[ "${#bundle_env[@]}" -gt 0 ]]; then
      for entry in "${bundle_env[@]}"; do
        key="${entry%%=*}"; value="${entry#*=}"
        plist_set "$plist" "LSEnvironment:$key" "$value"
      done
    fi
    # The seal covers Info.plist (and a swapped binary): re-signed ad hoc, as every copy that has to launch is
    # (lib/adhoc-seal.sh), with the original's unrestricted entitlements only: the copy starts signed out.
    entitlements="$dir/entitlements.plist"
    t_ident="$(now_s)"
    cmux_adhoc_seal "$app" "$from" "$entitlements" || die "the re-sealed copy does not verify"
    t_seal="$(now_s)"
    # Launch Services learns the new bundle id now, so the first open finds it.
    /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$app" 2>/dev/null || true
    version="$("$buddy" -c "Print :CFBundleVersion" "$from/Contents/Info.plist" 2>/dev/null || true)"
    # The key the app names its state roots by (BuildIdentity.key, CmuxNextCompat): the bundle id,
    # plus --<tag> when the bundle ships a CMUX_TAG (cmux NEXT ships cmux-next) other than the
    # tag its id ends in. The id here is already a path component, so no hash is added.
    shipped_tag="$("$buddy" -c "Print :LSEnvironment:CMUX_TAG" "$plist" 2>/dev/null || true)"
    key="$(identity_key "$bundle" "$shipped_tag")"
    printf 'app=%s\nbundle=%s\nkey=%s\nfrom=%s\nversion=%s\nlive=%s\nsocket=%s\nfresh=%s\nhelper=%s\n' "$app" "$bundle" "$key" "$from" "$version" "$live" "$sock" "$fresh" "$helper_id" >"$marker"
    # A spare (`spare`): whose, and which build of it (by inode), so clone hands out only a current one.
    if [[ -n "${SIDE_INSTANCE_SPARE_FOR:-}" ]]; then
      printf 'spare_for=%s\nspare_of=%s\n' "$SIDE_INSTANCE_SPARE_FOR" "$(app_inode "$from")" >>"$marker"
    elif [[ -n "$keep_spare" ]]; then
      echo "spare=1" >>"$marker"
    fi
    # The replaced identity's state goes once the new copy is in place (none of its processes run:
    # make refuses while the copy runs, and stop ends what ran from it).
    if [[ -n "$old_bundle" && ( "$old_bundle" != "$bundle" || "${old_key:-$old_bundle}" != "$key" ) ]]; then
      clear_state "$old_bundle" "$old_key" "$old_helper"
      echo "$name: cleared the state of its earlier identity $old_bundle"
    fi
    if [[ -n "$with_data" ]]; then
      # Its data is the source's, sign-in included: no kept session is put over it.
      clone_state "$src_bundle" "$src_key" "$bundle" "$key"
    elif [[ -n "$fresh" ]]; then
      # From zero: no kept session, and no privacy row under either new id.
      rm -rf "${kept:?}"
      tcc_reset "$bundle"; tcc_reset "$helper_id"
      echo "$name: from zero (signed out, no grants, HOME $dir/home)"
    else
      restore_sign_in "$bundle"
    fi
    history_prune
    # A spare is made from this copy, never one of a spare, a clone's own make (clone starts it) or a --fresh copy.
    if [[ -z "${SIDE_INSTANCE_SPARE_FOR:-}" && -z "${SIDE_INSTANCE_CLONE_DIR:-}" ]]; then spare_soon; fi
    t_done="$(now_s)"
    echo "$name: $app ($bundle)"
    python3 -c 'import sys; n, *t = sys.argv[1:]; t = [float(x) for x in t]; print("%s: made in %.2f s (copy %.2f, identity %.2f, seal %.2f, register and data %.2f)" % (n, t[4] - t[0], t[1] - t[0], t[2] - t[1], t[3] - t[2], t[4] - t[3]))' \
      "$name" "$t_make" "$t_copy" "$t_ident" "$t_seal" "$t_done"
    ;;
  launch)
    placement="${CMUX_SIDE_PLACEMENT:-parked}" args=() launch_env=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --front) placement=front; shift ;;
        --shown) placement=shown; shift ;;
        --parked) placement=parked; shift ;;
        --env)
          [[ $# -ge 2 && "$2" =~ ^[A-Z_][A-Z_0-9]*= ]] || die "--env needs KEY=VALUE"
          launch_env+=(--env "$2"); shift 2 ;;
        --) shift; args=("$@"); break ;;
        *) usage 1 ;;
      esac
    done
    case "$placement" in parked|shown|front) ;; *) die "CMUX_SIDE_PLACEMENT is parked, shown or front, not $placement" ;; esac
    app="$(app_of)"
    if running; then echo "$name already runs (pid $(pid_of))"; exit 0; fi
    exe="$(app_executable "$app")" || die "no bundle executable for $app"
    # Where it was asked to run, so rollback relaunches it there.
    echo "$placement" >"$dir/placement"
    # A fleet step never launches a bundle with a Network Extension: one deleted a host's Tailscale VPN
    # configuration (lib/tailnet-guard.sh).
    cmux_fleet_launch_guard "$app" || exit 1
    # On a Mac with a memory budget for agents' apps (leo-workspace tools/mac_budget.py, linked as mac-budget on
    # Leo's laptop), an agent's copy waits its turn while agents already hold the budget or the Mac is short of
    # memory, and is recorded with its owner and a deadline so the budget's reaper quits it once its owner ends.
    # A Mac without it, and a person's own shell, launch at once. Leo, 2026-11-22, after three agent copies ran his
    # laptop out of memory: "you guys simply need to be less stupid about [his laptop]".
    budget="$(command -v mac-budget 2>/dev/null || true)"
    if [[ -n "$budget" ]]; then
      "$budget" admit --kind side --name "$name" --wait "${SIDE_INSTANCE_BUDGET_WAIT_S:-1800}" --holder-pid $$ \
        || die "$name did not start: the Mac's memory budget for agent apps stayed full (mac-budget status names who holds it)"
    fi
    # A pid left by a copy that died would end a new park display at once (it exits when that pid is gone).
    rm -f "$dir/pid"
    park_stop
    # -n: a new process even when Launch Services still maps the id elsewhere; -g: behind the front app.
    # --stdout/--stderr: the copy's own output, which `open` otherwise drops, so a copy that dies or hangs before
    # its socket answers says why (hot-verify.py launch_failure; a look on 2026-11-28 said only "nothing within
    # 120 s").
    step_keychain
    rm -f "$dir/app.stdout.log" "$dir/app.stderr.log"
    # A cmux terminal exports the backend its own app chose (LaunchIdentity.cloudSelectionKnobs), and `open` hands it on:
    # the copy then signed in to that app's backend. Only --env names one for the copy.
    if [[ -n "${CMUX_NEXT_CLOUD_BACKEND:-}${CMUX_NEXT_CLOUD_ENV:-}" && " ${launch_env[*]-} " != *" CMUX_NEXT_CLOUD_BACKEND="* ]]; then
      echo "$name: this shell's CMUX_NEXT_CLOUD_BACKEND/ENV is ignored; --env CMUX_NEXT_CLOUD_BACKEND=NAME sets one for the copy" >&2
    fi
    unset CMUX_NEXT_CLOUD_RUNTIME CMUX_NEXT_CLOUD_ENV CMUX_NEXT_CLOUD_BACKEND CMUX_PLATFORM_ORIGIN
    open_args=(-n --stdout "$dir/app.stdout.log" --stderr "$dir/app.stderr.log")
    if grep -qx 'fresh=1' "$marker"; then
      fresh_keychain "$dir/home"
      # `open` hands the app this shell's environment, whose HOME and PATH win over the copy's LSEnvironment
      # (measured: the copy ran with the account's HOME and this shell's PATH); --env wins over both.
      open_args+=(--env HOME="$dir/home" --env PATH="$(fresh_path)")
    fi
    # The app's acpmux home for its session daemon, which derives it from HOME (step_acpmux_home).
    launch_acpmux_home="$(step_acpmux_home "$("$buddy" -c "Print :CFBundleIdentifier" "$app/Contents/Info.plist" 2>/dev/null || true)")"
    if [[ -n "$launch_acpmux_home" ]]; then open_args+=(--env ACPMUX_HOME="$launch_acpmux_home"); fi
    [[ "$placement" == front ]] || open_args+=(-g)
    # A parked copy is one no person looks at, and Chromium draws nothing in a background window: its popovers and
    # menus stayed invisible to window shots (2026-12-09). It draws anyway (CEFSwitches, CMUX_NEXT_CEF_UNTHROTTLE_
    # BACKGROUND), also when the park display falls back to --shown. An explicit --shown is a measurement's and keeps
    # Chromium's background throttles unless CMUX_SIDE_UNTHROTTLE=1; --front is in front already.
    if [[ "$placement" == parked || ( "$placement" == shown && "${CMUX_SIDE_UNTHROTTLE:-}" == 1 ) ]]; then
      open_args+=(--env CMUX_NEXT_CEF_UNTHROTTLE_BACKGROUND=1)
    fi
    if [[ "$placement" == parked ]]; then
      # The app never activates and no window of it becomes key; every window opens on the park display's screen
      # (TestWindowPlacement, WindowPlacement). A build older than those knobs opens behind, as --shown.
      if screen="$(park_start)"; then
        open_args+=(--env CMUX_NEXT_NO_ACTIVATE=1 --env CMUX_NEXT_TEST_WINDOW_SCREEN="$screen")
      else
        placement=shown
        echo "$name: no park display (see above); its windows open behind your app instead (--shown)" >&2
      fi
    fi
    # A driver's downloads folder (DownloadsFolder: Debug and bench builds read it; Release ignores it): a
    # copy under test never writes the account's ~/Downloads, whose first write waits on macOS's access
    # prompt, a prompt nobody answers on a fleet Mac (browser-auth-webkit.sh, as kit_downloads.py).
    [[ -n "${CMUX_NEXT_DOWNLOADS_DIR:-}" ]] && open_args+=(--env CMUX_NEXT_DOWNLOADS_DIR="$CMUX_NEXT_DOWNLOADS_DIR")
    # A driver that reads the copy's web pages through the accessibility tree (CuaDriver holds no grant that makes
    # CEF build one): CMUX_NEXT_ACCESSIBILITY=1 in the driver's environment goes to the copy (AssistiveClientRequests).
    [[ "${CMUX_NEXT_ACCESSIBILITY:-}" == 1 ]] && open_args+=(--env CMUX_NEXT_ACCESSIBILITY=1)
    if ! open "${open_args[@]}" ${launch_env[@]+"${launch_env[@]}"} "$app" ${args[@]+--args "${args[@]}"}; then park_stop; die "open $app failed"; fi
    launched=""
    # The newest process whose executable is exactly the copy's (a plain comparison: the path holds
    # spaces and #). Up to 30 s: a first launch waits on the system's scan of the new bundle. It is
    # only recorded here; stop signals the pid recorded in $dir/pid, never a fresh lookup.
    for _ in $(seq 1 300); do
      launched="$(ps -axo pid=,comm= | awk -v e="$exe" '{ p = $1; sub(/^ *[0-9]+ /, ""); if ($0 == e) last = p } END { if (last) print last }')"
      [[ -n "$launched" ]] && break
      /bin/sleep 0.1
    done
    [[ -n "$launched" ]] || { park_stop; die "$name did not start"; }
    echo "$launched" >"$dir/pid"
    side_log launch "pid=$launched" "placement=$placement"
    side_manifest "$launched"
    if [[ -n "$budget" ]]; then
      "$budget" record --name "$name" --kind side --app "$app" --pid "$launched" \
        --stop-argv "[\"$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)/$(basename "${BASH_SOURCE[0]}")\", \"stop\", \"$name\"]" \
        --stop-env "{\"CMUX_SIDE_ROOT\": \"$root\"}" || true
    fi
    echo "$name: pid $launched ($placement$([[ -f "$dir/park.pid" ]] && echo ", on park display screen $(sed -n 's/.*screen=\([0-9]*\).*/\1/p' "$dir/park.ready")"))"
    # Fail fast when the copy's own CLI cannot reach the copy's app: every later `cmux` step would read as a
    # product failure (or ask the runner's daemon). Up to SIDE_INSTANCE_CLI_WAIT_S (default 90); 0 skips it.
    cli_wait="${SIDE_INSTANCE_CLI_WAIT_S:-90}"
    if [[ "$cli_wait" != 0 && -x "$app/Contents/Resources/bin/cmux" && -n "$(socket_of)" ]]; then
      health="" rc=3
      cli_deadline=$((SECONDS + cli_wait))
      while (( SECONDS < cli_deadline )); do
        # perl's alarm bounds one call (macOS has no timeout(1)): a socket that accepts and never answers.
        # Exit 3 is the CLI's "no app answered" (cmux#66509's app_health); 142 is the alarm. Any other exit is an
        # answer, a build without `app health` included.
        rc=0
        health="$( (eval "$(cli_env)"; exec perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 20 "$app/Contents/Resources/bin/cmux" app health --json) 2>&1)" || rc=$?
        [[ "$rc" != 3 && "$rc" != 142 ]] && break
        kill -0 "$launched" 2>/dev/null || break
        # A quarter second: the copy's first answer ends a launch (and a rollback), so a whole-second poll added
        # up to a second to each.
        /bin/sleep 0.25
      done
      printf '%s\n' "$health" >"$dir/app-health.json"
      if [[ "$rc" == 3 || "$rc" == 142 ]]; then
        die "$name: its own CLI got no answer from its app at $(socket_of) within ${cli_wait} s (exit $rc: ${health: -300}); every \`cmux\` step would fail. Its logs: $dir/app.stderr.log"
      fi
      bad="$(python3 - "$dir/app-health.json" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
except Exception:
    sys.exit()
d = d.get("result", d) if isinstance(d, dict) else {}
checks = d.get("checks") if isinstance(d.get("checks"), list) else []
print("; ".join("%s: %s" % (c.get("name"), c.get("reason")) for c in checks if isinstance(c, dict) and not c.get("ok")))
PY
)"
      if [[ -n "$bad" ]]; then echo "$name: app health: $bad (in $dir/app-health.json)" >&2; fi
    fi
    ;;
  seed-chat)
    # A recorded chat in the copy's acpmux home (slot_chat_seed.py): a slot has no signed-in account, so its chat
    # starts no agent, but it can show a transcript. Before launch: the daemon reads its sessions at start.
    [[ -f "$marker" ]] || die "no side instance $name (side-instance.sh make $name)"
    seed_key="$(sed -n 's/^key=//p' "$marker")"
    [[ -n "$seed_key" ]] || die "$name has no build key in its marker"
    seed_account="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')" || die "no account home"
    python3 -I "$(dirname "${BASH_SOURCE[0]}")/slot_chat_seed.py" "$seed_account/.acpmux/builds/$seed_key" "$@"
    ;;
  stop)
    [[ $# == 0 || "$*" == --force ]] || usage 1
    [[ -f "$marker" ]] || { echo "$name is not running"; exit 0; }
    refuse_open_prompt "${1:-}"
    term_s="${SIDE_INSTANCE_STOP_TERM_SECONDS:-8}"
    [[ "$term_s" =~ ^[1-9][0-9]*$ ]] || term_s=8
    helper_term_s="${SIDE_INSTANCE_STOP_HELPER_TERM_SECONDS:-5}"
    [[ "$helper_term_s" =~ ^[1-9][0-9]*$ ]] || helper_term_s=5
    kill_s="${SIDE_INSTANCE_STOP_KILL_SECONDS:-5}"
    [[ "$kill_s" =~ ^[1-9][0-9]*$ ]] || kill_s=5
    term_ticks=$((term_s * 10))
    helper_ticks=$((helper_term_s * 10))
    kill_ticks=$((kill_s * 10))
    if running; then
      recorded="$(pid_of)"
      side_log stop "pid=$recorded"
      kill -TERM "$recorded" 2>/dev/null || true
      for (( _i = 0; _i < term_ticks; _i++ )); do kill -0 "$recorded" 2>/dev/null || break; /bin/sleep 0.1; done
      if kill -0 "$recorded" 2>/dev/null && running; then
        # A wedged copy (frozen main thread / modal sheet) ignores TERM indefinitely: escalate to KILL
        # after the grace period (running proved the pid is still this copy's own executable, never a
        # reused pid). Before, stop waited 30 s and died without KILL, leaving the wedged copy alive.
        ( trap '' PIPE; echo "side-instance: $name: pid $recorded ignored TERM for ${term_s} s, sending KILL" >&2 ) || true
        kill -KILL "$recorded" 2>/dev/null || true
        for (( _i = 0; _i < kill_ticks; _i++ )); do kill -0 "$recorded" 2>/dev/null || break; /bin/sleep 0.1; done
      fi
      if kill -0 "$recorded" 2>/dev/null && running; then
        die "$name (pid $recorded) is still running after KILL"
      fi
    fi
    rm -f "$dir/pid"
    park_stop
    # The daemon and helpers the copy started run from its bundle and outlive it.
    left="$(copy_pids)"
    if [[ -n "$left" ]]; then
      # shellcheck disable=SC2086 # one pid per word
      kill -TERM $left 2>/dev/null || true
      # Poll kill -0 on the known pids (zero forks per tick), then re-scan copy_pids once they exit.
      # shellcheck disable=SC2086 # one pid per word
      for (( _i = 0; _i < helper_ticks; _i++ )); do pids_alive $left || break; /bin/sleep 0.1; done
      # A helper that ignores TERM gets KILL: copy_pids matches only executables inside this
      # copy's own bundle, so nothing else can be hit. Before, stop died here and hot-verify marked a
      # look whose every step passed as failed (cmux#38805, 2 helpers left after TERM).
      left="$(copy_pids)"
      if [[ -n "$left" ]]; then
        ( trap '' PIPE; echo "side-instance: $name: $(echo $left | wc -w | tr -d ' ') process(es) ignored TERM for ${helper_term_s} s, sending KILL: $(echo $left)" >&2 ) || true
        # shellcheck disable=SC2086 # one pid per word
        kill -KILL $left 2>/dev/null || true
        # shellcheck disable=SC2086 # one pid per word
        for (( _i = 0; _i < kill_ticks; _i++ )); do pids_alive $left || break; /bin/sleep 0.1; done
      fi
      if [[ -n "$(copy_pids)" ]]; then die "processes of $name still run after KILL: $(copy_pids | tr '\n' ' ')"; fi
    fi
    if command -v mac-budget >/dev/null 2>&1; then mac-budget release --name "$name" || true; fi
    echo "$name stopped"
    ;;
  env)
    copy="$(app_of)"
    # CMUX_WEB_OVERLAY_APP: web-overlay.sh checks the overlay's web ABI against this copy, not the
    # installed NIGHTLY. Without it, hot-verify's look of cmux#62321 (2026-11-27) was refused: the
    # worker's stale installed NIGHTLY had ABI 7, while the copy, from NIGHTLY 4605751670101, had the
    # head's ABI 9.
    printf 'export CMUX_NEXT_CONFIG_FILE=%q CMUX_CUSTOMIZE_DIR=%q CMUX_WEB_OVERLAY_DIR=%q CMUX_WEB_SLOT_STATE_DIR=%q CMUX_WEB_OVERLAY_APP=%q\n' \
      "$(app_path "$dir")/config/cmux-next.json" "$dir/config/customize" "$dir/web-overlay" "$dir/web-slot" "$copy"
    cli_env
    ;;
  cli-env)
    cli_env
    ;;
  cli)
    [[ "${1:-}" == -- ]] && shift
    copy="$(app_of)"
    # Someone drives the copy: loop's idle bound reads this mark (IDLE_RELEASE_S); loop's own ping sets
    # CMUX_SIDE_NO_TOUCH, so a status sweep is not use.
    [[ -n "${CMUX_SIDE_NO_TOUCH:-}" ]] || touch "$dir/cli-used" 2>/dev/null || true
    eval "$(cli_env)"
    exec "$copy/Contents/Resources/bin/cmux" "$@"
    ;;
  windows|shot)
    app_of >/dev/null
    sock="$(socket_of)"
    [[ -n "$sock" ]] || die "$name was made before side instances named their socket: side-instance.sh make $name again"
    # side_window.py's own verbs are list and shot: `windows` is `list`; `shot` was passed on without its verb and
    # argparse took --out for it (2026-12-16, a leased slot: "invalid choice").
    if [[ "$cmd" == windows ]]; then set -- list "$@"; else set -- shot "$@"; fi
    touch "$dir/cli-used" 2>/dev/null || true
    exec python3 -I "$(dirname "${BASH_SOURCE[0]}")/side_window.py" "$sock" "$@"
    ;;
  open-settings|open-palette)
    copy="$(app_of)"
    sock="$(socket_of)"
    out="" setting=""
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --out) out="${2:?--out needs a file}"; shift 2 ;;
        --setting) [[ "$cmd" == open-settings ]] || usage 1; setting="${2:?--setting needs a key}"; shift 2 ;;
        *) usage 1 ;;
      esac
    done
    touch "$dir/cli-used" 2>/dev/null || true
    sw="$(dirname "${BASH_SOURCE[0]}")/side_window.py"
    before=" $(python3 -I "$sw" "$sock" list | awk '{print $1}' | tr '\n' ' ') "
    action=openSettings; kind=settings
    [[ "$cmd" == open-palette ]] && { action=commandPalette; kind=palette; }
    (eval "$(cli_env)"; "$copy/Contents/Resources/bin/cmux" action run "$action" ${setting:+--setting "$setting"}) || die "the $action action failed in $name"
    if [[ -n "$out" ]]; then
      # The action answers while the window still opens: wait up to 15 s for a visible window that was not there
      # before (Settings is an untitled web window, so no kind or title names it), and shoot that one by id.
      new=""
      for _ in $(seq 1 30); do
        while read -r wid wkind wvis _; do
          [[ "$wvis" == visible && "$before" != *" $wid "* && "$wid" -gt 0 ]] 2>/dev/null && new="$wid"
        done < <(python3 -I "$sw" "$sock" list)
        [[ -n "$new" ]] && break
        /bin/sleep 0.5
      done
      if [[ -z "$new" && "$cmd" == open-settings ]]; then
        # Settings opens as a tab of the main window by default ("Open Settings in: Tab"), so no window appears: the
        # old fallback shot whatever other window it found (a hidden or half-drawn one) and the PNG came out blank
        # (2026-12-16, a leased slot). Settings is then the main window's.
        sleep 1
        new="$(python3 -I "$sw" "$sock" list | awk '$2 == "main" && $3 == "visible" && $1 > 0 {id=$1} END {print id}')"
      fi
      if [[ -z "$new" ]]; then
        # Already open (a second run): the action raised it again, so shoot the newest visible window that is not main.
        new="$(python3 -I "$sw" "$sock" list | awk -v pal="$([[ "$cmd" == open-palette ]] && echo 1 || echo 0)" '$3 == "visible" && $2 != "main" && $1 > 0 && ($2 == "panel") == (pal == 1) {id=$1} END {print id}')"
      fi
      [[ -n "$new" ]] || die "no window of $action in $name (see: side-instance.sh windows $name)"
      /bin/sleep 1
      python3 -I "$sw" "$sock" shot --out "$out" --id "$new"
    fi
    ;;
  agents-ready)
    timeout=120
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --timeout) [[ "${2:-}" =~ ^[0-9]+$ ]] || die "--timeout needs seconds"; timeout="$2"; shift 2 ;;
        *) usage 1 ;;
      esac
    done
    copy="$(app_of)"
    cli="$copy/Contents/Resources/bin/cmux"
    [[ -x "$cli" ]] || die "$name: no bundled CLI at $cli"
    exports="$("$0" cli-env "$name")" || exit 1
    eval "$exports"
    deadline=$(( SECONDS + timeout ))
    why="" code=1
    while :; do
      # app + models: the app names its acpmux and that daemon answers. The other checks (relay, terminal)
      # are not this question.
      health="$("$cli" app health --json 2>&1)" || true
      why="$(printf '%s' "$health" | python3 -c '
import json, sys
text = sys.stdin.read()
try:
    body = json.loads(text)
except ValueError:
    print("app health: " + (text.strip()[-300:] or "no answer")); sys.exit()
for key in ("result", "data"):
    if isinstance(body, dict) and "checks" not in body and isinstance(body.get(key), dict):
        body = body[key]
checks = {c.get("name"): c for c in (body.get("checks") or []) if isinstance(c, dict)} if isinstance(body, dict) else {}
bad = []
for n in ("app", "models"):
    c = checks.get(n)
    if c is None:
        bad.append(n + ": not reported")
    elif not c.get("ok"):
        bad.append("{}: {} {}".format(n, c.get("reason"), str(c.get("detail") or "")[:200]).strip())
print("; ".join(bad))
')"
      code=1
      if [[ -z "$why" ]]; then
        code=2
        status="$("$cli" acp --json daemon status 2>&1)" && { echo "$name: agents ready (the app's acpmux lists models; the CLI's daemon answers)"; exit 0; }
        why="acp daemon status (the daemon this CLI dials): $(printf %s "$status" | tail -c 300)"
      fi
      (( SECONDS < deadline )) || break
      /bin/sleep 3
    done
    echo "side-instance: $name: agents not ready after ${timeout} s: $why (CMUX_SOCKET_PATH=$CMUX_SOCKET_PATH CMUX_BUNDLE_ID=$CMUX_BUNDLE_ID; side-instance.sh logs $name names its logs)" >&2
    exit "$code"
    ;;
  socket)
    app_of >/dev/null
    sock="$(socket_of)"
    [[ -n "$sock" ]] || die "$name was made before side instances named their socket: side-instance.sh make $name again"
    echo "$sock"
    ;;
  path)
    app_of
    ;;
  logs)
    app_of >/dev/null
    printf '%s\n%s\n' "$dir/app.stdout.log" "$dir/app.stderr.log"
    # The copy's agent daemon log too. The app keeps its acpmux home under the account's home (Swift reads the
    # account's home, never HOME), so a caller's own "$HOME"/.acpmux glob finds nothing under a --fresh HOME
    # (cloud-move-matrix runs 48264688618 and 48289103416 kept no daemon log). The account's first, then HOME's.
    key="$(sed -n 's/^key=//p' "$marker")"
    if [[ -n "$key" ]]; then
      account="$(python3 -c 'import os, pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || true)"
      homes=("${account:-$HOME}")
      if [[ -n "$account" && "$account" != "$HOME" ]]; then homes+=("$HOME"); fi
      for h in "${homes[@]}"; do
        for b in ${key:+"$key"} ${bundle:+"$bundle"}; do
          for f in "$h/.acpmux/builds/$b/daemon.log.1" "$h/.acpmux/builds/$b/daemon.log"; do
            if [[ -f "$f" ]]; then echo "$f"; fi
          done
        done
      done
    fi
    ;;
  history)
    json=""
    while [[ $# -gt 0 ]]; do
      case "$1" in --json) json=1; shift ;; *) usage 1 ;; esac
    done
    app_of >/dev/null
    state=stopped; running && state=running
    rows="$(
      printf '0\t%s\t%s\t%s\t%s\t%s\n' "$(build_commit "$(app_of)")" "$(build_time "$(app_of)")" "in place ($state)" \
        "$(sed -n 's/^bundle=//p' "$marker")" "$(app_of)"
      i=0
      while IFS= read -r e; do
        i=$((i + 1))
        printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$i" "$(build_commit "$e/app")" "$(build_time "$e/app")" \
          "replaced $(sed -n 's/^replaced=//p' "$e/side-instance")" "$(sed -n 's/^bundle=//p' "$e/side-instance")" "$e/app"
      done < <(history_list)
    )"
    if [[ -n "$json" ]]; then
      printf '%s\n' "$rows" | python3 -c '
import json, sys
keys = ("n", "commit", "built", "state", "bundle", "app")
rows = [dict(zip(keys, l.rstrip("\n").split("\t"))) for l in sys.stdin if l.strip()]
for r in rows: r["n"] = int(r["n"])
print(json.dumps({"name": sys.argv[1], "builds": rows}, indent=2))' "$name"
    else
      printf '%s\n' "$rows" | awk -F'\t' '{ c = $2 == "" ? "(no commit)" : substr($2, 1, 12); printf "%-3s %-12s  built %-20s  %s\n", $1, c, $3, $4 }'
      if [[ -z "$(history_list)" ]]; then echo "(no earlier build yet: the next remake keeps this one)"; fi
    fi
    ;;
  rollback)
    pick="${1:-1}"
    [[ -f "$marker" ]] || die "no side instance $name (side-instance.sh make $name)"
    entries=()
    while IFS= read -r e; do entries+=("$e"); done < <(history_list)
    (( ${#entries[@]} )) || die "$name has no earlier build to roll back to: a remake keeps the build it replaces (side-instance.sh history $name)"
    entry=""
    if [[ "$pick" =~ ^[0-9]{1,3}$ ]]; then
      (( pick >= 1 && pick <= ${#entries[@]} )) || die "$name keeps ${#entries[@]} earlier build(s): rollback takes 1 to ${#entries[@]} (side-instance.sh history $name)"
      entry="${entries[pick - 1]}"
    elif [[ "$pick" =~ ^[0-9a-fA-F]{4,40}$ ]]; then
      want="$(printf %s "$pick" | tr A-F a-f)"
      for e in "${entries[@]}"; do
        c="$(build_commit "$e/app" | tr A-F a-f)"
        if [[ -n "$c" && "$c" == "$want"* ]]; then entry="$e"; break; fi
      done
      [[ -n "$entry" ]] || die "no build of commit $pick in $name's history (side-instance.sh history $name)"
    else
      die "rollback takes N (1 is the build before) or a commit's hex prefix, not $pick"
    fi
    [[ -d "$entry/app" && -f "$entry/side-instance" ]] || die "$entry is not a whole history entry"
    t0="$(now_s)"
    was="" placement="$(cat "$dir/placement" 2>/dev/null || echo parked)"
    if running || [[ -n "$(copy_pids)" ]]; then was=1; "$0" stop "$name" --force >/dev/null; fi # loops call it, with nobody to answer a question
    t_stop="$(now_s)"
    cur="$(sed -n 's/^app=//p' "$marker")" prev_bundle="$(sed -n 's/^bundle=//p' "$marker")"
    target="$(sed -n 's/^app=//p' "$entry/side-instance")"
    [[ -n "$target" ]] || target="$cur"
    # The build in place becomes the newest entry, so `rollback NAME` again returns to it. A half-made copy (a make
    # that died) is not a build to return to.
    if [[ -n "$cur" && -d "$cur" ]]; then
      if half_made; then rm -rf "$cur"; else history_put "$cur" "$(cat "$marker")"; fi
    fi
    [[ ! -e "$target" ]] || die "$target is in the way of the rollback"
    mv "$entry/app" "$target"
    grep -v '^replaced=' "$entry/side-instance" >"$marker.tmp" && mv "$marker.tmp" "$marker"
    rm -f "$entry/side-instance"; rmdir "$entry"
    # Live-code patches belong to the build they were compiled against (remake_side does the same).
    if [[ -d "$dir/live-code" ]]; then
      mkdir -p "$dir/live-code/old"
      for f in "$dir/live-code"/patch-*; do if [[ -e "$f" ]]; then mv "$f" "$dir/live-code/old/"; fi; done
    fi
    # Launch Services learns the swapped bundle in the background; `open` of a path needs no registration first.
    (/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$target" >/dev/null 2>&1 &) || true
    t_swap="$(now_s)"
    commit="$(build_commit "$target")"
    if [[ -n "$was" ]]; then "$0" launch "$name" "--$placement"; fi
    t_end="$(now_s)"
    history_prune
    spare_soon
    echo "$name: rolled back to ${commit:-a build with no commit} (built $(build_time "$target")) in $(python3 -c "import sys; a=[float(x) for x in sys.argv[1:]]; print('%.2f s: stop %.2f, swap %.2f, launch %.2f' % (a[3]-a[0], a[1]-a[0], a[2]-a[1], a[3]-a[2]))" "$t0" "$t_stop" "$t_swap" "$t_end")"
    if [[ "$(sed -n 's/^bundle=//p' "$marker")" != "$prev_bundle" ]]; then
      echo "$name: that build is another identity ($(sed -n 's/^bundle=//p' "$marker")), whose data the remake away from it cleared: it starts signed out with fresh settings" >&2
    fi
    echo "$name: side-instance.sh rollback $name goes back to the build it replaced"
    ;;
  clone)
    new=""
    if [[ -n "${1:-}" && "$1" != --* ]]; then new="$1"; shift; fi
    if [[ -n "$new" ]]; then
      [[ "$new" =~ ^[a-z0-9][a-z0-9-]{0,39}$ ]] || die "clone NAME NEW: NEW is lower case letters, digits and dashes"
      [[ "$new" != "$name" ]] || die "clone NAME NEW: NEW is another name"
    fi
    label_set="" launch_new="" launch_args=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --label) [[ $# -ge 2 ]] || usage 1; label_set="$2"; shift 2 ;;
        --launch) launch_new=1; shift ;;
        --parked|--shown|--front) launch_args+=("$1"); shift ;;
        *) usage 1 ;;
      esac
    done
    src="$(app_of)"
    if grep -qx 'fresh=1' "$marker"; then die "$name is a --fresh copy (its own HOME); clone copies a copy that runs with the account's HOME"; fi
    t0="$(now_s)"
    spare_wait
    spare="$(spare_dir)" use_spare=""
    if [[ -n "$spare" ]] && ! grep -qx 'state=making' "$spare/.side-instance" \
      && grep -qx "spare_of=$(app_inode "$src")" "$spare/.side-instance" && [[ -z "$new" || "$new" == "$(basename "$spare")" ]]; then
      use_spare=1 new="$(basename "$spare")"
    fi
    if [[ -z "$new" ]]; then
      n=1; while [[ -e "$root/$name-f$n" ]]; do n=$((n + 1)); done; new="$name-f$n"
    fi
    [[ -n "$use_spare" || ! -e "$root/$new/.side-instance" ]] || die "$new exists (side-instance.sh remove $new first, or clone to another name)"
    if running; then echo "$name runs: its data is cloned as it is on disk now (crash-consistent, like a power cut)"; fi
    if [[ -n "$use_spare" ]]; then
      # The spare is copied and sealed already: it becomes NEW (no longer a spare), with NAME's data and settings.
      nm="$root/$new/.side-instance"
      grep -v -E '^spare_(for|of)=' "$nm" >"$nm.tmp" && mv "$nm.tmp" "$nm"
      for part in config/cmux-next.json config/debug-tunables.json config/customize customize web-overlay; do
        if [[ -e "$dir/$part" ]]; then
          rm -rf "${root:?}/$new/$part"; mkdir -p "$(dirname "$root/$new/$part")"
          cp -cR "$dir/$part" "$root/$new/$part" 2>/dev/null || cp -R "$dir/$part" "$root/$new/$part"
        fi
      done
      name="$new" clone_state "$(sed -n 's/^bundle=//p' "$marker")" "$(sed -n 's/^key=//p' "$marker")" \
        "$(sed -n 's/^bundle=//p' "$nm")" "$(sed -n 's/^key=//p' "$nm")"
      echo "$new: $(sed -n 's/^app=//p' "$nm") (from the warm spare)"
    else
      live=()
      if grep -qx 'live=1' "$marker"; then live=(--live-code); fi
      SIDE_INSTANCE_CLONE_DIR="$dir" "$0" make "$new" --from "$src" --label "${label_set:-cmux $new}" --with-data ${live[@]+"${live[@]}"}
    fi
    spare_soon
    t_made="$(now_s)"
    if [[ -n "$launch_new" ]]; then "$0" launch "$new" ${launch_args[@]+"${launch_args[@]}"}; fi
    echo "clone=$new"
    echo "$new: cloned from $name in $(python3 -c "import sys; a, m, e = map(float, sys.argv[1:]); print('%.2f s (copy, identity, seal and data %.2f s; launch %.2f s)' % (e - a, m - a, e - m))" "$t0" "$t_made" "$(now_s)")"
    ;;
  spare)
    app_of >/dev/null
    grep -qx 'fresh=1' "$marker" && die "$name is a --fresh copy: it has no spare"
    spare_wait
    src="$(app_of)" old="$(spare_dir)"
    if [[ -n "$old" ]]; then
      if grep -qx "spare_of=$(app_inode "$src")" "$old/.side-instance" && ! grep -qx 'state=making' "$old/.side-instance"; then
        echo "$name: its spare $(basename "$old") is current"; exit 0
      fi
      "$0" remove "$(basename "$old")" --force >/dev/null || true
    fi
    n=1; while [[ -e "$root/$name-f$n" ]]; do n=$((n + 1)); done
    live=(); if grep -qx 'live=1' "$marker"; then live=(--live-code); fi
    made=0
    SIDE_INSTANCE_SPARE_FOR="$name" "$0" make "$name-f$n" --from "$src" --label "cmux $name-f$n" ${live[@]+"${live[@]}"} || made=$?
    # The spare is done: a `clone` waiting for it goes on (spare_wait) while the leftovers of killed ones go.
    if [[ "$(cat "$dir/spare.pid" 2>/dev/null || true)" == "$$" ]]; then rm -f "$dir/spare.pid"; fi
    spare_sweep
    exit "$made"
    ;;
  leftovers)
    app_of >/dev/null
    spare_leftovers
    ;;
  list)
    [[ -d "$root" ]] || exit 0
    for m in "$root"/*/.side-instance; do
      [[ -f "$m" ]] || continue
      name="$(basename "$(dirname "$m")")" dir="$root/$name" marker="$m"
      if half_made; then echo "$name  (half made: side-instance.sh make $name again)"; continue; fi
      state=stopped; running && state="running, pid $(pid_of)"
      sp="$(sed -n 's/^spare_for=//p' "$m")"
      [[ -z "$sp" ]] || state="warm spare of $sp"
      echo "$name  $(app_of)  ($state)"
    done
    ;;
  remove)
    keep="" force=()
    while [[ $# -gt 0 ]]; do
      case "$1" in
        --keep-sign-in) keep=1; shift ;;
        --force) force=(--force); shift ;;
        *) usage 1 ;;
      esac
    done
    app_of >/dev/null
    "$0" stop "$name" ${force[@]+"${force[@]}"}
    sp="$(spare_dir)"
    spare_left=""
    if [[ -n "$sp" ]]; then
      # What the spare leaves counts too: the indented lines it prints, or its last line when it was not removed.
      spare_out="$("$0" remove "$(basename "$sp")" --force 2>&1)" && spare_rc=0 || spare_rc=$?
      spare_left="$(printf '%s\n' "$spare_out" | sed -n 's/^  \([a-z]* .*\)/\1/p')"
      if [[ -z "$spare_left" && "$spare_rc" != 0 ]]; then
        spare_left="spare $(basename "$sp") was not removed: $(printf '%s\n' "$spare_out" | tail -n 1)"
      fi
    fi
    spare_sweep
    if [[ -n "$keep" ]]; then keep_sign_in "$(sed -n 's/^bundle=//p' "$marker")"; else rm -rf "$kept"; fi
    clear_state "$(sed -n 's/^bundle=//p' "$marker")" "$(sed -n 's/^key=//p' "$marker")" "$(sed -n 's/^helper=//p' "$marker")"
    # The identities only its history holds (a build of another identity rolled away from) go too.
    while IFS= read -r e; do
      b="$(sed -n 's/^bundle=//p' "$e/side-instance" 2>/dev/null)"
      if [[ -n "$b" && "$b" != "$(sed -n 's/^bundle=//p' "$marker")" ]]; then
        clear_state "$b" "$(sed -n 's/^key=//p' "$e/side-instance")" "$(sed -n 's/^helper=//p' "$e/side-instance")"
      fi
    done < <(history_list)
    rm -rf "$dir"
    left="$(printf '%s\n%s\n' "$spare_left" "$(cleared_left)" | sed '/^$/d')"
    if [[ -z "$left" ]]; then echo "$name removed, nothing left"; exit 0; fi
    echo "$name removed, $(printf '%s\n' "$left" | wc -l | tr -d ' ') left:"
    printf '%s\n' "$left" | sed 's/^/  /'
    # A file left is said; a process left, or a count that failed, is an error.
    if printf '%s\n' "$left" | grep -qv '^file '; then exit 1; fi
    ;;
  *) usage 1 ;;
esac
