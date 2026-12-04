#!/usr/bin/env bun
/**
 * Build the cmux Cloud devbox Freestyle snapshot on the public platform
 * (freestyle@0.2.x; api.freestyle.sh) on top of the `freestyle/ubuntu` base,
 * plus the desktop layer (web/services/vms/images/devbox/desktop, ported
 * from the legacy cmux-devbox image): an openbox/TigerVNC desktop
 * with a tint2 dock, Ghostty, Chrome, Thunar, and noVNC on 6901.
 *
 * Usage:
 *   bun scripts/build-devbox-freestyle.ts <snapshot-slug> [--out <json>]
 *       [--replace-slug] [--no-desktop] [--keep-builder]
 *
 * Prints the bake result as JSON (and writes it to --out); the LAST stdout
 * line is `IMAGE_ID sh-…`. promote-devbox-image.ts drives this, verifies the
 * snapshot, and records the id in the manifest.
 *
 * Uses what the base already ships instead of replaying the container
 * Dockerfile's toolchain: `freestyle/ubuntu` comes with Node LTS under nvm
 * (symlinked into /usr/local/bin), Bun, Python 3.12, uv, Docker (running from
 * boot), git, jq, tmux, and an `ubuntu` user (uid 1000, passwordless sudo,
 * the API's default exec user and the SSH default), which the bake renames to
 * `cmux` and keeps as the machine's ONE work user. The bake adds the
 * chatmux-devbox devtools, gh, Chrome + cua-driver, the pinned coding agents
 * (`npm install -g` on the base's Node, so the exact Dockerfile pins replace
 * the base's copies), the ble.sh devshell, the agent-config generator, the
 * login banner, and the desktop. No mise, no extra users: `cmux` (uid 1000)
 * is the work user for terminals, agents, SSH, and the desktop session, and
 * the machine is renamed `cmux` so prompts read `cmux@cmux`.
 *
 * Auth: FREESTYLE_API_KEY (permanent key from the Freestyle dashboard or
 * `freestyle tokens create`), or FREESTYLE_STACK_ACCESS_TOKEN +
 * FREESTYLE_TEAM_ID for interactive use (mint via `npx freestyle login`).
 * FREESTYLE_API_URL overrides the edge.
 *
 * Snapshot slugs are unique per account and reassignable
 * (freestyle.vms.snapshots.update); the immutable sh-… id is still the
 * pointer the manifest pins. With --replace-slug the bake moves a taken slug
 * onto the new snapshot (the old holder keeps its data under its id);
 * without it a collision leaves the new snapshot slugless.
 *
 * Builder VM: freestyle/ubuntu-sm (2 vCPU / 4 GiB / 16 GB), the floor of
 * Freestyle's size ladder. VMs boot at their snapshot's size and resizing is
 * grow-only, so the bake happens once at the smallest shape and
 * derive-devbox-sizes.ts turns it into one snapshot per ladder size.
 * CMUX_FREESTYLE_BUILDER_SNAPSHOT overrides the base.
 * Outbound-only firewall; deleted whatever happens (unless --keep-builder).
 *
 * Daemon contract: the session daemon is cmux-tui (docs/cloud-cmux-tui-daemon.md).
 * The bake installs the pinned files.cmux.com build (sha256-verified, the same
 * install command the driver's attach-time heal uses) in the daemon user's home
 * and the cmux-tui-daemon systemd unit runs /usr/local/bin/cmux-devbox-boot,
 * which starts and supervises it. The bake proves the daemon answers on
 * [::]:1337, then parks it: a snapshot is a memory image, so a daemon left
 * running would give every machine the builder's Noise identity. The
 * supervisor binds the identity to the platform instance id (see the boot
 * script) and every machine created from the snapshot starts its own daemon,
 * with a fresh identity, within one supervisor tick of resume. The driver
 * (web/services/vms/drivers/freestyle.ts) therefore runs no install, start, or
 * readiness exec at create; it writes the model-plane env file and returns.
 * The unit binds the listener dual-stack (CMUX_TUI_REMOTE_WS_BIND=[::]:1337)
 * because the driver routes attaches to a private VPC address by default and
 * to the stable public IPv6 for legacy public-network machines. The daemon
 * itself drops to the work user, so every terminal pane is a non-root shell
 * with passwordless sudo and coding agents start.
 *
 * Desktop contract (web/services/vms/images/desktop.ts, desktop/start-vnc.sh):
 * RFB 5901 loopback, noVNC 6901, run as `cmux` by the cmux-desktop systemd
 * unit, which publishes DISPLAY and the accessibility bus at
 * /run/cmux-desktop/env for every other shell (/etc/cmux/desktop-env.sh). The
 * desktop packages, files and the Ghostty .deb come from the Dockerfile
 * (devbox-image-common.ts reads them), so the container recipe and this bake
 * cannot drift.
 *
 * Identity contract (web/services/vms/images/identity.ts): the machine is
 * `cmux`, not the base's `freestyle-vm`. The first step after the inventory
 * sets the static and live hostname, the 127.0.1.1 alias in /etc/hosts, and
 * regenerates the SSH host keys under that name; the last step before the
 * stamp re-checks all of it plus a whole-word residue audit, and the cleanup
 * starts the journal over so a machine's log begins under its own name. The
 * provider's `freestyle-vms` agent, units, and resolver drop-in stay: the
 * exec/fs API runs on them.
 */
import { Freestyle } from "freestyle";
import { fileURLToPath } from "node:url";
import { VM_GUEST_MODEL_PLANE_ENV_PATH, renderVmGuestModelPlaneEnvFile, vmGuestModelPlaneEnv } from "../services/coderouter/vmGuestEnv";
import { guestResourceReporterInstallCommand } from "../services/vms/guestResourceReporter";
import { guestBrowserInstallCommand } from "../services/vms/guestBrowser";
import { guestCliDistributionCommand } from "../services/vms/guestCliDistribution";
import { GUEST_CMUX_SHIM, GUEST_CMUX_SHIM_PATH } from "../services/vms/guestCli";
import {
  CMUX_TUI_LAYOUT_MARKER_PATH,
  CMUX_TUI_SESSION,
  CMUX_TUI_HOOK_PROVIDERS,
  cmuxTuiHooksReadyCommand,
  cmuxTuiInstallCommand,
  cmuxTuiServiceInstallCommand,
  cmuxTuiPinCheckCommand,
  cmuxTuiRunCommand,
  requireCmuxTuiAcpmux,
  resolveCmuxTuiSource,
} from "../services/vms/drivers/cmuxTuiDaemon";
import {
  retryFreestyleOverload,
  isFreestyleTransient,
  devboxBakeStepBudgetMs,
  devboxDaemonUnit,
  CMUX_TUI_STATE_IMAGE_PATH,
  CMUX_TUI_STATE_MOUNT_HELPER_PATH,
  CMUX_TUI_STATE_RESERVATION_MARKER_PATH,
  CMUX_TUI_STATE_RESERVATION_BYTES,
  DEVBOX_DESKTOP_INSTALLS,
  devboxTerminfoInstallCommand,
  DEVBOX_INSTANCE_ID_COMMAND,
  bakeMetadata,
  bakePreflight,
  devboxAgentPins,
  devboxBubblewrapInstallCommand,
  devboxBubblewrapSha256,
  devboxBubblewrapUrl,
  devboxBubblewrapVersion,
  devboxAgentDesktopInstallCommand,
  devboxAgentDesktopSha256,
  devboxAgentDesktopUrl,
  devboxAgentDesktopVersion,
  devboxCuaDriverVersion,
  devboxDesktopPackages,
  devboxFileBytes,
  devboxGhosttyDebSha256,
  devboxGhosttyDebUrl,
  devboxGhosttyVersion,
  devboxIdentityCheckCommand,
  devboxIdentityInstallCommand,
  devboxJournalResetCommand,
  devboxParkDaemonCommand,
  devboxSettleBeforeSnapshotCommand,
  devboxClaudeBakeStateResetCommand,
  devboxClaudeTeamOnboardingCheckCommand,
  devboxClaudeSettingsDefaultsCommand,
  devboxWorkUserCmuxConfigDirCommand,
  DEVBOX_MACHINE_HEALTH_PARKED_COMMAND,
  devboxPrepareTemplateTerminalCommand,
  devboxSnapshotClockCommand,
  devboxTeamKindDefaultCommand,
  devboxWaitForDaemonCommand,
  cmuxTuiWebsocketSmokeCommand,
  emitBakeResult,
  hasFlag,
  manifestEntrySkeleton,
} from "./devbox-image-common";
import {
  DEVBOX_WORK_HOME,
  DEVBOX_WORK_USER,
  devboxWorkUserSetupCommand,
} from "../services/vms/images/workUser";
import {
  DEVBOX_DESKTOP_DISPLAY,
  DEVBOX_DESKTOP_ENV_FILE,
  DEVBOX_DESKTOP_NOVNC_PORT,
  DEVBOX_DESKTOP_RFB_PORT,
  DEVBOX_DESKTOP_RUNTIME_DIR,
  DEVBOX_DESKTOP_START_SCRIPT,
  DEVBOX_DESKTOP_SUPERVISOR,
  DEVBOX_DESKTOP_UNIT,
} from "../services/vms/images/desktop";
import { DEVBOX_HOSTNAME } from "../services/vms/images/identity";
import {
  METADATA_GUARD_FILE,
  METADATA_GUARD_UNIT,
  metadataGuardEnableCommand,
  metadataGuardRules,
  metadataGuardUnit,
} from "../services/vms/images/metadataGuard";
import { machineHealthBakeCommand, machineHealthFiles } from "./cmux-vm-image/machine-health";
import { detachedExec } from "./cmux-vm-image/detached-exec";

const apiKey = process.env.FREESTYLE_API_KEY;
const stackToken = process.env.FREESTYLE_STACK_ACCESS_TOKEN;
const teamId = process.env.FREESTYLE_TEAM_ID;
const baseUrl = process.env.FREESTYLE_API_URL?.trim() || undefined;
const fs = (() => {
  if (apiKey) return new Freestyle({ apiKey, baseUrl });
  if (stackToken && teamId) return new Freestyle({ stackAccessToken: stackToken, teamId, baseUrl });
  throw new Error("set FREESTYLE_API_KEY, or FREESTYLE_STACK_ACCESS_TOKEN + FREESTYLE_TEAM_ID");
})();

const slug = process.argv[2];
if (!slug || slug.startsWith("--")) {
  throw new Error("usage: bun scripts/build-devbox-freestyle.ts <snapshot-slug> [--out <json>] [--replace-slug] [--no-desktop] [--keep-builder]");
}
if (!/^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?$/.test(slug) || slug.includes("--")) {
  throw new Error(`snapshot slug ${slug} must be 1–63 chars of [a-z0-9-] with no leading, trailing, or repeated hyphens`);
}
const withDesktop = !hasFlag("--no-desktop");
const keepBuilder = hasFlag("--keep-builder");
const replaceSlug = hasFlag("--replace-slug");

const preflight = bakePreflight({ desktop: withDesktop });
// Resolved before the builder exists so an outage, or a release file no trusted key signed,
// fails the bake for free: the daemon and hook come from the baked commit's verified
// release.json (resolveCmuxTuiSource), never from latest/manifest.json.
const cmuxTuiSource = await resolveCmuxTuiSource("freestyle");
// Every Cloud machine ships acpmux (cloud-subagents-DESIGN.md B9): refuse the bake before it
// creates a VM when the pinned build has no acpmux.
requireCmuxTuiAcpmux(cmuxTuiSource, `https://files.cmux.com/cmux-tui/${cmuxTuiSource.commit}/release.json`);
console.log(
  `cmux-tui ${cmuxTuiSource.commit.slice(0, 12)}: signed release verified (cmux-tui ${cmuxTuiSource.size} bytes); acpmux sha256 ${cmuxTuiSource.acpmuxSha256!.slice(0, 12)}…${cmuxTuiSource.acpmuxSize ? "" : " (from manifest.json until the release file lists acpmux)"}`,
);

// A step that hangs past its budget fails the bake. Steps run detached
// (short polls), so the exec API's 300 s cap does not bound them; a
// downloading step gets longer (devboxBakeStepBudgetMs).
const STEP_TIMEOUT_MS = 300_000;

// Per-exec env (the API replays it into every step). The base's login PATH
// puts the nvm bin dir first; /usr/local/bin carries the same tools as
// symlinks, so this is what a non-login shell sees too.
const BUILD_ENV = {
  PATH: "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
  DEBIAN_FRONTEND: "noninteractive",
  LANG: "C.UTF-8",
};

/**
 * The work user: the base's uid-1000 account renamed to `cmux`, so the API and
 * SSH default, the desktop session, and the terminals the cmux-tui daemon
 * opens are all the same non-root account.
 */
const WORK_USER = DEVBOX_WORK_USER;
const WORK_HOME = DEVBOX_WORK_HOME;

const instanceIdCommand = DEVBOX_INSTANCE_ID_COMMAND;

const builderSnapshot = process.env.CMUX_FREESTYLE_BUILDER_SNAPSHOT?.trim() || "freestyle/ubuntu-sm";
const { vm, vmId } = await retryFreestyleOverload("vm start", () => fs.vms.create({
  snapshotId: builderSnapshot,
  displayName: `cmux-devbox-builder ${slug}`,
  firewall: { rules: [{ action: "allow", source: {}, destination: { public: true } }] },
}));
console.log(`builder VM ${vmId} (base ${builderSnapshot}, desktop=${withDesktop})`);

async function deleteBuilder(): Promise<void> {
  if (keepBuilder) {
    console.log(`--keep-builder: leaving ${vmId} running`);
    return;
  }
  await vm.delete().catch((error: unknown) => console.warn(`builder delete failed: ${String(error)}`));
}

// Freestyle guest exec starts with an EMPTY $HOME; restore it before every
// step (npm and the installers all read it).
const HOME_PREFIX = 'export HOME="${HOME:-$(getent passwd $(id -u) | cut -d: -f6)}"';

let stepIndex = 0;
async function step(label: string, command: string): Promise<void> {
  const t0 = Date.now();
  const budgetMs = Math.max(STEP_TIMEOUT_MS, devboxBakeStepBudgetMs(command));
  // Detached, with short polls (detached-exec.ts): one exec held open for a
  // long step is what run 45920283687 lost in media-apt, with no step named.
  let r: Awaited<ReturnType<typeof detachedExec>>;
  try {
    r = await detachedExec(vm, command, {
      dir: `/var/tmp/cmux-bake-steps/${String(++stepIndex).padStart(3, "0")}-${label}`,
      budgetMs,
      env: BUILD_ENV,
      prefix: HOME_PREFIX,
      // The 0.2 API's default guest user is uid 1000 (the work user). Every
      // build step writes to /usr/local and /etc, so the bake runs as root.
      linuxUser: "root",
    });
  } catch (error) {
    console.error(`STEP FAILED [${label}] ${String(error)} (${((Date.now() - t0) / 1000).toFixed(1)}s)`);
    await deleteBuilder();
    process.exit(1);
  }
  const secs = ((Date.now() - t0) / 1000).toFixed(1);
  if (r.code !== 0) {
    const why = r.code === 124 || r.code === 137 ? ` (its ${budgetMs / 1000} s budget ran out)` : "";
    console.error(`STEP FAILED [${label}] status=${r.code}${why} (${secs}s)`);
    console.error("stdout:", r.stdout.slice(-3000));
    console.error("stderr:", r.stderr.slice(-3000));
    await deleteBuilder();
    process.exit(1);
  }
  const tail = r.stdout.trim().split("\n").slice(-3).join(" | ");
  console.log(`ok [${label}] ${secs}s :: ${tail}`);
}

/**
 * Ship a checked-in template file into the guest. The fs API writes as root,
 * atomically and sha256-verified, so no base64 smuggling through exec; the
 * mode is explicit because the API defaults new files to 0600.
 */
async function put(source: string, target: string, mode = 0o644): Promise<void> {
  const t0 = Date.now();
  await vm.fs.writeFile(target, devboxFileBytes(source), { mode });
  console.log(`put ${source} -> ${target} (${(mode).toString(8)}) ${((Date.now() - t0) / 1000).toFixed(1)}s`);
}

// The devshell chain goes into the per-user rc files, not /etc/bash.bashrc:
// bash sources the system file BEFORE ~/.bashrc, and Ubuntu's stock ~/.bashrc
// sets its own PS1, which would clobber the cmux prompt. Per-user only also
// loads ble.sh exactly once per shell (the container Dockerfile appends to
// both because its homes are shadowed by volumes at runtime).
const rcFiles = ["/etc/skel/.bashrc", "/root/.bashrc", `${WORK_HOME}/.bashrc`];
const pins = devboxAgentPins();
/**
 * A real interactive shell as the work user under a tmux pty (ble.sh refuses
 * `bash -c` and ttyless shells; `script` with a closed stdin is not a faithful
 * login either). Fails if the pane shows anything ble.sh or bash complained
 * about, the Ubuntu legal text, or (on the second run, once caches are seeded)
 * the tput-cache notice, and requires the cmux prompt. Runs as the work user
 * so nothing it creates is root-owned. Polls the pane for the prompt (up to
 * 20 s) instead of a fixed sleep: rebakes 45928043172 and 45937353738 read an
 * empty pane after a fixed 3 s while ble.sh was still loading.
 */
const interactiveShellProbe = (run: number): string =>
  `sudo -n -u ${WORK_USER} env -i HOME=${WORK_HOME} USER=${WORK_USER} TERM=xterm-256color PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -c 'tmux -L probe${run} new-session -d -s login -x 120 -y 30 || exit 1; t=0; while :; do sleep 0.5; t=$((t+1)); pane="$(tmux -L probe${run} capture-pane -pt login)"; printf "%s\\n" "$pane" | grep -q "λ" && break; [ $t -ge 40 ] && break; done; tmux -L probe${run} kill-server 2>/dev/null; printf "%s\\n" "$pane" | grep -iE "ble\\.sh|bleopt|ble-face|denied|not found|WARRANTY${run > 1 ? "|updating tput" : ""}" && { printf "%s\\n" "$pane"; exit 1; }; printf "%s\\n" "$pane" | grep -q "λ" || { printf "%s\\n" "$pane"; echo "no cmux prompt"; exit 1; }'`;

try {
  // TSC offsets can change across resized memory snapshots. Use the
  // hypervisor clock before snapshots so monotonic deadlines and auth time
  // survive migration; wall-clock resynchronization cannot repair timers.
  await step("snapshot-clock", devboxSnapshotClockCommand);
  await step(
    "base-inventory",
    `node --version && npm --version && bun --version && python3 --version && uv --version && docker --version && test -L /usr/local/bin/node && readlink /usr/local/bin/node | grep -q /usr/local/nvm/ && echo base-ok`,
  );

  // The machine's name, before anything records it (host keys, caches, the
  // daemon, the journal): see the identity contract in the header.
  await step("identity", devboxIdentityInstallCommand());

  // Then the account, before any layer writes into the home or names it: the
  // base's uid-1000 `ubuntu` becomes `cmux`, home moved with it, its NOPASSWD
  // policy rewritten. The prompt renders \u@\h, so with the name above this is
  // the other half of what a person reads on every line of every cmux
  // Cloud terminal.
  await step("work-user", devboxWorkUserSetupCommand());

  // The Dockerfile's devtools list.
  await step(
    "apt-devtools",
    "apt-get update -q && apt-get install -y --no-install-recommends git ripgrep build-essential curl ca-certificates unzip zip xz-utils zstd procps coreutils iproute2 openssh-client pkg-config locales jq fd-find fzf sqlite3 tmux less rsync file tree nano vim sudo util-linux e2fsprogs && locale-gen C.UTF-8 >/dev/null && rm -rf /var/lib/apt/lists/* && ln -sf $(command -v fdfind) /usr/local/bin/fd && echo 'LANG=C.UTF-8' > /etc/default/locale && fd --version && jq --version && fzf --version && sqlite3 --version && tmux -V",
  );

  // Muse needs the pinned upstream bubblewrap, rather than Ubuntu's 0.9.0.
  await step(
    "bubblewrap",
    devboxBubblewrapInstallCommand(devboxBubblewrapUrl(), devboxBubblewrapSha256(), devboxBubblewrapVersion()),
  );

  await step(
    "gh-cli",
    "curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /usr/share/keyrings/githubcli-archive-keyring.gpg && chmod go+r /usr/share/keyrings/githubcli-archive-keyring.gpg && echo \"deb [arch=$(dpkg --print-architecture) signed-by=/usr/share/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main\" > /etc/apt/sources.list.d/github-cli.list && apt-get update -q && apt-get install -y --no-install-recommends gh && rm -rf /var/lib/apt/lists/* && gh --version",
  );

  await step(
    "media-apt",
    "apt-get update -q && apt-get install -y --no-install-recommends ffmpeg imagemagick poppler-utils git-lfs xvfb xauth x11-utils xdotool fonts-dejavu-core fonts-liberation && rm -rf /var/lib/apt/lists/* && git lfs install --system --skip-repo && command -v Xvfb && command -v xdpyinfo && command -v xdotool && ffprobe -hide_banner -version >/dev/null && convert -version >/dev/null && command -v pdftotext",
  );

  await step(
    "chrome",
    "curl -fsSL -o /tmp/chrome.deb https://dl.google.com/linux/direct/google-chrome-stable_current_amd64.deb && apt-get update -q && apt-get install -y --no-install-recommends /tmp/chrome.deb && rm -f /tmp/chrome.deb && rm -rf /var/lib/apt/lists/* && google-chrome-stable --version",
  );

  await step("chrome-policy-dir", "mkdir -p /etc/opt/chrome/policies/managed");
  await put("chrome-managed-policy.json", "/etc/opt/chrome/policies/managed/cmux.json");
  await step(
    "chrome-policy",
    "jq -e '.DefaultSearchProviderSearchURL | test(\"duckduckgo\")' /etc/opt/chrome/policies/managed/cmux.json && echo 'export AGENT_BROWSER_EXECUTABLE_PATH=/usr/bin/google-chrome-stable' > /etc/profile.d/cmux-media.sh",
  );

  const cuaVersion = devboxCuaDriverVersion();
  await step(
    "cua-driver",
    `curl -fsSL https://cua.ai/driver/install.sh -o /tmp/cua-install.sh && CUA_DRIVER_RS_HOME=/opt/cua-driver CUA_DRIVER_RS_VERSION=${cuaVersion} CUA_DRIVER_BIN_DIR=/usr/local/bin CUA_DRIVER_NO_MODIFY_PATH=1 bash /tmp/cua-install.sh && rm -f /tmp/cua-install.sh && chmod -R a+rX /opt/cua-driver && cua-driver --version`,
  );

  // agent-desktop: the Dockerfile's pinned release archive (URL and SHA-256)
  // through the same install command (a test keeps them identical). It acts
  // on the desktop through /etc/cmux/desktop-env.sh, like cua-driver; the
  // verifier proves a snapshot of a desktop window.
  await step(
    "agent-desktop",
    devboxAgentDesktopInstallCommand(devboxAgentDesktopUrl(), devboxAgentDesktopSha256(), devboxAgentDesktopVersion()),
  );

  // Pinned coding agents on the base's Node: the exact Dockerfile pins
  // replace the base's own copies of claude/codex/opencode in nvm's global
  // node_modules, and every agent bin is symlinked into /usr/local/bin the
  // way the base does it, so non-login shells (daemon panes) find them too.
  await step(
    "agents",
    // The pin probes run AS the work user: an agent run as root with
    // its HOME leaves root-owned state dirs behind that break
    // ble.sh for every later login.
    `npm install -g --foreground-scripts ${pins.map((pin) => `'${pin.spec}'`).join(" ")} && nvm_bin="$(dirname "$(readlink -f /usr/local/bin/node)")" && ${pins.map((pin) => `ln -sfn "$nvm_bin/${pin.binary}" /usr/local/bin/${pin.binary}`).join(" && ")} && ${pins.map((pin) => `${pin.binary} --version`).join(" && ")} && ${pins.map((pin) => `sudo -n -u ${WORK_USER} env -i HOME=${WORK_HOME} USER=${WORK_USER} TERM=xterm bash -lc '${pin.binary} --version' | grep -F '${pin.version}'`).join(" && ")} && echo agents-pinned`,
  );

  // Claude Code machine policy. Fresh first-run answers are seeded below,
  // after the final public model-plane env exists; login and team-launch
  // paths use the same helper for any later fresh config home.
  await step(
    "claude-managed-settings",
    `mkdir -p /etc/claude-code && echo '{ "cleanupPeriodDays": 99999, "skipDangerousModePermissionPrompt": true }' > /etc/claude-code/managed-settings.json && node -e 'JSON.parse(require("fs").readFileSync("/etc/claude-code/managed-settings.json","utf8"))'`,
  );
  // codex managed defaults: folder trust for /root and the work HOME
  // (codex-managed.toml); cloned repos are trusted per launch by the codex()
  // wrapper in agent-config.sh.
  await step("codex-etc", "mkdir -p /etc/codex");
  await put("codex-managed.toml", "/etc/codex/managed_config.toml", 0o644);
  await step(
    "codex-managed-config",
    `python3 -c 'import tomllib; d = tomllib.load(open("/etc/codex/managed_config.toml", "rb")); assert d["projects"]["/root"]["trust_level"] == "trusted"; assert d["projects"]["${WORK_HOME}"]["trust_level"] == "trusted"'`,
  );

  // devshell replays the Dockerfile devshell + ble.sh tput cache bake (same
  // echo-fed seed shells and test -s guards; see ../services/vms/images/devbox/Dockerfile).
  // Cache seeds cover root and the work user (uid 1000).
  await step("cmux-etc", "mkdir -p /etc/cmux /etc/skel");
  // agent-config.sh keeps a caller's model-plane env only on an `owner` record (an absent or
  // team record is shared). The agent-config and agent-hooks checks below prove
  // that owner path before /etc/cmux/model-plane.env exists. The bake holds
  // `owner` through both checks, then writes the `team` boot default.
  await step("vm-kind-bake-owner", "echo owner > /etc/cmux/vm-kind && chmod 0644 /etc/cmux/vm-kind");
  await put("cmux-bashrc", "/etc/cmux/bashrc");
  await put("cmux-prompt.bash", "/etc/cmux/prompt.bash");
  await step("python-completion-dir", "mkdir -p /usr/local/share/bash-completion/completions");
  await put("cmux-python-completion.bash", "/usr/local/share/bash-completion/completions/python");
  await step(
    "python-completion",
    `for f in /usr/share/bash-completion/completions/python?* /usr/share/bash-completion/completions/pypy* /usr/share/bash-completion/completions/micropython; do if [ -e "$f" ]; then ln -sf python "/usr/local/share/bash-completion/completions/\${f##*/}"; fi; done && bash -n /usr/local/share/bash-completion/completions/python`,
  );
  await step("prompt-default-name", "echo cmux > /etc/cmux/vm-name");
  await put("seed-history", "/etc/cmux/seed-history");
  await put("cmux-terminfo.sh", "/etc/profile.d/cmux-terminfo.sh");
  await put("cmux-terminfo.src", "/etc/cmux/terminfo.src");
  await step("terminfo", devboxTerminfoInstallCommand);
  await step(
    "devshell",
    `curl -fsSL https://github.com/akinomyoga/ble.sh/releases/download/nightly/ble-nightly.tar.xz -o /tmp/ble.tar.xz && tar xJf /tmp/ble.tar.xz -C /tmp && rm -rf /usr/local/share/blesh && mv /tmp/ble-nightly /usr/local/share/blesh && rm -f /tmp/ble.tar.xz && test -f /usr/local/share/blesh/ble.sh && bash -n /etc/cmux/bashrc && ${rcFiles.map((rc) => `echo '[ -f /etc/cmux/bashrc ] && . /etc/cmux/bashrc' >> ${rc}`).join(" && ")} && echo 'set -g default-shell /bin/bash' >> /etc/tmux.conf && bash -ic 'head -2 $HOME/.bash_history' && mkdir -p /etc/cmux/blesh-cache-seed /tmp/blesh-seed-home && echo '[ -f /etc/cmux/bashrc ] && . /etc/cmux/bashrc' > /tmp/blesh-seed-home/.bashrc && for term in xterm-256color screen-256color tmux-256color linux xterm-ghostty; do echo 'ble-bind -m emacs -P >/dev/null; exit' | TERM="$term" HOME=/tmp/blesh-seed-home XDG_CACHE_HOME=/etc/cmux/blesh-cache-seed script -qec 'bash -i' /dev/null >/dev/null 2>&1 || true; done && rm -rf /tmp/blesh-seed-home && chmod -R a+rX /etc/cmux/blesh-cache-seed && test -s /etc/cmux/blesh-cache-seed/blesh/*/term.xterm-256color && test -s /etc/cmux/blesh-cache-seed/blesh/*/term.screen-256color && test -s /etc/cmux/blesh-cache-seed/blesh/*/term.tmux-256color && test -s /etc/cmux/blesh-cache-seed/blesh/*/term.linux && test -s /etc/cmux/blesh-cache-seed/blesh/*/term.xterm-ghostty && test -s /etc/cmux/blesh-cache-seed/blesh/*/keymap.emacs && mkdir -p /usr/local/share/blesh/cache.d/0 /usr/local/share/blesh/cache.d/1000 && chmod a+rwxt /usr/local/share/blesh/cache.d && cp /etc/cmux/blesh-cache-seed/blesh/*/term.* /etc/cmux/blesh-cache-seed/blesh/*/keymap.emacs /usr/local/share/blesh/cache.d/0/ && cp /etc/cmux/blesh-cache-seed/blesh/*/term.* /etc/cmux/blesh-cache-seed/blesh/*/keymap.emacs /usr/local/share/blesh/cache.d/1000/ && chmod 700 /usr/local/share/blesh/cache.d/0 /usr/local/share/blesh/cache.d/1000 && chown -R 1000:1000 /usr/local/share/blesh/cache.d/1000`,
  );

  await put("agent-config.sh", "/etc/cmux/agent-config.sh");
  await put("claude-onboarding.py", "/etc/cmux/claude-onboarding.py");
  // Agent sign-in launchers (Dockerfile parity): /usr/local/bin/<agent> is
  // /etc/cmux/<agent>, which resolves the team or own-login mode per launch
  // (agent-auth.sh) and execs /usr/local/libexec/cmux-<agent>-real. The base's
  // login PATH puts nvm's bin first, so its entries point at the launchers
  // too; otherwise login shells and execs would bypass them.
  await put("agent-auth.sh", "/etc/cmux/agent-auth.sh");
  for (const agent of ["claude", "codex", "opencode"]) await put(`cmux-${agent}`, `/etc/cmux/${agent}`, 0o755);
  await step("agent-launchers", 'sh -n /etc/cmux/agent-auth.sh && mkdir -p /usr/local/libexec && nvm_bin="$(dirname "$(readlink -f /usr/local/bin/node)")" && for a in claude codex opencode; do bash -n /etc/cmux/$a && ln -s "$(readlink -f /usr/local/bin/$a)" /usr/local/libexec/cmux-$a-real && test -f /usr/local/libexec/cmux-$a-real && rm -f /usr/local/bin/$a && chmod 755 /etc/cmux/$a && ln -s /etc/cmux/$a /usr/local/bin/$a && ln -sfn /etc/cmux/$a "$nvm_bin/$a" && $a --version >/dev/null || exit 1; done && sudo -n -u ' + WORK_USER + ' env -i HOME=' + WORK_HOME + ' USER=' + WORK_USER + ' TERM=xterm bash -lc \'for a in claude codex opencode; do test "$(readlink -f "$(type -P $a)")" = /etc/cmux/$a || exit 1; done\' && echo agent-launchers-on-login-path');
  await step(
    "agent-config",
    `bash -n /etc/cmux/agent-config.sh && echo '[ -f /etc/cmux/agent-config.sh ] && . /etc/cmux/agent-config.sh' > /etc/profile.d/cmux-agents.sh && ${rcFiles.map((rc) => `echo '[ -f /etc/cmux/agent-config.sh ] && . /etc/cmux/agent-config.sh' >> ${rc}`).join(" && ")} && rm -rf /tmp/agent-config-check && mkdir -p /tmp/agent-config-check && env HOME=/tmp/agent-config-check OPENAI_BASE_URL=https://example.invalid/v1 OPENAI_API_KEY=cmux-vm-edge-placeholder CMUX_CODEROUTER_URL=https://example.invalid ANTHROPIC_BASE_URL=https://example.invalid ANTHROPIC_API_KEY=cmux-vm-edge-placeholder CMUX_VM_ID=vm-check bash -lc 'true' && grep -q 'model_provider = "cmux"' /tmp/agent-config-check/.codex/config.toml && grep -q 'wire_api = "responses"' /tmp/agent-config-check/.codex/config.toml && grep -q 'supports_websockets = false' /tmp/agent-config-check/.codex/config.toml && grep -q "export OPENAI_API_KEY='cmux-vm-edge-placeholder'" /tmp/agent-config-check/.config/cmux/model-plane.env && grep -q "export ANTHROPIC_BASE_URL='https://example.invalid'" /tmp/agent-config-check/.config/cmux/model-plane.env && grep -q "export CMUX_VM_ID='vm-check'" /tmp/agent-config-check/.config/cmux/model-plane.env && [ "$(stat -c %a /tmp/agent-config-check/.config/cmux/model-plane.env)" = "600" ] && grep -qF '"apiKey": "e30.' /tmp/agent-config-check/.pi/agent/models.json && ! grep -q x-coderouter-route-token /tmp/agent-config-check/.pi/agent/models.json && ! grep -q crt_ /tmp/agent-config-check/.pi/agent/models.json && test ! -e /tmp/agent-config-check/.config/opencode/opencode.json && node -e 'const j = JSON.parse(require("fs").readFileSync("/tmp/agent-config-check/.claude.json","utf8")); if (!(j.hasCompletedOnboarding === true && j.bypassPermissionsModeAccepted === true && j.projects["/"].hasTrustDialogAccepted === true && Array.isArray(j.customApiKeyResponses.approved) && j.customApiKeyResponses.approved.includes("-vm-edge-placeholder"))) process.exit(1)' && [ "$(stat -c %a /tmp/agent-config-check/.claude.json)" = "600" ] && [ "$(env HOME=/tmp/agent-config-check bash -lc 'echo $CLAUDE_CODE_SANDBOXED:$IS_SANDBOX:$DISABLE_AUTOUPDATER')" = "1:1:1" ] && rm -rf /tmp/agent-config-check && test ! -e /root/.codex/config.toml && test ! -e /root/.pi/agent/models.json && test ! -e /root/.config/opencode/opencode.json && test ! -e ${WORK_HOME}/.codex/config.toml`,
  );

  // Login banner: pam_motd renders /etc/update-motd.d on SSH logins. The
  // stock Ubuntu scripts stay but go silent, Freestyle's static /etc/motd is
  // emptied, and the versions the banner prints are written once here (the
  // agent line straight from the Dockerfile pins) so login never runs a tool.
  await put("cmux-motd", "/etc/update-motd.d/00-cmux", 0o755);
  await step(
    "motd",
    `sh -n /etc/update-motd.d/00-cmux && for f in /etc/update-motd.d/*; do [ "$f" = /etc/update-motd.d/00-cmux ] || chmod -x "$f"; done && : > /etc/motd && echo '${pins.filter((pin) => pin.binary !== "agent-browser").map((pin) => `${pin.binary} ${pin.version}`).join(" · ")}' > /etc/cmux/tool-versions && echo "node $(node --version) · python $(python3 --version | awk '{print $2}') · bun $(bun --version) · uv $(uv --version | awk '{print $2}') · gh $(gh --version | head -1 | awk '{print $3}') · docker $(docker --version 2>/dev/null | awk '{print $3}' | tr -d ,)" >> /etc/cmux/tool-versions && cat /etc/cmux/tool-versions && run-parts /etc/update-motd.d | grep -q 'persistent cloud VM' && ! run-parts /etc/update-motd.d | grep -qi 'ubuntu.com' && echo motd-ok`,
  );

  if (withDesktop) {
    // Desktop + media stack (the Dockerfile's CMUX_IMAGE_DESKTOP_PACKAGES):
    // TigerVNC, openbox, tint2, Thunar, feh, noVNC + websockify, the
    // accessibility bus (at-spi2-core) and D-Bus, and the GL/Vulkan/xkb
    // libraries Ghostty and Chrome render with under Xvnc.
    await step(
      "desktop-apt",
      `apt-get update -q && apt-get install -y --no-install-recommends ${devboxDesktopPackages().join(" ")} && rm -rf /var/lib/apt/lists/* && { [ -e /usr/share/novnc/index.html ] || ln -s vnc.html /usr/share/novnc/index.html; } && command -v Xtigervnc && command -v vncconfig && command -v websockify && command -v openbox && command -v tint2 && command -v dbus-launch && command -v dbus-send && command -v gdbus && command -v feh && command -v thunar && { test -x /usr/libexec/at-spi-bus-launcher || test -x /usr/lib/at-spi2-core/at-spi-bus-launcher; }`,
    );

    // Ghostty: the Dockerfile's pinned community .deb for Ubuntu 24.04 (no
    // upstream .deb exists), verified against the Dockerfile's SHA-256 before
    // dpkg runs as root. libgl1-mesa-dri above is the software GL its
    // renderer uses.
    await step(
      "ghostty",
      `curl -fsSL -o /tmp/ghostty.deb ${devboxGhosttyDebUrl()} && echo '${devboxGhosttyDebSha256()}  /tmp/ghostty.deb' | sha256sum -c - && apt-get update -q && apt-get install -y --no-install-recommends /tmp/ghostty.deb && rm -rf /var/lib/apt/lists/* /tmp/ghostty.deb && ghostty +version | head -1`,
    );

    // Every desktop file, at the path the Dockerfile COPYs it to
    // (DEVBOX_DESKTOP_INSTALLS is the one map). Dock launchers and icons
    // live under /etc/cmux so the dock never depends on a distro's
    // /usr/share/applications or icon-theme layout.
    await step("desktop-dirs", "mkdir -p /etc/cmux/apps /etc/cmux/icons /usr/share/backgrounds/cmux");
    for (const install of DEVBOX_DESKTOP_INSTALLS) {
      await put(install.source, install.target, install.mode);
    }
    await step(
      "desktop-icons",
      "cp /opt/google/chrome/product_logo_128.png /etc/cmux/icons/google-chrome.png && cp \"$(find /usr/share/icons -name 'org.xfce.thunar.png' -path '*128*' | head -1)\" /etc/cmux/icons/thunar.png && cp \"$(find /usr/share/icons -name 'com.mitchellh.ghostty.png' -path '*128*' | head -1)\" /etc/cmux/icons/ghostty.png && test -s /etc/cmux/icons/thunar.png && test -s /etc/cmux/icons/ghostty.png && test -s /etc/cmux/icons/google-chrome.png",
    );

    // Bring the desktop up under systemd as the work user and prove the
    // contract. `systemctl enable --now` returns only once the Type=notify
    // unit has reported READY (start-vnc.sh: display accepting connections,
    // noVNC bound, session env published), so nothing here polls. Then: both
    // ports answer (RFB loopback-only), noVNC serves its client, the window
    // manager, dock, clipboard helper and accessibility bus run, the
    // wallpaper is on the root window, root can reach the display too (cmux
    // sessions run as root), exactly one desktop supervisor exists (systemd's;
    // cmux-devbox-boot must not start a second one under systemd), login
    // shells of both accounts inherit DISPLAY from the published env, the
    // work user's also the accessibility and session buses, and cua-driver's
    // doctor sees the display and the accessibility bus. The "First Run"
    // marker pre-accepts Chrome's first-run/ToS dialog (cmux-desktop-boot
    // re-asserts it on every boot).
    const desktopEnvLine = `'[ -f /etc/cmux/desktop-env.sh ] && . /etc/cmux/desktop-env.sh'`;
    /** One login shell as `user` (its own HOME, a clean PATH) running `command`. */
    const loginAs = (user: string, home: string, command: string): string =>
      `sudo -n -u ${user} env -i HOME=${home} USER=${user} TERM=xterm PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -lc '${command}'`;
    await step(
      "desktop-unit",
      [
        `bash -n ${DEVBOX_DESKTOP_START_SCRIPT} && sh -n ${DEVBOX_DESKTOP_SUPERVISOR} && sh -n /etc/cmux/desktop-env.sh`,
        `grep -q '^User=${WORK_USER}$' /etc/systemd/system/${DEVBOX_DESKTOP_UNIT}.service`,
        `grep -q '^RuntimeDirectory=${DEVBOX_DESKTOP_RUNTIME_DIR.replace("/run/", "")}$' /etc/systemd/system/${DEVBOX_DESKTOP_UNIT}.service`,
        `grep -q '^Type=notify$' /etc/systemd/system/${DEVBOX_DESKTOP_UNIT}.service && grep -q '^NotifyAccess=all$' /etc/systemd/system/${DEVBOX_DESKTOP_UNIT}.service`,
        `echo ${desktopEnvLine} > /etc/profile.d/cmux-desktop.sh`,
        ...rcFiles.map((rc) => `echo ${desktopEnvLine} >> ${rc}`),
        `mkdir -p ${WORK_HOME}/.config/google-chrome && touch '${WORK_HOME}/.config/google-chrome/First Run' && chown -R ${WORK_USER}:${WORK_USER} ${WORK_HOME}/.config`,
        `systemctl daemon-reload && systemctl enable --now ${DEVBOX_DESKTOP_UNIT} && systemctl is-active ${DEVBOX_DESKTOP_UNIT}`,
        `[ "$(systemctl show ${DEVBOX_DESKTOP_UNIT} -p Type --value)" = notify ] && [ "$(systemctl show ${DEVBOX_DESKTOP_UNIT} -p NotifyAccess --value)" = all ]`,
        `test -s ${DEVBOX_DESKTOP_ENV_FILE}`,
        `ss -tln | grep -q ':${DEVBOX_DESKTOP_RFB_PORT} ' && ss -tln | grep -q ':${DEVBOX_DESKTOP_NOVNC_PORT} '`,
        `ss -tln | grep ':${DEVBOX_DESKTOP_RFB_PORT} ' | grep -q '127.0.0.1:${DEVBOX_DESKTOP_RFB_PORT}'`,
        `curl -fsS http://127.0.0.1:${DEVBOX_DESKTOP_NOVNC_PORT}/ | grep -qi novnc`,
        `pgrep -u ${WORK_USER} -x 'Xvnc|Xtigervnc' >/dev/null && pgrep -u ${WORK_USER} -x openbox >/dev/null && pgrep -u ${WORK_USER} -x tint2 >/dev/null && pgrep -u ${WORK_USER} -x vncconfig >/dev/null && pgrep -u ${WORK_USER} -f at-spi-bus-launcher >/dev/null`,
        `[ "$(pgrep -u ${WORK_USER} -f ${DEVBOX_DESKTOP_SUPERVISOR} | wc -l)" = 1 ]`,
        `systemctl is-active ${DEVBOX_DESKTOP_UNIT}`,
        `runuser -u ${WORK_USER} -- env DISPLAY=${DEVBOX_DESKTOP_DISPLAY} xdpyinfo | grep dimensions`,
        `env DISPLAY=${DEVBOX_DESKTOP_DISPLAY} xdpyinfo >/dev/null`,
        `env DISPLAY=${DEVBOX_DESKTOP_DISPLAY} xprop -root _XROOTPMAP_ID | grep -q 0x`,
        `grep -q "^export DISPLAY='${DEVBOX_DESKTOP_DISPLAY}'$" ${DEVBOX_DESKTOP_ENV_FILE} && grep -q '^export AT_SPI_BUS_ADDRESS=' ${DEVBOX_DESKTOP_ENV_FILE} && grep -q '^export AT_SPI_BUS=' ${DEVBOX_DESKTOP_ENV_FILE}`,
        `[ "$(env -i HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -lc 'echo "$DISPLAY"')" = "${DEVBOX_DESKTOP_DISPLAY}" ]`,
        `[ -z "$(env -i HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin bash -lc 'echo "$DBUS_SESSION_BUS_ADDRESS"')" ]`,
        `[ "$(${loginAs(WORK_USER, WORK_HOME, 'echo "$DISPLAY"')})" = "${DEVBOX_DESKTOP_DISPLAY}" ]`,
        loginAs(WORK_USER, WORK_HOME, 'test -n "$DBUS_SESSION_BUS_ADDRESS" && test -n "$AT_SPI_BUS_ADDRESS"'),
        `${loginAs(WORK_USER, WORK_HOME, "cua-driver doctor")} > /tmp/cua-doctor.txt 2>&1; cat /tmp/cua-doctor.txt; grep -q 'X11 connection: connected' /tmp/cua-doctor.txt && grep -q 'AT-SPI: bus address present' /tmp/cua-doctor.txt && ! grep -q 'accessibility bus not reachable' /tmp/cua-doctor.txt && rm -f /tmp/cua-doctor.txt`,
        "echo desktop-ok",
      ].join(" && "),
    );
  }

  // Re-assert the work user's private-directory permissions before the daemon
  // first writes its identity: cmux-tui refuses a group- or other-writable
  // ancestor of its auth dir, and every layer above this ran shells as that
  // user. The umask is already 022 (devboxWorkUserSetupCommand), so this is a
  // guard, not a repair.
  await step(
    "home-perms",
    `find ${WORK_HOME} -type d -exec chmod g-w,o-w {} + && [ "$(find ${WORK_HOME} -type d \\( -perm -g+w -o -perm -o+w \\) | wc -l)" = 0 ] && [ "$(sudo -n -u ${WORK_USER} sh -c umask)" = 0022 ] && echo home-perms-ok`,
  );

  // The pinned cmux-tui build, installed with the driver's own command so the
  // bake and the attach-time heal can never disagree about path or digest.
  console.log(`cmux-tui pin: commit ${cmuxTuiSource.commit} sha256 ${cmuxTuiSource.sha256.slice(0, 12)}…`);
  await step("cmux-tui-install", cmuxTuiInstallCommand(cmuxTuiSource));
  // Keep the guest daemon alive across logout and image resume. This writes
  // the same canonical user unit as `acpmux host setup`, then enables it once
  // the binary and its state home are present.
  // The work user's ~/.config/cmux exists before the daemon starts, so no later
  // step makes a folder on the way to its harness sources: that reloads the
  // catalog, whose model probe starts Claude (devboxWorkUserCmuxConfigDirCommand).
  await step("cmux-config-dir", devboxWorkUserCmuxConfigDirCommand());
  await step("acpmux-service", cmuxTuiServiceInstallCommand());
  await step(
    "cmux-tui-pin",
    `${cmuxTuiPinCheckCommand(cmuxTuiSource)} && mkdir -p /etc/cmux && printf '%s %s\n' ${cmuxTuiSource.sha256} ${cmuxTuiSource.commit} > /etc/cmux/cmux-tui-pin && cat /etc/cmux/cmux-tui-pin`,
  );

  // The runtime VM path must not upload or install guest integration. These
  // files are immutable image assets: create only allocates the image, while
  // the boot supervisor starts the daemon and the reporter unit.
  await step("guest-cli-directory", "mkdir -p /usr/local/libexec");
  await vm.fs.writeFile(GUEST_CMUX_SHIM_PATH, GUEST_CMUX_SHIM, { mode: 0o755 });
  await step(
    "guest-cli-integration",
    `mkdir -p /usr/local/libexec && ${guestBrowserInstallCommand()} && ${guestCliDistributionCommand()} && chmod 0755 ${GUEST_CMUX_SHIM_PATH} && test -x ${GUEST_CMUX_SHIM_PATH} && ${guestCliDistributionCommand(true)} && echo guest-cli-integration-ok`,
  );
  await step("guest-resource-reporter", guestResourceReporterInstallCommand());

  // The install above also wrote the work user's Claude Code and Codex hooks
  // (cmux-tui agent hook install), so a Stop, permission request, or question
  // in either agent reaches the daemon journal and the owner's Mac as a
  // notification with no per-machine setup. Prove the four artifacts and that
  // the daemon user's own status verb agrees; then prove the two writers of
  // ~/.codex/config.toml compose: hooks first (bake), then the provider block
  // agent-config.sh adds at the first login that sees a boot env, with the
  // trust state intact and the result still one TOML document.
  await step(
    "agent-hooks",
    [
      cmuxTuiHooksReadyCommand(),
      `${cmuxTuiRunCommand(`--json agent hook status ${CMUX_TUI_HOOK_PROVIDERS.join(" ")}`)} > /tmp/hook-status.json`,
      `node -e 'const r = JSON.parse(require("fs").readFileSync("/tmp/hook-status.json","utf8")); const rows = r.providers || []; const by = Object.fromEntries(rows.map((p) => [p.provider, p])); for (const id of ${JSON.stringify([...CMUX_TUI_HOOK_PROVIDERS])}) { if (!by[id] || by[id].state !== "installed") { console.error(id, by[id]); process.exit(1); } }'`,
      `test "$(stat -c %U ${WORK_HOME}/.claude/settings.json ${WORK_HOME}/.codex/hooks.json ${WORK_HOME}/.codex/config.toml | sort -u)" = ${WORK_USER}`,
      `! grep -q '^model_provider = ' ${WORK_HOME}/.codex/config.toml`,
      `rm -rf /tmp/hook-merge-check && mkdir -p /tmp/hook-merge-check/.codex && cp ${WORK_HOME}/.codex/config.toml /tmp/hook-merge-check/.codex/config.toml`,
      `env HOME=/tmp/hook-merge-check OPENAI_BASE_URL=https://example.invalid/v1 OPENAI_API_KEY=cmux-vm-edge-placeholder CMUX_CODEROUTER_URL=https://example.invalid bash -lc 'true'`,
      `head -c 200 /tmp/hook-merge-check/.codex/config.toml | grep -q '^model_provider = "cmux"'`,
      `grep -q '^\\[hooks' /tmp/hook-merge-check/.codex/config.toml && grep -q '^\\[model_providers.cmux\\]' /tmp/hook-merge-check/.codex/config.toml`,
      `python3 -c 'import tomllib,sys; d = tomllib.load(open("/tmp/hook-merge-check/.codex/config.toml","rb")); assert d["model_provider"] == "cmux" and "hooks" in d and d["history"]["persistence"] == "save-all", d'`,
      `rm -rf /tmp/hook-merge-check /tmp/hook-status.json`,
      "echo agent-hooks-ok",
    ].join(" && "),
  );
  // The record every machine boots with (cmux-vm-kind-sync and the create replace it).
  // It comes after agent-hooks: that step's hook-merge login shell needs the
  // owner path too (a team record keeps no provider block).
  // On a team record a login shell keeps none of a caller's model-plane env
  // (cmux_prepare_shared_machine_model_env).
  await step(
    "vm-kind-default",
    devboxTeamKindDefaultCommand(),
  );

  // The Ghostty .deb pin, recorded for the acpmux daemon launch
  // (acpmuxPersonKey.ts); terminal panes carry cmux's own version.
  await step(
    "ghostty-version",
    `mkdir -p /etc/cmux && printf '%s\n' ${devboxGhosttyVersion()} > /etc/cmux/ghostty-version && cat /etc/cmux/ghostty-version`,
  );

  // The cmux-tui daemon supervisor + its systemd unit (see the header).
  const service = devboxDaemonUnit();
  await put("cmux-devbox-boot", "/usr/local/bin/cmux-devbox-boot", 0o755);
  await put("cmux-vm-kind-sync", "/usr/local/bin/cmux-vm-kind-sync", 0o755);
  await put("cmux-tui-state-mount", "/usr/local/bin/cmux-tui-state-mount", 0o755);
  await put("cmux-prompt-sync", "/usr/local/bin/cmux-prompt-sync", 0o755);
  await vm.fs.writeFile("/etc/systemd/system/cmux-tui-daemon.service", `${service}\n`, { mode: 0o644 });
  await vm.fs.writeFile(
    "/etc/systemd/system/cmux-prompt-sync.service",
    [
      "[Unit]",
      "Description=cmux Cloud prompt identity sync",
      "After=network-online.target cmux-tui-daemon.service",
      "Wants=network-online.target",
      "",
      "[Service]",
      "Type=simple",
      "ExecStart=/usr/local/bin/cmux-prompt-sync",
      "Restart=on-failure",
      "RestartSec=2",
      "",
      "[Install]",
      "WantedBy=multi-user.target",
    ].join("\n") + "\n",
    { mode: 0o644 },
  );
  // Quiet resume. Every machine is a memory-snapshot clone whose monotonic
  // clock jumps by the snapshot's age on resume, and the kernel would spend
  // the clone's first second (the New Machine critical path) printing a
  // workqueue-lockup report. The switch is runtime state, which the memory
  // snapshot carries into every clone and derived size; the tmpfiles line
  // re-applies it on a cold boot. Service watchdogs and housekeeping timers
  // are handled by cmux-devbox-boot's park branch, right before the snapshot.
  await step("snapshot-resume-dirs", "mkdir -p /etc/tmpfiles.d");
  await vm.fs.writeFile(
    "/etc/tmpfiles.d/cmux-snapshot-resume.conf",
    "# Clones resume with a monotonic clock jump; do not report a workqueue lockup.\nw- /sys/module/workqueue/parameters/watchdog_thresh - - - - 0\n",
    { mode: 0o644 },
  );
  await step(
    "snapshot-resume-quiet",
    "{ [ ! -e /sys/module/workqueue/parameters/watchdog_thresh ] || echo 0 > /sys/module/workqueue/parameters/watchdog_thresh; } && " +
      "echo snapshot-resume-quiet-ok",
  );
  // The metadata service for root only (services/vms/images/metadataGuard.ts),
  // loaded now so the snapshot carries it live, and at every cold boot by its unit.
  await vm.fs.writeFile(METADATA_GUARD_FILE, metadataGuardRules(), { mode: 0o644 });
  await vm.fs.writeFile(`/etc/systemd/system/${METADATA_GUARD_UNIT}`, metadataGuardUnit(), { mode: 0o644 });
  // Fails unless the work user is refused and root still reads the instance id.
  await step("metadata-guard", `out=$(${metadataGuardEnableCommand(WORK_USER)}) && echo "$out" && echo "$out" | grep -qx user_blocked=yes && echo "$out" | grep -qx root_reads=yes`);
  // Reserve one GiB inside the existing root disk for cmux-tui's state. The
  // image is fully allocated before it is mounted, then the daemon's existing
  // state (including the warm template host) is copied into it. This protects
  // SQLite/WAL writes when general-purpose files consume the rest of the disk
  // without changing the VM's provisioned disk size.
  await step(
    "cmux-tui-state-reservation",
    `sh -n ${CMUX_TUI_STATE_MOUNT_HELPER_PATH} && ${CMUX_TUI_STATE_MOUNT_HELPER_PATH} create ${WORK_HOME} ${WORK_USER} && mountpoint -q ${WORK_HOME}/.local/state/cmux-tui && [ "$(stat -c %s ${CMUX_TUI_STATE_IMAGE_PATH})" = ${CMUX_TUI_STATE_RESERVATION_BYTES} ] && printf 'cmux-tui-state-v1\\n' > ${CMUX_TUI_STATE_RESERVATION_MARKER_PATH} && chmod 0444 ${CMUX_TUI_STATE_RESERVATION_MARKER_PATH} && echo cmux-tui-state-reservation-ok`,
  );
  await step(
    "cmux-tui-daemon-unit",
    "sh -n /usr/local/bin/cmux-devbox-boot && rm -f /etc/cmux/bake-instance-id && mkdir -p /etc/systemd/system/multi-user.target.wants && ln -sf /etc/systemd/system/cmux-tui-daemon.service /etc/systemd/system/multi-user.target.wants/cmux-tui-daemon.service && systemctl daemon-reload && systemctl enable cmux-tui-daemon && systemctl restart cmux-tui-daemon && systemctl is-active cmux-tui-daemon",
  );
  await step(
    "cmux-prompt-sync-unit",
    "python3 -m py_compile /usr/local/bin/cmux-prompt-sync && systemctl daemon-reload && systemctl enable cmux-prompt-sync && systemctl is-enabled cmux-prompt-sync",
  );
  // Prove the daemon contract on the builder: the supervisor started the
  // daemon on its own, the session answers, and the listener is dual-stack.
  // Each condition is checked on its own, and a red names every one that
  // failed with what it saw, after the daemon's processes, listener and unit
  // log (the step keeps only the tail of stderr, so the summary prints last).
  const daemonStatus = cmuxTuiRunCommand(`server status --session ${CMUX_TUI_SESSION}`);
  await step(
    "cmux-tui-daemon-up",
    [
      `{ for i in $(seq 1 30); do ${daemonStatus} >/dev/null 2>&1 && grep -qi ':0539 ' /proc/net/tcp6 && break; sleep 1; done`,
      `fail=""`,
      `${daemonStatus} || fail="$fail server-status"`,
      `grep -qi ':0539 ' /proc/net/tcp6 || fail="$fail listener-1337-tcp6"`,
      `bound="$(cat /etc/cmux/daemon-instance-id 2>/dev/null)"; metadata="$(${instanceIdCommand})"; [ -n "$bound" ] && [ "$bound" = "$metadata" ] || fail="$fail instance-id(bound=$bound,metadata=$metadata)"`,
      `layout="$(cat ${CMUX_TUI_LAYOUT_MARKER_PATH} 2>/dev/null)"; [ "$layout" = user ] || fail="$fail layout($layout)"`,
      `users="$(ps -o user= -C cmux-tui | tr -d ' ' | sort -u | paste -sd, -)"; [ "$users" = ${WORK_USER} ] || fail="$fail daemon-user($users)"`,
      `if [ -n "$fail" ]; then ps -o pid=,ppid=,user=,comm=,args= -C cmux-tui -C exe | cut -c1-200 >&2; ss -ltnp 2>/dev/null | grep ':1337' >&2; systemctl status cmux-tui-daemon --no-pager -n 15 | cut -c1-200 >&2; echo "cmux-tui-daemon-up failed:$fail" | tee /dev/stderr; exit 1; fi`,
      `echo daemon-up-bound-to-builder; }`,
    ].join("; "),
  );
  // Wait after the daemon first reports ready, then exercise the real
  // WebSocket/Noise/RPC/PTY path before this machine can become a snapshot.
  await step("cmux-tui-ready", devboxWaitForDaemonCommand());
  await step("cmux-tui-websocket-smoke", cmuxTuiWebsocketSmokeCommand());
  // Create the warm template terminal the snapshot carries: one armed shell,
  // fully initialized and waiting at its first prompt. A clone's daemon adopts
  // its host process with fresh identity, so New Machine gets a live shell
  // without creating a workspace, terminal or PTY on its critical path.
  await step("cmux-tui-template-terminal", devboxPrepareTemplateTerminalCommand());
  // Let the daemon, first PTY and desktop settle before the memory snapshot.
  // Freestyle resumes the snapshot rather than replaying these startup steps.
  await step("cmux-tui-settle-before-snapshot", "sleep 30");
  // Park it (devboxParkDaemonCommand): the supervisor stops the daemon while
  // the machine's id equals the recorded bake id, and every per-machine file
  // is wiped except the template terminal's host record.
  await step("cmux-tui-daemon-park", devboxParkDaemonCommand());

  // cmux-machine-health (images/cmux-vm/machine-health), the same install as
  // the cmux VM image: the script's own `install --no-start` (the 60 s timer
  // enabled, not started; the guard drop-ins for login sessions, user.slice
  // and the work user's manager) and one check-only pass, so no fix and no
  // disk hygiene runs during the bake. Installed after the park, whose
  // park_housekeeping already ran: the timer stays stopped into the snapshot
  // and a clone starts it with the other HOUSEKEEPING_TIMERS
  // (DEVBOX_MACHINE_HEALTH_PARKED_COMMAND).
  for (const file of machineHealthFiles()) await vm.fs.writeFile(file.path, file.text, { mode: file.mode });
  await step("machine-health", machineHealthBakeCommand());

  await step(
    "ghost-text-smoke",
    "tmux new-session -d -s ghost -x 100 -y 24 && sleep 2 && tmux send-keys -t ghost cl && sleep 2 && tmux capture-pane -pt ghost | grep -o 'claude --dangerously-skip-permissions' | head -1; rc=$?; tmux kill-session -t ghost 2>/dev/null; tmux kill-server 2>/dev/null; test $rc -eq 0",
  );

  // Home hygiene, after every layer that could have touched the work user's
  // home: ble.sh needs a writable state dir (XDG state when it already
  // exists, else <blesh>/state.d/<uid>, which must be world-writable-sticky
  // like cache.d), nothing in the home may be root-owned, and Ubuntu's
  // pam_motd prints /etc/legal on every login (twice: sshd lists pam_motd
  // twice) until ~/.cache/motd.legal-displayed exists. Then prove two real
  // interactive logins as the work user are silent and ghost text works.
  await step(
    "home-hygiene",
    `mkdir -p /usr/local/share/blesh/state.d && chmod a+rwxt /usr/local/share/blesh/state.d && for h in ${WORK_HOME} /root /etc/skel; do mkdir -p "$h/.cache" "$h/.local/state" && touch "$h/.cache/motd.legal-displayed"; done && chown -R ${WORK_USER}:${WORK_USER} ${WORK_HOME} && find ${WORK_HOME} -type d -exec chmod g-w,o-w {} + && [ "$(find ${WORK_HOME} -not -user ${WORK_USER} | wc -l)" = 0 ] && ${interactiveShellProbe(1)} && ${interactiveShellProbe(2)} && sudo -n -u ${WORK_USER} env -i HOME=${WORK_HOME} USER=${WORK_USER} TERM=xterm-256color bash -c 'tmux -L bake new-session -d -s ghost -x 100 -y 24 && sleep 2 && tmux -L bake send-keys -t ghost cl && sleep 2 && tmux -L bake capture-pane -pt ghost | grep -o "claude --dangerously-skip-permissions" | head -1; rc=$?; tmux -L bake kill-server 2>/dev/null; exit $rc' && [ "$(find ${WORK_HOME} -not -user ${WORK_USER} | wc -l)" = 0 ] && echo home-hygiene-ok`,
  );

  // The model-plane env is the same bytes for every machine (an alias host the
  // edge routes per deployment), so it is baked and create writes nothing. It
  // goes in after every layer that opens a login shell: once it exists, any
  // shell materializes the harness configs, and the image must carry none.
  await vm.fs.writeFile(VM_GUEST_MODEL_PLANE_ENV_PATH, renderVmGuestModelPlaneEnvFile(vmGuestModelPlaneEnv()), { mode: 0o644 });
  await step("model-plane-env", `sh -n ${VM_GUEST_MODEL_PLANE_ENV_PATH} && grep -q "^export OPENAI_BASE_URL='https://" ${VM_GUEST_MODEL_PLANE_ENV_PATH} && ! grep -q crt_ ${VM_GUEST_MODEL_PLANE_ENV_PATH} && env -i HOME=/tmp/mp-check bash -c '. /etc/cmux/agent-config.sh; echo $OPENAI_BASE_URL' | grep -q '^https://' && rm -rf /tmp/mp-check && echo model-plane-env-baked`);
  // The identity survived every layer above, and none of them wrote the
  // provider's machine name anywhere the machine speaks for itself.
  await step("identity-final", devboxIdentityCheckCommand());
  // Stamp last: its presence tells the driver and the verifier every layer
  // above baked successfully, and which layers the image carries.
  await step(
    "image-stamp",
    `mkdir -p /etc/cmux && echo "cmux-devbox ${preflight.epoch}${withDesktop ? " desktop" : ""}" > /etc/cmux/image-stamp && cat /etc/cmux/image-stamp`,
  );

  // The journal starts over so a machine's log begins under its own name,
  // not with the base's boot as `freestyle-vm`.
  // The interactive bake probes above ran login shells for root and the work
  // user before the model-plane env was baked, so their ~/.claude.json seeds
  // lack the placeholder key approval, and a Claude any daemon path started in
  // team mode rewrote its team config with that one install's ids
  // (devboxClaudeBakeStateResetCommand). Replace those bake-owned seeds using
  // the final public model env, including Claude's isolated team config home.
  // (The static codex config those shells wrote
  // is the same bytes on every machine and stays; the verifier checks it.)
  await step("clean", `rm -rf /var/lib/apt/lists/* /root/.npm/_cacache ${WORK_HOME}/.npm/_cacache 2>/dev/null; ${devboxClaudeBakeStateResetCommand()}; ${devboxJournalResetCommand}; sync; true`);
  await step("claude-onboarding", `. ${VM_GUEST_MODEL_PLANE_ENV_PATH} && python3 -I /etc/cmux/claude-onboarding.py /root/.claude.json /root/.config/cmux/claude-team/.claude.json && sudo -n -u ${WORK_USER} env ANTHROPIC_API_KEY="$ANTHROPIC_API_KEY" python3 -I /etc/cmux/claude-onboarding.py ${WORK_HOME}/.claude.json ${WORK_HOME}/.config/cmux/claude-team/.claude.json && echo claude-onboarding-seeded`);
  await step("claude-settings-defaults", devboxClaudeSettingsDefaultsCommand());
  // After the bake's last shell: the timer is enabled but stopped and the
  // bake pass's files are gone, so a clone runs no pass until its re-arm.
  await step("machine-health-parked", DEVBOX_MACHINE_HEALTH_PARKED_COMMAND);
  // Last guest step before the snapshot; see devboxSettleBeforeSnapshotCommand.
  // The seeded Claude team configs are still the seed after the settle: nothing
  // started Claude on them during the bake (devboxClaudeTeamOnboardingCheckCommand).
  await step("settle-before-snapshot", `${devboxSettleBeforeSnapshotCommand()} && ${devboxClaudeTeamOnboardingCheckCommand()}`);
} catch (error) {
  console.error(`bake failed: ${String(error)}`);
  await deleteBuilder();
  process.exit(1);
}

// Snapshot slugless first (the sh-… id is the pointer), then attach the slug.
// A slug already held by another snapshot only moves with --replace-slug.
const displayName = `cmux devbox ${slug} (epoch ${preflight.epoch}, ${preflight.sha.slice(0, 10)})`;
// A server error on the snapshot ask is the provider's, not the image's: a
// bake whose every step passed was lost to one. Ask again; a snapshot a
// failed ask did make carries the cmux-devbox-ci-* name, so prune reaps it.
const snap = await retryFreestyleOverload("bake snapshot", () => vm.snapshot({ displayName }), 5 * 60_000, 15_000, isFreestyleTransient);
const snapshotId = snap.snapshotId;
console.log("SNAPSHOT_RESULT", JSON.stringify(snap));
if (!snapshotId) {
  await deleteBuilder();
  throw new Error("Freestyle snapshot response carried no snapshot id; do not pin this bake");
}
await deleteBuilder();
console.log(keepBuilder ? "builder kept" : "builder deleted");

let assignedSlug: string | null = null;
try {
  await fs.vms.snapshots.update(snapshotId, { slug });
  assignedSlug = slug;
} catch (error) {
  if (!replaceSlug) {
    console.warn(`slug ${slug} not assigned (${String(error).slice(0, 160)}); pass --replace-slug to move it. The id is the pointer.`);
  } else {
    const { snapshots } = await fs.vms.snapshots.list();
    const holder = snapshots.find((candidate) => candidate.slug === slug && candidate.id !== snapshotId);
    if (!holder) throw error;
    await fs.vms.snapshots.update(holder.id, { slug: "" });
    console.log(`slug ${slug} released from ${holder.id}`);
    await fs.vms.snapshots.update(snapshotId, { slug });
    assignedSlug = slug;
  }
}

const metadata = bakeMetadata(preflight, fileURLToPath(import.meta.url), withDesktop ? "desktop" : "base");
emitBakeResult({
  provider: "freestyle",
  imageId: snapshotId,
  slug: assignedSlug,
  builderSnapshot,
  desktop: withDesktop,
  manifestEntry: {
    ...manifestEntrySkeleton(
      "freestyle",
      `freestyle-${slug}`,
      snapshotId,
      "FREESTYLE_SANDBOX_SNAPSHOT",
      metadata,
      withDesktop
        ? `Devbox on the Freestyle public platform (api.freestyle.sh) from ${builderSnapshot}: the base's Node/Bun/Python/uv/Docker plus pinned agents, devtools, Chrome + cua-driver, ble.sh devshell, cmux login banner, and the desktop layer (openbox/TigerVNC 5901, noVNC 6901, Ghostty, Chrome, Thunar) run by the cmux-desktop systemd unit as ${WORK_USER}; ${WORK_USER} (uid 1000, NOPASSWD sudo) is the work user and the daemon's session user, so terminals are non-root; hostname ${DEVBOX_HOSTNAME} (static, live, 127.0.1.1 alias; SSH host keys regenerated under it; journal reset); baked cmux-tui daemon ${cmuxTuiSource.commit.slice(0, 10)}, identity bound to the instance id, no create-time bootstrap.`
        : `Devbox on the Freestyle public platform (api.freestyle.sh) from ${builderSnapshot}: the base's Node/Bun/Python/uv/Docker plus pinned agents, devtools, Chrome + cua-driver, ble.sh devshell, cmux login banner; ${WORK_USER} (uid 1000, NOPASSWD sudo) is the work user and the daemon's session user, so terminals are non-root; hostname ${DEVBOX_HOSTNAME} (static, live, 127.0.1.1 alias; SSH host keys regenerated under it; journal reset); baked cmux-tui daemon ${cmuxTuiSource.commit.slice(0, 10)}, identity bound to the instance id, no create-time bootstrap.`,
      withDesktop ? "desktop" : "base",
    ),
    cmuxTuiCommit: cmuxTuiSource.commit,
    cmuxTuiSha256: cmuxTuiSource.sha256,
  },
  next: `bun scripts/verify-devbox-image.ts freestyle ${snapshotId}`,
});
