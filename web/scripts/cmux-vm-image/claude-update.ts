/**
 * The running-VM Claude Code self-updater (images/cmux-vm/claude-update): `cmux-claude-update.timer`
 * runs every 6 hours on long-lived Cloud machines (Cloud Chief and persistent user VMs), verifies
 * Anthropic's release manifest (sha256 + byte size + `--version`), installs into `/opt/cmux/store/<sha256>`,
 * and atomically switches `/opt/cmux/current` to a new profile generation.
 *
 * Installed enabled but not started (`--no-start`) during the bake so no network check runs while
 * later bake steps execute, then armed right before the snapshot beside `MACHINE_HEALTH_ARM_COMMAND`.
 * Bakes, repros and smokes keep `/etc/cmux/no-self-update`, which makes `cmux-claude-update` exit 0.
 */
import { readFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";

export const CLAUDE_UPDATE_DIR = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../../../images/cmux-vm/claude-update");
export const CLAUDE_UPDATE_STAGED = "/root/cmux-claude-update";
export const CLAUDE_UPDATE_FILES = [
  { name: "install.sh", mode: 0o755 },
  { name: "cmux-claude-update", mode: 0o755 },
  { name: "cmux-claude-update.service", mode: 0o644 },
  { name: "cmux-claude-update.timer", mode: 0o644 },
] as const;

export function claudeUpdateFiles(): Array<{ path: string; text: string; mode: number }> {
  return CLAUDE_UPDATE_FILES.map((f) => ({
    path: `${CLAUDE_UPDATE_STAGED}/${f.name}`,
    text: readFileSync(path.join(CLAUDE_UPDATE_DIR, f.name), "utf8"),
    mode: f.mode,
  }));
}

/** install.sh --no-start, verify units parse & timer is enabled, run --check-only. */
export function claudeUpdateInstallCommand(): string {
  return [
    `sh -n ${CLAUDE_UPDATE_STAGED}/install.sh && sh -n ${CLAUDE_UPDATE_STAGED}/cmux-claude-update`,
    `sh ${CLAUDE_UPDATE_STAGED}/install.sh ${CLAUDE_UPDATE_STAGED} --no-start`,
    "systemd-analyze verify /etc/systemd/system/cmux-claude-update.service /etc/systemd/system/cmux-claude-update.timer",
    'test "$(systemctl is-enabled cmux-claude-update.timer 2>/dev/null || true)" = enabled',
    "/usr/local/sbin/cmux-claude-update --check-only",
    `rm -rf ${CLAUDE_UPDATE_STAGED}`,
    "echo claude-update-ok",
  ].join(" && ");
}

/** Armed right before the snapshot so resumed clones start a fresh 15 min / 6 h cadence timer. */
export const CLAUDE_UPDATE_ARM_COMMAND = "systemctl restart cmux-claude-update.timer && systemctl is-active cmux-claude-update.timer";
