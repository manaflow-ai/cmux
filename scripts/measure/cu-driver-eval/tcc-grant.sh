#!/usr/bin/env bash
# Denies microphone and camera for the Nightly and Safari/WebKit (no prompt may appear), and grants Accessibility, event posting, screen capture and Apple events to Safari to each executable named, in a throwaway
# macOS VM with SIP off (scripts/measure/cu-driver-bench.sh suite=input-ab). Only there: it writes
# the TCC database directly, which SIP forbids on a real Mac, and a fleet worker is never touched.
#   tcc-grant.sh PATH...
#   tcc-grant.sh --diagnose     the rows for these clients, the table's schema and tccd's recent
#                               decisions, for a run whose grants did not take
# Each PATH is granted by path, with its designated requirement when it has a signature, in the
# system database, where macOS keeps these three services. Then tccd restarts so the rows are read.
# Needs passwordless sudo. Prints one line per grant; exits 3 when SIP is on, 1 when a write fails.
set -uo pipefail
csrutil status 2>/dev/null | grep -q disabled || { echo "tcc-grant.sh: SIP is on; refusing" >&2; exit 3; }
system_db="/Library/Application Support/com.apple.TCC/TCC.db"
if [[ "${1:-}" == --diagnose ]]; then
  echo "== access rows"
  sudo -n sqlite3 "$system_db" "SELECT service, client, client_type, auth_value, auth_reason, auth_version, length(csreq), flags
    FROM access WHERE client LIKE '%cu-eval%' OR client LIKE '%bash%' OR client LIKE '%python%' OR client LIKE '%Python%'
    OR client LIKE '%driver%' OR client LIKE '%cmux-cua%' OR client LIKE 'com.cmuxterm.%';"
  echo "== schema"
  sudo -n sqlite3 "$system_db" ".schema access"
  echo "== tccd, last 10 minutes"
  sudo -n log show --last 10m --style compact --predicate 'process == "tccd"' 2>/dev/null |
    grep -i -E "attribution|responsible|requirement|csreq|AUTHREQ|cu-eval|/bin/bash|python|denied|kTCCService(Accessibility|PostEvent|ScreenCapture)" | tail -200
  exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
status=0
for path in "$@"; do
  path=$(cd "$(dirname "$path")" && pwd -P)/$(basename "$path")
  [[ -x "$path" ]] || { echo "tcc-grant.sh: $path is not an executable" >&2; status=1; continue; }
  csreq=NULL
  # codesign writes the requirement among its other -d lines, on stderr on some releases: read both.
  # An ad-hoc signature's requirement is its cdhash, printed as a comment: "# designated => cdhash H"..."".
  if requirement=$(codesign -d -r- "$path" 2>&1 | sed -n 's/^\(# \)\{0,1\}designated => //p' | head -1) && [[ -n "$requirement" ]] &&
    csreq -r- -b "$work/req" < <(printf '%s\n' "$requirement") 2>/dev/null; then
    csreq="X'$(xxd -p "$work/req" | tr -d '\n')'"
  fi
  # client_type 1 is a path. An app bundle's executable is also looked up by the bundle's id
  # (client_type 0), so it gets a row under that id too.
  clients=("1:$path")
  if [[ "$path" == *.app/Contents/MacOS/* && -f "${path%/MacOS/*}/Info.plist" ]]; then
    bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "${path%/MacOS/*}/Info.plist" 2>/dev/null)
    [[ "$bundle_id" =~ ^[A-Za-z0-9.-]+$ ]] && clients+=("0:$bundle_id")
  fi
  for entry in "${clients[@]}"; do
    client_type=${entry%%:*} client=${entry#*:}
    quoted=${client//\'/\'\'}
    for service in kTCCServiceAccessibility kTCCServicePostEvent kTCCServiceScreenCapture; do
      # auth_value 2 is allowed; auth_reason 4 is "set by the system".
      row="INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version,
        csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, flags, last_modified,
        boot_uuid, last_reminded) VALUES ('$service', '$quoted', $client_type, 2, 4, 1, $csreq, NULL, 0, 'UNUSED', 0,
        CAST(strftime('%s','now') AS INTEGER), 'UNUSED', CAST(strftime('%s','now') AS INTEGER));"
      sudo -n sqlite3 -cmd ".timeout 15000" "$system_db" "$row" || { echo "tcc-grant.sh: $service for $client: system write failed" >&2; status=1; }
    done
  done
  echo "tcc-grant.sh: granted ${clients[*]} (csreq ${csreq:0:4})"
done
# Microphone and camera are denied outright for the Nightly, its screen-sharing helper and Safari's
# WebKit processes. The Computer Use worker asks for the microphone right after SCShareableContent;
# left undetermined (authValue 1) tccd shows a prompt that stops the run (cueval run 20, 2026-12-16).
# A Deny row (auth_value 0) answers it silently. PPPC profiles are not honored in this VM (no
# user-approved MDM), and this VM has SIP off, so the rows are written into the databases directly:
# the user's, where macOS keeps these two services, and the system's, for requests made by daemons.
# Every write waits up to 15 s for the database's lock: tccd holds it while it answers, and a write that
# met it at once failed with "database is locked (5)" and lost a whole run (CI step 2f21857b, 2026-12-16).
user_db="$HOME/Library/Application Support/com.apple.TCC/TCC.db"
mkdir -p "$(dirname "$user_db")"
# Each executable named may send Apple events to Safari: the harness opens a web fixture in a running
# Safari as a new window with `osascript ... make new document` (platform_env.app_command), and left
# undetermined that asks the person, unanswered in this VM, so every osascript timed out after 30 s and
# every multi-agent scenario failed. Automation lives in the user's database.
for path in "$@"; do
  path=$(cd "$(dirname "$path")" && pwd -P)/$(basename "$path")
  quoted=${path//\'/\'\'}
  row="INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version,
    csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, flags, last_modified,
    boot_uuid, last_reminded) VALUES ('kTCCServiceAppleEvents', '$quoted', 1, 2, 4, 1, NULL, NULL, 0, 'com.apple.Safari', 0,
    CAST(strftime('%s','now') AS INTEGER), 'UNUSED', CAST(strftime('%s','now') AS INTEGER));"
  sqlite3 -cmd ".timeout 15000" "$user_db" "$row" 2>/dev/null || sudo -n sqlite3 -cmd ".timeout 15000" "$user_db" "$row" ||
    { echo "tcc-grant.sh: kTCCServiceAppleEvents to Safari for $path failed" >&2; status=1; }
done
for db in "$user_db" "$system_db"; do
  for client in com.cmuxterm.app.nightly com.cmuxterm.app.nightly.screen-sharing com.apple.Safari \
    com.apple.WebKit.GPU com.apple.WebKit.WebContent com.apple.WebKit.Networking; do
    for service in kTCCServiceMicrophone kTCCServiceCamera; do
      row="INSERT OR REPLACE INTO access (service, client, client_type, auth_value, auth_reason, auth_version,
        csreq, policy_id, indirect_object_identifier_type, indirect_object_identifier, flags, last_modified,
        boot_uuid, last_reminded) VALUES ('$service', '$client', 0, 0, 4, 1, NULL, NULL, 0, 'UNUSED', 0,
        CAST(strftime('%s','now') AS INTEGER), 'UNUSED', CAST(strftime('%s','now') AS INTEGER));"
      if [[ "$db" == "$system_db" ]]; then sudo -n sqlite3 -cmd ".timeout 15000" "$db" "$row"; else sqlite3 -cmd ".timeout 15000" "$db" "$row" 2>/dev/null || sudo -n sqlite3 -cmd ".timeout 15000" "$db" "$row"; fi ||
        { echo "tcc-grant.sh: deny $service for $client in $db failed" >&2; status=1; }
    done
  done
done
echo "tcc-grant.sh: denied microphone and camera for the Nightly, its helper and Safari/WebKit"
# The system tccd must restart to read the new rows: one that kept running answered a run's checks
# from its old state ("Query for current DB state returns error: 1") and denied every grant. So
# restart it until its pid changes, and say so. It starts on demand, so gone counts as restarted. A
# restart that can't be confirmed is only a warning: guest-start.sh runs this under set -e, and the
# eval checks the grants itself.
tccd_pid() { sudo -n launchctl print "$1" 2>/dev/null | awk '$1 == "pid" {print $3; exit}'; }
# The system daemon's label is com.apple.tccd.system (com.apple.tccd is the per-user agent, and
# system/com.apple.tccd does not exist, so restarting it silently did nothing); use whichever is loaded.
tccd=system/com.apple.tccd.system
for label in system/com.apple.tccd.system system/com.apple.tccd; do
  sudo -n launchctl print "$label" >/dev/null 2>&1 && { tccd=$label; break; }
done
before=$(tccd_pid "$tccd")
after=$before
for attempt in 1 2 3; do
  if (( attempt < 3 )); then
    sudo -n launchctl kickstart -k "$tccd" >/dev/null 2>&1 || true
  else
    sudo -n launchctl kill SIGKILL "$tccd" >/dev/null 2>&1 || true
  fi
  for _ in $(seq 1 20); do
    sleep 0.5
    after=$(tccd_pid "$tccd")
    [[ "$after" != "$before" ]] && break 2
  done
done
echo "tcc-grant.sh: $tccd pid ${before:-none} -> ${after:-none}"
[[ "$after" != "$before" ]] || echo "tcc-grant.sh: warning: the system tccd did not restart" >&2
# The user's tccd may hold an earlier answer; from inside the login session this restarts it too.
launchctl kickstart -k "gui/$(id -u)/com.apple.tccd" >/dev/null 2>&1 || true
sleep 2 # tccd answers once it has reread the databases
exit $status
