# Sourced by stage-table.sh and screen-stream-eval.sh: where a stage-table host half gets its hub sign-in.
# Without one, the sharing app never signs in and cmux Present and Total stay null even on a clean run
# (pair ss-stage-45a777e72f39-83147.3, 2026-11-29: "no hub sign-in file ... and no step session").
# The hub sign-in file of this Mac, or nothing.
auth_file() {
  local f="${CMUX_STAGE_TABLE_AUTH_FILE:-}" home
  if [[ -n "$f" ]]; then [[ -f "$f" ]] && printf '%s\n' "$f"; return; fi
  home=$(dscl . -read "/Users/$(id -un)" NFSHomeDirectory 2>/dev/null | sed -n 's/^NFSHomeDirectory: //p')
  for f in "$home/rd-hub-rig/private/creds.env" "$home/.secrets/cmuxterm-dev.env"; do
    [[ -f "$f" ]] && { printf '%s\n' "$f"; return 0; }
  done
  return 1
}
no_signin="no hub sign-in file (CMUX_STAGE_TABLE_AUTH_FILE, ~/rd-hub-rig/private/creds.env, ~/.secrets/cmuxterm-dev.env) and no step session (cmux-ci run --sign-in agent)"
# True when this Mac's host half can sign its sharing app in to the hub.
host_has_signin() { [[ -n "$(auth_file)" || -n "${CMUX_CI_SIGNIN_FILE:-}" ]]; }
