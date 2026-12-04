#!/usr/bin/env bash
# Zero-downtime upgrade of a hop/1 relay PoP (RFD 0142 M3): the idle slot (a or b) starts the new build,
# which takes the running slot's UDP sockets and every session's leg state over the handoff socket
# (SCM_RIGHTS); the old slot exits. Its binary stays on disk, so rollback.sh hands back the same way.
#
#   HOP_RELAY_BIN=./cmux-hop-relay ./upgrade.sh             # upgrade the running slot
#   HOP_RELAY_BIN=./cmux-hop-relay ./upgrade.sh --from-legacy  # once: move install.sh's unit to slots
#   ./upgrade.sh --rollback                                  # hand back to the other slot's binary
#
# --from-legacy is a plain restart (the legacy unit has no handoff socket); every later upgrade is not.
# Run as root on the box, after install.sh (it reuses /etc/cmux-hop-relay/env and secret).
set -euo pipefail
mode=upgrade
case "${1:-}" in
  --from-legacy) mode=legacy ;;
  --rollback) mode=rollback ;;
  "") ;;
  *) echo "upgrade.sh: unknown argument $1" >&2; exit 2 ;;
esac
PREFIX=/opt/cmux-hop-relay
RUN=/run/cmux-hop-relay
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[[ $EUID -eq 0 ]] || { echo "upgrade.sh: run as root" >&2; exit 1; }
[[ -r /etc/cmux-hop-relay/env ]] || { echo "upgrade.sh: no /etc/cmux-hop-relay/env; run install.sh first" >&2; exit 1; }
# shellcheck source=/dev/null
. /etc/cmux-hop-relay/env
if [[ $mode != rollback ]]; then
  : "${HOP_RELAY_BIN:?set HOP_RELAY_BIN (the new cmux-hop-relay build for this box)}"
  [[ -x "$HOP_RELAY_BIN" ]] || { echo "upgrade.sh: $HOP_RELAY_BIN is not an executable" >&2; exit 1; }
fi

active() { systemctl is-active --quiet "cmux-hop-relay@$1"; }
put_bin() { # slot
  mkdir -p "$PREFIX/slot-$1"
  install -m 755 "$HOP_RELAY_BIN" "$PREFIX/slot-$1/cmux-hop-relay.new"
  mv -f "$PREFIX/slot-$1/cmux-hop-relay.new" "$PREFIX/slot-$1/cmux-hop-relay"
}
stun_ok() { "$1" stun-check "127.0.0.1:$HOP_RELAY_PORT" --tries 3 --timeout-ms 500 >/dev/null; }

mkdir -p "$PREFIX/bin"
install -m 755 "$here/pop-start.sh" "$PREFIX/bin/pop-start"
install -m 644 "$here/cmux-hop-relay@.service" /etc/systemd/system/cmux-hop-relay@.service
systemctl daemon-reload

if active a && active b; then
  echo "upgrade.sh: both slots are active (a handoff in progress?); nothing changed" >&2; exit 1
elif active a; then old=a; new=b
elif active b; then old=b; new=a
elif [[ $mode == legacy ]]; then
  put_bin a
  systemctl disable --now cmux-hop-relay >/dev/null 2>&1 || true
  systemctl enable --now cmux-hop-relay@a >/dev/null
  for _ in $(seq 1 20); do
    if stun_ok "$PREFIX/slot-a/cmux-hop-relay"; then echo "upgrade.sh: slot a up (moved from cmux-hop-relay.service, restarted)"; exit 0; fi
    sleep 0.5
  done
  echo "upgrade.sh: slot a did not answer STUN" >&2; journalctl -u cmux-hop-relay@a -n 30 --no-pager >&2 || true; exit 1
else
  echo "upgrade.sh: no slot is active; on a box from install.sh run once with --from-legacy" >&2; exit 1
fi
[[ $mode == legacy ]] && { echo "upgrade.sh: slot $old already runs; --from-legacy is done, upgrade without it" >&2; exit 1; }

if [[ $mode == rollback ]]; then
  [[ -x "$PREFIX/slot-$new/cmux-hop-relay" ]] || { echo "upgrade.sh: slot $new has no binary to roll back to" >&2; exit 1; }
else
  put_bin "$new"
fi
[[ -S "$RUN/handoff.sock" ]] || { echo "upgrade.sh: slot $old has no handoff socket at $RUN/handoff.sock; nothing changed" >&2; exit 1; }

# Hand off: the marker makes pop-start pass --take-over; the old slot exits 0 once it has sent everything.
install -m 644 -o cmux-hop-relay /dev/null "$RUN/take-over-$new"
started=$(date +%s%N)
systemctl start "cmux-hop-relay@$new"
for _ in $(seq 1 150); do
  active "$old" || break
  sleep 0.1
done
if active "$old"; then
  rm -f "$RUN/take-over-$new"
  echo "upgrade.sh: slot $old still runs after 15 s; slot $new did not take over (sessions stay on $old)" >&2
  journalctl -u "cmux-hop-relay@$new" -n 30 --no-pager >&2 || true
  systemctl stop "cmux-hop-relay@$new" || true
  exit 1
fi
handed_ms=$(( ($(date +%s%N) - started) / 1000000 ))
active "$new" || { echo "upgrade.sh: slot $new exited after the handoff; crash restarts bind fresh" >&2; journalctl -u "cmux-hop-relay@$new" -n 30 --no-pager >&2 || true; exit 1; }
systemctl disable "cmux-hop-relay@$old" >/dev/null 2>&1 || true
systemctl enable "cmux-hop-relay@$new" >/dev/null
stun_ok "$PREFIX/slot-$new/cmux-hop-relay" || { echo "upgrade.sh: slot $new holds the sockets but did not answer STUN" >&2; exit 1; }
echo "upgrade.sh: $mode done: slot $old -> $new in ${handed_ms} ms (start to old exit), STUN answered."
echo "upgrade.sh: slot $old keeps its binary; ./rollback.sh hands back to it."
