import { afterAll, describe, expect, test as bunTest } from "bun:test";
import { concurrentTest as test } from "./helpers/concurrent-test";

declare const Bun: {
  readonly TOML: { parse(input: string): unknown };
};
import { spawn } from "node:child_process";
import { runChild } from "./helpers/run-child";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { createServer, type IncomingMessage, type ServerResponse } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  CMUX_TUI_PORT,
  CMUX_TUI_SESSION,
  cmuxTuiDaemonCommand,
  cmuxTuiLayoutSelector,
} from "../services/vms/drivers/cmuxTuiDaemon";
import {
  AGENT_PIN_ARGS,
  DEVBOX_SOURCE_SCHEMA,
  DEVBOX_TEMPLATE_FILES,
  CMUX_TUI_STATE_MOUNT_HELPER_PATH,
  CMUX_TUI_STATE_RESERVATION_MARKER_PATH,
  CMUX_TUI_STATE_RESERVATION_BYTES,
  CMUX_TUI_STATE_MAX_BYTES,
  agentPinDrift,
  devboxAgentPins,
  devboxAgentDesktopInstallCommand,
  devboxAgentDesktopSha256,
  devboxAgentDesktopUrl,
  devboxAgentDesktopVersion,
  DEVBOX_AGENT_DESKTOP_SNAPSHOT_PROBE,
  devboxBubblewrapInstallCommand,
  devboxBubblewrapSha256,
  devboxBubblewrapUrl,
  devboxBubblewrapVersion,
  devboxCuaDriverVersion,
  devboxGhosttyVersion,
  devboxWaitForDaemonCommand,
  devboxParkDaemonCommand,
  DEVBOX_MACHINE_HEALTH_PARKED_COMMAND,
  DEVBOX_MACHINE_HEALTH_REARM_COMMAND,
  DEVBOX_MACHINE_HEALTH_RESUME_COMMAND,
  DEVBOX_MACHINE_HEALTH_STOP_COMMAND,
  devboxBakedPayloads,
  devboxHousekeepingDelay,
  devboxMachineHealthRearmProblems,
  devboxMachineHealthResumeProblems,
  devboxSourceDigest,
  devboxSourceManifest,
  devboxTeamKindDefaultCommand,
  devboxClaudeBakeStateResetCommand,
  devboxClaudeTeamOnboardingCheckCommand,
  devboxClaudeTeamCloneCheckCommand,
  devboxWorkUserCmuxConfigDirCommand,
  devboxClaudeSettingsDefaultsCommand,
  devboxClaudeSettingsDefaultsCheckCommand,
  normalizedBakeScript,
  normalizedDockerfileInstructions,
  rewriteDevboxAgentPins,
  devboxDaemonUnit,
} from "../scripts/devbox-image-common";
import { DEVBOX_DESKTOP_USER } from "../services/vms/images/desktop";
import { hostUnit } from "../scripts/cmux-vm-image/host-agent";
import {
  DEVBOX_WORK_HOME,
  DEVBOX_WORK_UID,
  DEVBOX_WORK_USER,
  devboxWorkUserSetupCommand,
} from "../services/vms/images/workUser";
import { machineHealthBakeCommand, machineHealthSmokeCommand } from "../scripts/cmux-vm-image/machine-health";

// Contract tests for the shared cmux Cloud devbox image template
// (services/vms/images/devbox), consumed by build-devbox-freestyle.ts,
// which replays its steps over Freestyle exec. These pin the
// pieces other code depends on: the cmux-tui daemon contract each driver
// expects and the Dockerfile portability restrictions. The template IS the
// artifact, so it is pinned here rather than only exercised by a live bake.

const templateDir = path.join(import.meta.dirname, "../services/vms/images/devbox");
const scriptsDir = path.join(import.meta.dirname, "../scripts");
const read = (name: string) => readFileSync(path.join(templateDir, name), "utf8");
const readScript = (name: string) => readFileSync(path.join(scriptsDir, name), "utf8");

// Behavioral generator tests model an owner-only machine. The production
// script reads a root-owned kind file and deliberately fails closed when it is
// absent, so source a transformed fixture rather than the host's /etc state.
const agentConfigFixtureRoot = mkdtempSync(path.join(tmpdir(), "cmux-agent-config-owner-"));
const agentConfigFixtureKind = path.join(agentConfigFixtureRoot, "vm-kind");
const ownerAgentConfig = path.join(agentConfigFixtureRoot, "agent-config.sh");
writeFileSync(agentConfigFixtureKind, "owner\n");
writeFileSync(
  ownerAgentConfig,
  read("agent-config.sh")
    .replaceAll("/etc/cmux/vm-kind", agentConfigFixtureKind)
    .replaceAll("/etc/cmux/claude-onboarding.py", path.join(templateDir, "claude-onboarding.py")),
);
afterAll(() => rmSync(agentConfigFixtureRoot, { recursive: true, force: true }));

const dockerfile = read("Dockerfile");
const bashrc = read("cmux-bashrc");
const devboxBoot = read("cmux-devbox-boot");

// A throwaway local HTTP server standing in for the coderouter opencode
// config endpoint, and a shell run sourcing the generator against it.
const listen = (
  handler: (request: IncomingMessage, response: ServerResponse) => void,
): Promise<{ origin: string; close: () => Promise<void> }> =>
  new Promise((resolve, reject) => {
    const server = createServer(handler);
    server.on("error", reject);
    server.listen(0, "127.0.0.1", () => {
      const address = server.address() as AddressInfo;
      resolve({
        origin: `http://127.0.0.1:${address.port}`,
        close: () =>
          new Promise((done) => {
            server.close(() => done());
            server.closeAllConnections();
          }),
      });
    });
  });

// Process groups of sourceAgentConfig shells that have not been reaped. A
// test that times out never reaches its finally block, so the shells (and a
// writer they started) would outlive it and keep writing into a temp dir
// that is deleted later; afterEach kills every group still listed.
const liveAgentConfigGroups = new Set<number>();
const killAgentConfigGroup = (pid: number) => {
  try {
    process.kill(-pid, "SIGKILL");
  } catch {
    // The group is already gone.
  }
  liveAgentConfigGroups.delete(pid);
};
afterAll(() => {
  for (const pid of [...liveAgentConfigGroups]) killAgentConfigGroup(pid);
});

const sourceAgentConfig = (home: string, coderouterOrigin: string, fetchOpenCodeConfig = false, onFetchStarted?: () => void): Promise<void> =>
  new Promise((resolve, reject) => {
    const child = spawn("/bin/bash", ["-c", `. ${ownerAgentConfig}; ${fetchOpenCodeConfig ? "printf 'cmux-fetch-started\\n'; cmux_ensure_opencode_config" : ":"}`], {
      env: {
        ...process.env,
        HOME: home,
        OPENAI_BASE_URL: `${coderouterOrigin}/v1`,
        OPENAI_API_KEY: "cmux-vm-edge-placeholder",
        CMUX_CODEROUTER_URL: coderouterOrigin,
      },
      stdio: ["ignore", "pipe", "ignore"],
      detached: true,
    });
    if (child.pid !== undefined) liveAgentConfigGroups.add(child.pid);
    let output = "";
    let reportedStart = false;
    child.stdout.on("data", (data: Buffer) => {
      output += data.toString();
      if (!reportedStart && output.includes("cmux-fetch-started\n")) {
        reportedStart = true;
        onFetchStarted?.();
      }
    });
    child.on("error", reject);
    child.on("exit", (code) => {
      // Nothing the shell started may outlive it.
      if (child.pid !== undefined) killAgentConfigGroup(child.pid);
      code === 0 ? resolve() : reject(new Error(`agent-config.sh exited ${code}`));
    });
  });

describe("devbox image template", () => {
  test("the bake keeps the current store ahead of user-local acpmux", () => {
    const bake = readFileSync(path.join(scriptsDir, "cmux-vm-image/bake.ts"), "utf8");
    expect(bake).toContain('await L.step(vm, "acpmux-current-link", cmuxTuiImageAcpmuxLinkCommand());');
    expect(bake).toContain('await L.step(vm, "store-user-profile", storeUserProfilePathCommand());');
    expect(bake).toContain("return `${cmuxTuiLayoutSelector()} && ${cmuxTuiAcpmuxLinkCommand(`${CURRENT_BIN}/acpmux`, true)}`;");
    expect(bake).toContain('GITHUB_SHIM_DIR + ":" + CURRENT_BIN + \'${PATH:+:$PATH}"\'');
    expect(bake).not.toContain('PATH="${CURRENT_BIN}${"${PATH:+:$PATH}"}"');
  });

  test("template directory contains exactly the expected files", () => {
    expect(readdirSync(templateDir).sort()).toEqual([
      "Dockerfile",
      "README.md",
      "agent-auth.sh",
      "agent-config.sh",
      "chrome-managed-policy.json",
      "claude-onboarding.py",
      "cmux-bashrc",
      "cmux-claude",
      "cmux-codex",
      "cmux-devbox-boot",
      "cmux-motd",
      "cmux-opencode",
      "cmux-prompt-sync",
      "cmux-prompt.bash",
      "cmux-python-completion.bash",
      "cmux-terminfo.sh",
      "cmux-terminfo.src",
      "cmux-tui-state-mount",
      "cmux-vm-kind-sync",
      "codex-managed.toml",
      // The desktop layer (Freestyle only); pinned by vm-devbox-desktop.test.ts.
      "desktop",
      "seed-history",
    ]);
    // The bake scripts' preflight covers the same set (minus the README).
    expect([...DEVBOX_TEMPLATE_FILES].sort()).toEqual([
      "Dockerfile",
      "agent-auth.sh",
      "agent-config.sh",
      "chrome-managed-policy.json",
      "claude-onboarding.py",
      "cmux-bashrc",
      "cmux-claude",
      "cmux-codex",
      "cmux-devbox-boot",
      "cmux-motd",
      "cmux-opencode",
      "cmux-prompt.bash",
      "cmux-python-completion.bash",
      "cmux-terminfo.sh",
      "cmux-terminfo.src",
      "cmux-tui-state-mount",
      "cmux-vm-kind-sync",
      "codex-managed.toml",
      "seed-history",
    ]);
  });

  test("the Ghostty version panes announce comes from the .deb pin and is a release version", () => {
    expect(devboxGhosttyVersion()).toMatch(/^\d+\.\d+\.\d+$/);
    expect(devboxGhosttyVersion("ARG CMUX_IMAGE_GHOSTTY_DEB_URL=https://x/ghostty_1.2.3-0.ppa2_amd64_24.04.deb\n")).toBe("1.2.3");
    expect(() => devboxGhosttyVersion("ARG CMUX_IMAGE_GHOSTTY_DEB_URL=https://x/ghostty.deb\n")).toThrow(/ghostty_<x.y.z>/);
  });

  test("agent-config.sh carries the cmux workspace and terminal ids as usage headers", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-agent-config-origin-"));
    try {
      const run = (extraEnv: Record<string, string>) =>
        runChild("/bin/bash", ["-c", `. ${ownerAgentConfig}; printf '%s' "\${ANTHROPIC_CUSTOM_HEADERS-}"`], {
          env: {
            NODE_ENV: "test",
            PATH: process.env.PATH ?? "/usr/bin:/bin",
            HOME: home,
            OPENAI_BASE_URL: "https://coderouter.cmux.test/v1",
            OPENAI_API_KEY: "cmux-vm-edge-placeholder",
            CMUX_CODEROUTER_URL: "https://coderouter.cmux.test",
            ...extraEnv,
          },
        });
      expect((await run({})).stdout).toBe("");
      expect((await run({ CMUX_WORKSPACE_ID: "ws_abc" })).stdout).toBe("x-cmux-workspace-id: ws_abc");
      expect((await run({ CMUX_WORKSPACE_ID: "ws_abc", CMUX_SURFACE_ID: "sf_1" })).stdout).toBe(
        "x-cmux-workspace-id: ws_abc\nx-cmux-surface-id: sf_1",
      );
      expect((await run({ CMUX_WORKSPACE_ID: "ws_abc", ANTHROPIC_CUSTOM_HEADERS: "x-mine: 1" })).stdout).toBe("x-mine: 1");
      const codexConfig = readFileSync(path.join(home, ".codex", "config.toml"), "utf8");
      expect(codexConfig).toContain("[model_providers.cmux.env_http_headers]");
      expect(codexConfig).toContain('"x-cmux-workspace-id" = "CMUX_WORKSPACE_ID"');
      expect(codexConfig).toContain('"x-cmux-surface-id" = "CMUX_SURFACE_ID"');
      expect(codexConfig.indexOf("[model_providers.cmux.env_http_headers]")).toBeLessThan(codexConfig.indexOf("[history]"));
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("every shell file parses", async () => {
    for (const name of ["cmux-bashrc", "cmux-prompt.bash", "agent-config.sh", "cmux-terminfo.sh"]) {
      const result = await runChild("/bin/bash", ["-n", path.join(templateDir, name)]);
      expect({ name, status: result.status }).toEqual({ name, status: 0 });
    }
    for (const name of ["cmux-devbox-boot", "cmux-tui-state-mount", "cmux-motd"]) {
      const result = await runChild("sh", ["-n", path.join(templateDir, name)]);
      expect({ name, status: result.status }).toEqual({ name, status: 0 });
    }
  });

  test("reserves an isolated, preallocated cmux-tui state filesystem with bounded growth", () => {
    const mount = read("cmux-tui-state-mount");
    const freestyle = readScript("build-devbox-freestyle.ts");
    const upgrade = readScript("upgrade-fleet-cmux-tui.ts");
    expect(mount).toContain(`STATE_SIZE_BYTES=${CMUX_TUI_STATE_RESERVATION_BYTES}`);
    expect(mount).toContain(`STATE_MAX_BYTES=${CMUX_TUI_STATE_MAX_BYTES}`);
    expect(mount).toContain("grow_if_needed");
    expect(mount).toContain("STATE_LOCK=/var/lib/cmux/cmux-tui-state.lock");
    expect(mount).toContain("flock -x 9");
    expect(mount).toContain("losetup -c");
    expect(mount).toContain("resize2fs");
    expect(mount).toContain('resize2fs "$loop_device"');
    expect(mount).toContain("ensure_locked");
    expect(mount).toContain("ROOT_MIN_FREE_KB");
    expect(upgrade).toContain('writeFileCommand(`${runDir}/state-mount.sh`, stateMountScript)');
    expect(upgrade).toContain("CMUX_TUI_STATE_MOUNT_HELPER_PATH");
    expect(mount).toContain("fallocate -l \"$STATE_SIZE_BYTES\"");
    expect(mount).toContain("mkfs.ext4 -F -m 0");
    expect(mount).toContain("mount -o loop");
    expect(mount).toContain("[ -f \"$STATE_IMAGE\" ] || return 0");
    expect(read("cmux-devbox-boot")).toContain("cmux-tui state reservation is unavailable");
    expect(read("cmux-devbox-boot")).toContain(`STATE_RESERVATION_MARKER=${CMUX_TUI_STATE_RESERVATION_MARKER_PATH}`);
    expect(read("cmux-devbox-boot")).toContain("[ ! -x \"$STATE_MOUNT\" ] || [ ! -f \"$STATE_IMAGE\" ]");
    expect(freestyle).toContain(`await put("cmux-tui-state-mount", "${CMUX_TUI_STATE_MOUNT_HELPER_PATH}", 0o755);`);
    expect(freestyle).toContain('"cmux-tui-state-reservation"');
    expect(freestyle).toContain("stat -c %s ${CMUX_TUI_STATE_IMAGE_PATH}");
    expect(freestyle).toContain("printf 'cmux-tui-state-v1");
    expect(freestyle).toContain("> ${CMUX_TUI_STATE_RESERVATION_MARKER_PATH}");
    expect(mount).toContain('if [ -d "$state" ]; then');
    expect(mount).toContain('cp -a "$state/." "$seed/"');
    expect(mount).toContain('cp -a "$seed/." "$state/"');
    expect(mount).not.toContain('cp -a "$state/." "$seed/" 2>/dev/null || true');
    expect(mount).not.toContain('cp -a "$seed/." "$state/" 2>/dev/null || true');
    // The resource ladder remains the source of the VM's provisioned disk;
    // this fix must not smuggle in a larger storageMb or a new image size.
    expect(freestyle).not.toContain("storageMb: 65536");
    expect(freestyle).not.toContain("CMUX_VM_DISK_MB");
  });

  test("the login banner is cmux's, offline, and installed everywhere the base motd was", () => {
    const motd = read("cmux-motd");
    // The `cmux cloud` chevron logo, gradient and tagline. The motd is the
    // only copy now: the Swift CLI that also drew it was removed (#16174).
    expect(motd).toContain("persistent cloud VM");
    expect(motd).toContain("ready for coding agents");
    for (const rgb of ["0;212;255", "24;181;250", "48;150;245", "72;119;241", "96;88;239", "110;73;238", "124;58;237"]) {
      expect(motd).toContain(`38;2;${rgb}m`);
    }
    // Seeds are readable by the work user (the seed pass runs as root and
    // ble.sh creates its cache dir 0700), and Ghostty's TERM is seeded too.
    expect(dockerfile).toContain("chmod -R a+rX /etc/cmux/blesh-cache-seed");
    expect(readScript("build-devbox-freestyle.ts")).toContain("chmod -R a+rX /etc/cmux/blesh-cache-seed");
    expect(readScript("build-devbox-freestyle.ts")).toContain("linux xterm-ghostty; do");
    // Fast and offline: only baked files and cheap local commands.
    for (const forbidden of ["curl", "wget", "npm ", "claude --version", "apt"]) {
      expect({ forbidden, present: motd.includes(forbidden) }).toEqual({ forbidden, present: false });
    }
    // Same sections as `cmux welcome`: shortcuts and the links.
    expect(motd).toContain("Shortcuts");
    for (const line of ["New workspace", "Command palette", "Jump to latest unread", "https://cmux.com/docs", "https://discord.gg/xsgFEVrWCZ", "founders@manaflow.com"]) {
      expect(motd).toContain(line);
    }
    expect(dockerfile).toContain("COPY cmux-motd /etc/update-motd.d/00-cmux");
    const freestyleScript = readScript("build-devbox-freestyle.ts");
    expect(freestyleScript).toContain('"cmux-motd", "/etc/update-motd.d/00-cmux", 0o755');
    // The stock Ubuntu scripts stay in place but silent; the static motd is emptied.
    expect(freestyleScript).toContain("chmod -x");
    expect(freestyleScript).toContain(": > /etc/motd");
  });

  test("the Freestyle bake uses the base's toolchain and pins the agents on top of it", () => {
    // freestyle/ubuntu ships Node LTS under nvm (symlinked into /usr/local/bin),
    // Bun, Python 3.12, uv and Docker, plus its own copies of Claude Code,
    // Codex and OpenCode. The bake keeps that toolchain (no mise) and replaces
    // the agent copies with the exact Dockerfile pins via the base's npm, then
    // symlinks every agent bin into /usr/local/bin so non-login shells (daemon
    // panes) resolve them without a profile.
    const freestyleScript = readScript("build-devbox-freestyle.ts");
    expect(freestyleScript).not.toContain("mise.run");
    expect(freestyleScript).not.toContain("/opt/mise");
    expect(freestyleScript).toContain("readlink /usr/local/bin/node | grep -q /usr/local/nvm/");
    expect(freestyleScript).toContain("npm install -g --foreground-scripts");
    expect(freestyleScript).toContain('nvm_bin="$(dirname "$(readlink -f /usr/local/bin/node)")"');
    expect(freestyleScript).toContain('ln -sfn "$nvm_bin/${pin.binary}" /usr/local/bin/${pin.binary}');
    // The pins are proven from a clean login shell AS the work user during the
    // bake itself (probing as root with the work user's HOME leaves root-owned
    // state dirs that break ble.sh for every later login).
    expect(freestyleScript).toContain("sudo -n -u ${WORK_USER} env -i HOME=${WORK_HOME} USER=${WORK_USER} TERM=xterm bash -lc '${pin.binary} --version' | grep -F '${pin.version}'");
    // Home hygiene: single devshell source, ble.sh state dir, legal notice
    // silenced, home owned by the work user, two silent real logins.
    // Per-user rc files only: after Ubuntu's own PS1, and loaded once.
    expect(freestyleScript).toContain('const rcFiles = ["/etc/skel/.bashrc", "/root/.bashrc", `${WORK_HOME}/.bashrc`]');
    expect(freestyleScript).toContain("chmod a+rwxt /usr/local/share/blesh/state.d");
    expect(freestyleScript).toContain("motd.legal-displayed");
    expect(freestyleScript).toContain("chown -R ${WORK_USER}:${WORK_USER} ${WORK_HOME}");
    // The interactive probe is a real pty (tmux) as the work user and requires the cmux prompt.
    expect(freestyleScript).toContain("interactiveShellProbe(1)");
    expect(freestyleScript).toContain("interactiveShellProbe(2)");
    expect(freestyleScript).toContain('grep -q "λ"');
    expect(readScript("verify-devbox-image.ts")).toContain("work-user-login-silent-");
    expect(readScript("verify-devbox-image.ts")).toContain("home-owned-by-work-user");
    expect(readScript("verify-devbox-image.ts")).toContain("devshell-sourced-once");
    // The verifier checks both shell families without PATH help of its own.
    const verify = readScript("verify-devbox-image.ts");
    expect(verify).toContain("-login-pin-ok");
    expect(verify).toContain("-nonlogin-pin-ok");
    expect(verify).toContain("test ! -e /opt/mise");
  });

  test("ble.sh runtime files do not follow a transient XDG runtime directory", async () => {
    const directory = mkdtempSync(path.join(tmpdir(), "cmux-blesh-runtime-"));
    const blesh = path.join(directory, "blesh");
    const transientRuntime = path.join(directory, "transient-runtime");
    const bootRuntime = path.join(directory, "boot-runtime");
    mkdirSync(blesh);
    mkdirSync(transientRuntime);
    writeFileSync(path.join(blesh, "ble.sh"), [
      "BLE_VERSION=fixture",
      "BLE_RUNTIME_DIR=\"$XDG_RUNTIME_DIR\"",
      "bleopt() { mkdir -p \"$BLE_RUNTIME_DIR/blesh\"; printf ok > \"$BLE_RUNTIME_DIR/blesh/live\"; }",
      "ble-face() { :; }",
      "ble-bind() { :; }",
      "printf '%s' \"$XDG_RUNTIME_DIR\" > \"$HOME/ble-runtime\"",
    ].join("\n"));
    writeFileSync(path.join(directory, "terminfo.sh"), "");
    writeFileSync(path.join(directory, "prompt.bash"), "PROMPT_COMMAND=()");
    const rc = path.join(directory, "bashrc");
    writeFileSync(
      rc,
      bashrc
        .replaceAll("/etc/profile.d/cmux-terminfo.sh", path.join(directory, "terminfo.sh"))
        .replaceAll("/etc/cmux", directory)
        .replaceAll("/tmp/cmux-blesh-runtime-${UID}", bootRuntime)
        .replaceAll("/usr/local/share/blesh", blesh),
    );
    try {
      const result = await runChild("bash", ["--noprofile", "--norc", "-ic", `. '${rc}'; rm -rf '${bootRuntime}/blesh'; bleopt; test -f '${bootRuntime}/blesh/live'; printf '%s' \"$XDG_RUNTIME_DIR\"`], {
        env: {
          NODE_ENV: "test",
          PATH: process.env.PATH!,
          HOME: directory,
          USER: "cmux",
          TERM: "dumb",
          XDG_RUNTIME_DIR: transientRuntime,
        },
      });
      expect(result.status).toBe(0);
      expect(readFileSync(path.join(directory, "ble-runtime"), "utf8")).toBe(
        bootRuntime,
      );
      expect(result.stdout).toBe(transientRuntime);
    } finally {
      rmSync(directory, { recursive: true, force: true });
    }
  });

  test("dotted python -m completion lists one package's submodules without importing others", async () => {
    // ble.sh ghost text runs programmable completion after every keystroke.
    // Ubuntu's stock helper walks (imports) every installed package once the
    // word has a dot, which stalled typing `python -m http.` for ~5 s.
    const python = (await runChild("bash", ["-c", "command -v python3"])).stdout.trim();
    expect(python).not.toBe("");
    const directory = mkdtempSync(path.join(tmpdir(), "cmux-python-completion-"));
    const marker = path.join(directory, "imported");
    mkdirSync(path.join(directory, "noisy"));
    writeFileSync(path.join(directory, "noisy", "__init__.py"), `open(${JSON.stringify(marker)}, "w").close()\n`);
    mkdirSync(path.join(directory, "target", "beta"), { recursive: true });
    // Resolving `target.` must not execute the package itself either.
    writeFileSync(path.join(directory, "target", "__init__.py"), `open(${JSON.stringify(marker)}, "w").close()\n`);
    // A checkout in the shell's cwd must not shadow the helper's imports.
    const checkout = path.join(directory, "checkout");
    mkdirSync(path.join(checkout, "evil"), { recursive: true });
    writeFileSync(path.join(checkout, "pkgutil.py"), `open(${JSON.stringify(marker)}, "w").close()\n`);
    writeFileSync(path.join(checkout, "evil", "__init__.py"), `open(${JSON.stringify(marker)}, "w").close()\n`);
    writeFileSync(path.join(directory, "target", "alpha.py"), "");
    writeFileSync(path.join(directory, "target", "beta", "__init__.py"), "");
    // Namespace levels (no __init__.py) under a regular and a namespace parent.
    mkdirSync(path.join(directory, "target", "spaced", "leaf"), { recursive: true });
    writeFileSync(path.join(directory, "target", "spaced", "leaf", "__init__.py"), "");
    mkdirSync(path.join(directory, "nsroot", "nsmid"), { recursive: true });
    writeFileSync(path.join(directory, "nsroot", "nsmid", "tip.py"), "");
    const stock = path.join(directory, "stock-python-completion");
    writeFileSync(stock, "");
    const completion = path.join(directory, "python-completion");
    writeFileSync(
      completion,
      readFileSync(path.join(templateDir, "cmux-python-completion.bash"), "utf8")
        .replaceAll("/usr/share/bash-completion/completions/python", stock),
    );
    try {
      const complete = async (cur: string) => {
        const result = await runChild("bash", ["--noprofile", "--norc", "-c", `. '${completion}'; cur='${cur}'; COMPREPLY=(); _python_modules '${python}'; printf '%s\\n' "\${COMPREPLY[@]}" | sort`], {
          cwd: checkout,
          // The leading empty entry is how `PYTHONPATH=$PYTHONPATH:/x` adds the cwd.
          env: { PATH: process.env.PATH!, HOME: directory, PYTHONPATH: `:${directory}` },
        });
        expect(result.status).toBe(0);
        return result.stdout.trim().split("\n");
      };
      expect(await complete("target.")).toEqual(["target.alpha", "target.beta"]);
      expect(await complete("target.spaced.")).toEqual(["target.spaced.leaf"]);
      expect(await complete("nsroot.nsmid.")).toEqual(["nsroot.nsmid.tip"]);
      expect(await complete("target.al")).toEqual(["target.alpha"]);
      expect(await complete("targ")).toEqual(["target"]);
      await complete("evil.x.");
      await complete("ht");
      expect(existsSync(marker)).toBe(false);
    } finally {
      rmSync(directory, { recursive: true, force: true });
    }
  });

  test("one non-root work user named cmux, on a machine named cmux", () => {
    // Half the complaint this answers: a cmux Cloud terminal opened as
    // `root@freestyle-vm`, and `claude --dangerously-skip-permissions` refuses
    // to start as root. The machine's own name is the other half, and its own
    // contract (services/vms/images/identity.ts, vm-devbox-identity.test.ts).
    expect(DEVBOX_WORK_USER).toBe("cmux");
    expect(DEVBOX_WORK_HOME).toBe("/home/cmux");
    // Renamed, not added: the provider's exec default is the uid-1000 account,
    // so a second account would split the machine between two homes.
    expect(DEVBOX_WORK_UID).toBe(1000);
    const setup = devboxWorkUserSetupCommand();
    expect(setup).toContain("usermod -l cmux -d /home/cmux -m \"$old\"");
    expect(setup).toContain("groupmod -n cmux \"$old\"");
    // Idempotent: a re-bake over an already-renamed machine must not fail.
    expect(setup).toContain("if ! id -u cmux >/dev/null 2>&1; then");
    // The base's NOPASSWD policy names the account being renamed away.
    expect(setup).toContain("grep -q '^cmux[[:space:]]' \"$f\" || rm -f \"$f\"");
    expect(setup).toContain("sudo -n -u cmux sudo -n true");
    // Ubuntu's user-private-group umask leaves the daemon's state dir
    // group-writable, and cmux-tui refuses to store its identity under one.
    expect(setup).toContain("USERGROUPS_ENAB no");
    expect(setup).toContain('[ "$(sudo -n -u cmux sh -c umask)" = 0022 ]');
    // The bake sets this up before any layer writes into the home or names
    // the account, and the desktop session runs as the same user.
    const freestyleScript = readScript("build-devbox-freestyle.ts");
    const workUserStep = freestyleScript.indexOf('await step("work-user"');
    expect(workUserStep).toBeGreaterThan(0);
    expect(workUserStep).toBeLessThan(freestyleScript.indexOf('"apt-devtools",'));
    expect(DEVBOX_DESKTOP_USER).toBe(DEVBOX_WORK_USER);
    // The verifier proves the whole chain on a real machine.
    const verify = readScript("verify-devbox-image.ts");
    expect(verify).toContain("one-work-user");
    expect(verify).toContain("hostname-ok");
    expect(verify).toContain("prompt-says-cmux-at-cmux");
    expect(verify).toContain("claude-reaches-the-prompt");
    expect(verify).toContain("daemon-runs-as-work-user");
  });

  test("the image pipeline waits on readiness signals, never on the clock", () => {
    // 30 fixed `sleep 30`s were 15 of the ~26 minutes a full two-ladder
    // refresh took, while the verifier's own log showed the daemon answering
    // in under a second. Every one of them now waits on the daemon's actual
    // readiness, bounded so a daemon that never comes up fails instead of
    // hanging. This is the same rule the repo already applies to runtime code.
    const wait = devboxWaitForDaemonCommand(120);
    expect(wait).toContain("server status --session cloud");
    expect(wait).toContain("grep -qi ':0539 ' /proc/net/tcp6");
    // Bound to THIS machine, not merely present: a clone resumes the source
    // machine's daemon, which answers with the source's identity until the
    // supervisor re-keys it.
    expect(wait).toContain('[ "$(cat /etc/cmux/daemon-instance-id 2>/dev/null)" = "$cmux_instance" ]');
    expect(wait).toContain("latest/meta-data/instance-id");
    // Both sides non-empty: an unreachable metadata service yields an empty id
    // and an unwritten marker reads empty, so a bare comparison would call
    // "" = "" a bound identity and report ready on the first poll.
    expect(wait).toContain('[ -n "$cmux_instance" ]');
    // Bounded and fails closed.
    expect(wait).toContain("seq 1 240");
    expect(wait).toContain("exit 1");
    for (const name of ["build-devbox-freestyle.ts", "verify-devbox-image.ts", "derive-devbox-sizes.ts", "check-devbox-image-reachable.ts"]) {
      const script = readScript(name);
      const sleeps = /sleep 30\b|setTimeout\(resolve, 30_000\)|sleep\(30_000\)/.test(script);
      expect({ name, sleeps }).toEqual({ name, sleeps: name === "build-devbox-freestyle.ts" });
      expect({ name, waits: script.includes("devboxWaitForDaemonCommand") }).toEqual({ name, waits: true });
    }
    // The ladder rows are independent, so they run concurrently, and the full
    // Noise/RPC/PTY round trip runs once per ladder instead of on all six.
    const derive = readScript("derive-devbox-sizes.ts");
    expect(derive).toContain("CMUX_DEVBOX_DERIVE_CONCURRENCY");
    expect(derive).toContain("async function deriveSize(");
    expect(derive).toContain("if (name === smokeSize) {");
  });

  test("the readiness wait fails closed when it cannot identify the machine", async () => {
    // Runs the generated shell for real on a host with no metadata service and
    // no marker file: the honest answer is "not ready", not an instant pass.
    const script = path.join(mkdtempSync(path.join(tmpdir(), "cmux-ready-")), "wait.sh");
    writeFileSync(script, devboxWaitForDaemonCommand(1));
    const result = await runChild("/bin/sh", [script], { timeout: 20_000 });
    expect(result.status).toBe(1);
    expect(`${result.stderr}`).toContain("not ready");
  });

  test("ble.sh integration stays minimal: no token highlighting, ghost text only", () => {
    // User feedback 2026-08-31: any token highlighting (colored backgrounds
    // under mistyped commands included) reads as noise. The bashrc turns the
    // highlight layers off entirely and keeps only gray history ghost text.
    expect(bashrc).toContain("bleopt highlight_syntax= highlight_filename= highlight_variable=");
    const faceLines = bashrc.split("\n").filter((l) => l.trimStart().startsWith("ble-face"));
    expect(faceLines).toEqual(["  ble-face auto_complete=fg=245"]);
    for (const line of faceLines) {
      expect(line).not.toContain("bg=");
    }
  });

  test("keeps Alt+Backspace word delete working in ble.sh", () => {
    // Once ble.sh identifies the terminal from its DA2 reply it enables xterm
    // modifyOtherKeys, and then Alt+Backspace does nothing: the legacy ESC DEL
    // binding is gone and CSI 27;3;127~ does not decode back to M-C-?. Cloud
    // panes send the legacy form, so the bashrc pins the legacy encoding and
    // binds both backspace spellings.
    expect(bashrc).toContain(
      "bleopt term_modifyOtherKeys_internal=0 term_modifyOtherKeys_external=0",
    );
    expect(bashrc).toContain("ble-bind -f 'M-C-?' kill-backward-cword");
    expect(bashrc).toContain("ble-bind -f 'M-C-h' kill-backward-cword");
  });

  test("bakes ble.sh cache seeds for every shared devbox provider", () => {
    // The shared bashrc guard is useful only when each bake creates the seed.
    for (const term of ["xterm-256color", "screen-256color", "tmux-256color", "linux"]) {
      expect(dockerfile).toContain(`test -s /etc/cmux/blesh-cache-seed/blesh/*/term.${term}`);
    }
    expect(dockerfile).toContain("/usr/local/share/blesh/cache.d/0");
    expect(readScript("build-devbox-freestyle.ts")).toContain("blesh-cache-seed");
    // Without the keymap seed the first shell spends ~0.25 s (seconds on a slow
    // clone) showing "ble.sh: updating cache/keymap.emacs..." before its prompt.
    expect(dockerfile).toContain("test -s /etc/cmux/blesh-cache-seed/blesh/*/keymap.emacs");
    for (const uid of ["0", "1000"]) {
      expect(dockerfile).toContain(
        `/etc/cmux/blesh-cache-seed/blesh/*/keymap.emacs /usr/local/share/blesh/cache.d/${uid}/`,
      );
    }
    expect(bashrc).toContain("/etc/cmux/blesh-cache-seed/blesh/*/keymap.emacs; do");
    expect(bashrc).toContain("/usr/local/share/blesh/lib/keymap.emacs.sh");
    // ble.sh loads the emacs keymap lazily: a seed shell fed a bare `exit`
    // never writes keymap.emacs (rebake 46100366318). Both bakes force the load.
    const seedInput = "echo 'ble-bind -m emacs -P >/dev/null; exit' | TERM=\"$term\"";
    expect(dockerfile).toContain(seedInput);
    expect(readScript("build-devbox-freestyle.ts")).toContain(seedInput);
    expect(dockerfile).not.toContain("echo exit | TERM=");
    expect(readScript("build-devbox-freestyle.ts")).not.toContain("echo exit | TERM=");
  });

  test("publishes each ble.sh cache seed atomically", () => {
    // Shells that start at once must never read a half-copied seed: copy into a
    // same-directory temp file, then rename it into place (#11348).
    expect(bashrc).toContain('__cmux_tmp="$(mktemp "${__cmux_dst}.tmp.XXXXXX" 2>/dev/null)"');
    expect(bashrc).toContain('cp "$__cmux_seed" "$__cmux_tmp"');
    expect(bashrc).toContain('mv -f "$__cmux_tmp" "$__cmux_dst"');
    expect(bashrc).not.toContain('cp "$__cmux_seed" "$__cmux_dst"');
    // A failed attempt removes only the temp file it made, never a stale value.
    expect(bashrc.indexOf("      __cmux_tmp=\n")).toBeGreaterThan(-1);
    expect(bashrc.indexOf("      __cmux_tmp=\n")).toBeLessThan(bashrc.indexOf('if mkdir -p "${__cmux_dst%/*}"'));
  });

  test("the Dockerfile is the Ubuntu 24.04 recipe the Freestyle bake replays, desktop included", () => {
    // freestyle/ubuntu is Ubuntu 24.04; the reference recipe builds on the
    // same distro so its package names, the Ghostty .deb and the desktop
    // stack are exactly what the bake installs (desktop pins are read from
    // this file: vm-devbox-desktop.test.ts).
    expect(dockerfile).toMatch(/^FROM ubuntu:24\.04$/m);
    expect(dockerfile).toContain("ARG CMUX_IMAGE_DESKTOP_PACKAGES=");
    expect(dockerfile).toContain("ARG CMUX_IMAGE_GHOSTTY_DEB_URL=");
    // The work user is the base's uid-1000 account renamed to cmux, with
    // passwordless sudo, on both recipes (services/vms/images/workUser.ts).
    expect(dockerfile).toContain('usermod -l cmux -d /home/cmux -m "$old" && groupmod -n cmux "$old"');
    expect(dockerfile).toContain('echo "cmux ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/91-cmux-work-user');
    expect(dockerfile).toContain('[ "$(id -u cmux)" = 1000 ]');
    expect(readScript("build-devbox-freestyle.ts")).toContain('await step("work-user", devboxWorkUserSetupCommand());');
    // ss for the desktop's port probes (start-vnc.sh) on both recipes.
    expect(dockerfile).toContain("iproute2");
    expect(readScript("build-devbox-freestyle.ts")).toContain("iproute2");
  });

  test("stays within the Dockerfile portability restrictions", () => {
    // These began as E2B Dockerfile-parser limits and are kept because the
    // Freestyle replay executes the same instructions over exec: backslash
    // escape sequences inside RUN strings are unreliable (printf '\n'
    // corrupts written files), ENTRYPOINT is not the boot mechanism (boot
    // commands come from the build script), and PATH must be literal.
    const instructionLines = dockerfile
      .split("\n")
      .filter((line) => !line.trimStart().startsWith("#"));
    expect(instructionLines.join("\n")).not.toContain("printf");
    expect(dockerfile).not.toMatch(/^ENTRYPOINT/m);
    expect(dockerfile).not.toMatch(/^CMD/m);
    expect(dockerfile).not.toMatch(/^USER/m);
    expect(dockerfile).toContain(
      "PATH=/opt/mise/shims:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
    );
  });

  test("cmux-tui is the one session daemon; nothing cmuxd-era survives", () => {
    // The supervisor runs the exact daemon command the drivers use, so the
    // two can never drift apart.
    expect(CMUX_TUI_PORT).toBe(1337);
    expect(CMUX_TUI_SESSION).toBe("cloud");
    // The boot script parameterizes only the listener bind (the env Freestyle
    // public platform's systemd unit sets); everything else must match the drivers'
    // command byte for byte, so passing the shell expansion as the bind
    // reconstructs the script's exact line.
    expect(devboxBoot).toContain(
      cmuxTuiDaemonCommand('"${CMUX_TUI_REMOTE_WS_BIND:-0.0.0.0:1337}"'),
    );
    expect(cmuxTuiDaemonCommand()).toContain("--remote-ws 0.0.0.0:1337");
    // The supervisor reads the daemon layout the same way the command does, so
    // the state it wipes on a clone is the state the daemon actually writes.
    expect(devboxBoot).toContain(cmuxTuiLayoutSelector());
    expect(devboxBoot).toContain('BIN="$CMUX_TUI_BIN"');
    expect(devboxBoot).toContain('if [ -x "$BIN" ]');
    expect(dockerfile).toContain("COPY cmux-devbox-boot /usr/local/bin/cmux-devbox-boot");
    expect(dockerfile).toContain("COPY cmux-tui-state-mount /usr/local/bin/cmux-tui-state-mount");
    expect(dockerfile).toContain("    e2fsprogs \\");
    expect(readScript("build-devbox-freestyle.ts")).toContain('await put("cmux-tui-state-mount", "/usr/local/bin/cmux-tui-state-mount", 0o755);');
    // A Freestyle snapshot is a memory image: the supervisor keys the daemon
    // identity on the platform instance id and holds the daemon on the
    // builder. A fork or checkpoint of a running machine carries its parent's
    // remote identity, so a clone drops auth and connection state.
    expect(devboxBoot).toContain('REMOTE_STATE_DIR="$CMUX_TUI_HOME/.local/state/cmux/remote"');
    expect(devboxBoot).toContain("/latest/meta-data/instance-id");
    expect(devboxBoot).toContain("BOUND_INSTANCE_FILE=/etc/cmux/daemon-instance-id");
    expect(devboxBoot).toContain("BAKE_INSTANCE_FILE=/etc/cmux/bake-instance-id");
    expect(devboxBoot).toContain('find "$REMOTE_STATE_DIR/sessions"');
    expect(devboxBoot).toContain('rm -rf "$REMOTE_STATE_DIR/connections"');
    // The supervisor owns the daemon as a background child so it can stop a
    // daemon that belongs to another machine (a clone of a live machine).
    expect(devboxBoot).toContain("daemon_pid=$!");
    expect(devboxBoot).toContain("stop_daemon");
    // The desktop it may start (containers only) is a sibling, never wired
    // into the daemon's command or lifecycle.
    expect(devboxBoot).toContain("start_desktop");
    expect(devboxBoot.split("start_desktop").length - 1).toBe(2);
    // The Freestyle bake installs the pin with the driver's own install
    // command, proves the daemon, and parks it before the snapshot; the size
    // derive parks before each of its snapshots too.
    const freestyleBake = readScript("build-devbox-freestyle.ts");
    expect(freestyleBake).toContain('await step("cmux-tui-install", cmuxTuiInstallCommand(cmuxTuiSource));');
    expect(freestyleBake).toContain('await step("cmux-tui-daemon-park", devboxParkDaemonCommand());');
    expect(readScript("derive-devbox-sizes.ts")).toContain("await sh(vm, devboxParkDaemonCommand(), 120_000);");
    expect(devboxParkDaemonCommand()).toContain("> /etc/cmux/bake-instance-id");
    expect(devboxParkDaemonCommand()).toContain("daemon-parked-for-clones");
    // The container image bakes no binary, and the old cmuxd stack is gone everywhere.
    // The image itself carries nothing cmuxd-era, and no bake or verify
    // script installs or launches the old daemon (prose references to the
    // legacy driver are fine).
    expect(dockerfile).not.toContain("cmuxd");
    expect(devboxBoot).not.toContain("cmuxd");
    for (const name of [
      "build-devbox-freestyle.ts",
      "verify-devbox-image.ts",
    ]) {
      expect({ name, installsCmuxd: readScript(name).includes("/usr/local/bin/cmuxd-remote") })
        .toEqual({ name, installsCmuxd: false });
    }
  });

  test("the daemon supervisor replaces a live but unresponsive cmux-tui", () => {
    // Process liveness alone misses the incident this image is meant to
    // recover from: cmux-tui can consume a vCPU while never answering its
    // local lifecycle socket. Keep this contract close to the image source so
    // a future supervisor edit cannot silently remove the recovery fence.
    expect(devboxBoot).toContain("server status --session cloud");
    expect(devboxBoot).toContain('timeout --signal=TERM --kill-after=1s');
    expect(devboxBoot).toContain("DAEMON_HEALTH_FAILURE_LIMIT=3");
    expect(devboxBoot).toContain("DAEMON_HEALTH_STARTUP_GRACE=48");
    // Recovery uses the existing lifecycle functions, which do not delete the
    // daemon's state directory or its remote terminal hosts.
    expect(devboxBoot).toContain('REMOTE_STATE_DIR="$CMUX_TUI_HOME/.local/state/cmux/remote"');
  });

  test("the health fence waits through startup and then restarts after consecutive failures", async () => {
    // Exercise the actual POSIX functions from the image in isolation. The
    // fixture replaces only process start/stop and the probe, so this proves
    // the startup grace and consecutive-failure state machine without booting
    // a VM or touching the host daemon.
    const announceMarker = devboxBoot.indexOf("\nannounce_loop &");
    expect(announceMarker).toBeGreaterThanOrEqual(0);
    const prefix = devboxBoot.slice(0, announceMarker);
    const fixture = `${prefix}
set -e
DAEMON_HEALTH_STARTUP_GRACE=6
daemon_health_grace=6
daemon_pid=fixture
restart_count=0
daemon_health_probe() { return 1; }
stop_daemon() { daemon_pid=""; }
start_daemon() { restart_count=$((restart_count + 1)); daemon_pid=fixture; daemon_health_ticks=0; daemon_health_failures=0; daemon_health_grace=$DAEMON_HEALTH_STARTUP_GRACE; }
    for i in $(seq 1 44); do check_daemon_health; done
test "$restart_count" = 0
test "$daemon_pid" = fixture
    check_daemon_health
test "$restart_count" = 1
test "$daemon_pid" = fixture
`;
    const result = await runChild("/bin/sh", ["-c", fixture], { timeout: 20_000 });
    expect({ status: result.status, stderr: result.stderr }).toEqual({
      status: 0,
      stderr: "cmux-devbox-boot: cmux-tui health probe failed 3 times; restarting daemon\n",
    });
  });

  test("the Freestyle boot path supervises the daemon through systemd", () => {
    const freestyleScript = readScript("build-devbox-freestyle.ts");
    expect(devboxDaemonUnit()).toContain("ExecStart=/usr/local/bin/cmux-devbox-boot");
    expect(freestyleScript).toContain("cmux-tui-daemon.service");
    expect(devboxDaemonUnit()).toContain("Restart=always");
  });

  test("the image bakes acpmux's durable user service before the daemon", () => {
    const freestyleScript = readScript("build-devbox-freestyle.ts");
    const vmBake = readScript("cmux-vm-image/bake.ts");
    for (const bake of [freestyleScript, vmBake]) {
      expect(bake).toContain("cmuxTuiServiceInstallCommand");
    }
    const service = readFileSync(path.join(import.meta.dirname, "../services/vms/drivers/cmuxTuiDaemon.ts"), "utf8");
    expect(service).toContain('loginctl enable-linger');
    expect(service).toContain('systemctl --user enable --now acpmux.service');
    expect(service).toContain('systemctl --user is-active --quiet acpmux.service');
    // The image contract stays explicit: the work user has the tools needed
    // by agent turns and the locale/shims are preserved by the base recipe.
    const dockerfile = readScript("../services/vms/images/devbox/Dockerfile");
    expect(dockerfile).toContain("build-essential");
    expect(dockerfile).toContain("pkg-config");
    expect(dockerfile).toContain("locales");
    expect(dockerfile).toContain("LANG=C.UTF-8");
    expect(dockerfile).toContain("cmux ALL=(ALL) NOPASSWD:ALL");
    expect(freestyleScript).toContain("pkg-config locales");
    expect(freestyleScript).toContain("locale-gen C.UTF-8");
    const workUser = readFileSync(path.join(import.meta.dirname, "../services/vms/workUser.ts"), "utf8");
    expect(workUser).toContain("91-cmux-work-user");
    expect(workUser).toContain("NOPASSWD:ALL");
    // An in-place upgrade installs the service too, through its install script.
    expect(readScript("upgrade-fleet-cmux-tui.ts")).toContain("cmuxTuiUpgradeInstallScript");
    expect(readFileSync(path.join(import.meta.dirname, "../services/vms/drivers/cmuxTuiUpgradeInstall.ts"), "utf8")).toContain("cmuxTuiServiceInstallCommand()");
  });

  test("the cmux-tui units never give up after repeated failed starts", () => {
    // Like acpmux.service: no start limit, retries back off to 60 s.
    for (const unit of [devboxDaemonUnit(), hostUnit([], "/usr/bin:/bin")]) {
      const service = unit.indexOf("[Service]");
      expect(unit.indexOf("StartLimitIntervalSec=0\n")).toBeGreaterThan(0);
      expect(unit.indexOf("StartLimitIntervalSec=0\n")).toBeLessThan(service);
      for (const line of ["Restart=always", "RestartSec=3", "RestartSteps=5", "RestartMaxDelaySec=60"]) {
        expect(unit.split("\n")).toContain(line);
      }
      expect(unit).not.toContain("StartLimitBurst=");
    }
  });

  test("the Freestyle replay carries the ble.sh cache bake", () => {
    // The replay embeds its own copy of the Dockerfile bake; pin the guards
    // and both cache targets so the provider-specific path cannot silently
    // drift while the Dockerfile path stays correct.
    const freestyleScript = readScript("build-devbox-freestyle.ts");
    expect(freestyleScript).toContain("mkdir -p /etc/cmux/blesh-cache-seed");
    for (const term of ["xterm-256color", "screen-256color", "tmux-256color", "linux"]) {
      expect(freestyleScript).toContain(
        `test -s /etc/cmux/blesh-cache-seed/blesh/*/term.${term}`,
      );
    }
    expect(freestyleScript).toContain("/usr/local/share/blesh/cache.d/0/");
    expect(freestyleScript).toContain("/usr/local/share/blesh/cache.d/1000/");
    expect(freestyleScript).toContain("test -s /etc/cmux/blesh-cache-seed/blesh/*/keymap.emacs");
    for (const uid of ["0", "1000"]) {
      expect(freestyleScript).toContain(
        `/etc/cmux/blesh-cache-seed/blesh/*/keymap.emacs /usr/local/share/blesh/cache.d/${uid}/`,
      );
    }
    expect(freestyleScript).toContain(
      "chown -R 1000:1000 /usr/local/share/blesh/cache.d/1000",
    );
  });

  test("agent and CUA driver pins are exact and reach the build scripts", () => {
    for (const arg of [
      "CMUX_IMAGE_CLAUDE_CODE_VERSION",
      "CMUX_IMAGE_CODEX_VERSION",
      "CMUX_IMAGE_OPENCODE_VERSION",
      "CMUX_IMAGE_PI_VERSION",
      "CMUX_IMAGE_AGENT_BROWSER_VERSION",
    ]) {
      const devboxPin = new RegExp(`^ARG ${arg}=(\\S+)$`, "m").exec(dockerfile)?.[1];
      // Ranges and floating tags would make a bake unreproducible.
      expect({ arg, exact: /^\d+\.\d+\.\d+$/.test(devboxPin ?? "") }).toEqual({ arg, exact: true });
    }
    // The build scripts derive their pins from the same ARGs.
    expect(devboxAgentPins(dockerfile).map((pin) => pin.pkg)).toEqual([
      "@anthropic-ai/claude-code",
      "@openai/codex",
      "opencode-ai",
      "@earendil-works/pi-coding-agent",
      "agent-browser",
    ]);

    const devboxCuaVersion = /CUA_DRIVER_RS_VERSION=(\S+)/.exec(dockerfile)?.[1];
    expect(devboxCuaVersion).toBeTruthy();
    expect(devboxCuaDriverVersion(dockerfile)).toBe(devboxCuaVersion!);
    // The Freestyle replay reads the pin through the helper, never a second copy.
    expect(readScript("build-devbox-freestyle.ts")).toContain("CUA_DRIVER_RS_VERSION=${cuaVersion}");
    expect(readScript("build-devbox-freestyle.ts")).toContain("devboxCuaDriverVersion()");
  });

  test("agent pins are bumped through the rewrite helper, exactly and only for baked packages", () => {
    // `bun run devbox:pins:check --write` is the one sanctioned way to bump a
    // pin: it rewrites the ARG line and nothing else, refuses ranges, tags and
    // packages the image does not bake, and fails on a Dockerfile whose ARG
    // table no longer matches.
    const pins = devboxAgentPins(dockerfile);
    const bumped = Object.fromEntries(pins.map((pin) => [pin.pkg, `${pin.version}9`]));
    const rewritten = rewriteDevboxAgentPins(dockerfile, bumped);
    expect(devboxAgentPins(rewritten).map((pin) => [pin.pkg, pin.version])).toEqual(Object.entries(bumped));
    // Every other byte survives: revert the pins and the file is byte-identical.
    expect(rewriteDevboxAgentPins(rewritten, Object.fromEntries(pins.map((pin) => [pin.pkg, pin.version])))).toBe(dockerfile);
    expect(rewriteDevboxAgentPins(dockerfile, {})).toBe(dockerfile);
    for (const bad of ["^2.1.0", "latest", "2.1", "2.1.0-beta.1"]) {
      expect(() => rewriteDevboxAgentPins(dockerfile, { "@openai/codex": bad })).toThrow(/not an exact x\.y\.z release/);
    }
    expect(() => rewriteDevboxAgentPins(dockerfile, { "left-pad": "1.0.0" })).toThrow(/not a devbox agent pin/);
    expect(() => rewriteDevboxAgentPins("FROM ubuntu:24.04\n", { "@openai/codex": "1.0.0" })).toThrow(/missing ARG CMUX_IMAGE_CODEX_VERSION/);
    // The drift report keys by package and flags any pin that is not the registry's latest.
    const latest = Object.fromEntries(pins.map((pin) => [pin.pkg, pin.version]));
    expect(agentPinDrift(pins, latest).every((row) => !row.behind)).toBe(true);
    const codex = pins.find((pin) => pin.pkg === "@openai/codex")!;
    const drift = agentPinDrift(pins, { ...latest, "@openai/codex": `${codex.version}9` });
    expect(drift.filter((row) => row.behind).map((row) => row.pkg)).toEqual(["@openai/codex"]);
    expect(() => agentPinDrift(pins, {})).toThrow(/no registry version/);
    expect(AGENT_PIN_ARGS.map((row) => row.binary)).toEqual(["claude", "codex", "opencode", "pi", "agent-browser"]);
  });

  test("the source digest covers what the Freestyle bake takes from this checkout, per layer set", () => {
    const base = devboxSourceManifest("base", dockerfile);
    const desktop = devboxSourceManifest("desktop", dockerfile);
    // Pins, epoch and the verbatim files: a pin bump, an epoch bump, or a
    // template edit each changes the digest; Dockerfile prose does not.
    expect(DEVBOX_SOURCE_SCHEMA).toBe(3);
    expect(base).toMatchObject({ schema: 3, layers: "base", agentPins: Object.fromEntries(devboxAgentPins(dockerfile).map((pin) => [pin.pkg, pin.version])) });
    expect(typeof base.dockerfileInstructions).toBe("string");
    expect(typeof base.bakeScript).toBe("string");
    expect(Object.keys(base.files as Record<string, string>).sort()).toEqual([...DEVBOX_TEMPLATE_FILES].filter((name) => name !== "Dockerfile").sort());
    expect(base).not.toHaveProperty("desktopFiles");
    expect(desktop).toHaveProperty("desktopFiles");
    expect(desktop).toHaveProperty("desktopPackages");
    expect(devboxSourceDigest("base", dockerfile)).not.toBe(devboxSourceDigest("desktop", dockerfile));
    expect(devboxSourceDigest("base", dockerfile)).toBe(devboxSourceDigest("base", `${dockerfile}\n# a comment changes no machine\n`));
    const codex = devboxAgentPins(dockerfile).find((pin) => pin.pkg === "@openai/codex")!;
    expect(devboxSourceDigest("base", rewriteDevboxAgentPins(dockerfile, { "@openai/codex": `${codex.version}9` }))).not.toBe(devboxSourceDigest("base", dockerfile));
    expect(devboxSourceDigest("base", dockerfile.replace(/^ENV CMUX_IMAGE_EPOCH=.*$/m, "ENV CMUX_IMAGE_EPOCH=1999-01-01-r1"))).not.toBe(devboxSourceDigest("base", dockerfile));
    // Schema 2 also sees a Dockerfile instruction change (a package added to a
    // RUN, no ARG moved) and any non-blank line change in the bake script; a
    // Dockerfile comment moves nothing. Schema 1, the formula the first
    // promoted ladders were recorded with, ignores both.
    const withStep = dockerfile.replace(/^    e2fsprogs \\$/m, "    e2fsprogs \\\n    cowsay \\");
    expect(withStep).not.toBe(dockerfile);
    expect(devboxSourceDigest("base", withStep)).not.toBe(devboxSourceDigest("base", dockerfile));
    expect(devboxSourceDigest("base", withStep, 1)).toBe(devboxSourceDigest("base", dockerfile, 1));
    expect(devboxSourceDigest("base", `${dockerfile}\n# a comment changes no machine\n`)).toBe(devboxSourceDigest("base", dockerfile));
    const bake = readScript("build-devbox-freestyle.ts");
    const withCode = () => `${bake}\nconsole.log("one more step");\n`;
    // A `*`-prefixed code line (a continued multiplication, a generator
    // method) is code, not a doc block: a change limited to it must move the
    // digest, so no line heuristic drops it.
    const withStar = () => bake.replace(/\nconst STEP_TIMEOUT_MS = 300_000;\n/, "\nconst STEP_TIMEOUT_MS = 300\n  * 1_000;\n");
    const withStarChanged = () => bake.replace(/\nconst STEP_TIMEOUT_MS = 300_000;\n/, "\nconst STEP_TIMEOUT_MS = 300\n  * 2_000;\n");
    expect(withStar()).not.toBe(bake);
    expect(devboxSourceDigest("base", dockerfile, 2, withCode)).not.toBe(devboxSourceDigest("base", dockerfile, 2, () => bake));
    expect(devboxSourceDigest("base", dockerfile, 2, withStarChanged)).not.toBe(devboxSourceDigest("base", dockerfile, 2, withStar));
    // A comment edit to the bake script moves it too (stated trade-off: no lexer).
    expect(devboxSourceDigest("base", dockerfile, 2, () => `${bake}\n// one more comment\n`)).not.toBe(devboxSourceDigest("base", dockerfile, 2, () => bake));
    expect(devboxSourceDigest("base", dockerfile, 1, withCode)).toBe(devboxSourceDigest("base", dockerfile, 1, () => bake));
    expect(() => devboxSourceDigest("base", dockerfile, 4)).toThrow(/unknown devbox source schema/);
    // The normalizers themselves: Dockerfile comments gone by the grammar
    // (a parser directive before the first instruction is kept, a `#` line
    // inside a continued RUN is a comment), bake-script lines kept verbatim
    // but for blank lines and trailing whitespace.
    expect(normalizedDockerfileInstructions("# syntax=docker/dockerfile:1\n# c\n\nFROM ubuntu:24.04  \nRUN apt-get install \\\n  # inside a continuation\n  cowsay\nRUN echo hi # keep\n# escape=`\n")).toBe("# syntax=docker/dockerfile:1\nFROM ubuntu:24.04\nRUN apt-get install \\\n  cowsay\nRUN echo hi # keep");
    expect(normalizedBakeScript("// c\n/**\n * doc\n */\nconst a = 1  \n\n  * 2;\n")).toBe("// c\n/**\n * doc\n */\nconst a = 1\n  * 2;");
    // Both bake entry points record the digest for the layers they baked.
    expect(readScript("build-devbox-freestyle.ts")).toContain('bakeMetadata(preflight, fileURLToPath(import.meta.url), withDesktop ? "desktop" : "base")');
    expect(readScript("promote-devbox-image.ts")).toContain("devboxSourceDriftProblems({ ...next, images: added })");
    expect(readScript("validate-devbox-ladder.ts")).toContain("devboxSourceDriftProblems(manifest)");
    // A promotion records the rows it appended and can replay them onto a
    // manifest that changed underneath it (two ladders in flight), through the
    // same append + demotion rule, never by hand.
    const promote = readScript("promote-devbox-image.ts");
    expect(promote).toContain('argValue("--replay")');
    expect(promote).toContain("appendImageManifestEntries(manifest, rows)");
    expect(promote).toContain("entries: added,");
  });

  test("agent-desktop is the pinned release in both recipes and the verifier snapshots the desktop with it", () => {
    // Lawrence (2026-10-31): pre-bundle vercel-labs/agent-desktop into every
    // cmux Cloud snapshot. One pinned archive, one install command.
    const url = devboxAgentDesktopUrl(dockerfile);
    const sha256 = devboxAgentDesktopSha256(dockerfile);
    const version = devboxAgentDesktopVersion(dockerfile);
    expect(url).toBe(`https://github.com/vercel-labs/agent-desktop/releases/download/v${version}/agent-desktop-v${version}-x86_64-unknown-linux-gnu.tar.gz`);
    expect(sha256).toMatch(/^[0-9a-f]{64}$/);
    const instructions = dockerfile.replace(/[ \t]*\\\n[ \t]*/g, " ").split("\n");
    const install = instructions.find((line) => line.startsWith("RUN ") && line.includes("/tmp/agent-desktop.tar.gz"))!;
    expect(install).toBeDefined();
    expect(install.slice(4).replaceAll("$CMUX_IMAGE_AGENT_DESKTOP_URL", url).replaceAll("$CMUX_IMAGE_AGENT_DESKTOP_SHA256", sha256)).toBe(devboxAgentDesktopInstallCommand(url, sha256, version));
    // The archive is checked before it is unpacked, and the version printed is the pin.
    const command = devboxAgentDesktopInstallCommand(url, sha256, version);
    expect(command.indexOf("sha256sum -c -")).toBeLessThan(command.indexOf("tar -xzf"));
    expect(command).toContain(`test "$(agent-desktop --version)" = "agent-desktop ${version}"`);
    expect(readScript("build-devbox-freestyle.ts")).toContain("devboxAgentDesktopInstallCommand(devboxAgentDesktopUrl(), devboxAgentDesktopSha256(), devboxAgentDesktopVersion())");
    // The verifier runs the probe in the desktop user's login shell, which
    // wraps it in single quotes, so the probe carries none.
    expect(DEVBOX_AGENT_DESKTOP_SNAPSHOT_PROBE).not.toContain("'");
    expect(DEVBOX_AGENT_DESKTOP_SNAPSHOT_PROBE).toContain("agent-desktop snapshot --app thunar");
    expect(DEVBOX_AGENT_DESKTOP_SNAPSHOT_PROBE).toContain("agent-desktop close-app thunar");
    const verify = readScript("verify-devbox-image.ts");
    expect(verify).toContain("loginAs(DEVBOX_DESKTOP_USER, DEVBOX_DESKTOP_HOME, DEVBOX_AGENT_DESKTOP_SNAPSHOT_PROBE)");
    expect(verify).toContain("agent-desktop-pinned");
  });

  test("codex's Linux sandbox prerequisite is installed and the first agent launch is verified", () => {
    // The Dockerfile and Freestyle bake select the same checksum-pinned
    // upstream release; the Ubuntu integration test exercises the install.
    const url = devboxBubblewrapUrl(dockerfile);
    const sha256 = devboxBubblewrapSha256(dockerfile);
    const version = devboxBubblewrapVersion(dockerfile);
    const instructions = dockerfile.replace(/[ \t]*\\\n[ \t]*/g, " ").split("\n");
    const install = instructions.find((line) => line.startsWith("RUN ") && line.includes("/tmp/bubblewrap.tar.xz"))!;
    expect(install).toBeDefined();
    expect(install.slice(4).replaceAll("$CMUX_IMAGE_BUBBLEWRAP_URL", url).replaceAll("$CMUX_IMAGE_BUBBLEWRAP_SHA256", sha256)).toBe(devboxBubblewrapInstallCommand(url, sha256, version));
    const bake = readScript("build-devbox-freestyle.ts");
    expect(bake).toContain("devboxBubblewrapInstallCommand(devboxBubblewrapUrl(), devboxBubblewrapSha256(), devboxBubblewrapVersion())");
    // The verifier launches the real claude (root) and codex (root and the
    // work user) TUIs and requires the ready composer with no first-run gate text.
    const verify = readScript("verify-devbox-image.ts");
    expect(verify).toContain("devboxBubblewrapCheckCommand()");
    // The work user's claude launch is the verifier's own
    // `claude-reaches-the-prompt`; these add root (the provider's exec API
    // runs as root) and codex for both accounts.
    for (const label of ["claude-root-launch", "codex-root-launch", "codex-work-user-launch"]) {
      expect(verify).toContain(`"${label}"`);
    }
    expect(verify).toContain("claude-reaches-the-prompt");
    expect(verify).toContain('const CLAUDE_LAUNCH_MARKER = "bypass permissions on"');
    expect(verify).toContain('const CODEX_LAUNCH_MARKER = "Ask Codex to do anything"');
    expect(verify).toContain("...AGENT_LAUNCH_CHECKS,");
  });

  test("agent PTY readiness handles output, gates, exit, timeout and cancellation", async () => {
    const result = await runChild("python3", [fileURLToPath(new URL("./devbox-agent-launch-test.py", import.meta.url))], {
      timeout: 30_000,
    });
    expect({ status: result.status, output: result.stderr }).toEqual({ status: 0, output: expect.stringContaining("OK") });
  }, 35_000);

  test("codex's own hook-trust verdict gates a daemon pane's codex launch", async () => {
    // Codex draws its composer before "Hooks need review", so the PTY probes
    // above cannot see a cmux-tui codex wrapper whose injected trust codex
    // ignores (#20482); the verifier asks codex's hooks/list instead.
    const verify = readScript("verify-devbox-image.ts");
    expect(verify).toContain('codexHookTrustCheck(DEVBOX_WORK_USER, DEVBOX_WORK_HOME, "codex-pane-hooks-trusted"');
    expect(verify).toContain("Hooks need review");
    const result = await runChild("python3", [fileURLToPath(new URL("./devbox-codex-hook-trust-test.py", import.meta.url))], {
      timeout: 30_000,
    });
    expect({ status: result.status, output: result.stderr }).toEqual({ status: 0, output: expect.stringContaining("OK") });
  }, 35_000);

  test("one public-platform SDK serves the bake, the verifier, and the driver", () => {
    // There is a single Freestyle arm now: the public platform on freestyle@0.2.x.
    // A stray `freestyle-beta` alias would silently send one of these three at
    // the retired beta-api endpoint.
    expect(readScript("build-devbox-freestyle.ts")).toContain('from "freestyle"');
    expect(readScript("build-devbox-freestyle.ts")).not.toContain("freestyle-beta");
    expect(readScript("verify-devbox-image.ts")).toContain('from "freestyle"');
    expect(readScript("verify-devbox-image.ts")).not.toContain("freestyle-beta");
    // The freestyle bake's systemd unit binds the daemon dual-stack: the
    // driver's route is the VM's public IPv6 straight to port 1337.
    expect(devboxDaemonUnit()).toContain("Environment=CMUX_TUI_REMOTE_WS_BIND=[::]:1337");
    // Both the bake and the verifier must pin root: the 0.2 API's default guest
    // user is uid 1000, which the devbox image ships.
    expect(readScript("build-devbox-freestyle.ts")).toContain('linuxUser: "root"');
    expect(readScript("verify-devbox-image.ts")).toContain('linuxUser: "root"');
    const driver = readFileSync(
      path.join(import.meta.dirname, "../services/vms/drivers/freestyle.ts"),
      "utf8",
    );
    expect(driver).toContain('from "freestyle"');
    expect(driver).not.toContain("freestyle-beta");
    const packageJson = JSON.parse(
      readFileSync(path.join(import.meta.dirname, "../package.json"), "utf8"),
    ) as { dependencies: Record<string, string> };
    expect(packageJson.dependencies.freestyle).toBe("0.2.21");
    expect(packageJson.dependencies["freestyle-beta"]).toBeUndefined();
  });

  test("agent config generator is sourced for every shell family", () => {
    expect(dockerfile).toContain(
      "'[ -f /etc/cmux/agent-config.sh ] && . /etc/cmux/agent-config.sh' > /etc/profile.d/cmux-agents.sh",
    );
    for (const target of ["/etc/bash.bashrc", "/etc/skel/.bashrc", "/root/.bashrc"]) {
      expect(dockerfile).toContain(
        `'[ -f /etc/cmux/agent-config.sh ] && . /etc/cmux/agent-config.sh' >> ${target}`,
      );
      expect(dockerfile).toContain(`'[ -f /etc/cmux/bashrc ] && . /etc/cmux/bashrc' >> ${target}`);
    }
    // The image must prove generation in a throwaway HOME and ship none.
    expect(readScript("build-devbox-freestyle.ts")).toContain(
      "env HOME=/tmp/agent-config-check bash -lc 'echo $CLAUDE_CODE_SANDBOXED:$IS_SANDBOX:$DISABLE_AUTOUPDATER'",
    );
    expect(dockerfile).toContain("test ! -e /root/.codex/config.toml");
    expect(dockerfile).toContain(
      "grep -q 'supports_websockets = false' /tmp/agent-config-check/.codex/config.toml",
    );
    expect(dockerfile).toContain("test ! -e /root/.pi/agent/models.json");
    expect(dockerfile).toContain("test ! -e /root/.config/opencode/opencode.json");
    expect(dockerfile).toContain("test ! -e /root/.config/cmux/model-plane.env");
    // The build check proves the pi config generates with the placeholder JWT
    // and no route-token header (the edge injects it), that every model-plane
    // var is persisted, and that an unreachable config endpoint writes no
    // opencode config. The same check runs in the Freestyle bake and verify.
    for (const check of [
      `grep -qF '"apiKey": "e30.' /tmp/agent-config-check/.pi/agent/models.json`,
      "! grep -q 'x-coderouter-route-token' /tmp/agent-config-check/.pi/agent/models.json",
      "! grep -q 'crt_' /tmp/agent-config-check/.pi/agent/models.json",
      "test ! -e /tmp/agent-config-check/.config/opencode/opencode.json",
      `grep -q "export CMUX_VM_ID='vm-check'" /tmp/agent-config-check/.config/cmux/model-plane.env`,
      `grep -q "export ANTHROPIC_BASE_URL='https://example.invalid'" /tmp/agent-config-check/.config/cmux/model-plane.env`,
    ]) {
      expect(dockerfile).toContain(check);
    }
    for (const script of ["build-devbox-freestyle.ts", "verify-devbox-image.ts"]) {
      const source = readScript(script);
      expect(source).toContain("OPENAI_API_KEY=cmux-vm-edge-placeholder");
      expect(source).toContain("CMUX_VM_ID=vm-check");
      expect(source).toContain("x-coderouter-route-token");
      expect(source).not.toContain("OPENAI_API_KEY=crt_check");
    }
    // No bake self-check may feed a token-shaped key into the generator.
    expect(dockerfile).not.toContain("crt_check");
    expect(dockerfile).not.toContain("crt_persisted");
  });

  test("agent config exports the platform CA to Node only when the file exists", async () => {
    // Freestyle installs freestyle-tls.crt; other hosts install the second
    // file. Node trusts the first one present.
    const caDir = "/usr/local/share/ca-certificates/";
    const freestyle = "freestyle-tls.crt";
    const ownHost = "cmux-vmd-edge.crt";
    const agentConfig = read("agent-config.sh");
    for (const name of [freestyle, ownHost]) {
      expect(agentConfig).toContain(`${caDir}${name}`);
    }
    // Source a copy whose CA directory is a temp dir, so each case controls
    // which files exist. The export is guarded by the file's existence and
    // does not override a user's own setting.
    const root = mkdtempSync(path.join(tmpdir(), "cmux-devbox-ca-"));
    const home = path.join(root, "home");
    const certs = path.join(root, "certs");
    mkdirSync(home);
    mkdirSync(certs);
    const script = path.join(root, "agent-config.sh");
    writeFileSync(script, readFileSync(ownerAgentConfig, "utf8").replaceAll(caDir, `${certs}/`));
    const nodeCa = async (present: string[], userSet?: string) => {
      for (const name of [freestyle, ownHost]) {
        rmSync(path.join(certs, name), { force: true });
      }
      for (const name of present) {
        writeFileSync(path.join(certs, name), "cert\n");
      }
      const result = await runChild(
        "sh",
        ["-c", `. ${script}; printf '%s' "\${NODE_EXTRA_CA_CERTS-unset}"; [ -z "\${cmux_edge_ca+x}" ] || printf ' leaked'`],
        { env: { ...process.env, HOME: home, NODE_EXTRA_CA_CERTS: userSet } },
      );
      expect(result.status).toBe(0);
      return result.stdout.toString();
    };
    try {
      expect(await nodeCa([])).toBe("unset");
      expect(await nodeCa([freestyle])).toBe(path.join(certs, freestyle));
      expect(await nodeCa([ownHost])).toBe(path.join(certs, ownHost));
      expect(await nodeCa([freestyle, ownHost])).toBe(path.join(certs, freestyle));
      expect(await nodeCa([freestyle, ownHost], "/tmp/mine.crt")).toBe("/tmp/mine.crt");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("concurrent shell starts merge the codex provider once, stay bounded, and leave no writer behind", async () => {
    // Every terminal of a machine sources agent-config.sh at the same moment.
    // The merge once re-read config.toml while writing a shared temp name: one
    // shell's rename made another shell's open output config.toml, and its
    // `cat config.toml` appended the file to itself (an orphaned cat wrote
    // 71.6 GB into a deleted test dir). Each shell runs under `ulimit -f` so a
    // regression fails here instead of filling the disk.
    const hooks = '[hooks.state."/home/cmux/.codex/hooks.json:Stop:0:0"]\ntrusted_hash = "3f0c"\n';
    // The computer-use MCP writer edits the same file on every start; a fake
    // driver on PATH makes both writers race, and both entries must survive.
    const bin = mkdtempSync(path.join(tmpdir(), "cmux-devbox-agent-config-race-bin-"));
    writeFileSync(path.join(bin, "cua-driver"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    try {
      for (const existing of [hooks, null]) {
        for (let round = 0; round < 3; round += 1) {
          const home = mkdtempSync(path.join(tmpdir(), "cmux-devbox-agent-config-race-"));
          try {
            mkdirSync(path.join(home, ".codex"), { recursive: true });
            if (existing !== null) writeFileSync(path.join(home, ".codex/config.toml"), existing);
            const env = {
              ...process.env,
              HOME: home,
              PATH: `${bin}:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin`,
              OPENAI_BASE_URL: "https://example.invalid/v1",
              OPENAI_API_KEY: "cmux-vm-edge-placeholder",
              CMUX_CODEROUTER_URL: "https://example.invalid",
            };
            const results = await Promise.all(Array.from({ length: 8 }, () =>
              runChild("/bin/bash", ["-c", `ulimit -f 256; . ${ownerAgentConfig}`], { env, timeout: 20_000, reapGroup: true }),
            ));
            for (const result of results) {
              expect(result.error).toBeUndefined();
              expect(result.status).toBe(0);
              expect(result.orphans).toBe(false);
            }
            const merged = readFileSync(path.join(home, ".codex/config.toml"), "utf8");
            expect(merged.length).toBeLessThan(4096);
            const parsed = Bun.TOML.parse(merged) as Record<string, unknown>;
            expect(parsed.model_provider).toBe("cmux");
            expect(merged.match(/^model_provider = /gm)).toHaveLength(1);
            expect(merged.match(/^\[model_providers\.cmux\]$/gm)).toHaveLength(1);
            if (existing !== null) expect(merged).toContain('trusted_hash = "3f0c"');
            expect((parsed.mcp_servers as Record<string, unknown> | undefined)?.["cua-driver"]).toBeDefined();
            expect(readdirSync(path.join(home, ".codex")).filter((name) => name.includes("cmux-tmp") || name.startsWith(".cmux-cua-"))).toEqual([]);
          } finally {
            rmSync(home, { recursive: true, force: true });
          }
        }
      }
    } finally {
      rmSync(bin, { recursive: true, force: true });
    }
  }, 120_000);

  test("the bake keeps caller model env through both owner checks, then verifies the team default", () => {
    const bake = readScript("build-devbox-freestyle.ts");
    const steps = [...bake.matchAll(/await step\(\s*"([^"]+)"/g)].map((match) => match[1]);
    const ordered = ["vm-kind-bake-owner", "agent-config", "agent-hooks", "vm-kind-default", "model-plane-env", "settle-before-snapshot"];
    for (const name of ordered) expect(steps.filter((step) => step === name)).toHaveLength(1);
    for (let i = 1; i < ordered.length; i++) {
      expect(steps.indexOf(ordered[i - 1])).toBeLessThan(steps.indexOf(ordered[i]));
    }
  });

  // Rebake 43439441654: the work user's ~/.config/cmux did not exist until the
  // claude-onboarding seed made it, after the model-plane env; acpmux watched
  // ~/.config for that folder (on the way to its harness sources), reloaded its
  // catalog, and the live model probe started Claude in team mode on the fresh
  // seed, which Claude rewrote without `theme`. The verify after the snapshot
  // caught it; the bake now makes the folder before the daemon starts and
  // checks the seed itself before the snapshot.
  test("the bake makes the work user's cmux config folder before acpmux starts and checks the Claude team seed before the snapshot", () => {
    const bake = readScript("build-devbox-freestyle.ts");
    const steps = [...bake.matchAll(/await step\(\s*"([^"]+)"/g)].map((match) => match[1]);
    expect(steps.filter((step) => step === "cmux-config-dir")).toHaveLength(1);
    expect(steps.indexOf("cmux-config-dir")).toBeLessThan(steps.indexOf("acpmux-service"));
    expect(steps.indexOf("acpmux-service")).toBeLessThan(steps.indexOf("claude-onboarding"));
    expect(bake).toContain('await step("cmux-config-dir", devboxWorkUserCmuxConfigDirCommand());');
    expect(devboxWorkUserCmuxConfigDirCommand()).toContain(`sudo -n -u ${DEVBOX_WORK_USER} mkdir -p ${DEVBOX_WORK_HOME}/.config/cmux`);
    expect(bake).toContain(
      'await step("settle-before-snapshot", `${devboxSettleBeforeSnapshotCommand()} && ${devboxClaudeTeamOnboardingCheckCommand()}`);',
    );
    expect(readScript("verify-devbox-image.ts")).toContain("  devboxClaudeTeamCloneCheckCommand(),");
  });

  test("the Claude team seed check passes on the seed and fails on the config a Claude start rewrote", async () => {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-claude-team-seed-"));
    try {
      const homes = [path.join(root, "root"), path.join(root, "work")];
      const configs = homes.map((home) => path.join(home, ".config/cmux/claude-team/.claude.json"));
      const seeded = await runChild("python3", ["-I", path.join(templateDir, "claude-onboarding.py"), ...configs], {
        env: { ...process.env, ANTHROPIC_API_KEY: "cmux-vm-edge-placeholder" },
      });
      expect(seeded.status).toBe(0);
      const check = devboxClaudeTeamOnboardingCheckCommand(homes);
      const fresh = await runChild("/bin/sh", ["-c", check]);
      expect(fresh.stdout).toContain("claude-team-onboarding-ok");
      expect(fresh.status).toBe(0);
      // The work user's file as the failing verify read it: Claude kept the
      // seed's other keys and dropped `theme` (its default) when it wrote.
      writeFileSync(
        configs[1],
        JSON.stringify({
          customApiKeyResponses: { approved: ["-vm-edge-placeholder"], rejected: [] },
          hasCompletedOnboarding: true,
          projects: { "/": { hasTrustDialogAccepted: true } },
          firstStartTime: "2026-11-13T14:19:03.206Z",
          firstStartVersion: "2.1.299",
          migrationVersion: 14,
        }),
        { mode: 0o600 },
      );
      const rewritten = await runChild("/bin/sh", ["-c", check]);
      expect(rewritten.status).not.toBe(0);
      expect(rewritten.stdout).not.toContain("claude-team-onboarding-ok");
      // A start that kept `theme` still leaves per-install ids every clone would share.
      writeFileSync(
        configs[1],
        JSON.stringify({
          customApiKeyResponses: { approved: ["-vm-edge-placeholder"], rejected: [] },
          hasCompletedOnboarding: true,
          theme: "dark",
          projects: { "/": { hasTrustDialogAccepted: true } },
          firstStartTime: "2026-11-13T14:19:03.206Z",
        }),
        { mode: 0o600 },
      );
      expect((await runChild("/bin/sh", ["-c", check])).status).not.toBe(0);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  // rebake 46248413354: Claude started in team mode while the daemon was up and
  // rewrote the work user's team config (machineID, userID, firstStartTime).
  // claude-onboarding.py never overwrites a file that exists, so `clean` has
  // to remove it or the rewritten file ships in every clone.
  test("clean resets a team config a Claude start rewrote mid-bake, so the reseed passes the pre-snapshot check", async () => {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-claude-team-reset-"));
    try {
      const homes = [path.join(root, "root"), path.join(root, "work")];
      const configs = homes.map((home) => path.join(home, ".config/cmux/claude-team/.claude.json"));
      const seed = () =>
        runChild("python3", ["-I", path.join(templateDir, "claude-onboarding.py"), ...configs], {
          env: { ...process.env, ANTHROPIC_API_KEY: "cmux-vm-edge-placeholder" },
        });
      expect((await seed()).status).toBe(0);
      writeFileSync(
        configs[1],
        JSON.stringify({
          customApiKeyResponses: { approved: ["-vm-edge-placeholder"], rejected: [] },
          hasCompletedOnboarding: true,
          projects: { "/": { hasTrustDialogAccepted: true } },
          firstStartTime: "2026-11-29T10:08:27.695Z",
          machineID: "212e9cd9",
          userID: "eccd79fd",
        }),
        { mode: 0o600 },
      );
      mkdirSync(path.join(homes[1], ".config/cmux/claude-team/projects"), { recursive: true });
      for (const home of homes) writeFileSync(path.join(home, ".claude.json"), "{}\n");
      const check = devboxClaudeTeamOnboardingCheckCommand(homes);
      // Without the reset the seed keeps the rewritten file and the check fails.
      expect((await seed()).status).toBe(0);
      expect((await runChild("/bin/sh", ["-c", check])).status).not.toBe(0);
      const reset = await runChild("/bin/sh", ["-c", devboxClaudeBakeStateResetCommand(homes)]);
      expect(reset.status).toBe(0);
      for (const home of homes) {
        expect(existsSync(path.join(home, ".claude.json"))).toBe(false);
        expect(existsSync(path.join(home, ".config/cmux/claude-team"))).toBe(false);
      }
      expect((await seed()).status).toBe(0);
      const after = await runChild("/bin/sh", ["-c", check]);
      expect(after.stdout).toContain("claude-team-onboarding-ok");
      expect(after.status).toBe(0);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("the bake's clean runs the Claude state reset before claude-onboarding reseeds", () => {
    const bake = readScript("build-devbox-freestyle.ts");
    const clean = bake.indexOf('await step("clean", `');
    expect(clean).toBeGreaterThan(-1);
    expect(bake.slice(clean, bake.indexOf("\n", clean))).toContain("${devboxClaudeBakeStateResetCommand()}");
    expect(clean).toBeLessThan(bake.indexOf('await step("claude-onboarding"'));
    expect(devboxClaudeBakeStateResetCommand()).toContain(`rm -rf /root/.config/cmux/claude-team ${DEVBOX_WORK_HOME}/.config/cmux/claude-team`);
  });

  test("the clone's Claude team check takes the warm pool's start after resume and refuses ids from the bake", async () => {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-claude-team-clone-"));
    try {
      const homes = [path.join(root, "root"), path.join(root, "work")];
      const configs = homes.map((home) => path.join(home, ".config/cmux/claude-team/.claude.json"));
      const stamp = path.join(root, "image-stamp");
      writeFileSync(stamp, "cmux-devbox test\n");
      const bakedAt = new Date("2026-11-27T06:48:35Z");
      utimesSync(stamp, bakedAt, bakedAt);
      const seeded = await runChild("python3", ["-I", path.join(templateDir, "claude-onboarding.py"), ...configs], {
        env: { ...process.env, ANTHROPIC_API_KEY: "cmux-vm-edge-placeholder" },
      });
      expect(seeded.status).toBe(0);
      const check = devboxClaudeTeamCloneCheckCommand(homes, stamp);
      expect((await runChild("/bin/sh", ["-c", check])).stdout).toContain("claude-team-onboarding-ok");
      // The work user's file as rebake 45947789684's verify read it: the warm
      // pool's Claude started 8 s after resume and dropped `theme`.
      const started = (firstStartTime: string) =>
        writeFileSync(
          configs[1],
          JSON.stringify({
            customApiKeyResponses: { approved: ["-vm-edge-placeholder"], rejected: [] },
            hasCompletedOnboarding: true,
            projects: { "/": { hasTrustDialogAccepted: true } },
            firstStartTime,
            machineID: "m",
            userID: "u",
          }),
          { mode: 0o600 },
        );
      started("2026-11-27T06:57:31.874Z");
      const resumed = await runChild("/bin/sh", ["-c", check]);
      expect(resumed.stdout).toContain("claude-team-onboarding-ok");
      expect(resumed.status).toBe(0);
      // Ids from a start before the stamp came from the bake: every clone shares them.
      started("2026-11-27T06:40:00.000Z");
      expect((await runChild("/bin/sh", ["-c", check])).status).not.toBe(0);
      // Ids with no start time, or a lost trust entry, fail too.
      writeFileSync(configs[1], JSON.stringify({ hasCompletedOnboarding: true, theme: "dark", projects: { "/": { hasTrustDialogAccepted: true } }, customApiKeyResponses: { approved: ["-vm-edge-placeholder"] }, userID: "u" }), { mode: 0o600 });
      expect((await runChild("/bin/sh", ["-c", check])).status).not.toBe(0);
      started("2026-11-27T06:57:31.874Z");
      chmodSync(configs[1], 0o644);
      expect((await runChild("/bin/sh", ["-c", check])).status).not.toBe(0);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("the bake team-default command resets owner and rejects any persisted caller model env", async () => {
    const root = mkdtempSync(path.join(tmpdir(), "cmux-bake-team-default-"));
    const kind = path.join(root, "kind");
    const home = path.join(root, "home");
    const config = path.join(root, "agent-config.sh");
    try {
      writeFileSync(kind, "owner\n");
      writeFileSync(config, read("agent-config.sh")
        .replaceAll("/etc/cmux/vm-kind", kind)
        .replaceAll("/etc/cmux/model-plane.env", path.join(root, "no-baked-model-env"))
        .replaceAll("/etc/cmux/claude-onboarding.py", path.join(templateDir, "claude-onboarding.py")));
      const command = devboxTeamKindDefaultCommand(kind, home, config);
      const result = await runChild("/bin/bash", ["-c", command], { env: { PATH: process.env.PATH ?? "/usr/bin:/bin" } });
      expect(result.status).toBe(0);
      expect(result.stdout).toContain("team-kind-keeps-no-caller-env");
      expect(readFileSync(kind, "utf8")).toBe("team\n");
      expect(existsSync(home)).toBe(false);
      // Prove the assertion rejects a generator that retains the caller key
      // or endpoint, rather than merely checking that the reset ran.
      for (const variable of ["OPENAI_API_KEY", "OPENAI_BASE_URL"]) {
        writeFileSync(config, `mkdir -p "$HOME"; printf '%s' "$${variable}" > "$HOME/leak"\n`);
        const leaked = await runChild("/bin/bash", ["-c", command], { env: { PATH: process.env.PATH ?? "/usr/bin:/bin" } });
        expect(leaked.status).not.toBe(0);
        expect(leaked.stdout).not.toContain("team-kind-keeps-no-caller-env");
      }
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("agent config generator adds the codex provider around hook trust state another writer left first", async () => {
    // The bake runs `cmux-tui agent hook install codex` before any shell has
    // seen a boot env, so ~/.codex/config.toml already exists with only the
    // hook trust table. The provider block goes in around it: bare key on
    // top, tables at the end, trust state untouched, one TOML document.
    const home = mkdtempSync(path.join(tmpdir(), "cmux-devbox-agent-config-merge-"));
    try {
      mkdirSync(path.join(home, ".codex"), { recursive: true });
      const hooks = [
        "[hooks]",
        "",
        '[hooks.state."/home/cmux/.codex/hooks.json:Stop:0:0"]',
        'trusted_hash = "3f0c"',
        "",
      ].join("\n");
      writeFileSync(path.join(home, ".codex/config.toml"), hooks);
      const env = {
        ...process.env,
        HOME: home,
        // Keep modern Python on macOS/CI while excluding a developer's local
        // cua-driver; this case isolates Codex provider merging.
        PATH: "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
        OPENAI_BASE_URL: "https://example.invalid/v1",
        OPENAI_API_KEY: "cmux-vm-edge-placeholder",
        CMUX_CODEROUTER_URL: "https://example.invalid",
      };
      expect((await runChild("/bin/bash", ["-c", `. ${ownerAgentConfig}`], { env })).status).toBe(0);
      const merged = readFileSync(path.join(home, ".codex/config.toml"), "utf8");
      const parsed = Bun.TOML.parse(merged) as Record<string, unknown>;
      expect(parsed.model_provider).toBe("cmux");
      expect(parsed.hooks).toEqual({ state: { "/home/cmux/.codex/hooks.json:Stop:0:0": { trusted_hash: "3f0c" } } });
      expect(parsed.model_providers).toEqual({
        cmux: {
          name: "cmux",
          base_url: "https://example.invalid/v1",
          env_key: "OPENAI_API_KEY",
          wire_api: "responses",
          requires_openai_auth: false,
          supports_websockets: false,
          env_http_headers: {
            "x-cmux-surface-id": "CMUX_SURFACE_ID",
            "x-cmux-workspace-id": "CMUX_WORKSPACE_ID",
          },
        },
      });
      expect(parsed.history).toEqual({ persistence: "save-all" });
      // The bare key precedes the first table header, or TOML would file it under [hooks].
      expect(merged.indexOf('model_provider = "cmux"')).toBeLessThan(merged.indexOf("[hooks]"));
      expect(readdirSync(path.join(home, ".codex")).filter((name) => name.includes("cmux-tmp"))).toEqual([]);
      // Idempotent: a second login sees the provider and rewrites nothing.
      expect((await runChild("/bin/bash", ["-c", `. ${ownerAgentConfig}`], { env })).status).toBe(0);
      expect(readFileSync(path.join(home, ".codex/config.toml"), "utf8")).toBe(merged);
      // A config that already names a provider is the user's, even without
      // ours, however the key is spaced (TOML allows none around "=").
      for (const theirs of [
        'model_provider = "openai"\n',
        'model_provider="openai"\n',
        '  model_provider\t=  "openai"\n',
        '"model_provider" = "openai"\n',
        "'model_provider' = \"openai\"\n",
        '"model\\u005fprovider" = "openai"\n',
        '[ model_providers . cmux ]\nname = "x"\n',
        '[ "model_providers" . "cmux" ]\nname = "x"\n',
        "[ 'model_providers' . 'cmux' ]\nname = \"x\"\n",
        'model_providers.cmux.name = "x"\n',
        ' [history]\npersistence = "none"\n',
        ' [ "history" ]\npersistence = "none"\n',
        "['history']\npersistence = \"none\"\n",
        'history = { persistence = "none" }\n',
        'model_provider = "unterminated\n',
      ]) {
        writeFileSync(path.join(home, ".codex/config.toml"), theirs);
        expect((await runChild("/bin/bash", ["-c", `. ${ownerAgentConfig}`], { env })).status).toBe(0);
        expect(readFileSync(path.join(home, ".codex/config.toml"), "utf8")).toBe(theirs);
      }
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("agent config generator installs an idempotent CUA MCP server for every bundled agent", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-devbox-cua-config-"));
    const bin = mkdtempSync(path.join(tmpdir(), "cmux-devbox-cua-bin-"));
    const driver = path.join(bin, "cua-driver");
    writeFileSync(driver, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    try {
      const claudeConfig = {
        hasCompletedOnboarding: true,
        mcpServers: { existing: { command: "existing-mcp", args: [] } },
      };
      mkdirSync(path.join(home, ".codex"), { recursive: true });
      mkdirSync(path.join(home, ".config/opencode"), { recursive: true });
      writeFileSync(path.join(home, ".claude.json"), JSON.stringify(claudeConfig));
      writeFileSync(
        path.join(home, ".codex/config.toml"),
        '[mcp_servers.existing]\ncommand = "existing-mcp"\nargs = []\n',
      );
      writeFileSync(
        path.join(home, ".config/opencode/opencode.json"),
        JSON.stringify({ mcp: { existing: { type: "local", command: ["existing-mcp"] } } }),
      );
      const env = {
        ...process.env,
        HOME: home,
        PATH: `${bin}:${process.env.PATH ?? "/usr/bin:/bin"}`,
        OPENAI_BASE_URL: "",
        OPENAI_API_KEY: "",
        CMUX_CODEROUTER_URL: "",
        ANTHROPIC_BASE_URL: "",
        ANTHROPIC_API_KEY: "",
      };
      const source = `. ${ownerAgentConfig}; cmux_write_cua_mcp_config allow-missing`;
      expect((await runChild("/bin/bash", ["-c", source], { env })).status).toBe(0);

      const claude = JSON.parse(readFileSync(path.join(home, ".claude.json"), "utf8")) as {
        hasCompletedOnboarding: boolean;
        mcpServers: Record<string, { command: string; args: string[] }>;
      };
      expect(claude.hasCompletedOnboarding).toBe(true);
      expect(claude.mcpServers.existing).toEqual({ command: "existing-mcp", args: [] });
      expect(claude.mcpServers["cua-computer-use"]).toEqual({ command: driver, args: ["mcp"] });

      const codex = Bun.TOML.parse(readFileSync(path.join(home, ".codex/config.toml"), "utf8")) as {
        mcp_servers: Record<string, { command: string; args: string[] }>;
      };
      expect(codex.mcp_servers.existing).toEqual({ command: "existing-mcp", args: [] });
      expect(codex.mcp_servers["cua-driver"]).toEqual({ command: driver, args: ["mcp"] });

      const opencode = JSON.parse(readFileSync(path.join(home, ".config/opencode/opencode.json"), "utf8")) as {
        mcp: Record<string, unknown>;
      };
      expect(opencode.mcp.existing).toEqual({ type: "local", command: ["existing-mcp"] });
      expect(opencode.mcp["cua-driver"]).toEqual({
        type: "local",
        command: [driver, "mcp"],
        enabled: true,
      });

      const after = [
        ".claude.json",
        ".codex/config.toml",
        ".config/opencode/opencode.json",
      ].map((relative) => readFileSync(path.join(home, relative), "utf8"));
      expect((await runChild("/bin/bash", ["-c", source], { env })).status).toBe(0);
      expect([
        ".claude.json",
        ".codex/config.toml",
        ".config/opencode/opencode.json",
      ].map((relative) => readFileSync(path.join(home, relative), "utf8"))).toEqual(after);

      writeFileSync(path.join(home, ".codex/config.toml"), "[mcp_servers\n");
      expect((await runChild("/bin/bash", ["-c", source], { env })).status).toBe(0);
      expect(readFileSync(path.join(home, ".codex/config.toml"), "utf8")).toBe("[mcp_servers\n");
    } finally {
      rmSync(home, { recursive: true, force: true });
      rmSync(bin, { recursive: true, force: true });
    }
  });

  test("agent config generator writes CUA to the selected OpenCode config", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-devbox-cua-opencode-selected-"));
    const bin = mkdtempSync(path.join(tmpdir(), "cmux-devbox-cua-opencode-bin-"));
    const driver = path.join(bin, "cua-driver");
    const selected = path.join(home, ".config/cmux/opencode-team.json");
    writeFileSync(driver, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    try {
      const env = {
        ...process.env,
        HOME: home,
        PATH: `${bin}:${process.env.PATH ?? "/usr/bin:/bin"}`,
        OPENCODE_CONFIG: selected,
        OPENAI_BASE_URL: "",
        OPENAI_API_KEY: "",
        CMUX_CODEROUTER_URL: "",
        ANTHROPIC_BASE_URL: "",
        ANTHROPIC_API_KEY: "",
      };
      const source = `. ${ownerAgentConfig}; cmux_write_cua_mcp_config allow-missing`;
      expect((await runChild("/bin/bash", ["-c", source], { env })).status).toBe(0);

      const config = JSON.parse(readFileSync(selected, "utf8")) as {
        mcp: Record<string, unknown>;
      };
      expect(config.mcp["cua-driver"]).toEqual({
        type: "local",
        command: [driver, "mcp"],
        enabled: true,
      });
      expect(existsSync(path.join(home, ".config/opencode/opencode.json"))).toBe(false);
    } finally {
      rmSync(home, { recursive: true, force: true });
      rmSync(bin, { recursive: true, force: true });
    }
  });

  test("agent config generator reports per-file write errors without a traceback", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-devbox-cua-opencode-error-"));
    const bin = mkdtempSync(path.join(tmpdir(), "cmux-devbox-cua-opencode-error-bin-"));
    const driver = path.join(bin, "cua-driver");
    const blocked = path.join(home, "blocked");
    const selected = path.join(blocked, "opencode.json");
    writeFileSync(driver, "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    writeFileSync(blocked, "not a directory");
    try {
      const env = {
        ...process.env,
        HOME: home,
        PATH: `${bin}:${process.env.PATH ?? "/usr/bin:/bin"}`,
        OPENCODE_CONFIG: selected,
        OPENAI_BASE_URL: "",
        OPENAI_API_KEY: "",
        CMUX_CODEROUTER_URL: "",
        ANTHROPIC_BASE_URL: "",
        ANTHROPIC_API_KEY: "",
      };
      const source = `. ${ownerAgentConfig}; cmux_write_cua_mcp_config allow-missing`;
      const result = await runChild("/bin/bash", ["-c", source], { env });
      expect(result.status).toBe(0);
      const stderr = result.stderr.toString();
      expect(stderr).toBe(
        "cmux: unable to update OpenCode computer-use configuration; keeping existing settings.\n",
      );
      expect(stderr).not.toContain("Traceback");
      expect(stderr.trim().split("\n")).toHaveLength(1);
    } finally {
      rmSync(home, { recursive: true, force: true });
      rmSync(bin, { recursive: true, force: true });
    }
  });

  test("agent config generator materializes the coderouter plane from boot env", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-devbox-agent-config-"));
    try {
      const result = await runChild(
        "bash",
        ["-c", `. ${ownerAgentConfig}`],
        {
          env: {
            ...process.env,
            HOME: home,
            OPENAI_BASE_URL: "https://example.invalid/v1",
            OPENAI_API_KEY: "cmux-vm-edge-placeholder",
            CMUX_CODEROUTER_URL: "https://example.invalid",
            ANTHROPIC_BASE_URL: "https://example.invalid",
            ANTHROPIC_API_KEY: "cmux-vm-edge-placeholder",
            CMUX_VM_ID: "11111111-2222-4333-8444-555555555555",
          },
        },
      );
      expect(result.status).toBe(0);
      const codex = readFileSync(path.join(home, ".codex/config.toml"), "utf8");
      expect(codex).toContain('model_provider = "cmux"');
      expect(codex).toContain('base_url = "https://example.invalid/v1"');
      expect(codex).toContain('wire_api = "responses"');
      // The /v1 plane is HTTP-only; pin the Responses WebSocket transport off
      // instead of relying on the custom-provider default.
      expect(codex).toContain("supports_websockets = false");
      expect(codex).toContain('persistence = "save-all"');
      // Every model-plane var is persisted generically, single-quoted.
      const plane = readFileSync(path.join(home, ".config/cmux/model-plane.env"), "utf8");
      expect(plane).toBe(
        [
          "# generated by cmux from machine boot env; managed, do not edit",
          "export OPENAI_BASE_URL='https://example.invalid/v1'",
          "export OPENAI_API_KEY='cmux-vm-edge-placeholder'",
          "export CMUX_CODEROUTER_URL='https://example.invalid'",
          "export ANTHROPIC_BASE_URL='https://example.invalid'",
          "export ANTHROPIC_API_KEY='cmux-vm-edge-placeholder'",
          "export CMUX_VM_ID='11111111-2222-4333-8444-555555555555'",
          "",
        ].join("\n"),
      );
      // pi: the built-in openai-codex provider is pointed at the plane with
      // the public placeholder JWT (pi requires a JWT-shaped key
      // client-side). No route-token header is configured: the edge injects
      // it, so the file carries no secret and no header line.
      const pi = readFileSync(path.join(home, ".pi/agent/models.json"), "utf8");
      expect(JSON.parse(pi)).toEqual({
        providers: {
          "openai-codex": {
            name: "cmux",
            baseUrl: "https://example.invalid/v1",
            apiKey:
              "e30.eyJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiY29kZXJvdXRlciJ9fQ.signature",
          },
        },
      });
      expect(pi).not.toContain("x-coderouter-route-token");
      expect(pi).not.toContain("crt_");
      // claude: env only, nothing generated.
      expect(existsSync(path.join(home, ".claude"))).toBe(false);
      // opencode config is lazy; a normal shell never contacts the endpoint.
      expect(existsSync(path.join(home, ".config/cmux/opencode-team.json"))).toBe(false);
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("opencode config is fetched from the coderouter endpoint and de-tokenized", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-devbox-opencode-"));
    let authorization: string | undefined;
    const server = await listen((request, response) => {
      authorization = request.headers.authorization;
      response.setHeader("content-type", "application/json");
      response.end(
        JSON.stringify({
          provider: {
            go: {
              npm: "@ai-sdk/openai-compatible",
              options: {
                baseURL: "http://127.0.0.1:9/api/coderouter/opencode/proxy/go",
                apiKey: "crt_test-token",
              },
            },
          },
        }),
      );
    });
    try {
      // Shell initialization must never perform optional network discovery.
      await sourceAgentConfig(home, server.origin);
      expect(authorization).toBeUndefined();
      await sourceAgentConfig(home, server.origin, true);
      // The guest sends only the placeholder; the edge adds the route token.
      expect(authorization).toBe("Bearer cmux-vm-edge-placeholder");
      const configPath = path.join(home, ".config/cmux/opencode-team.json");
      const written = readFileSync(configPath, "utf8");
      // A route token the endpoint inlined is swapped for a runtime env
      // reference (as is the placeholder itself), so no token lands on disk.
      expect(JSON.parse(written)).toEqual({
        provider: {
          go: {
            npm: "@ai-sdk/openai-compatible",
            options: {
              baseURL: "http://127.0.0.1:9/api/coderouter/opencode/proxy/go",
              apiKey: "{env:OPENAI_API_KEY}",
            },
          },
        },
      });
      expect(written).not.toContain("crt_test-token");
      // Write-if-missing: a second shell leaves the user's file alone.
      authorization = undefined;
      await sourceAgentConfig(home, server.origin, true);
      expect(authorization).toBeUndefined();
    } finally {
      await server.close();
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("concurrent OpenCode starts wait for one authenticated config and preserve a user file", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-opencode-concurrent-"));
    let requests = 0;
    let started = 0;
    let releaseResponse!: () => void;
    const allStarted = new Promise<void>((resolve) => { releaseResponse = resolve; });
    const server = await listen((_request, response) => {
      requests += 1;
      void allStarted.then(() => {
        response.end(JSON.stringify({ provider: { go: { options: { apiKey: "crt_test" } } } }));
      });
    });
    try {
      await Promise.all(Array.from({ length: 4 }, () => sourceAgentConfig(home, server.origin, true, () => {
        if (++started === 4) releaseResponse();
      })));
      expect(requests).toBe(1);
      const config = path.join(home, ".config/cmux/opencode-team.json");
      expect(JSON.parse(readFileSync(config, "utf8")).provider.go.options.apiKey).toBe("{env:OPENAI_API_KEY}");
      writeFileSync(config, '{"provider":{"mine":{}}}');
      await sourceAgentConfig(home, server.origin, true);
      expect(readFileSync(config, "utf8")).toBe('{"provider":{"mine":{}}}');
      expect(requests).toBe(1);
    } finally {
      releaseResponse();
      await server.close();
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("failed OpenCode config cannot launch a command without its configured provider", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-opencode-failure-"));
    let requests = 0;
    const server = await listen((_request, response) => {
      requests += 1;
      response.statusCode = 503;
      response.end("unavailable");
    });
    try {
      await expect(sourceAgentConfig(home, server.origin, true)).rejects.toThrow();
      await expect(sourceAgentConfig(home, server.origin, true)).rejects.toThrow();
      expect(requests).toBe(1);
      expect(existsSync(path.join(home, ".config/cmux/opencode-team.json"))).toBe(false);
    } finally {
      await server.close();
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("opencode config tolerates a coderouter without a usable account", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-devbox-opencode-503-"));
    let body = JSON.stringify({ error: "no_usable_account" });
    let status = 503;
    const server = await listen((_request, response) => {
      response.statusCode = status;
      response.setHeader("content-type", "application/json");
      response.end(body);
    });
    try {
      const configPath = path.join(home, ".config/cmux/opencode-team.json");
      // 503 no_usable_account: nothing written, the shell exits clean.
      await expect(sourceAgentConfig(home, server.origin, true)).rejects.toThrow();
      expect(existsSync(configPath)).toBe(false);
      // An empty catalog is not persisted either (it would block retries).
      rmSync(path.join(home, ".cache/cmux"), { recursive: true, force: true });
      body = JSON.stringify({ provider: {} });
      status = 200;
      await expect(sourceAgentConfig(home, server.origin, true)).rejects.toThrow();
      expect(existsSync(configPath)).toBe(false);
    } finally {
      await server.close();
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("opencode config names the way out when the team has no OpenCode account", async () => {
    const home = mkdtempSync(path.join(tmpdir(), "cmux-devbox-opencode-403-"));
    const message = "No OpenCode account is shared with this Cloud machine's team. Or use your own provider sign-in on this machine: run `cr use own opencode`.";
    const server = await listen((_request, response) => {
      response.statusCode = 403;
      response.setHeader("content-type", "application/json");
      response.end(JSON.stringify({ error: { message, type: "invalid_request_error", code: "no_account_configured" } }));
    });
    try {
      const result = await runChild("/bin/bash", ["-c", `. ${ownerAgentConfig}; cmux_ensure_opencode_config`], {
        env: {
          PATH: process.env.PATH ?? "/usr/bin:/bin",
          HOME: home,
          CMUX_CODEROUTER_URL: server.origin,
          OPENAI_BASE_URL: `${server.origin}/v1`,
          OPENAI_API_KEY: "cmux-vm-edge-placeholder",
        },
      });
      expect(result.status).toBe(78);
      expect(result.stderr).toBe(`cmux: ${message}\n`);
      expect(result.stderr).not.toContain("retry");
      expect(existsSync(path.join(home, ".config/cmux/opencode-team.json"))).toBe(false);
    } finally {
      await server.close();
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("claude transcript retention is pinned everywhere", () => {
    const managed = '{ "cleanupPeriodDays": 99999, "skipDangerousModePermissionPrompt": true }';
    expect(dockerfile).toContain(managed);
    expect(readScript("build-devbox-freestyle.ts")).toContain(managed);
  });

  // Leo, 2026-11-18, "can you make this accept", "they shouldnt hold em". Accept is a default in the person's
  // user settings, never a managed setting: managed settings outrank the person's, and their "refuse" must win.
  test("messages from other sessions are a user-settings default, never a managed one", () => {
    for (const source of [dockerfile, readScript("build-devbox-freestyle.ts"), readScript("cmux-vm-image/bake.ts")]) {
      expect(source).not.toMatch(/managed-settings[^\n]*crossSessionInbound/);
      expect(source).not.toContain("managed-settings.d");
    }
    expect(dockerfile).toContain("claude-onboarding.py --settings-default /root/.claude/settings.json");
    expect(dockerfile).toContain("sudo -n -u cmux python3 -I /etc/cmux/claude-onboarding.py --settings-default /home/cmux/.claude/settings.json");
    expect(readScript("build-devbox-freestyle.ts")).toContain('step("claude-settings-defaults", devboxClaudeSettingsDefaultsCommand())');
    expect(readScript("cmux-vm-image/bake.ts")).toContain('L.step(vm, "claude-settings-defaults", devboxClaudeSettingsDefaultsCommand())');
    expect(readScript("verify-devbox-image.ts")).toContain("devboxClaudeSettingsDefaultsCheckCommand()");
    expect(devboxClaudeSettingsDefaultsCommand()).toContain(`sudo -n -u ${DEVBOX_WORK_USER} python3 -I /etc/cmux/claude-onboarding.py --settings-default ${DEVBOX_WORK_HOME}/.claude/settings.json`);
  });

  test("claude-onboarding.py --settings-default adds only the keys a person's settings.json does not set", async () => {
    const root = mkdtempSync(path.join(tmpdir(), "claude-settings-defaults-"));
    try {
      const refused = path.join(root, "refused/settings.json");
      mkdirSync(path.dirname(refused));
      writeFileSync(refused, '{"crossSessionInbound":"refuse","theme":"dark"}');
      const held = path.join(root, "held/settings.json");
      mkdirSync(path.dirname(held));
      writeFileSync(held, '{"crossSessionInbound":"hold"}');
      const hooks = path.join(root, "hooks/settings.json");
      mkdirSync(path.dirname(hooks));
      writeFileSync(hooks, '{"hooks":{"Stop":[]}}');
      // writeFileSync's mode is masked by the runner's umask (027 on some pool runners gave 0o640): set it outright.
      chmodSync(hooks, 0o644);
      const fresh = path.join(root, "fresh/.claude/settings.json");
      const result = await runChild("python3", ["-I", path.join(templateDir, "claude-onboarding.py"), "--settings-default", refused, held, hooks, fresh], { timeout: 10_000 });
      expect(result.status).toBe(0);
      expect(readFileSync(refused, "utf8")).toBe('{"crossSessionInbound":"refuse","theme":"dark"}');
      expect(readFileSync(held, "utf8")).toBe('{"crossSessionInbound":"hold"}');
      expect(JSON.parse(readFileSync(hooks, "utf8"))).toEqual({ hooks: { Stop: [] }, crossSessionInbound: "accept" });
      expect(statSync(hooks).mode & 0o777).toBe(0o644);
      expect(JSON.parse(readFileSync(fresh, "utf8"))).toEqual({ crossSessionInbound: "accept" });
      expect(statSync(fresh).mode & 0o777).toBe(0o600);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  for (const [label, existing] of [["accept", "accept"], ["hold", "hold"], ["refuse", "refuse"]] as const) {
    test(`Claude settings verifier accepts an existing ${label} choice`, async () => {
      const root = mkdtempSync(path.join(tmpdir(), `claude-settings-verify-${label}-`));
      try {
        const file = path.join(root, "settings.json");
        writeFileSync(file, JSON.stringify({ crossSessionInbound: existing }));
        const seeded = await runChild("python3", ["-I", path.join(templateDir, "claude-onboarding.py"), "--settings-default", file], { timeout: 10_000 });
        expect(seeded.status).toBe(0);
        const result = await runChild("/bin/sh", ["-c", devboxClaudeSettingsDefaultsCheckCommand([file], null)]);
        expect(result.status).toBe(0);
        expect(result.stdout).toContain("claude-settings-defaults-ok");
        expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ crossSessionInbound: existing });
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    });
  }

  test("Claude settings verifier requires accept when the key was unset", async () => {
    const root = mkdtempSync(path.join(tmpdir(), "claude-settings-verify-unset-"));
    try {
      const file = path.join(root, "settings.json");
      writeFileSync(file, "{}\n");
      const unseeded = await runChild("/bin/sh", ["-c", devboxClaudeSettingsDefaultsCheckCommand([file], null)]);
      expect(unseeded.status).not.toBe(0);
      const seeded = await runChild("python3", ["-I", path.join(templateDir, "claude-onboarding.py"), "--settings-default", file], { timeout: 10_000 });
      expect(seeded.status).toBe(0);
      expect(JSON.parse(readFileSync(file, "utf8"))).toEqual({ crossSessionInbound: "accept" });
      const result = await runChild("/bin/sh", ["-c", devboxClaudeSettingsDefaultsCheckCommand([file], null)]);
      expect(result.status).toBe(0);
      expect(result.stdout).toContain("claude-settings-defaults-ok");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  for (const managedFile of ["managed-settings.json", "managed-settings.d/50-cross-session.json"]) {
    test(`Claude settings verifier rejects a managed override in ${managedFile}`, async () => {
      const root = mkdtempSync(path.join(tmpdir(), "claude-settings-managed-"));
      try {
        const file = path.join(root, "settings.json");
        writeFileSync(file, '{"crossSessionInbound":"refuse"}');
        const managedRoot = path.join(root, "managed");
        const managed = path.join(managedRoot, managedFile);
        mkdirSync(path.dirname(managed), { recursive: true });
        const command = devboxClaudeSettingsDefaultsCheckCommand([file], null).replaceAll("/etc/claude-code", managedRoot);
        writeFileSync(managed, "{}");
        expect((await runChild("/bin/sh", ["-c", command])).status).toBe(0);
        writeFileSync(managed, '{"crossSessionInbound":"accept"}');
        expect((await runChild("/bin/sh", ["-c", command])).status).not.toBe(0);
      } finally {
        rmSync(root, { recursive: true, force: true });
      }
    });
  }

  test("never installs docker (deliberate image-scope choice)", () => {
    // This began as a hard limit: the old sandbox providers could not run
    // Docker at all. Freestyle VMs can (nested virtualization), so this is now
    // a scope choice about image size rather than a platform constraint —
    // revisit it deliberately if the devbox should ship a container runtime.
    expect(dockerfile.toLowerCase()).not.toContain("docker.io");
    expect(dockerfile.toLowerCase()).not.toContain("docker-ce");
    expect(dockerfile.toLowerCase()).not.toContain("get.docker.com");
  });
});

describe("model-plane env reaches provider creates", () => {
  // The workflow provisions coderouter model-plane env (placeholders) into
  // CreateOptions.envs plus the edge rule into CreateOptions.edgeRules; the
  // devbox agent-config generator consumes the env. Freestyle has no VM-level
  // create env, so the driver persists the file the guest sources instead and
  // passes the rule inline on the create.
  test("the model-plane env is baked once, the guest falls back to it, and the edge rule rides inline", () => {
    const driver = readFileSync(
      path.join(import.meta.dirname, "../services/vms/drivers/freestyle.ts"),
      "utf8",
    );
    expect(driver).not.toContain("writeModelPlaneEnv");
    expect(driver).toContain("tls: { rules: tlsRules }");
    expect(readScript("build-devbox-freestyle.ts")).toContain("renderVmGuestModelPlaneEnvFile(vmGuestModelPlaneEnv())");
    expect(readScript("verify-devbox-image.ts")).toContain("test -s /etc/cmux/model-plane.env");
    expect(read("agent-config.sh")).toContain("elif [ -f /etc/cmux/model-plane.env ]; then");
  });
});

// The terminfo overlay the guest resolves TERM against. It is the cmux app's
// Resources/terminfo-overlay (Ghostty's entry under xterm-ghostty and under
// the xterm-256color name cmux exports, bright colors as indexed 38;5;n) as
// infocmp source, because Linux tic cannot read the app's compiled files.
// Compiled here with the local tic and queried like a guest program would.
const hasNcurses = (await runChild("tic", ["-V"])).status === 0 && (await runChild("infocmp", ["-V"])).status === 0;
describe("devbox terminfo overlay", () => {
  (hasNcurses ? test : bunTest.skip)("compiles with tic and serves cmux's capabilities under every exported name", async () => {
    const compiled = mkdtempSync(path.join(tmpdir(), "cmux-terminfo-"));
    /** Queries the compiled overlay with tput and returns its raw output. */
    const tput = async (term: string, ...args: string[]) => {
      const result = await runChild("tput", ["-T", term, ...args], { env: { ...process.env, TERMINFO: compiled, TERMINFO_DIRS: compiled } });
      expect({ term, args, status: result.status, stderr: result.stderr.toString() }).toMatchObject({ term, args, status: 0 });
      return result.stdout;
    };
    /** Dumps a compiled overlay entry with infocmp. */
    const infocmp = async (term: string) => {
      const result = await runChild("infocmp", ["-x", "-A", compiled, term]);
      expect({ term, status: result.status, stderr: result.stderr.toString() }).toMatchObject({ term, status: 0 });
      return result.stdout.toString();
    };
    try {
      const tic = await runChild("tic", ["-x", "-o", compiled, path.join(templateDir, "cmux-terminfo.src")]);
      expect({ status: tic.status, stderr: tic.stderr.toString() }).toMatchObject({ status: 0 });
      for (const term of ["xterm-ghostty", "ghostty", "xterm-256color"]) {
        expect((await tput(term, "colors")).trim()).toBe("256");
        const caps = await infocmp(term);
        expect(caps).toMatch(/\bTc\b/);
        expect(caps).toMatch(/\bSu\b/);
        expect(caps).toMatch(/\bfullkbd\b/);
        // Bright black is the indexed sequence, not SGR 90 (invisible ghost text).
        expect(await tput(term, "setaf", "8")).toBe("\x1b[38;5;8m");
        expect(await tput(term, "setab", "8")).toBe("\x1b[48;5;8m");
        expect(await tput(term, "setaf", "7")).toBe("\x1b[37m");
        expect(await tput(term, "setaf", "16")).toBe("\x1b[38;5;16m");
      }
    } finally {
      rmSync(compiled, { recursive: true, force: true });
    }
  });

  test("the bake installs it before seeding ble.sh's per-TERM tput caches", () => {
    // Both recipes: ble.sh caches tput output per TERM, so a seed taken
    // against stock terminfo would replay stock SGR 90 forever.
    const bake = readScript("build-devbox-freestyle.ts");
    expect(bake.indexOf('await step("terminfo"')).toBeGreaterThan(0);
    expect(bake.indexOf('await step("terminfo"')).toBeLessThan(bake.indexOf('await step(\n    "devshell"'));
    expect(bake).toContain('await put("cmux-terminfo.sh", "/etc/profile.d/cmux-terminfo.sh")');
    expect(dockerfile.indexOf("tic -x -o /etc/terminfo")).toBeGreaterThan(0);
    expect(dockerfile.indexOf("tic -x -o /etc/terminfo")).toBeLessThan(dockerfile.indexOf("blesh-cache-seed"));
    expect(dockerfile).toContain("xterm-ghostty; do");
    expect(readFileSync(path.join(templateDir, "cmux-terminfo.sh"), "utf8")).toContain("TERMINFO_DIRS=/etc/terminfo:");
  });
});

describe("devbox cmux-machine-health", () => {
  const bake = readScript("build-devbox-freestyle.ts");
  const at = (label: string) => {
    const i = bake.indexOf(`await step("${label}"`);
    expect({ label, found: i > 0 }).toEqual({ label, found: true });
    return i;
  };
  const stepsAfter = (i: number) => bake.slice(i).match(/await step\("[^"]+"/g) ?? [];

  test("the bake installs it after the daemon park with a check-only pass", () => {
    const install = at("machine-health");
    expect(install).toBeGreaterThan(at("cmux-tui-daemon-park"));
    expect(bake).toContain('await step("machine-health", machineHealthBakeCommand());');
    // The script and the hygiene command are written just before the install step.
    expect(bake.lastIndexOf("machineHealthFiles()", install)).toBeGreaterThan(at("cmux-tui-daemon-park"));
    expect(machineHealthBakeCommand()).toContain("install --no-start");
    expect(machineHealthBakeCommand()).toContain("cmux-machine-health run --check-only");
    expect(machineHealthBakeCommand()).not.toContain("systemctl start cmux-machine-health.service");
    expect(machineHealthBakeCommand()).not.toContain("systemctl start cmux-machine-health.timer");
  });

  test("the timer is parked after clean, right before the settle, and never started during the bake", () => {
    const parked = at("machine-health-parked");
    expect(parked).toBeGreaterThan(at("clean"));
    expect(stepsAfter(parked)).toEqual(['await step("machine-health-parked"', 'await step("settle-before-snapshot"']);
    // A running timer at the snapshot would fire in a clone's first second; the clone's re-arm starts it.
    expect(bake).not.toContain("MACHINE_HEALTH_ARM_COMMAND");
    expect(bake).not.toContain("systemctl start cmux-machine-health");
    expect(DEVBOX_MACHINE_HEALTH_PARKED_COMMAND).toContain("rm -f /run/cmux/machine-health.json /run/cmux/machine-health-state.json");
    expect(DEVBOX_MACHINE_HEALTH_PARKED_COMMAND).toContain("! systemctl is-active --quiet cmux-machine-health.timer");
    expect(/^HOUSEKEEPING_TIMERS="[^"\n]* cmux-machine-health\.timer"$/m.test(devboxBoot)).toBe(true);
  });

  test("park stops the re-arm, the timer, a pass and its hygiene units, proves none is left, then deletes the health files", () => {
    // A derive clone parks again before its own snapshot, and its re-arm may have started all of them.
    const park = devboxParkDaemonCommand();
    const stop = park.indexOf(DEVBOX_MACHINE_HEALTH_STOP_COMMAND);
    expect(stop).toBeGreaterThan(park.indexOf("cmux-tui server [s]tart' >/dev/null"));
    expect(stop).toBeLessThan(park.indexOf("/run/cmux/machine-health.json /run/cmux/machine-health-state.json"));
    const order = ["cmux-housekeeping-rearm.timer", "cmux-machine-health.timer", "cmux-machine-health.service", "'cmux-machine-health-hygiene-*'", "systemctl kill", "list-units"]
      .map((needle) => DEVBOX_MACHINE_HEALTH_STOP_COMMAND.indexOf(needle));
    expect(order.every((i, n) => i >= 0 && (n === 0 || i > order[n - 1]))).toBe(true);
  });

  test("the stop fails while a health unit is still running, and passes once none is", async () => {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-health-stop-"));
    try {
      // Fake systemctl: logs each call; list-units prints a unit while $dir/stuck exists.
      writeFileSync(path.join(dir, "systemctl"), `#!/bin/sh\necho "$*" >> '${dir}/calls'\ncase "$1" in list-units) [ -e '${dir}/stuck' ] && echo 'cmux-machine-health-hygiene-0.service loaded active running x';; esac\nexit 0\n`, { mode: 0o755 });
      writeFileSync(path.join(dir, "timeout"), '#!/bin/sh\nshift\nexec "$@"\n', { mode: 0o755 });
      writeFileSync(path.join(dir, "sleep"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
      const env = { ...process.env, PATH: `${dir}:${process.env.PATH}` };
      expect((await runChild("bash", ["-c", DEVBOX_MACHINE_HEALTH_STOP_COMMAND], { env })).status).toBe(0);
      const calls = readFileSync(path.join(dir, "calls"), "utf8").split("\n");
      expect(calls[0]).toBe("stop cmux-housekeeping-rearm.timer cmux-housekeeping-rearm.service cmux-machine-health.timer cmux-machine-health.service cmux-machine-health-hygiene-*");
      expect(calls[1]).toBe("kill --signal=SIGKILL cmux-machine-health.service cmux-machine-health-hygiene-*");
      writeFileSync(path.join(dir, "stuck"), "");
      expect((await runChild("bash", ["-c", DEVBOX_MACHINE_HEALTH_STOP_COMMAND], { env })).status).not.toBe(0);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("the source digest covers the machine-health payloads from schema 3", () => {
    const payloads = devboxBakedPayloads();
    expect(Object.keys(payloads).sort()).toEqual(["cmux-machine-health", "cmux-machine-hygiene", "cmux-vm-image/machine-health.ts"]);
    const digest = (schema: number, over: Record<string, string> = {}) => devboxSourceDigest("desktop", dockerfile, schema, undefined, () => ({ ...payloads, ...over }));
    for (const name of Object.keys(payloads)) {
      expect(digest(3, { [name]: `${payloads[name]}\n# changed\n` })).not.toBe(digest(3));
      // Older formulas never saw them, so entries recorded with them stay valid.
      expect(digest(2, { [name]: "changed" })).toBe(digest(2));
    }
    expect(digest(3)).toBe(devboxSourceDigest("desktop", dockerfile));
  });

  test("the hygiene default reaches the work user's home", () => {
    // cmux-machine-health runs cmux-machine-hygiene for /home/NAME accounts with uid 1000..59999.
    expect(DEVBOX_WORK_HOME).toBe(`/home/${DEVBOX_WORK_USER}`);
    expect(DEVBOX_WORK_UID).toBeGreaterThanOrEqual(1000);
    expect(DEVBOX_WORK_UID).toBeLessThan(60000);
  });

  test("verify checks the resume state, then starts the timer through the real re-arm and runs the smoke", () => {
    const verify = readScript("verify-devbox-image.ts");
    expect(verify).toContain("exec(DEVBOX_MACHINE_HEALTH_RESUME_COMMAND, 30_000)");
    expect(verify).toContain("exec(`${DEVBOX_MACHINE_HEALTH_REARM_COMMAND}; ${machineHealthSmokeCommand(DEVBOX_WORK_USER)}`, 240_000)");
    expect(verify).toContain("...devboxMachineHealthRearmProblems(healthSmoke.output), ...machineHealthSmokeProblems(healthSmoke.output)");
    expect(verify).toContain("pass = pass && healthOk;");
    // The re-arm starts the other housekeeping timers too: after every other check.
    expect(verify.indexOf("DEVBOX_MACHINE_HEALTH_REARM_COMMAND}")).toBeGreaterThan(verify.indexOf('pass = await runChecks("freestyle"'));
    expect(verify).not.toContain("systemctl start cmux-machine-health");
    expect(DEVBOX_MACHINE_HEALTH_REARM_COMMAND).toContain("systemctl start cmux-housekeeping-rearm.service");
    expect(DEVBOX_MACHINE_HEALTH_REARM_COMMAND).not.toContain("systemctl start cmux-machine-health");
  });

  test("a broken re-arm fails verification", () => {
    expect(devboxHousekeepingDelay()).toBe("10min");
    const resume = (over: Record<string, string> = {}) => Object.entries({
      timer: "inactive",
      health: "absent",
      rearm: "active",
      rearmdelay: "{ OnActiveUSec=10min ; next_elapse=Mon 2026-10-26 02:40:00 UTC }",
      rearmunit: "cmux-housekeeping-rearm.service",
      rearmexec: `{ path=/bin/sh ; argv[]=/bin/sh -c systemd-analyze service-watchdogs yes; systemctl start ${/^HOUSEKEEPING_TIMERS="([^"]+)"$/m.exec(devboxBoot)![1]} ; ignore_errors=no ; start_time=[n/a] ; stop_time=[n/a] ; pid=0 ; code=(null) ; status=0/0 }`,
      ...over,
    }).map(([k, v]) => `${k}=${v}`).join("\n");
    expect(devboxMachineHealthResumeProblems(resume())).toEqual([]);
    expect(devboxMachineHealthResumeProblems(resume({ timer: "active", health: "present", rearm: "inactive" }))).toHaveLength(3);
    expect(devboxMachineHealthResumeProblems(resume({ rearmdelay: "{ OnActiveUSec=1s ; next_elapse=x }" }))[0]).toContain("re-arm delay");
    expect(devboxMachineHealthResumeProblems(resume({ rearmunit: "other.service" }))[0]).toContain("re-arm target");
    expect(devboxMachineHealthResumeProblems(resume({ rearmexec: "{ path=/bin/sh ; argv[]=/bin/sh -c systemctl start logrotate.timer ; }" }))[0]).toContain("does not start cmux-machine-health.timer");
    expect(devboxMachineHealthResumeProblems("")).toHaveLength(6);
    expect(devboxMachineHealthRearmProblems("rearmpath=started\nrearmed=active\nwatchdogs=yes")).toEqual([]);
    expect(devboxMachineHealthRearmProblems("rearmpath=fired\nrearmed=active\nwatchdogs=yes")).toEqual([]);
    expect(devboxMachineHealthRearmProblems("rearmpath=started\nrearmed=inactive\nwatchdogs=yes")).toEqual(["machine-health timer after the re-arm: inactive (want active)"]);
    expect(devboxMachineHealthRearmProblems("rearmpath=start-failed\nrearmed=inactive\nwatchdogs=no")).toHaveLength(3);
  });

  test("every command parses", async () => {
    for (const command of [
      machineHealthBakeCommand(),
      DEVBOX_MACHINE_HEALTH_PARKED_COMMAND,
      DEVBOX_MACHINE_HEALTH_RESUME_COMMAND,
      DEVBOX_MACHINE_HEALTH_STOP_COMMAND,
      devboxParkDaemonCommand(),
      `${DEVBOX_MACHINE_HEALTH_REARM_COMMAND}; ${machineHealthSmokeCommand(DEVBOX_WORK_USER)}`,
    ]) {
      expect((await runChild("bash", ["-n"], { input: command })).status).toBe(0);
    }
  });
});
