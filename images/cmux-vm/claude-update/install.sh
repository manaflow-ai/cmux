#!/bin/sh
# install.sh DIR [--no-start]: install cmux-claude-update script and systemd timer. Run as root.
# Safe to run both during image bake (--no-start) and on existing persistent Cloud VMs.
set -eu
dir="$1"
no_start=0
if [ "${2:-}" = "--no-start" ]; then
  no_start=1
fi
install -D -m 0755 "$dir/cmux-claude-update" /usr/local/sbin/cmux-claude-update
install -D -m 0644 "$dir/cmux-claude-update.service" /etc/systemd/system/cmux-claude-update.service
install -D -m 0644 "$dir/cmux-claude-update.timer" /etc/systemd/system/cmux-claude-update.timer
install -d -m 0755 /var/lib/cmux-claude /var/lib/cmux-claude/managed
systemctl daemon-reload
if [ "$no_start" = "1" ]; then
  systemctl enable cmux-claude-update.timer >/dev/null 2>&1
else
  systemctl enable --now cmux-claude-update.timer >/dev/null 2>&1
fi
check_out="$(/usr/local/sbin/cmux-claude-update --check-only 2>&1)"
echo "claude-update-installed $(printf '%s\n' "$check_out" | tail -n 1)"
