#!/usr/bin/env bun
/**
 * Post-bake verification for the cmux Cloud devbox images, run directly
 * against the provider SDKs. Boots ONE sandbox for the named provider,
 * asserts everything the devbox promises (pinned agents, the toolchain,
 * devtools, Chrome + cua-driver, ble.sh ghost text under a real PTY, the
 * agent-config generator byte-identical to this checkout, the desktop
 * contract on a desktop image), then asserts the
 * daemon contract with NO bootstrap of its own: the baked cmux-tui daemon must
 * come up by itself after resume, bound to this machine's instance id, with
 * the binary at the current files.cmux.com pin. A second machine from the same
 * snapshot must hold a different daemon identity (the snapshot is a memory
 * image; see cmux-devbox-boot). Both sandboxes are deleted.
 *
 * Usage:
 *   FREESTYLE_API_KEY=... bun scripts/verify-devbox-image.ts freestyle <snapshot-id>
 *
 * Exit 0 means every check passed; record validationStatus "passed" in the
 * manifest entry then. Creates only its own sandboxes and deletes them in a
 * finally block.
 */
// The devbox freestyle bake targets the public platform (see
// build-devbox-freestyle.ts), the same platform the shipped driver speaks.
import { Freestyle } from "freestyle";
import { agentLaunchCheck, codexHookTrustCheck } from "./devbox-agent-launch";
import { DEFAULT_VM_EDGE_ALIAS_DOMAIN } from "../services/coderouter/vmGuestEnv";
import path from "node:path";
import {
  CMUX_TUI_HOOK_PROVIDERS,
  CMUX_TUI_LAYOUT_MARKER_PATH,
  CMUX_TUI_SESSION,
  cmuxTuiHooksReadyCommand,
  cmuxTuiLayoutSelector,
  cmuxTuiRunCommand,
  resolveCmuxTuiSource,
} from "../services/vms/drivers/cmuxTuiDaemon";
import {
  DEVBOX_WORK_HOME,
  DEVBOX_WORK_UID,
  DEVBOX_WORK_USER,
} from "../services/vms/images/workUser";
import {
  startAnsweringVm,
  CMUX_TUI_STATE_IMAGE_PATH,
  CMUX_TUI_STATE_MOUNT_HELPER_PATH,
  CMUX_TUI_STATE_RESERVATION_MARKER_PATH,
  CMUX_TUI_STATE_RESERVATION_BYTES,
  DEVBOX_AGENT_DESKTOP_SNAPSHOT_PROBE,
  DEVBOX_DESKTOP_INSTALLS,
  DEVBOX_INSTANCE_ID_COMMAND,
  DEVBOX_MACHINE_HEALTH_REARM_COMMAND,
  DEVBOX_MACHINE_HEALTH_RESUME_COMMAND,
  devboxAgentDesktopVersion,
  devboxAgentPins,
  devboxBubblewrapCheckCommand,
  devboxMachineHealthRearmProblems,
  devboxMachineHealthResumeProblems,
  devboxDir,
  devboxGhosttyVersion,
  devboxIdentityCheckCommand,
  devboxIdleWakeupCheckCommand,
  devboxTerminfoCheckCommand,
  devboxWaitForDaemonCommand,
  cmuxTuiWebsocketSmokeCommand,
  sha256File,
  devboxClaudeTeamCloneCheckCommand,
  devboxClaudeSettingsDefaultsCheckCommand,
} from "./devbox-image-common";
import {
  DEVBOX_DESKTOP_DISPLAY,
  DEVBOX_DESKTOP_ENV_FILE,
  DEVBOX_DESKTOP_HOME,
  DEVBOX_DESKTOP_NOVNC_PORT,
  DEVBOX_DESKTOP_RFB_PORT,
  DEVBOX_DESKTOP_START_SCRIPT,
  DEVBOX_DESKTOP_SUPERVISOR,
  DEVBOX_DESKTOP_UNIT,
  DEVBOX_DESKTOP_USER,
} from "../services/vms/images/desktop";
import { DEVBOX_HOSTNAME } from "../services/vms/images/identity";
import { machineHealthSmokeCommand, machineHealthSmokeProblems } from "./cmux-vm-image/machine-health";

/**
 * What a failed machine-health smoke prints next: the health unit's own journal (which step of
 * the pass ran out its 45 s, or what killed it), the units still starting (the re-arm's overdue
 * housekeeping timers share the disk with the pass, which runs at idle I/O priority), and load.
 * Here, not in cmux-vm-image/machine-health.ts, so it is no rebake input.
 */
const MACHINE_HEALTH_FAILURE_CONTEXT_COMMAND = [
  "journalctl -u cmux-machine-health.service -o short-monotonic --no-pager -n 40",
  "echo activating: $(systemctl list-units --state=activating --no-legend --plain | awk '{print $1}' | tr '\\n' ' ')",
  "echo loadavg: $(cat /proc/loadavg)",
  "echo psi-io: $(tr '\\n' ' ' < /proc/pressure/io 2>/dev/null)",
].join("; ");

const pins = devboxAgentPins();
const shaOf = (name: string): string => sha256File(path.join(devboxDir, name));
/** A TCP port as the 4-hex-digit form /proc/net/tcp prints. */
const hexPort = (port: number): string => port.toString(16).toUpperCase().padStart(4, "0");

// Every file the image bakes from this checkout must ship byte-identical.
const FILE_PIN_CHECKS = [
  ["cmux-bashrc", "/etc/cmux/bashrc"],
  ["agent-config.sh", "/etc/cmux/agent-config.sh"],
  ["agent-auth.sh", "/etc/cmux/agent-auth.sh"],
  ["claude-onboarding.py", "/etc/cmux/claude-onboarding.py"],
  ["seed-history", "/etc/cmux/seed-history"],
  ["cmux-devbox-boot", "/usr/local/bin/cmux-devbox-boot"],
  ["chrome-managed-policy.json", "/etc/opt/chrome/policies/managed/cmux.json"],
].map(([source, target]) => `echo '${shaOf(source)}  ${target}' | sha256sum -c -`);

const CHECKS: readonly string[] = [
  // Pinned coding agents: exact installed versions, not just runnable.
  `ls=$(npm ls -g --depth=0) && ${pins
    .map((pin) => `echo "$ls" | grep -F ' ${pin.spec}'`)
    .join(" && ")} && echo agent-pins-ok`,
  ...pins.map((pin) => `${pin.binary} --version`),
  // Toolchain present (where it comes from is provider-specific, below).
  "node --version && npm --version && python --version && python3 --version && bun --version && uv --version && echo toolchain-ok",
  "git --version; rg --version | head -1",
  "jq --version; fd --version; fzf --version; gh --version | head -1; sqlite3 --version; tmux -V; rsync --version | head -1; file --version | head -1; tree --version; vim --version | head -1",
  // The private-network announce (images/network.ts): arping is installed and
  // the boot supervisor's announce loop is running on the booted machine.
  // `[b]oot` keeps pgrep from matching this check's own shell command line.
  "command -v arping && pgrep -f 'cmux-devbox-[b]oot' >/dev/null && grep -q 'announce_loop &' /usr/local/bin/cmux-devbox-boot && echo network-announce-ok",
  // Quiet resume (cmux-devbox-boot park/re-arm, build-devbox-freestyle.ts
  // "snapshot-resume-quiet"): this clone's resume killed no service by
  // watchdog, fired no parked housekeeping timer, printed no workqueue
  // lockup, and scheduled the delayed re-arm (or already ran it). Each clause
  // that fails prints its own name and what it saw (rebakes 46277568098 and
  // 46288672116 failed here with exit=1 and no line saying which clause).
  "m=\"$(journalctl -b --no-pager -o short-monotonic 2>/dev/null | grep -E 'Watchdog timeout|workqueue lockup|Starting (logrotate|man-db|dpkg-db-backup)\\.service' | head -20)\"; " +
    "t=\"$(cat /sys/module/workqueue/parameters/watchdog_thresh 2>/dev/null || echo absent)\"; " +
    "w=\"$(systemctl show -p ServiceWatchdogs --value)\"; " +
    "if [ -n \"$m\" ]; then printf 'resume-journal-noisy:\\n%s\\n' \"$m\"; false; " +
    "elif [ \"$t\" != absent ] && [ \"$t\" != 0 ]; then echo \"resume-watchdog-thresh=$t (want 0)\"; false; " +
    "elif ! systemctl list-timers --all --no-pager | grep -q cmux-housekeeping-rearm && [ \"$w\" != yes ]; then echo \"resume-rearm-missing: no cmux-housekeeping-rearm timer and ServiceWatchdogs=$w\"; systemctl list-timers --all --no-pager | head -20; false; " +
    "else echo snapshot-resume-quiet-ok; fi",
  // Chrome + managed policy + browser/computer-use drivers.
  "google-chrome-stable --version",
  "jq -e '.DefaultSearchProviderSearchURL | test(\"duckduckgo\")' /etc/opt/chrome/policies/managed/cmux.json >/dev/null && echo chrome-ddg-policy-ok",
  "grep -q AGENT_BROWSER_EXECUTABLE_PATH /etc/profile.d/cmux-media.sh && echo media-profile-ok",
  "cua-driver --version",
  `test "$(agent-desktop --version)" = "agent-desktop ${devboxAgentDesktopVersion()}" && echo agent-desktop-pinned`,
  "ffmpeg -version | head -1 && command -v Xvfb && command -v xdpyinfo && command -v xdotool",
  // Media and dev tools people's chats reach for (Leo, 2026-11-25: "ffprobe isn't installed"): each one runs.
  "ffprobe -hide_banner -version | head -1 && convert -version | head -1 && identify -version >/dev/null && pdfinfo -v 2>&1 | grep -i poppler && command -v pdftotext && command -v pdftoppm && git lfs version && sqlite3 --version && unzip -v | head -1 && zip -v | sed -n 2p && echo media-dev-tools-ok",
  // Prove the current upstream binary is selected and can sandbox as cmux.
  devboxBubblewrapCheckCommand(),
  // Baked files are byte-identical to this checkout.
  ...FILE_PIN_CHECKS,
  // Devshell: ble.sh installed, bashrc chained, tmux pinned to bash, seed
  // history lands on first interactive shell.
  "test -f /usr/local/share/blesh/ble.sh && grep -q '/etc/cmux/bashrc' /etc/skel/.bashrc && echo bashrc-chain-ok",
  "grep default-shell /etc/tmux.conf",
  "bash -ic 'head -2 ~/.bash_history'",
  // Ghost-text smoke under a real PTY: type "cl" and expect ble.sh to render
  // the seeded claude command as the history suggestion.
  "tmux new-session -d -s ghost -x 100 -y 24 && sleep 2 && tmux send-keys -t ghost cl && sleep 2 && tmux capture-pane -pt ghost | grep -o 'claude --dangerously-skip-permissions' | head -1; rc=$?; tmux kill-session -t ghost 2>/dev/null; exit $rc",
  // ble.sh ghost text runs programmable completion per keystroke; the stock
  // python helper imported every package for a dotted word (~5 s per key on
  // `python -m http.`). The baked override must answer fast and correctly.
  "cd /tmp && bash -c 'source /usr/share/bash-completion/bash_completion; __load_completion python3; COMP_LINE=\"python3 -m http.\"; COMP_POINT=${#COMP_LINE}; COMP_WORDS=(python3 -m http.); COMP_CWORD=2; COMPREPLY=(); s=$(date +%s%N); _python python3 http. -m; e=$(date +%s%N); ms=$(( (e-s)/1000000 )); echo \"ms=$ms ${COMPREPLY[*]}\"; [ $ms -lt 1000 ] && [[ \" ${COMPREPLY[*]} \" == *\" http.server \"* ]]' && echo python-module-completion-fast",
  // Quiet-marks smoke: the bashrc blanks ble.sh's status marks and pins USER
  // so no [ble: ...] or "insane environment" text ever renders.
  "tmux new-session -d -s marks -x 100 -y 24 && sleep 3 && tmux send-keys -t marks not-a-command Enter && sleep 2 && tmux send-keys -t marks 'printf no-newline' Enter && sleep 2 && out=$(tmux capture-pane -pt marks); tmux kill-session -t marks 2>/dev/null; printf '%s\\n' \"$out\" | grep -E '\\[ble:|ble\\.sh:' && exit 1; echo no-ble-marks",
  // Coding-agent hooks: the work user's Claude Code and Codex hooks are
  // installed and current (helper byte-equal to the pinned one, cmux marker
  // in both provider configs, codex trust table), and the daemon user's own
  // status verb reports both providers installed.
  `${cmuxTuiHooksReadyCommand()} && ${cmuxTuiRunCommand(`--json agent hook status ${CMUX_TUI_HOOK_PROVIDERS.join(" ")}`)} > /tmp/hook-status.json && node -e 'const r = JSON.parse(require("fs").readFileSync("/tmp/hook-status.json","utf8")); for (const id of ${JSON.stringify([...CMUX_TUI_HOOK_PROVIDERS])}) { const p = (r.providers || []).find((x) => x.provider === id); if (!p || p.state !== "installed") { console.error(id, p); process.exit(1); } }' && rm -f /tmp/hook-status.json && echo agent-hooks-ok`,
  // Agent-config generator: a login shell under a throwaway HOME with fake
  // model-plane env (placeholder keys, never a token) materializes the codex
  // custom provider plus the pi openai-codex override (no route-token
  // header: the edge injects it) and persists every var 0600; the
  // unreachable config endpoint writes no opencode config; the image ships
  // no pre-generated config for root.
  `grep -q agent-config.sh /etc/profile.d/cmux-agents.sh && echo owner > /tmp/cmux-vm-kind.verify && sed 's#/etc/cmux/vm-kind#/tmp/cmux-vm-kind.verify#g' /etc/cmux/agent-config.sh > /tmp/cmux-agent-config.verify.sh && { rm -rf /tmp/cmux-agent-config-verify && env HOME=/tmp/cmux-agent-config-verify OPENAI_BASE_URL=https://example.invalid/v1 OPENAI_API_KEY=cmux-vm-edge-placeholder CMUX_CODEROUTER_URL=https://example.invalid ANTHROPIC_BASE_URL=https://example.invalid ANTHROPIC_API_KEY=cmux-vm-edge-placeholder CMUX_VM_ID=vm-check bash -c '. /tmp/cmux-agent-config.verify.sh' && grep -q 'model_provider = "cmux"' /tmp/cmux-agent-config-verify/.codex/config.toml && grep -q 'wire_api = "responses"' /tmp/cmux-agent-config-verify/.codex/config.toml && grep -q "export OPENAI_API_KEY='cmux-vm-edge-placeholder'" /tmp/cmux-agent-config-verify/.config/cmux/model-plane.env && grep -q "export CMUX_VM_ID='vm-check'" /tmp/cmux-agent-config-verify/.config/cmux/model-plane.env && [ "$(stat -c %a /tmp/cmux-agent-config-verify/.config/cmux/model-plane.env)" = "600" ] && grep -qF '"apiKey": "e30.' /tmp/cmux-agent-config-verify/.pi/agent/models.json && ! grep -q x-coderouter-route-token /tmp/cmux-agent-config-verify/.pi/agent/models.json && ! grep -q crt_ /tmp/cmux-agent-config-verify/.pi/agent/models.json && test ! -e /tmp/cmux-agent-config-verify/.config/opencode/opencode.json; }; rc=$?; rm -f /tmp/cmux-vm-kind.verify /tmp/cmux-agent-config.verify.sh; [ "$rc" = 0 ] && rm -rf /tmp/cmux-agent-config-verify && grep -q 'base_url = "https://' /root/.codex/config.toml && grep -qF "${DEFAULT_VM_EDGE_ALIAS_DOMAIN}/v1" /root/.codex/config.toml && ! grep -q crt_ /root/.codex/config.toml && ! grep -q crt_ /root/.pi/agent/models.json && test ! -e /root/.config/opencode/opencode.json && echo agent-config-ok`,
  // A team record (the image's default until cmux-vm-kind-sync or the create replaces it):
  // agent-config keeps none of a caller's model-plane env. Both generator probes read a
  // private record (a copy of agent-config.sh pointed at a temp file), so the live
  // /etc/cmux/vm-kind the boot supervisor's sync writes is never touched or raced.
  "echo team > /tmp/cmux-vm-kind.team-verify && sed 's#/etc/cmux/vm-kind#/tmp/cmux-vm-kind.team-verify#g' /etc/cmux/agent-config.sh > /tmp/cmux-agent-config.team-verify.sh && rm -rf /tmp/cmux-team-kind-verify && { env HOME=/tmp/cmux-team-kind-verify OPENAI_BASE_URL=https://example.invalid/v1 OPENAI_API_KEY=cmux-team-kind-check bash -c '. /tmp/cmux-agent-config.team-verify.sh' && ! grep -rqs -e cmux-team-kind-check -e example.invalid /tmp/cmux-team-kind-verify; }; rc=$?; rm -rf /tmp/cmux-vm-kind.team-verify /tmp/cmux-agent-config.team-verify.sh /tmp/cmux-team-kind-verify; [ \"$rc\" = 0 ] && echo team-kind-keeps-no-caller-env",
  "python3 -c \"import json; s = json.load(open('/etc/claude-code/managed-settings.json')); assert s['cleanupPeriodDays'] == 99999 and s['skipDangerousModePermissionPrompt'] is True\" && echo claude-retention-ok",
  // Trust everywhere: the managed HOME entries for codex, the claude first-run
  // seed for root, and the sandbox env every login shell exports.
  `python3 -c 'import tomllib; d = tomllib.load(open("/etc/codex/managed_config.toml", "rb")); assert d["projects"]["/root"]["trust_level"] == "trusted"; assert d["projects"]["${DEVBOX_DESKTOP_HOME}"]["trust_level"] == "trusted"' && bash -lc 'test "$CLAUDE_CODE_SANDBOXED:$IS_SANDBOX:$DISABLE_AUTOUPDATER" = 1:1:1' && python3 -c "import json; j = json.load(open('/root/.claude.json')); assert j['hasCompletedOnboarding'] is True and j['bypassPermissionsModeAccepted'] is True and j['projects']['/']['hasTrustDialogAccepted'] is True and isinstance(j['customApiKeyResponses']['approved'], list) and '-vm-edge-placeholder' in j['customApiKeyResponses']['approved']" && echo agent-trust-ok`,
  devboxClaudeTeamCloneCheckCommand(),
  devboxClaudeSettingsDefaultsCheckCommand(),
  "whoami; nproc; free -m | sed -n 2p; df -h / | tail -1",
];

// The daemon came up on its own after resume: it serves the session, listens
// on 1337 (hex 0539), the baked binary is the one on PATH, and its identity is
// bound to THIS machine's instance id, not the builder's.
const INSTANCE_ID = DEVBOX_INSTANCE_ID_COMMAND;
// cmux-remote keys per-session state by the base64url session name under its
// default root state dir; the Noise static identity lives in auth/.
const REMOTE_IDENTITY = `${DEVBOX_WORK_HOME}/.local/state/cmux/remote/sessions/${Buffer.from(CMUX_TUI_SESSION).toString("base64url")}/auth/identity.json`;
// cmux-tui's own per-machine secrets, regenerated on first start after the bake.
const MACHINE_SECRETS = `${DEVBOX_WORK_HOME}/.local/state/cmux-tui/sessions/machine-id ${DEVBOX_WORK_HOME}/.local/state/cmux-tui/sessions/resource-effect-pepper`;
const DAEMON_CHECKS: readonly string[] = [
  // [s]tart: the pattern must not match the exec shell carrying this very command line.
  "pgrep -f 'cmux-tui server [s]tart' >/dev/null && echo daemon-running",
  `${cmuxTuiRunCommand(`server status --session ${CMUX_TUI_SESSION}`)} >/dev/null && echo daemon-status-ok`,
  "awk '$2 ~ /:0539$/ && $4 == \"0A\" { found=1 } END { exit !found }' /proc/net/tcp /proc/net/tcp6 && echo daemon-port-1337-ok",
  `test "$(readlink /usr/local/bin/cmux-tui)" = ${DEVBOX_WORK_HOME}/.cmux/bin/cmux-tui && echo cmux-tui-symlink-ok`,
  // Sessions are the work user's, not root's: the daemon took the user layout,
  // the process really runs as that account, and a pane it opens is a non-root
  // shell in that home on a machine named cmux.
  `[ "$(cat ${CMUX_TUI_LAYOUT_MARKER_PATH})" = user ] && echo daemon-layout-user`,
  `[ "$(ps -o user= -C cmux-tui | tr -d ' ' | sort -u)" = ${DEVBOX_WORK_USER} ] && echo daemon-runs-as-work-user`,
  `test -s ${REMOTE_IDENTITY} && echo daemon-identity-present`,
  `test "$(cat /etc/cmux/daemon-instance-id)" = "$(${INSTANCE_ID})" && echo daemon-identity-bound-to-this-instance`,
  `test -s /etc/cmux/bake-instance-id && test "$(cat /etc/cmux/bake-instance-id)" != "$(${INSTANCE_ID})" && echo builder-instance-differs`,
  `test -f ${CMUX_TUI_STATE_RESERVATION_MARKER_PATH} && test -x ${CMUX_TUI_STATE_MOUNT_HELPER_PATH} && test -f ${CMUX_TUI_STATE_IMAGE_PATH} && mountpoint -q ${DEVBOX_WORK_HOME}/.local/state/cmux-tui && test "$(stat -c %s ${CMUX_TUI_STATE_IMAGE_PATH})" = ${CMUX_TUI_STATE_RESERVATION_BYTES} && echo daemon-state-reservation-ok`,
  // The static model-plane env is baked; a shell with no boot env sources it.
  `test -s /etc/cmux/model-plane.env && grep -q "^export OPENAI_BASE_URL='https://" /etc/cmux/model-plane.env && ! grep -q crt_ /etc/cmux/model-plane.env && env -i HOME=/tmp/mp-verify bash -c '. /etc/cmux/agent-config.sh; printf %s "$OPENAI_BASE_URL"' | grep -q '^https://' && rm -rf /tmp/mp-verify && echo model-plane-env-baked`,
  "systemctl is-active cmux-tui-daemon >/dev/null && echo systemd-supervisor-active",
  "test -x /usr/local/bin/cmux-prompt-sync && python3 -m py_compile /usr/local/bin/cmux-prompt-sync && systemctl is-enabled cmux-prompt-sync >/dev/null && echo prompt-sync-contract-ok",
  cmuxTuiWebsocketSmokeCommand(),
];

// The desktop layer (Freestyle bakes; /etc/cmux/image-stamp says "desktop"),
// the contract in web/services/vms/images/desktop.ts: the cmux-desktop
// systemd unit runs start-vnc.sh as the work user, RFB 5901 (hex 170D) is
// loopback-only, noVNC answers on 6901 (hex 1AF5), the window manager, dock,
// clipboard helper and accessibility bus are up, the wallpaper is on the
// root window, root reaches the display too, exactly one desktop supervisor
// runs (systemd's), every login shell inherits DISPLAY from the published
// session env (the work user's also its buses), cua-driver's doctor sees the
// display and the accessibility bus, Ghostty and Chrome are installed with
// first run pre-accepted, and every desktop file ships byte-identical at the
// path DEVBOX_DESKTOP_INSTALLS names. Hashed lazily: a base-only
// verification must not read the desktop assets.
const desktopFilePinChecks = (): string[] =>
  DEVBOX_DESKTOP_INSTALLS.map((install) => `echo '${sha256File(path.join(devboxDir, install.source))}  ${install.target}' | sha256sum -c -`);

/** One login shell as `user` (its own HOME, a clean PATH) running `command`. */
const loginAs = (user: string, home: string, command: string): string =>
  `sudo -n -u ${user} env -i HOME=${home} USER=${user} TERM=xterm PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -lc '${command}'`;
/** One root login shell with a clean environment running `command`. */
const rootLogin = (command: string): string =>
  `env -i HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -lc '${command}'`;

const desktopChecks = (): readonly string[] => [
  `systemctl is-active ${DEVBOX_DESKTOP_UNIT} >/dev/null && echo desktop-unit-active`,
  // Readiness is the unit's own signal: Type=notify, READY sent by start-vnc.sh.
  `[ "$(systemctl show ${DEVBOX_DESKTOP_UNIT} -p Type --value)" = notify ] && [ "$(systemctl show ${DEVBOX_DESKTOP_UNIT} -p NotifyAccess --value)" = all ] && echo desktop-unit-notify-ready`,
  `awk '$2 ~ /:${hexPort(DEVBOX_DESKTOP_RFB_PORT)}$/ && $4 == "0A" { found=1 } END { exit !found }' /proc/net/tcp /proc/net/tcp6 && echo vnc-5901-listening`,
  // 5901 must be loopback-only: every listener on it is bound to 127.0.0.1 (0100007F) or ::1.
  `awk '$2 ~ /:${hexPort(DEVBOX_DESKTOP_RFB_PORT)}$/ && $4 == "0A" && $2 !~ /^0100007F:/ && $2 !~ /^00000000000000000000000001000000:/ { bad=1 } END { exit bad }' /proc/net/tcp /proc/net/tcp6 && echo vnc-5901-loopback-only`,
  `awk '$2 ~ /:${hexPort(DEVBOX_DESKTOP_NOVNC_PORT)}$/ && $4 == "0A" { found=1 } END { exit !found }' /proc/net/tcp /proc/net/tcp6 && echo novnc-6901-listening`,
  `curl -fsS http://127.0.0.1:${DEVBOX_DESKTOP_NOVNC_PORT}/ | grep -qi novnc && echo novnc-6901-serves-client`,
  `curl --noproxy '*' -g -fsS http://[::1]:${DEVBOX_DESKTOP_NOVNC_PORT}/ | grep -qi novnc && echo novnc-6901-serves-ipv6-client`,
  // start-vnc.sh runs whichever of Xvnc/Xtigervnc is on PATH; the process
  // name follows the invoked path (Ubuntu's Xvnc is a symlink to Xtigervnc).
  `pgrep -u ${DEVBOX_DESKTOP_USER} -x 'Xvnc|Xtigervnc' >/dev/null && pgrep -u ${DEVBOX_DESKTOP_USER} -x openbox >/dev/null && pgrep -u ${DEVBOX_DESKTOP_USER} -x tint2 >/dev/null && echo desktop-session-ok`,
  `pgrep -u ${DEVBOX_DESKTOP_USER} -x vncconfig >/dev/null && echo clipboard-helper-ok`,
  `pgrep -u ${DEVBOX_DESKTOP_USER} -f at-spi-bus-launcher >/dev/null && echo accessibility-bus-ok`,
  `pgrep -u ${DEVBOX_DESKTOP_USER} -x websockify >/dev/null || pgrep -u ${DEVBOX_DESKTOP_USER} -f websockify >/dev/null && echo websockify-ok`,
  // One supervisor: systemd's. cmux-devbox-boot must not start a second one
  // on a machine with systemd.
  `[ "$(pgrep -u ${DEVBOX_DESKTOP_USER} -f ${DEVBOX_DESKTOP_SUPERVISOR} | wc -l)" = 1 ] && echo single-desktop-supervisor`,
  `runuser -u ${DEVBOX_DESKTOP_USER} -- env DISPLAY=${DEVBOX_DESKTOP_DISPLAY} xdpyinfo | grep dimensions`,
  `env DISPLAY=${DEVBOX_DESKTOP_DISPLAY} xdpyinfo >/dev/null && echo root-reaches-display`,
  `env DISPLAY=${DEVBOX_DESKTOP_DISPLAY} xprop -root _XROOTPMAP_ID | grep -q 0x && echo wallpaper-on-root-window`,
  `grep -q "^export DISPLAY='${DEVBOX_DESKTOP_DISPLAY}'$" ${DEVBOX_DESKTOP_ENV_FILE} && grep -q '^export AT_SPI_BUS_ADDRESS=' ${DEVBOX_DESKTOP_ENV_FILE} && grep -q '^export AT_SPI_BUS=' ${DEVBOX_DESKTOP_ENV_FILE} && echo session-env-published`,
  `[ "$(${rootLogin('echo "$DISPLAY"')})" = "${DEVBOX_DESKTOP_DISPLAY}" ] && [ -z "$(${rootLogin('echo "$DBUS_SESSION_BUS_ADDRESS"')})" ] && echo root-login-display-ok`,
  `[ "$(${loginAs(DEVBOX_DESKTOP_USER, DEVBOX_DESKTOP_HOME, 'echo "$DISPLAY"')})" = "${DEVBOX_DESKTOP_DISPLAY}" ] && ${loginAs(DEVBOX_DESKTOP_USER, DEVBOX_DESKTOP_HOME, 'test -n "$DBUS_SESSION_BUS_ADDRESS" && test -n "$AT_SPI_BUS_ADDRESS"')} && echo work-user-login-display-ok`,
  // The accessibility bus itself answers a client (the registry activates on demand).
  `${loginAs(DEVBOX_DESKTOP_USER, DEVBOX_DESKTOP_HOME, 'gdbus introspect --session --dest org.a11y.Bus --object-path /org/a11y/bus >/dev/null && gdbus call --address "$AT_SPI_BUS_ADDRESS" --dest org.a11y.atspi.Registry --object-path /org/a11y/atspi/accessible/root --method org.a11y.atspi.Accessible.GetChildren >/dev/null')} && echo accessibility-bus-answers`,
  `${loginAs(DEVBOX_DESKTOP_USER, DEVBOX_DESKTOP_HOME, "cua-driver doctor")} 2>&1 | tee /tmp/cua-doctor.txt | grep -q 'X11 connection: connected' && grep -q 'AT-SPI: bus address present' /tmp/cua-doctor.txt && ! grep -q 'accessibility bus not reachable' /tmp/cua-doctor.txt && rm -f /tmp/cua-doctor.txt && echo cua-driver-sees-desktop`,
  // agent-desktop reads the desktop's accessibility tree: a snapshot of a
  // window it launched (DEVBOX_AGENT_DESKTOP_SNAPSHOT_PROBE).
  `${loginAs(DEVBOX_DESKTOP_USER, DEVBOX_DESKTOP_HOME, DEVBOX_AGENT_DESKTOP_SNAPSHOT_PROBE)} && echo agent-desktop-sees-desktop`,
  "ghostty +version | head -1",
  `test -f '${DEVBOX_DESKTOP_HOME}/.config/google-chrome/First Run' && echo chrome-first-run-ok`,
  "test -s /etc/cmux/icons/google-chrome.png && test -s /etc/cmux/icons/thunar.png && test -s /etc/cmux/icons/ghostty.png && echo dock-icons-ok",
  `test -x ${DEVBOX_DESKTOP_START_SCRIPT} && grep -q '/etc/cmux/desktop-env.sh' /etc/profile.d/cmux-desktop.sh && grep -q '/etc/cmux/desktop-env.sh' ${DEVBOX_DESKTOP_HOME}/.bashrc && grep -q '/etc/cmux/desktop-env.sh' /root/.bashrc && echo desktop-env-chained`,
  ...desktopFilePinChecks(),
];

// These probes watch real PTY output with a deadline and cancellation cleanup.
// The work-user Claude flow is also covered by FREESTYLE_BASE_CHECKS below.
const CLAUDE_LAUNCH_MARKER = "bypass permissions on";
const CLAUDE_GATE_TEXTS = "Do you trust|Detected a custom API key|text style that looks best|Yes, I accept|cannot be used with root|Select login method";
const CODEX_LAUNCH_MARKER = "Ask Codex to do anything";
// "Hooks need review" is codex's hook-trust gate: every hook cmux installs or
// injects must already be trusted.
const CODEX_GATE_TEXTS = "Do you trust|new version|bubblewrap|sandbox prerequisites|Sign in with ChatGPT|Hooks need review";
const AGENT_LAUNCH_CHECKS: readonly string[] = [
  agentLaunchCheck("root", "/root", "claude-root-launch", "CMUX_CLAUDE_AUTH=team claude --dangerously-skip-permissions", CLAUDE_LAUNCH_MARKER, CLAUDE_GATE_TEXTS),
  agentLaunchCheck("root", "/root", "codex-root-launch", "CMUX_CODEX_AUTH=team codex", CODEX_LAUNCH_MARKER, CODEX_GATE_TEXTS),
  agentLaunchCheck(DEVBOX_DESKTOP_USER, DEVBOX_DESKTOP_HOME, "codex-work-user-launch", "CMUX_CODEX_AUTH=team codex", CODEX_LAUNCH_MARKER, CODEX_GATE_TEXTS),
  // A daemon pane starts codex through cmux-tui's codex wrapper (the pane
  // PATH's codex shim), which injects per-terminal hooks and their trust.
  // Codex draws the composer before "Hooks need review", so ask codex itself
  // whether every hook it would run is trusted (#20482).
  codexHookTrustCheck(DEVBOX_WORK_USER, DEVBOX_WORK_HOME, "codex-pane-hooks-trusted", `${DEVBOX_WORK_HOME}/.cmux/bin/cmux-tui`, `/tmp/cmux-tui-$(id -u)/${CMUX_TUI_SESSION}.sock`),
  // Nothing a launch wrote in the work user's home may be root-owned (the
  // root probes ran with HOME=/root, never the work user's home).
  `[ "$(find ${DEVBOX_DESKTOP_HOME} -not -user ${DEVBOX_DESKTOP_USER} | wc -l)" = 0 ] && echo home-still-owned-by-${DEVBOX_DESKTOP_USER}`,
];

// Freestyle: the work user is the base's uid-1000 account renamed to `cmux`
// (passwordless sudo, the API's default exec user and the SSH default), the
// machine is named `cmux`, the toolchain is the base's (Node under nvm
// symlinked into /usr/local/bin, Bun, Python, uv, Docker) with the pinned
// agents installed on top, and the pins must win in every shell family: a
// clean login shell (no PATH help from this verifier) and a daemon pane
// (non-login, the unit's PATH).
const FREESTYLE_BASE_CHECKS: readonly string[] = [
  // One work user, and no trace of the account it was renamed from: a leftover
  // `ubuntu` would take uid 1000 back from the provider's exec default.
  `[ "$(getent passwd ${DEVBOX_WORK_UID} | cut -d: -f1)" = ${DEVBOX_WORK_USER} ] && ! id -u ubuntu >/dev/null 2>&1 && test ! -e /home/ubuntu && echo one-work-user`,
  `[ "$(hostname)" = ${DEVBOX_HOSTNAME} ] && [ "$(cat /etc/hostname)" = ${DEVBOX_HOSTNAME} ] && grep -q '^127\\.0\\.1\\.1[[:space:]]\\+${DEVBOX_HOSTNAME}$' /etc/hosts && echo hostname-ok`,
  // The prompt a person reads on every line: \u@\h under a real login shell.
  // Polls up to 30 s for it (the first login builds ble.sh's key map cache).
  `sudo -n -u ${DEVBOX_WORK_USER} env -i HOME=${DEVBOX_WORK_HOME} USER=${DEVBOX_WORK_USER} TERM=xterm-256color PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -c 'tmux -L prompt new-session -d -s p -x 120 -y 30 && i=0 && pane="" && while [ $i -lt 120 ]; do pane="$(tmux -L prompt capture-pane -pt p)"; printf "%s\\n" "$pane" | grep -q "${DEVBOX_WORK_USER}@${DEVBOX_HOSTNAME}" && break; sleep 0.25; i=$((i+1)); done; sleep 1; pane="$(tmux -L prompt capture-pane -pt p)"; tmux -L prompt kill-server 2>/dev/null; printf "%s\\n" "$pane" | grep -q "${DEVBOX_WORK_USER}@${DEVBOX_HOSTNAME}"' && echo prompt-says-cmux-at-cmux`,
  // The reason none of this is cosmetic, and the exact thing a person does on
  // a new machine: type the seeded command into a pane and get a prompt.
  // `claude --dangerously-skip-permissions --version` is NOT this check —
  // it exits 0 even as root. Only the interactive path refuses root, and only
  // the interactive path shows the five first-run dialogs, so the probe is a
  // real PTY with an interactive shell (what the daemon spawns), types the
  // command, and reads the screen.
  `sudo -n -u ${DEVBOX_WORK_USER} env -i HOME=${DEVBOX_WORK_HOME} USER=${DEVBOX_WORK_USER} TERM=xterm-256color PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -c 'tmux -L claude new-session -d -s c -x 110 -y 34 && sleep 1 && tmux -L claude send-keys -t c "CMUX_CLAUDE_AUTH=team claude --dangerously-skip-permissions" Enter; pane=""; for i in $(seq 1 120); do pane="$(tmux -L claude capture-pane -pt c)"; printf "%s\\n" "$pane" | grep -qE "bypass permissions on|root/sudo|Lets get started|Select login method|use this API key|trust this folder|Do you want to proceed" && break; sleep 0.5; done; tmux -L claude kill-server 2>/dev/null; printf "%s\\n" "$pane"; printf "%s\\n" "$pane" | grep -qiE "root/sudo|Lets get started|Select login method|use this API key|trust this folder|Do you want to proceed" && exit 1; printf "%s\\n" "$pane" | grep -q "bypass permissions on"' && echo claude-reaches-the-prompt`,
  `[ "$(id -u ${DEVBOX_WORK_USER})" = 1000 ] && sudo -n -u ${DEVBOX_WORK_USER} sudo -n true && echo work-user-sudo-ok`,
  `sudo -n -u ${DEVBOX_WORK_USER} bash -ic 'head -1 ~/.bash_history' | grep -q claude && echo work-user-shell-ok`,
  "test ! -e /opt/mise && test ! -e /usr/local/bin/mise && readlink /usr/local/bin/node | grep -q /usr/local/nvm/ && echo base-toolchain-in-use",
  "for b in node claude codex opencode pi agent-browser bun; do test -L /usr/local/bin/$b || exit 1; done && echo agent-symlinks-ok",
  // Agent sign-in modes: each entry is its launcher, which resolves team or
  // own login per launch (agent-auth.sh); a login shell's PATH (nvm first)
  // resolves each agent to its launcher too, and no shell carries Claude's
  // model-plane key.
  'for a in claude codex opencode; do test "$(readlink /usr/local/bin/$a)" = /etc/cmux/$a && test -x /usr/local/libexec/cmux-$a-real || exit 1; done && sh -n /etc/cmux/agent-auth.sh && bash -lc \'test -z "${ANTHROPIC_API_KEY-}" && test -n "${CMUX_CLAUDE_TEAM_BASE_URL-}" && for a in claude codex opencode; do test "$(readlink -f "$(type -P $a)")" = /etc/cmux/$a && test "$(type -t $a)" = function || exit 1; done\' && echo agent-launchers-ok',
  ...pins.map((pin) => `env -i HOME=${DEVBOX_WORK_HOME} TERM=xterm sudo -n -u ${DEVBOX_WORK_USER} bash -lc '${pin.binary} --version' | grep -F '${pin.version}' >/dev/null && echo ${pin.binary}-login-pin-ok`),
  // Non-login probe, as the work user: probing as root with the work user's
  // HOME would itself leave root-owned state dirs behind.
  ...pins.map((pin) => `sudo -n -u ${DEVBOX_WORK_USER} env -i HOME=${DEVBOX_WORK_HOME} USER=${DEVBOX_WORK_USER} TERM=xterm PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin ${pin.binary} --version | grep -F '${pin.version}' >/dev/null && echo ${pin.binary}-nonlogin-pin-ok`),
  "systemctl show cmux-tui-daemon -p Environment | grep -q 'PATH=/usr/local/sbin:/usr/local/bin:' && echo daemon-env-path-ok",
  // Every pane inherits the daemon's terminal identity (cmux-devbox-boot):
  // TERM_PROGRAM=cmux and no Ghostty version (the daemon stamps cmux's own
  // TERM_PROGRAM_VERSION on each pane). The bake still records its Ghostty pin.
  `pid=$(pgrep -f 'cmux-tui server [s]tart' | head -1) && tr '\\0' '\\n' < /proc/$pid/environ > /tmp/daemon-env && grep -qx TERM=xterm-256color /tmp/daemon-env && grep -qx TERM_PROGRAM=cmux /tmp/daemon-env && ! grep -q '^TERM_PROGRAM_VERSION=' /tmp/daemon-env && test "$(cat /etc/cmux/ghostty-version)" = ${devboxGhosttyVersion()} && rm -f /tmp/daemon-env && echo daemon-terminal-identity-ok`,
  devboxTerminfoCheckCommand,
  `sudo -n -u ${DEVBOX_WORK_USER} env -i HOME=${DEVBOX_WORK_HOME} TERM=xterm-256color PATH=/usr/bin:/bin sh -c 'tput setaf 8 | od -An -tx1 | tr -d " \\n"' | grep -qx 1b5b33383b353b386d && echo work-user-terminfo-ok`,
  "grep -qx 'unset TERMINFO' /etc/profile.d/cmux-terminfo.sh && grep -qx 'export TERMINFO_DIRS=/etc/terminfo:' /etc/profile.d/cmux-terminfo.sh && echo terminfo-search-path-ok",
  `shadow=$(mktemp -d) && mkdir -p "$shadow/.terminfo" && tic -x -o "$shadow/.terminfo" /etc/cmux/terminfo.src && sudo -n -u ${DEVBOX_WORK_USER} env -i HOME="$shadow" USER=${DEVBOX_WORK_USER} TERM=xterm-256color PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -lc 'test -z "$TERMINFO" && test "$TERMINFO_DIRS" = /etc/terminfo: && test "$(tput setaf 8 | od -An -tx1 | tr -d " \\n")" = 1b5b33383b353b386d && infocmp -x xterm-256color | head -1 | grep -q /etc/terminfo/ && tput -T screen-256color colors | grep -qx 256' && rm -rf "$shadow" && echo terminfo-shadow-resistant`,
  `docker --version && sudo -n -u ${DEVBOX_WORK_USER} docker ps >/dev/null && echo docker-ok`,
  // Home hygiene: nothing root-owned in the work user's home, ble.sh's
  // fallback state dir writable, the legal-notice marker present, and two
  // real interactive logins as the work user print nothing from ble.sh or
  // the shell (a `bash -c` probe would not load ble.sh at all).
  `[ "$(find ${DEVBOX_WORK_HOME} -not -user ${DEVBOX_WORK_USER} | wc -l)" = 0 ] && echo home-owned-by-work-user`,
  // ble.sh uses a boot-scoped /tmp runtime root instead of the transient
  // XDG runtime directory. Keep that root present while the durable shell
  // runs, then prove the caller's XDG value remains independent. Each wait
  // polls up to 30 s: a fixed 3 s/1 s sleep lost the race on a loaded bake VM
  // (rebake runs 45897047683 and 45920283687 attempt 2).
  `runtime_probe=$(mktemp -d /tmp/cmux-blesh-runtime-probe.XXXXXX) && chown ${DEVBOX_WORK_USER}:${DEVBOX_WORK_USER} "$runtime_probe" && sudo -n -u ${DEVBOX_WORK_USER} env -i HOME=${DEVBOX_WORK_HOME} USER=${DEVBOX_WORK_USER} TERM=xterm-256color XDG_RUNTIME_DIR="$runtime_probe" CMUX_BLESH_RUNTIME_SENTINEL="$runtime_probe/sentinel" PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -c 'set -eu; wait_for() { n=0; until "$@"; do n=$((n+1)); if [ "$n" -ge 120 ]; then echo "timed out after 30 s waiting for: $*"; tmux -L blesh-runtime-probe capture-pane -pt login || true; tmux -L blesh-runtime-probe kill-server 2>/dev/null || true; exit 1; fi; sleep 0.25; done; }; tmux -L blesh-runtime-probe new-session -d -s login -x 120 -y 30; wait_for test -d "/tmp/cmux-blesh-runtime-$(id -u)/blesh"; tmux -L blesh-runtime-probe send-keys -t login "printf CMUX_BLESH_RUNTIME_OK > \\\"$CMUX_BLESH_RUNTIME_SENTINEL\\\"" Enter; wait_for test -s "$CMUX_BLESH_RUNTIME_SENTINEL"; tmux -L blesh-runtime-probe kill-server' && test -s "$runtime_probe/sentinel" && rm -rf "$runtime_probe" && echo blesh-runtime-dir-isolated`,
  // Not cosmetic: cmux-tui refuses to store its Noise identity under a group-
  // or other-writable ancestor, and the daemon's state dir lives in this home.
  // Ubuntu's user-private-group umask (002) is what puts it there.
  `[ "$(find ${DEVBOX_WORK_HOME} -type d \\( -perm -g+w -o -perm -o+w \\) | wc -l)" = 0 ] && [ "$(sudo -n -u ${DEVBOX_WORK_USER} sh -c umask)" = 0022 ] && echo home-perms-ok`,
  "[ \"$(stat -c %a /usr/local/share/blesh/state.d)\" = 1777 ] && [ \"$(stat -c %a /usr/local/share/blesh/cache.d)\" = 1777 ] && echo blesh-dirs-ok",
  `test -f ${DEVBOX_WORK_HOME}/.cache/motd.legal-displayed && test -f /root/.cache/motd.legal-displayed && test -f /etc/skel/.cache/motd.legal-displayed && echo legal-notice-silenced`,
  ...[1, 2].map((run) =>
    `sudo -n -u ${DEVBOX_WORK_USER} env -i HOME=${DEVBOX_WORK_HOME} USER=${DEVBOX_WORK_USER} TERM=xterm-256color PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -c 'tmux -L vprobe${run} new-session -d -s login -x 120 -y 30 && i=0 && pane="" && while [ $i -lt 120 ]; do pane="$(tmux -L vprobe${run} capture-pane -pt login)"; printf "%s\\n" "$pane" | grep -q "λ" && break; sleep 0.25; i=$((i+1)); done; sleep 1; pane="$(tmux -L vprobe${run} capture-pane -pt login)"; tmux -L vprobe${run} kill-server 2>/dev/null; printf "%s\\n" "$pane" | grep -iE "ble\\.sh|bleopt|ble-face|denied|not found|WARRANTY${run > 1 ? "|updating tput" : ""}" && { printf "%s\\n" "$pane"; exit 1; }; printf "%s\\n" "$pane" | grep -q "@cmux" && printf "%s\\n" "$pane" | grep -q "λ" && echo work-user-login-silent-${run}'`,
  ),
  // The devshell chain lives in the per-user rc files (after Ubuntu's own
  // PS1), never in /etc/bash.bashrc, so it loads once and the cmux prompt wins.
  `grep -q '/etc/cmux/bashrc' ${DEVBOX_WORK_HOME}/.bashrc && grep -q '/etc/cmux/bashrc' /etc/skel/.bashrc && ! grep -q '/etc/cmux/bashrc' /etc/bash.bashrc && echo devshell-sourced-once`,
  // The login banner is cmux's and offline.
  "run-parts /etc/update-motd.d | grep -q 'persistent cloud VM' && ! run-parts /etc/update-motd.d | grep -qi 'ubuntu.com' && test ! -s /etc/motd && echo motd-ok",
  // ble.sh tput-cache seeds are readable by the work user and land in its
  // XDG cache verbatim on first shell, so no login prints the tput notice.
  "[ \"$(find /etc/cmux/blesh-cache-seed -not -perm -o+r | wc -l)\" = 0 ] && test -s /etc/cmux/blesh-cache-seed/blesh/*/term.xterm-ghostty && echo blesh-seeds-readable",
  `sudo -n -u ${DEVBOX_WORK_USER} env -i HOME=${DEVBOX_WORK_HOME} USER=${DEVBOX_WORK_USER} TERM=xterm-256color PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -c 'rm -rf ~/.cache/blesh; tmux -L seed new-session -d -s s -x 100 -y 24 "env TERM=xterm-256color bash -i" && sleep 3; tmux -L seed kill-server 2>/dev/null; cmp ~/.cache/blesh/*/term.xterm-256color /etc/cmux/blesh-cache-seed/blesh/*/term.xterm-256color' && echo blesh-cache-seeded`,
  `echo '${shaOf("cmux-motd")}  /etc/update-motd.d/00-cmux' | sha256sum -c -`,
  "cat /etc/cmux/tool-versions",
  "cat /etc/cmux/image-stamp",
];

// The machine is `cmux`, not the base's `freestyle-vm`
// (services/vms/images/identity.ts): the shared check covers the static and
// live hostname, $HOSTNAME, the loopback alias, sudo, the host-key comment
// and the residue audit; on top of that, the prompt a person sees in a real
// pty names the machine for both accounts, and the journal of this boot knows
// no other name (the bake started it over). The pty probes wait on a
// readiness signal, not a delay: the shell's own PROMPT_COMMAND signals a tmux
// channel each time it is about to draw a prompt, and after an Enter the
// second signal means the first prompt line is fully on screen.
const IDENTITY_CHECKS: readonly string[] = [
  devboxIdentityCheckCommand(),
  `env TERM=xterm-256color PROMPT_COMMAND='tmux -L idroot wait-for -S prompt' tmux -L idroot new-session -d -s login -x 120 -y 30 && timeout 20 tmux -L idroot wait-for prompt && tmux -L idroot send-keys -t login Enter && timeout 20 tmux -L idroot wait-for prompt && pane="$(tmux -L idroot capture-pane -pt login)"; tmux -L idroot kill-server 2>/dev/null; printf '%s\n' "$pane" | grep -q 'root@${DEVBOX_HOSTNAME} in' && echo root-prompt-names-${DEVBOX_HOSTNAME}`,
  `sudo -n -u ${DEVBOX_DESKTOP_USER} env -i HOME=${DEVBOX_DESKTOP_HOME} USER=${DEVBOX_DESKTOP_USER} TERM=xterm-256color PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin PROMPT_COMMAND='tmux -L iduser wait-for -S prompt' bash -c 'tmux -L iduser new-session -d -s login -x 120 -y 30 && timeout 20 tmux -L iduser wait-for prompt && tmux -L iduser send-keys -t login Enter && timeout 20 tmux -L iduser wait-for prompt && pane="$(tmux -L iduser capture-pane -pt login)"; tmux -L iduser kill-server 2>/dev/null; printf "%s\n" "$pane" | grep -q "${DEVBOX_DESKTOP_USER}@${DEVBOX_HOSTNAME} in" && echo user-prompt-names-${DEVBOX_HOSTNAME}'`,
  `[ "$(journalctl -b -o json --no-pager 2>/dev/null | jq -r '._HOSTNAME // empty' | sort -u | tr '\n' ' ')" = '${DEVBOX_HOSTNAME} ' ] && echo journal-host-${DEVBOX_HOSTNAME}`,
];

type Exec = (cmd: string, timeoutMs?: number) => Promise<{ exitCode: number; output: string }>;

async function runChecks(label: string, checks: readonly string[], exec: Exec): Promise<boolean> {
  let ok = true;
  for (const cmd of checks) {
    const r = await exec(cmd);
    if (r.exitCode !== 0) ok = false;
    console.log(
      `  $ ${cmd}\n    exit=${r.exitCode}\n    ${r.output.trim().split("\n").join("\n    ")}`,
    );
  }
  console.log(ok ? `[${label}] ALL CHECKS PASSED` : `[${label}] CHECKS FAILED`);
  return ok;
}

/**
 * Waits for the baked daemon to answer on its own. Nothing is installed or
 * started here: a machine the driver creates gets exactly this treatment
 * (vms.create, then the Mac dials), so this is the contract being verified.
 * Returns the milliseconds from the call until the session answered.
 */
async function waitForBakedDaemon(provider: string, exec: Exec): Promise<number> {
  const t0 = Date.now();
  for (let attempt = 0; attempt < 45; attempt += 1) {
    const status = await exec(cmuxTuiRunCommand(`server status --session ${CMUX_TUI_SESSION}`), 30_000);
    if (status.exitCode === 0) return Date.now() - t0;
    await new Promise((resolve) => setTimeout(resolve, 1000));
  }
  throw new Error(`${provider}: baked cmux-tui daemon did not come up by itself`);
}

const provider = process.argv[2] ?? "";
const image = process.argv[3] ?? "";
if (!image) {
  throw new Error("usage: bun scripts/verify-devbox-image.ts freestyle <snapshot-id> [--expect-kind desktop|base] [--strict-clone-identity]");
}
// Machine id and random state per clone: reported always, failing only with
// --strict-clone-identity until the bind step regenerates the machine id
// (plans/cmux-next/vm-image.md, "Production promotion").
const strictCloneIdentity = process.argv.includes("--strict-clone-identity");
// Prototype runs name their sandboxes (for example cmuxnp-dev-verify) so they
// are told apart from production machines on a shared provider account.
const verifyName = process.env.CMUX_DEVBOX_VERIFY_NAME?.trim() || "cmux-devbox-verify";
// The caller's belief about the image (promote-devbox-image.ts derives it from
// --no-desktop). The stamp baked into the image is the truth; a mismatch fails
// the verification so a base image is never promoted as the desktop default.
const expectKindIndex = process.argv.indexOf("--expect-kind");
const expectKind = expectKindIndex === -1 ? undefined : process.argv[expectKindIndex + 1];
if (expectKind !== undefined && expectKind !== "desktop" && expectKind !== "base") {
  throw new Error(`--expect-kind: expected desktop or base, got ${expectKind ?? "(nothing)"}`);
}
let pass = false;

if (provider === "freestyle") {
  console.log(`===== freestyle (snapshot ${image}, public platform) =====`);
  const apiKey = process.env.FREESTYLE_API_KEY;
  const stackToken = process.env.FREESTYLE_STACK_ACCESS_TOKEN;
  const teamId = process.env.FREESTYLE_TEAM_ID;
  const baseUrl = process.env.FREESTYLE_API_URL?.trim() || undefined;
  const fs = apiKey
    ? new Freestyle({ apiKey, baseUrl })
    : stackToken && teamId
      ? new Freestyle({ stackAccessToken: stackToken, teamId, baseUrl })
      : (() => {
          throw new Error("set FREESTYLE_API_KEY, or FREESTYLE_STACK_ACCESS_TOKEN + FREESTYLE_TEAM_ID");
        })();
  // Creates require an explicit firewall; outbound only, like the driver's
  // private-network machines. Nothing here needs inbound.
  const firewall = { rules: [{ action: "allow" as const, source: {}, destination: { public: true as const } }] };
  const execFor = (vm: Awaited<ReturnType<typeof fs.vms.create>>["vm"]): Exec => async (cmd, timeoutMs = 120_000) => {
    // Login bash for the mise shims; Freestyle guest exec has an empty HOME.
    const wrapped = `bash -lc 'export HOME="$\{HOME:-$(getent passwd $(id -u) | cut -d: -f6)\}"; export PATH="/opt/mise/shims:$\{PATH\}"; ${cmd.replace(/'/g, `'\\''`)}'`;
    // The 0.2 API defaults to uid 1000; the driver runs everything as root.
    const r = await vm.exec({ command: wrapped, timeoutMs: Math.min(timeoutMs, 300_000), linuxUser: "root" });
    return {
      exitCode: r.statusCode ?? 124,
      output: `${r.stdout ?? ""}${r.stderr ?? ""}`,
    };
  };
  type Started = Awaited<ReturnType<typeof fs.vms.create>>;
  const deleteStarted = async (started: Started) => {
    await started.vm.delete();
    console.log(`deleted ${started.vmId}`);
  };
  // A machine whose guest stops answering before its daemon does is
  // Freestyle's fault: it is deleted and a fresh one started.
  const t0 = Date.now();
  const first = await startAnsweringVm(
    "vm start",
    () => fs.vms.create({ snapshotId: image, displayName: verifyName, firewall }),
    (started) => waitForBakedDaemon("freestyle", execFor(started.vm)),
    deleteStarted,
  );
  const { vm, vmId } = first.vm;
  console.log(`provisioned ${vmId} (${((Date.now() - t0) / 1000).toFixed(1)}s with its daemon's first answer)`);
  try {
    const exec = execFor(vm);
    const daemonMs = first.ready;
    console.log(`baked daemon answered ${daemonMs} ms after the first probe (${Date.now() - t0} ms after create)`);
    const settled = await exec(devboxWaitForDaemonCommand(), 200_000);
    if (settled.exitCode !== 0) throw new Error(`baked daemon never reached its listener: ${settled.output.slice(-500)}`);
    // cmux-machine-health resumed parked: no pass in the clone's first seconds,
    // its timer waiting on the housekeeping re-arm (cmux-devbox-boot), which
    // is scheduled to start it.
    const healthResume = await exec(DEVBOX_MACHINE_HEALTH_RESUME_COMMAND, 30_000);
    const healthResumeProblems = devboxMachineHealthResumeProblems(healthResume.output);
    console.log(`  $ machine-health at resume\n    ${(healthResumeProblems.join("\n") || healthResume.output.trim()).split("\n").join("\n    ")}`);
    // The baked binary must be the pin the bake resolved and recorded in
    // /etc/cmux/cmux-tui-pin (that is the image's contract; the manifest entry
    // carries the same commit). The live files.cmux.com pin moves with every
    // cmux-tui release, so drift from it is reported, not failed: a new pin
    // reaches machines through a rebake.
    const bakedPin = await exec("cat /etc/cmux/cmux-tui-pin", 30_000);
    const [bakedSha, bakedCommit] = bakedPin.output.trim().split(/\s+/);
    if (bakedPin.exitCode !== 0 || !/^[0-9a-f]{64}$/.test(bakedSha ?? "")) {
      throw new Error(`image carries no readable /etc/cmux/cmux-tui-pin: ${bakedPin.output.slice(-300)}`);
    }
    const pin = await exec(`printf '%s  %s\\n' ${bakedSha} ${DEVBOX_WORK_HOME}/.cmux/bin/cmux-tui | sha256sum -c >/dev/null 2>&1 && echo baked-pin-ok`, 30_000);
    if (pin.exitCode !== 0) {
      // Name what replaced the baked file: its digest, size, mtime and build,
      // the folders beside it, and any self-update the clone ran on its own.
      const bin = `${DEVBOX_WORK_HOME}/.cmux/bin/cmux-tui`;
      const why = await exec(
        [
          `ls -l --time-style=full-iso ${bin} ${DEVBOX_WORK_HOME}/.local/bin/ ${DEVBOX_WORK_HOME}/.cmux/bin/ 2>&1`,
          `sha256sum "$(readlink -f ${bin})" 2>&1; stat -c 'size=%s mtime=%y' "$(readlink -f ${bin})" 2>&1`,
          `${bin} --version 2>&1 | head -2`,
          `ls -la ${DEVBOX_WORK_HOME}/.acpmux/ 2>&1 | head -30`,
          `XDG_RUNTIME_DIR=/run/user/${DEVBOX_WORK_UID} setpriv --reuid=${DEVBOX_WORK_UID} --regid=${DEVBOX_WORK_UID} --init-groups systemctl --user list-timers --all --no-pager 2>&1 | head -15`,
          `journalctl --no-pager -o short-iso _UID=${DEVBOX_WORK_UID} 2>/dev/null | grep -iE 'self-update|acpmux-update|cmux-tui (updated|replaced)|installed' | tail -25`,
          `journalctl --no-pager -o short-iso 2>/dev/null | grep -iE 'acpmux-update' | tail -15`,
        ].join("; echo ---; "),
        60_000,
      );
      throw new Error(
        `baked cmux-tui does not match the pin recorded at bake time (${bakedSha} ${bakedCommit}):\n${why.output.slice(-6000)}`,
      );
    }
    const live = await resolveCmuxTuiSource("freestyle");
    console.log(
      live.sha256 === bakedSha
        ? `cmux-tui pin: ${bakedCommit} (${bakedSha.slice(0, 12)}…), the current files.cmux.com pin`
        : `cmux-tui pin: baked ${bakedCommit} (${bakedSha.slice(0, 12)}…); files.cmux.com now pins ${live.commit} (${live.sha256.slice(0, 12)}…), a rebake picks it up`,
    );
    // An idle machine must not wake: the terminal host's main thread (the warm
    // template terminal) stays under a small bound of voluntary context
    // switches over a quiet minute. Runs before the agent and desktop checks,
    // which start processes of their own.
    const idle = await exec(devboxIdleWakeupCheckCommand(), 180_000);
    console.log(`  $ idle-wakeup check\n    exit=${idle.exitCode}\n    ${idle.output.trim().split("\n").join("\n    ")}`);
    const idleOk = idle.exitCode === 0;
    let cloneIdentityOk = true;
    // A second machine from the same memory snapshot must mint its own
    // identity; a shared one would let every machine impersonate every other.
    const { vm: second } = await startAnsweringVm(
      "second vm start",
      () => fs.vms.create({ snapshotId: image, displayName: `${verifyName}-2`, firewall }),
      (started) => waitForBakedDaemon("freestyle", execFor(started.vm)),
      deleteStarted,
    );
    try {
      const exec2 = execFor(second.vm);
      const settled2 = await exec2(devboxWaitForDaemonCommand(), 200_000);
      if (settled2.exitCode !== 0) throw new Error(`second machine's daemon never reached its listener: ${settled2.output.slice(-500)}`);
      const digest = `cat ${REMOTE_IDENTITY} ${MACHINE_SECRETS} | sha256sum | cut -c1-64`;
      const [a, b] = await Promise.all([exec(digest, 30_000), exec2(digest, 30_000)]);
      const digestA = a.output.trim();
      const digestB = b.output.trim();
      if (a.exitCode !== 0 || b.exitCode !== 0 || digestA.length !== 64 || digestB.length !== 64) {
        throw new Error(`could not read both daemon identities: ${a.output.slice(-200)} / ${b.output.slice(-200)}`);
      }
      if (digestA === digestB) {
        throw new Error(`two machines from ${image} share one daemon identity (${digestA.slice(0, 12)}…)`);
      }
      console.log(`daemon identity + machine secrets differ across machines: ${digestA.slice(0, 12)}… vs ${digestB.slice(0, 12)}…`);
      // The SSH host keys are per machine as well: cmux-devbox-boot regenerates
      // them on a clone, under the machine's own name.
      const hostKey = `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub | awk '{ print $2 }'`;
      const [keyA, keyB] = await Promise.all([exec(hostKey, 30_000), exec2(hostKey, 30_000)]);
      const fingerprintA = keyA.output.trim();
      const fingerprintB = keyB.output.trim();
      if (keyA.exitCode !== 0 || keyB.exitCode !== 0 || !fingerprintA.startsWith("SHA256:") || !fingerprintB.startsWith("SHA256:")) {
        throw new Error(`could not read both SSH host keys: ${keyA.output.slice(-200)} / ${keyB.output.slice(-200)}`);
      }
      if (fingerprintA === fingerprintB) {
        throw new Error(`two machines from ${image} share one SSH host key (${fingerprintA})`);
      }
      console.log(`SSH host keys differ across machines: ${fingerprintA.slice(7, 19)}… vs ${fingerprintB.slice(7, 19)}…`);
      // machine-id (journald, D-Bus) must be per machine too. boot_id is
      // reported for the record: memory-snapshot clones share it by design.
      // The random state is not compared here: by now both kernels have used
      // randomness, so their output differs even if the clones resumed with
      // one state; the reseed is proven at clone time, not by this read.
      const perMachine = "echo mid=$(cat /etc/machine-id 2>/dev/null); echo boot=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)";
      const [idA, idB] = await Promise.all([exec(perMachine, 30_000), exec2(perMachine, 30_000)]);
      const field = (output: string, key: string) => output.match(new RegExp(`^${key}=(\\S*)$`, "m"))?.[1] ?? "";
      const machineA = field(idA.output, "mid");
      const machineB = field(idB.output, "mid");
      const machineIdShared = !/^[0-9a-f]{32}$/.test(machineA) || !/^[0-9a-f]{32}$/.test(machineB) || machineA === machineB;
      const bootShared = field(idA.output, "boot") === field(idB.output, "boot");
      console.log(`machine-id ${machineIdShared ? "SHARED or unreadable" : "differs"} across machines (${machineA.slice(0, 8)}… vs ${machineB.slice(0, 8)}…); boot_id ${bootShared ? "shared" : "differs"}`);
      if (strictCloneIdentity && machineIdShared) cloneIdentityOk = false;
    } finally {
      await deleteStarted(second);
    }
    // The image stamp says which layers were baked; a desktop image must
    // pass the desktop contract, a base image must not carry a desktop.
    const stamp = await exec("cat /etc/cmux/image-stamp 2>/dev/null || true", 30_000);
    const desktop = /\bdesktop\b/.test(stamp.output);
    console.log(`image stamp: ${stamp.output.trim() || "(none)"} -> desktop checks ${desktop ? "on" : "off"}`);
    const stampKind = desktop ? "desktop" : "base";
    if (expectKind !== undefined && expectKind !== stampKind) {
      throw new Error(`image stamp says ${stampKind} but --expect-kind ${expectKind} was requested`);
    }
    pass = await runChecks("freestyle", [
      ...CHECKS,
      ...DAEMON_CHECKS,
      ...FREESTYLE_BASE_CHECKS,
      ...AGENT_LAUNCH_CHECKS,
      ...IDENTITY_CHECKS,
      ...(desktop
        ? desktopChecks()
        : [`test ! -e ${DEVBOX_DESKTOP_START_SCRIPT} && echo base-image-has-no-desktop`]),
    ], exec) && idleOk && cloneIdentityOk;
    // cmux-machine-health last: the re-arm also starts the other housekeeping
    // timers, whose overdue runs the quiet-resume check above must not see.
    // The re-arm starts the health timer (its service by hand, not its 10 min
    // wait), the timer runs a pass, one more pass reports no problem, and the
    // guard drop-ins apply (cmux-vm-image/machine-health.ts).
    const healthSmoke = await exec(`${DEVBOX_MACHINE_HEALTH_REARM_COMMAND}; ${machineHealthSmokeCommand(DEVBOX_WORK_USER)}`, 240_000);
    const healthProblems = [...healthResumeProblems, ...devboxMachineHealthRearmProblems(healthSmoke.output), ...machineHealthSmokeProblems(healthSmoke.output)];
    console.log(`  $ machine-health smoke\n    ${(healthProblems.join("\n") || healthSmoke.output.trim()).split("\n").join("\n    ")}`);
    const healthOk = healthProblems.length === 0;
    if (!healthOk) {
      // Run 45897047683 failed with only "one pass: exit 1, result timeout": the problem list
      // can't say which step of the pass ran past the unit's 45 s, or what else held the disk.
      const why = await exec(MACHINE_HEALTH_FAILURE_CONTEXT_COMMAND, 30_000);
      console.log(`  $ machine-health failure context\n    ${why.output.trim().split("\n").join("\n    ")}`);
    }
    pass = pass && healthOk;
    if (!idleOk) console.log("[freestyle] idle-wakeup check FAILED");
    if (!healthOk) console.log("[freestyle] machine-health check FAILED");
    if (!cloneIdentityOk) console.log("[freestyle] clone identity check FAILED (--strict-clone-identity)");
  } finally {
    await vm.delete();
    console.log(`deleted ${vmId}`);
  }
} else {
  throw new Error("usage: bun scripts/verify-devbox-image.ts freestyle <snapshot-id>");
}

if (!pass) process.exit(1);
