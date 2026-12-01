#!/usr/bin/env bash
# ExecStart of cmux-hop-relay@SLOT.service (RFD 0142 M3): run slot SLOT's binary, taking over the
# running PoP when upgrade.sh left a marker for this slot. The marker is consumed first, so a crash
# restart binds fresh instead of retrying a take-over from a PoP that is gone.
set -euo pipefail
slot="${1:?usage: pop-start a|b}"
[[ "$slot" == a || "$slot" == b ]] || { echo "pop-start: slot must be a or b, not $slot" >&2; exit 2; }
run="${HOP_RELAY_RUN_DIR:-/run/cmux-hop-relay}"
bin="${HOP_RELAY_PREFIX:-/opt/cmux-hop-relay}/slot-$slot/cmux-hop-relay"
args=(serve --bind "0.0.0.0:${HOP_RELAY_PORT:?}" --secret-file "${HOP_RELAY_SECRET_FILE:-/etc/cmux-hop-relay/secret}"
  --public-ip "${HOP_RELAY_PUBLIC_IP:?}" --relay-bind-ip 0.0.0.0 --health "${HOP_RELAY_HEALTH:?}"
  --stats-every-ms 60000 --handoff-socket "$run/handoff.sock")
if [[ -e "$run/take-over-$slot" ]]; then
  rm -f "$run/take-over-$slot"
  args+=(--take-over "$run/handoff.sock")
fi
[[ -n "${POP_START_DRY_RUN:-}" ]] && { printf '%q ' "$bin" "${args[@]}"; echo; exit 0; }
exec "$bin" "${args[@]}"
