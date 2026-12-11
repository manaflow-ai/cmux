#!/bin/bash
# Runs once inside the builder VM, as root. Installs the machine agent, the ACP harness
# adapters at the versions the lock names, and the unit that starts the agent at boot.
# Inputs (uploaded by build.ts): /tmp/cloud-ts-image/{cloud-ts-machine,instance-id,cloud-ts-machine.service,machine.env}
set -euo pipefail
: "${CLAUDE_ACP_VERSION:?}" "${CODEX_ACP_VERSION:?}"
SRC=/tmp/cloud-ts-image
ROOT=/opt/cloud-ts

install -d -m 0755 "$ROOT/bin" "$ROOT/npm" /etc/cloud-ts
install -m 0755 "$SRC/cloud-ts-machine" "$ROOT/bin/cloud-ts-machine"
install -m 0755 "$SRC/instance-id" "$ROOT/bin/instance-id"
install -m 0644 "$SRC/machine.env" /etc/cloud-ts/machine.env
install -m 0644 "$SRC/cloud-ts-machine.service" /etc/systemd/system/cloud-ts-machine.service

# The adapters, pinned. --ignore-scripts: nothing from the registry runs as root here.
npm install --global --prefix "$ROOT/npm" --ignore-scripts --no-audit --no-fund --loglevel=error \
  "@agentclientprotocol/claude-agent-acp@${CLAUDE_ACP_VERSION}" \
  "@zed-industries/codex-acp@${CODEX_ACP_VERSION}"
test -x "$ROOT/npm/bin/claude-agent-acp"
test -x "$ROOT/npm/bin/codex-acp"

# What got installed, for the manifest (names and versions only).
npm ls --global --prefix "$ROOT/npm" --all --parseable --long 2>/dev/null | sed 's/.*://' | sort >"$ROOT/npm-packages.txt"
sha256sum "$ROOT/bin/cloud-ts-machine" | cut -d' ' -f1 >"$ROOT/agent.sha256"

rm -rf "$SRC" /root/.npm
systemctl daemon-reload
systemctl enable --now cloud-ts-machine.service
