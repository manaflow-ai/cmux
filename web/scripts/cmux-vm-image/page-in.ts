/**
 * cmux-page-in: fault the agent CLIs back in after a clone or a resume, before a chat starts one.
 *
 * A Cloud machine is a clone of a memory snapshot, and a paused machine resumes from one: its guest page cache
 * says the agent CLIs are resident (the bake read them in, `warmBindPathCommand`), but the host restores guest
 * memory lazily, so the first chat to exec a harness pays for every page of it. Measured on production
 * spares (2026-12-01): `cat codex` (425 MB) 2,773 ms the first time and 113 ms the next, `cat opencode` 1,298 ms,
 * `claude --version` 3,597 ms then 797 ms. That is the cold part of `session_new` when a start finds no warm
 * pooled agent (a project folder's chat, a harness with no spare, a pool entry ended by the pause).
 *
 * The service reads the harness store entries (whole trees: a Node harness's bundle is its package, not its
 * launcher), node, git and gh once at start and again after each clock gap (a clone, a resume), at idle CPU and
 * I/O priority, Claude first. It never writes, and it reads only root-owned store files. Between gaps it sleeps:
 * one `sleep` every PAGE_IN_TICK_S, no other work.
 */
import { CHAT_ADAPTERS_DIR } from "./chat-adapters";
import { CURRENT_BIN } from "./lock";

export const PAGE_IN_UNIT = "cmux-page-in.service";
export const PAGE_IN_SCRIPT = "/usr/local/sbin/cmux-page-in";
/** How often the loop looks at the clocks. */
export const PAGE_IN_TICK_S = 5;
/** A tick that took longer than this was a pause, a resume or a clone: read the CLIs in again. */
export const PAGE_IN_GAP_S = 30;
/** The agent CLIs a chat starts, the default first; then what a start's checks and GitHub login run. */
export const PAGE_IN_BINS = ["claude", "codex", "opencode", "cursor-agent", "gemini", "pi", "agy", "grok", "cmux-tui", "gh"] as const;

export function pageInScript(): string {
  return `#!/bin/bash
# cmux-page-in (images/cmux-vm page-in.ts). Managed, do not edit.
set -u
bin=${CURRENT_BIN}
# The store entry a CLI is in (/opt/cmux/store/<sha256>), else the file itself.
entry() { local f; f=$(readlink -f "$bin/$1" 2>/dev/null) || return 1; [ -e "$f" ] || return 1
  case "$f" in /opt/cmux/store/*/*) echo "$f" | cut -d/ -f1-5 ;; *) echo "$f" ;; esac; }
page_in() {
  local why=$1 t0 t1 d seen=" " n=0
  t0=$(date +%s%3N)
  # The adapters a Cloud chat runs its agent with, first: the person who just started one waits for them.
  for d in ${CHAT_ADAPTERS_DIR}/claude ${CHAT_ADAPTERS_DIR}/codex; do
    [ -d "$d" ] || continue
    find "$d" -type f -print0 2>/dev/null | xargs -0 -r cat > /dev/null 2>&1
    n=$((n + 1))
  done
  for b in ${PAGE_IN_BINS.join(" ")}; do
    d=$(entry "$b") || continue
    case "$seen" in *" $d "*) continue ;; esac
    seen="$seen$d "
    find "$d" -type f -print0 2>/dev/null | xargs -0 -r cat > /dev/null 2>&1
    n=$((n + 1))
  done
  # The unit's PATH has no nvm: node is where the image puts it.
  for f in /usr/local/nvm/versions/node/*/bin/node /usr/local/bin/node /usr/bin/git; do
    f=$(readlink -f "$f" 2>/dev/null) && [ -f "$f" ] && cat "$f" > /dev/null 2>&1
  done
  t1=$(date +%s%3N)
  echo "page-in ($why): $n store entries, node and git read in $((t1 - t0)) ms"
}
page_in start
prev=$(date +%s)
while :; do
  sleep ${PAGE_IN_TICK_S}
  now=$(date +%s)
  if [ $((now - prev)) -gt ${PAGE_IN_GAP_S} ]; then page_in "gap $((now - prev)) s"; now=$(date +%s); fi
  prev=$now
done
`;
}

export function pageInUnit(): string {
  return [
    "[Unit]",
    "Description=cmux: read the agent CLIs back in after a clone or resume (images/cmux-vm page-in.ts)",
    "",
    "[Service]",
    `ExecStart=${PAGE_IN_SCRIPT}`,
    "Restart=always",
    "RestartSec=5",
    "Nice=19",
    "CPUSchedulingPolicy=idle",
    "IOSchedulingClass=idle",
    "MemoryMax=64M",
    "NoNewPrivileges=yes",
    "ProtectSystem=strict",
    "ProtectHome=yes",
    "PrivateTmp=yes",
    "",
    "[Install]",
    "WantedBy=multi-user.target",
    "",
  ].join("\n");
}

/**
 * Enable and start it now: a clone resumes this running system (no boot), so an enabled-only unit would never run.
 * The check waits for its first pass, so the snapshot is taken with the loop already sleeping.
 */
export function pageInEnableCommand(): string {
  return [
    `systemd-analyze verify /etc/systemd/system/${PAGE_IN_UNIT}`,
    "systemctl daemon-reload",
    `systemctl enable --now --quiet ${PAGE_IN_UNIT}`,
    `for i in $(seq 1 120); do journalctl -u ${PAGE_IN_UNIT} -o cat --no-pager 2>/dev/null | grep -q '^page-in (start)' && break; sleep 1; done`,
    `systemctl is-active ${PAGE_IN_UNIT}`,
    `journalctl -u ${PAGE_IN_UNIT} -o cat --no-pager | grep '^page-in (start)' | tail -1`,
  ].join(" && ");
}
