import { spawn } from "node:child_process";
import { runChild } from "./helpers/run-child";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect } from "bun:test";
import { concurrentTest as test } from "./helpers/concurrent-test";
import {
  CMUX_TUI_DAEMON_TERMINAL_ENV,
  CMUX_TUI_LAYOUT_MARKER_PATH,
  cmuxTuiDaemonCommand,
  cmuxTuiAsDaemonUser,
  cmuxTuiHooksReadyCommand,
  cmuxTuiInstallCommand,
  cmuxTuiServiceInstallCommand,
  cmuxTuiDaemonSettleScript,
  cmuxTuiAcpmuxLinkCommand,
  cmuxTuiPinnedManifestUrl,
  CMUX_TUI_EXIT_NO_WORK_USER,
  cmuxTuiAgentLayoutSelector,
  cmuxTuiLayoutSelector,
  cmuxTuiPinCheckCommand,
  cmuxTuiManifestUrl,
  cmuxTuiRunCommand,
  cmuxTuiApprovalCommand,
  parseCmuxTuiManifest,
  cmuxTuiAttachBundleCommand,
  cmuxTuiTrustedListenerProbe,
  parseCmuxTuiAttachBundle,
  mintCmuxTuiInvitation,
} from "../services/vms/drivers/cmuxTuiDaemon";

const SHA = "c7a3155341a85a2f10a873d69a041bdf1855ec059a802e58e0779a7a6bdec607";
const COMMIT = "5a4780614cecd8e8ef040a24478f928ef31cc4ae";
const MANIFEST = `https://files.cmux.com/cmux-tui/${COMMIT}/manifest.json`;
const URL = `https://files.cmux.com/cmux-tui/${COMMIT}/cmux-tui-x86_64-unknown-linux-musl`;
const HOOK_SHA = "9f2e4c1a7b3d5e6f0a1b2c3d4e5f60718293a4b5c6d7e8f9a0b1c2d3e4f5a6b7";
const HOOK_URL = `https://files.cmux.com/cmux-tui/${COMMIT}/cmux-tui-hook-x86_64-unknown-linux-musl`;

function withEnv(values: Record<string, string | undefined>, run: () => void) {
  const previous: Record<string, string | undefined> = {};
  for (const [key, value] of Object.entries(values)) {
    previous[key] = process.env[key];
    if (value === undefined) delete process.env[key];
    else process.env[key] = value;
  }
  try {
    run();
  } finally {
    for (const [key, value] of Object.entries(previous)) {
      if (value === undefined) delete process.env[key];
      else process.env[key] = value;
    }
  }
}

describe("cmux-tui daemon source", () => {
  test("follows the rolling latest manifest unless a deployment pins one", () => {
    withEnv({ CMUX_VM_CMUX_TUI_MANIFEST_URL: undefined }, () =>
      expect(cmuxTuiManifestUrl()).toBe("https://files.cmux.com/cmux-tui/latest/manifest.json"));
    withEnv({ CMUX_VM_CMUX_TUI_MANIFEST_URL: MANIFEST }, () => expect(cmuxTuiManifestUrl()).toBe(MANIFEST));
    withEnv({ CMUX_VM_CMUX_TUI_MANIFEST_URL: "http://files.cmux.com/x/manifest.json" }, () =>
      expect(() => cmuxTuiManifestUrl()).toThrow(/https/));
  });

  test("takes the linux musl build and its sha256 from the manifest", () => {
    const source = parseCmuxTuiManifest(MANIFEST, {
      commit: COMMIT,
      builtAt: "2026-08-19T07:05:35Z",
      binaries: {
        "cmux-tui-aarch64-apple-darwin": "a".repeat(64),
        "cmux-tui-x86_64-unknown-linux-musl": SHA.toUpperCase(),
        "cmux-tui-hook-x86_64-unknown-linux-musl": HOOK_SHA.toUpperCase(),
      },
    });
    // The hook helper comes from the same commit as the daemon: a machine
    // never pairs a daemon with a helper of another generation.
    expect(source).toEqual({ url: URL, sha256: SHA, commit: COMMIT, builtAt: "2026-08-19T07:05:35Z", hookUrl: HOOK_URL, hookSha256: HOOK_SHA, acpmuxUrl: null, acpmuxSha256: null });
  });

  test("pins binaries from the manifest commit when the manifest uses latest", () => {
    const source = parseCmuxTuiManifest("https://files.cmux.com/cmux-tui/latest/manifest.json", {
      commit: COMMIT,
      binaries: {
        "cmux-tui-x86_64-unknown-linux-musl": SHA,
        "cmux-tui-hook-x86_64-unknown-linux-musl": HOOK_SHA,
      },
    });
    expect(source.url).toBe(URL);
    expect(source.hookUrl).toBe(HOOK_URL);
  });

  test("fails closed on a manifest without a commit, without the musl build, or without the hook helper", () => {
    const both = { "cmux-tui-x86_64-unknown-linux-musl": SHA, "cmux-tui-hook-x86_64-unknown-linux-musl": HOOK_SHA };
    expect(() => parseCmuxTuiManifest(MANIFEST, { binaries: both })).toThrow(/commit/);
    expect(() => parseCmuxTuiManifest(MANIFEST, { commit: COMMIT, binaries: { "cmux-tui-x86_64-unknown-linux-gnu": SHA, "cmux-tui-hook-x86_64-unknown-linux-musl": HOOK_SHA } })).toThrow(/musl/);
    expect(() => parseCmuxTuiManifest(MANIFEST, { commit: COMMIT, binaries: { "cmux-tui-x86_64-unknown-linux-musl": SHA } })).toThrow(/vm_artifact_unavailable/);
    expect(() => parseCmuxTuiManifest(MANIFEST, "nonsense")).toThrow();
  });

  test("a pinned manifest is the commit's sibling of the rolling pointer", () => {
    expect(cmuxTuiPinnedManifestUrl(COMMIT)).toBe(MANIFEST);
    withEnv({ CMUX_VM_CMUX_TUI_MANIFEST_URL: "https://files.example/tui/deadbeef/manifest.json" }, () =>
      expect(cmuxTuiPinnedManifestUrl(COMMIT)).toBe(`https://files.example/tui/${COMMIT}/manifest.json`));
    expect(() => cmuxTuiPinnedManifestUrl("abc")).toThrow(/full sha/);
  });
});

describe("cmux-tui install and daemon commands", () => {
  test("bakes the canonical acpmux user service with linger and enable-now", () => {
    const command = cmuxTuiServiceInstallCommand();
    expect(command).toContain("loginctl enable-linger \"$CMUX_TUI_USER\"");
    const startManager = command.indexOf('systemctl start "user@$(id -u "$CMUX_TUI_USER").service"');
    const waitBus = command.indexOf('while [ "$i" -lt 30 ]');
    expect(startManager).toBeGreaterThanOrEqual(0);
    expect(startManager).toBeLessThan(waitBus);
    expect(command).toContain("acpmux.service");
    expect(command).toContain("systemctl --user enable --now acpmux.service");
    expect(command).toContain("systemctl --user is-active --quiet acpmux.service");
    const stop = command.indexOf("systemctl --user stop acpmux.service");
    const shutdown = command.indexOf("daemon shutdown --keep-agents");
    const settle = command.indexOf("daemon status");
    const enable = command.indexOf("systemctl --user enable --now acpmux.service");
    expect(stop).toBeGreaterThanOrEqual(0);
    expect(shutdown).toBeGreaterThan(stop);
    expect(command).toContain("timeout 15s");
    expect(command).toContain("timeout 5s");
    expect(command).toContain("sh -c");
    expect(command).toContain("kill -0");
    expect(command).toContain("status_rc=$?");
    expect(command).toContain("probe_status || exit 3");
    expect(command).toContain("probe_status()");
    expect(command).toContain('XDG_RUNTIME_DIR="/run/user/$(id -u "$CMUX_TUI_USER")"');
    expect(command).toContain("exit 3");
    const lines = command.split("\n");
    expect(lines).toContain(
      cmuxTuiAsDaemonUser(
        'XDG_RUNTIME_DIR="/run/user/$(id -u "$CMUX_TUI_USER")" timeout 15s "$CMUX_TUI_HOME/.local/bin/acpmux" daemon shutdown --keep-agents >/dev/null 2>&1 || true',
      ),
    );
    expect(command).toContain("acpmux daemon did not stop before service start");
    expect(settle).toBeGreaterThan(shutdown);
    expect(enable).toBeGreaterThan(settle);
    expect(command).not.toContain("systemctl --user restart acpmux.service");
    expect(command).toContain("stop_lock_holder()");
    expect(command).toContain('"$HOME/.acpmux/daemon.lock"');
    expect(command).toContain('flock -n "$lock" true');
    expect(command).toContain('exe=${exe%" (deleted)"}');
    expect(command).toContain('case "$exe" in */acpmux)');
    expect(command).toContain('kill -KILL "$lock_pid"');
  });

  test("fails closed when the daemon status probe times out or errors", async () => {
    const home = mkdtempSync(join(tmpdir(), "cmux-tui-settle-"));
    const bin = join(home, "bin");
    mkdirSync(bin);
    const timeout = join(bin, "timeout");
    writeFileSync(timeout, "#!/bin/sh\nexit ${TIMEOUT_RC:-124}\n");
    chmodSync(timeout, 0o755);
    try {
      const script = cmuxTuiDaemonSettleScript();
      for (const timeoutRc of ["124", "7"]) {
        const result = await runChild("/bin/sh", ["-c", script], {
          env: { HOME: home, PATH: `${bin}:/usr/bin:/bin`, TIMEOUT_RC: timeoutRc },
        });
        expect(result.status).toBe(3);
      }
      writeFileSync(timeout, "#!/bin/sh\nprintf '%s\\n' 'Error: no acpmux daemon at /tmp/acpmux (run acpmux daemon)' >&2\nexit 1\n");
      const noDaemon = await runChild("/bin/sh", ["-c", script], {
        env: { HOME: home, PATH: `${bin}:/usr/bin:/bin` },
      });
      expect(noDaemon.status).toBe(0);
      writeFileSync(timeout, "#!/bin/sh\nprintf '%s\\n' '{\"code\":\"server.unavailable\",\"details\":{},\"message\":\"cannot connect to the local server; check that the named session is running and retry\",\"retryable\":false}' >&2\nexit 3\n");
      const pinnedNoDaemon = await runChild("/bin/sh", ["-c", script], {
        env: { HOME: home, PATH: `${bin}:/usr/bin:/bin` },
      });
      expect(pinnedNoDaemon.status).toBe(0);
      writeFileSync(timeout, "#!/bin/sh\nprintf '%s\\n' '{\"code\":\"permission.denied\"}' >&2\nexit 3\n");
      const unexpected = await runChild("/bin/sh", ["-c", script], {
        env: { HOME: home, PATH: `${bin}:/usr/bin:/bin` },
      });
      expect(unexpected.status).toBe(3);
      expect(unexpected.stderr).toContain("acpmux daemon status failed (exit 3)");
      mkdirSync(join(home, ".acpmux"));
      writeFileSync(join(home, ".acpmux", "daemon.lock"), "999999\n");
      writeFileSync(timeout, "#!/bin/sh\nprintf '%s\\n' '{\"running\":false}'\n");
      const stale = await runChild("/bin/sh", ["-c", script], {
        env: { HOME: home, PATH: `${bin}:/usr/bin:/bin` },
      });
      expect(stale.status).toBe(0);
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("settles a daemon from an image store after its executable was replaced", async () => {
    const home = mkdtempSync(join(tmpdir(), "cmux-tui-settle-store-"));
    const bin = join(home, "bin");
    const store = join(home, "store");
    mkdirSync(bin);
    mkdirSync(store);
    let daemonPid: number | undefined;
    try {
      mkdirSync(join(home, ".acpmux"));
      mkdirSync(join(home, ".local", "bin"), { recursive: true });
      writeFileSync(join(home, ".acpmux", "daemon.lock"), "0\n");
      writeFileSync(join(bin, "timeout"), "#!/bin/sh\nshift\nexec \"$@\"\n");
      writeFileSync(join(home, ".local", "bin", "acpmux"), "#!/bin/sh\nprintf '%s\\n' '{\"running\":false}'\n");
      writeFileSync(join(bin, "flock"), "#!/bin/sh\nexit 1\n");
      chmodSync(join(bin, "timeout"), 0o755);
      chmodSync(join(home, ".local", "bin", "acpmux"), 0o755);
      chmodSync(join(bin, "flock"), 0o755);
      const daemonBin = join(store, "acpmux");
      const pidFile = join(home, "daemon.pid");
      const starter = join(bin, "start-daemon");
      writeFileSync(daemonBin, readFileSync("/usr/bin/tail"));
      chmodSync(daemonBin, 0o755);
      writeFileSync(starter, `#!/bin/sh\n"${daemonBin}" -f /dev/null daemon run >/dev/null 2>&1 & echo $! > "${pidFile}"\n`);
      chmodSync(starter, 0o755);
      const starterProcess = spawn(starter, { stdio: "ignore" });
      await new Promise<void>((resolve) => starterProcess.once("close", () => resolve()));
      daemonPid = Number(readFileSync(pidFile, "utf8").trim());
      expect(daemonPid).toBeGreaterThan(0);
      writeFileSync(join(home, ".acpmux", "daemon.lock"), `${daemonPid}\n`);
      const result = await runChild("/bin/sh", ["-c", cmuxTuiDaemonSettleScript()], {
        env: { HOME: home, PATH: `${bin}:/usr/bin:/bin` },
      });
      expect(result.status).toBe(0);
      expect(existsSync(`/proc/${daemonPid}`)).toBe(false);
    } finally {
      if (daemonPid !== undefined && existsSync(`/proc/${daemonPid}`)) {
        try {
          process.kill(daemonPid, "SIGKILL");
        } catch {
          // The settle script already reaped it.
        }
      }
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("keeps the baked unit byte-identical to acpmux's canonical unit", () => {
    const command = cmuxTuiServiceInstallCommand();
    const baked = command.match(/<<'ACPMUX_UNIT'\n([\s\S]*?)ACPMUX_UNIT/);
    expect(baked?.[1]).toBeDefined();
    const hosts = readFileSync(join(import.meta.dirname, "../../cmux-tui/crates/acpmux/src/cli/hosts.rs"), "utf8");
    const canonical = hosts.match(/const SYSTEMD_UNIT: &str = "([\s\S]*?)";\n\n\/\/\/ Unit texts earlier/);
    expect(canonical?.[1]).toBeDefined();
    expect(baked?.[1]).toBe(canonical?.[1]);
  });

  test("installs into the daemon's own home, verifies the pin before and after download, and probes the binary", () => {
    const command = cmuxTuiInstallCommand({ url: URL, sha256: SHA, commit: COMMIT, builtAt: null, hookUrl: "https://files.cmux.com/cmux-tui/test/cmux-tui-hook-x86_64-unknown-linux-musl", hookSha256: "1".repeat(64) });
    // One runtime selection, shared with the daemon launch, so install and
    // launch can never disagree about where the binary lives.
    expect(command).toContain(cmuxTuiLayoutSelector());
    expect(command).toContain('mkdir -p "$(dirname "$CMUX_TUI_BIN")"');
    // Skip the download when the installed copy already matches the pin.
    expect(command).toContain(`'${SHA}' "$CMUX_TUI_BIN" | sha256sum -c >/dev/null 2>&1; then :; else`);
    // The download is verified against the same pin before it replaces anything.
    expect(command).toContain(`curl -fsSL --retry 3 -o "$CMUX_TUI_TMP" '${URL}'`);
    expect(command).toContain(`wget -q -O "$CMUX_TUI_TMP" '${URL}'`);
    expect(command).toContain(`'${SHA}' "$CMUX_TUI_TMP" | sha256sum -c >/dev/null 2>&1 && chmod 755`);
    expect(command).toContain('ln -sfn "$CMUX_TUI_BIN" /usr/local/bin/cmux-tui');
    // Only the nodes the install created; never a walk of the state tree.
    expect(command).toContain('chown "$CMUX_TUI_USER:$CMUX_TUI_USER" "$CMUX_TUI_HOME/.cmux" "$CMUX_TUI_HOME/.cmux/bin" "$CMUX_TUI_BIN"');
    expect(command).not.toContain("chown -R");
    expect(command).toContain('"$CMUX_TUI_BIN" --version');
    expect(command).toContain('ln -sfn "$CMUX_TUI_BIN" "$CMUX_TUI_HOME/.local/bin/acpmux"');
  });

  test("materializes the local acpmux path before the service settle probe", async () => {
    const home = mkdtempSync(join(tmpdir(), "cmux-tui-acpmux-link-"));
    const bin = join(home, "bin");
    mkdirSync(bin);
    mkdirSync(join(home, ".cmux", "bin"), { recursive: true });
    const tui = join(home, ".cmux", "bin", "cmux-tui");
    writeFileSync(tui, "#!/bin/sh\nprintf '%s\\n' '{\"running\":false}'\n");
    chmodSync(tui, 0o755);
    // The rendered install runs as root on the image. Stub ownership changes so
    // this executes the same generated shell on an unprivileged test runner.
    writeFileSync(join(bin, "chown"), "#!/bin/sh\nexit 0\n");
    chmodSync(join(bin, "chown"), 0o755);
    try {
      const result = await runChild("/bin/sh", ["-c", `${cmuxTuiAcpmuxLinkCommand()}; ${cmuxTuiDaemonSettleScript()}`], {
        env: {
          HOME: home,
          PATH: `${bin}:/usr/bin:/bin`,
          CMUX_TUI_HOME: home,
          CMUX_TUI_BIN: tui,
          CMUX_TUI_USER: "image-user",
        },
      });
      expect(result.status).toBe(0);
      expect(readFileSync(join(home, ".local", "bin", "acpmux"), "utf8")).toContain('"running":false');
    } finally {
      rmSync(home, { recursive: true, force: true });
    }
  });

  test("installs the hook helper beside the daemon from the same pin and writes the Claude Code and Codex hooks as the daemon user", () => {
    const source = { url: URL, sha256: SHA, commit: COMMIT, builtAt: null, hookUrl: HOOK_URL, hookSha256: HOOK_SHA };
    const command = cmuxTuiInstallCommand(source);
    // Beside the binary: the one place `agent hook install` finds it without a PATH search.
    expect(command).toContain('CMUX_TUI_HOOK_BIN="$(dirname "$CMUX_TUI_BIN")/cmux-tui-hook"');
    expect(command).toContain(`'${HOOK_SHA}' "$CMUX_TUI_HOOK_BIN" | sha256sum -c >/dev/null 2>&1; then :; else`);
    expect(command).toContain(`curl -fsSL --retry 3 -o "$CMUX_TUI_HOOK_TMP" '${HOOK_URL}'`);
    expect(command).toContain(`'${HOOK_SHA}' "$CMUX_TUI_HOOK_TMP" | sha256sum -c >/dev/null 2>&1 && chmod 755`);
    expect(command).toContain('"$CMUX_TUI_BIN" "$CMUX_TUI_HOOK_BIN" 2>/dev/null || true');
    // The hooks are the daemon user's (HOME=/home/cmux), never root's: root's
    // settings are invisible to the terminals the daemon spawns.
    const install = cmuxTuiAsDaemonUser('"$CMUX_TUI_BIN" agent hook install claude codex >/dev/null');
    expect(command).toContain(install);
    expect(command.indexOf('"$CMUX_TUI_BIN" --version')).toBeLessThan(command.indexOf(install));
    // And proven, not assumed: helper installed and byte-equal to the pin,
    // every provider config carrying the cmux marker, codex trust state written.
    expect(command).toContain('test -x "$CMUX_TUI_HOME/.local/share/cmux-tui/bin/cmux-tui-hook"');
    expect(command).toContain('cmp -s "$CMUX_TUI_HOOK_BIN" "$CMUX_TUI_HOME/.local/share/cmux-tui/bin/cmux-tui-hook"');
    // Structured status, not a text grep: a user-edited entry reports partial and is repaired.
    expect(command).toContain(cmuxTuiAsDaemonUser('"$CMUX_TUI_BIN" --json agent hook status claude codex'));
    expect(command).toContain('all(s.get(i) == "installed" for i in ["claude","codex"])');
    expect(command).not.toContain("grep -q cmux-tui-journal-hook");
  });

  test("the pinned manifest URL keeps the mirror's origin and query and handles a root-level pointer", () => {
    withEnv({ CMUX_VM_CMUX_TUI_MANIFEST_URL: "https://mirror.example/manifest.json?token=abc" }, () =>
      expect(cmuxTuiPinnedManifestUrl(COMMIT)).toBe(`https://mirror.example/${COMMIT}/manifest.json?token=abc`));
    withEnv({ CMUX_VM_CMUX_TUI_MANIFEST_URL: "https://files.example/tui/latest/manifest.json?x=1" }, () =>
      expect(cmuxTuiPinnedManifestUrl(COMMIT)).toBe(`https://files.example/tui/${COMMIT}/manifest.json?x=1`));
    withEnv({ CMUX_VM_CMUX_TUI_MANIFEST_URL: "https://files.example/tui/latest/index.json" }, () =>
      expect(() => cmuxTuiPinnedManifestUrl(COMMIT)).toThrow(/manifest\.json/));
  });

  test("the hooks-ready check runs as the daemon layout and checks the installed helper", () => {
    expect(cmuxTuiHooksReadyCommand()).toContain(cmuxTuiLayoutSelector());
    expect(cmuxTuiHooksReadyCommand()).toContain('test -x "$CMUX_TUI_HOME/.local/share/cmux-tui/bin/cmux-tui-hook"');
  });

  // Regression: `sha256sum -c -s` is BusyBox-only. GNU coreutils (the xfce-vnc desktop
  // image) rejects `-s` ("invalid option -- 's'"), which failed every create with a 502.
  test("the pin check never uses the BusyBox-only sha256sum -s flag", () => {
    const command = cmuxTuiInstallCommand({ url: URL, sha256: SHA, commit: COMMIT, builtAt: null, hookUrl: "https://files.cmux.com/cmux-tui/test/cmux-tui-hook-x86_64-unknown-linux-musl", hookSha256: "1".repeat(64) });
    expect(command).not.toMatch(/sha256sum[^|&;]*\s-s\b/);
    expect(command).not.toContain("--status");
    expect(command).toContain("sha256sum -c >/dev/null 2>&1");
  });

  test("the pin check reads the same binary the daemon runs", () => {
    const command = cmuxTuiPinCheckCommand({ url: URL, sha256: SHA, commit: COMMIT, builtAt: null, hookUrl: "https://files.cmux.com/cmux-tui/test/cmux-tui-hook-x86_64-unknown-linux-musl", hookSha256: "1".repeat(64) });
    expect(command).toContain(cmuxTuiLayoutSelector());
    expect(command).toContain('test -x "$CMUX_TUI_BIN"');
    expect(command).toContain(`'${SHA}' "$CMUX_TUI_BIN" | sha256sum -c`);
  });

  test("the daemon drops to the work user and serves /v1/link on its own port", () => {
    const command = cmuxTuiDaemonCommand();
    // Terminals must be non-root shells: agents refuse root
    // (`claude --dangerously-skip-permissions`), sudo is the escalation path.
    expect(command).toContain(cmuxTuiLayoutSelector());
    // setpriv, not runuser or su: it EXECs in place, so the daemon is the
    // direct child of its supervisor. With a wrapper in between, SIGTERM never
    // reached the daemon (it was SIGKILLed, and its next start rejected the
    // half-written shutdown record), and `pgrep -f` matched the wrapper first.
    expect(command).toContain(
      `exec setpriv --reuid="$CMUX_TUI_USER" --regid="$CMUX_TUI_USER" --init-groups env HOME="$CMUX_TUI_HOME" USER="$CMUX_TUI_USER" LOGNAME="$CMUX_TUI_USER" SHELL=/bin/bash ${CMUX_TUI_DAEMON_TERMINAL_ENV} "$CMUX_TUI_BIN"`,
    );
    expect(command).not.toContain("runuser");
    expect(command).toContain('cd "$CMUX_TUI_HOME"');
    expect(command).toContain(`printf '%s\\n' "$CMUX_TUI_LAYOUT" > ${CMUX_TUI_LAYOUT_MARKER_PATH}`);
    expect(command).toContain("server start --session cloud --remote-ws 0.0.0.0:1337 --remote-ws-insecure-bind --remote-ws-trusted-carrier");
  });

  test("driver-side cmux-tui calls read the daemon's own state, not root's", () => {
    const command = cmuxTuiRunCommand("server status --session cloud");
    expect(command).toContain(cmuxTuiLayoutSelector());
    expect(command).toContain('setpriv --reuid="$CMUX_TUI_USER" --regid="$CMUX_TUI_USER" --init-groups env HOME="$CMUX_TUI_HOME"');
    expect(command).toContain('"$CMUX_TUI_BIN" server status --session cloud');
  });

  test("the work user is used only when it can do the job it promises", () => {
    const selector = cmuxTuiLayoutSelector();
    expect(selector).toContain("id -u cmux");
    expect(selector).toContain("command -v setpriv");
    expect(selector).toContain("setpriv --reuid=cmux --regid=cmux --init-groups test -w /home/cmux");
    // Passwordless sudo is part of the promise: a session that cannot escalate
    // is worse than a root session, so a broken sudoers picks the root layout.
    expect(selector).toContain("setpriv --reuid=cmux --regid=cmux --init-groups sudo -n true");
    // No PAM session per probe: the supervisor evaluates this on every restart.
    expect(selector).not.toContain("runuser");
    expect(selector).toContain("CMUX_TUI_USER=root; CMUX_TUI_HOME=/root; CMUX_TUI_LAYOUT=root");
  });

  /** Runs a shell snippet with `bin` first on PATH and returns its stdout. */
  async function runWithStubs(snippet: string, stubs: Record<string, string>): Promise<string> {
    const root = mkdtempSync(join(tmpdir(), "cmux-tui-layout-"));
    const fakeBin = join(root, "bin");
    mkdirSync(fakeBin, { recursive: true });
    try {
      for (const [name, body] of Object.entries(stubs)) {
        const file = join(fakeBin, name);
        writeFileSync(file, body);
        chmodSync(file, 0o755);
      }
      const result = await runChild("/bin/sh", ["-c", snippet], {
        env: { ...process.env, PATH: [fakeBin, "/usr/bin", "/bin"].join(":") },
      });
      expect(result.status).toBe(0);
      return (result.stdout ?? "").trim();
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }

  const report = '; printf %s:%s:%s "$CMUX_TUI_USER" "$CMUX_TUI_HOME" "$CMUX_TUI_BIN"';

  test("a machine with a usable work user runs its sessions as that user", async () => {
    const out = await runWithStubs(`${cmuxTuiLayoutSelector()}${report}`, {
      id: "#!/bin/sh\nexit 0\n",
      setpriv: "#!/bin/sh\nexit 0\n",
      sudo: "#!/bin/sh\nexit 0\n",
    });
    expect(out).toBe("cmux:/home/cmux:/home/cmux/.cmux/bin/cmux-tui");
  });

  test("a machine from a pre-work-user image keeps its root daemon and /root state", async () => {
    const out = await runWithStubs(`${cmuxTuiLayoutSelector()}${report}`, {
      // No such user: an image baked before the work user existed.
      id: "#!/bin/sh\nexit 1\n",
      setpriv: "#!/bin/sh\nexit 0\n",
    });
    expect(out).toBe("root:/root:/root/.cmux/bin/cmux-tui");
  });

  test("a work user without passwordless sudo falls back to root rather than trapping the session", async () => {
    const out = await runWithStubs(`${cmuxTuiLayoutSelector()}${report}`, {
      id: "#!/bin/sh\nexit 0\n",
      // the writability probe passes, the `sudo -n true` probe does not.
      setpriv: '#!/bin/sh\ncase "$*" in *sudo*) exit 1;; esac\nexit 0\n',
      sudo: "#!/bin/sh\nexit 0\n",
    });
    expect(out).toBe("root:/root:/root/.cmux/bin/cmux-tui");
  });
});

describe("agent layout selector fails closed", () => {
  /** Runs `snippet` with stub binaries first on PATH; returns status, stdout and stderr. */
  async function run(snippet: string, stubs: Record<string, string>) {
    const root = mkdtempSync(join(tmpdir(), "cmux-tui-agent-layout-"));
    const fakeBin = join(root, "bin");
    mkdirSync(fakeBin, { recursive: true });
    try {
      for (const [name, body] of Object.entries(stubs)) {
        const file = join(fakeBin, name);
        writeFileSync(file, body);
        chmodSync(file, 0o755);
      }
      const result = await runChild("/bin/sh", ["-c", snippet], {
        env: { ...process.env, PATH: [fakeBin, "/usr/bin", "/bin"].join(":") },
      });
      return { status: result.status, stdout: (result.stdout ?? "").trim(), stderr: (result.stderr ?? "").trim() };
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }

  const report = '; printf %s:%s:%s "$CMUX_TUI_USER" "$CMUX_TUI_HOME" "$CMUX_TUI_BIN"';
  const ok = "#!/bin/sh\nexit 0\n";

  test("never names the root layout", () => {
    const selector = cmuxTuiAgentLayoutSelector();
    expect(selector).not.toContain("CMUX_TUI_USER=root");
    expect(selector).not.toContain("/root");
    expect(selector).toContain(`exit ${CMUX_TUI_EXIT_NO_WORK_USER}`);
  });

  test("a usable work user runs the agent as that user", async () => {
    const out = await run(`${cmuxTuiAgentLayoutSelector()}${report}`, { id: ok, setpriv: ok, sudo: ok });
    expect(out.status).toBe(0);
    expect(out.stdout).toBe("cmux:/home/cmux:/home/cmux/.cmux/bin/cmux-tui");
  });

  for (const [name, stubs] of [
    ["a missing work user", { id: "#!/bin/sh\nexit 1\n", setpriv: ok }],
    ["no setpriv", { id: ok }],
    ["a work home it cannot write", { id: ok, setpriv: '#!/bin/sh\ncase "$*" in *test*) exit 1;; esac\nexit 0\n', sudo: ok }],
    ["no passwordless sudo", { id: ok, setpriv: '#!/bin/sh\ncase "$*" in *sudo*) exit 1;; esac\nexit 0\n', sudo: ok }],
  ] as const) {
    test(`${name} fails the start with a clear error, never root`, async () => {
      const snippet = `${cmuxTuiAgentLayoutSelector()}${report}`;
      // `command -v setpriv` must miss for the no-setpriv case: drop it from the PATH entirely.
      const out = name === "no setpriv"
        ? await run(snippet.replace("command -v setpriv", "command -v cmux-no-such-setpriv"), stubs)
        : await run(snippet, stubs);
      expect(out.status).toBe(CMUX_TUI_EXIT_NO_WORK_USER);
      expect(out.stdout).toBe("");
      expect(out.stderr).toContain("agents never run as root");
    });
  }
});

describe("cmux-tui attach bundle", () => {
  const stdoutFor = (probe: string, devices: string, trusted: string) =>
    ["__CMUX_PROBE__", probe, "__CMUX_DEVICES__", devices, "__CMUX_TRUSTED__", trusted, "__CMUX_END__", ""].join("\n");

  /** Runs the attach bundle against a fake cmux-tui and returns its result and recorded calls. */
  const runBundle = async (readyGate: string, deviceFingerprint?: string) => {
    const root = mkdtempSync(join(tmpdir(), "cmux-tui-attach-bundle-"));
    const binary = join(root, "cmux-tui");
    const callsPath = join(root, "calls");
    // The bundle reads the daemon's state, so it runs every call as the
    // daemon's user. This host has no setpriv (and no such user); the stub
    // makes the drop-to-user a pass-through so the rest of the bundle is
    // exercised as written.
    const fakeBin = join(root, "bin");
    mkdirSync(fakeBin, { recursive: true });
    const setpriv = join(fakeBin, "setpriv");
    writeFileSync(setpriv, ["#!/bin/sh", "while [ $# -gt 0 ]; do case \"$1\" in --*) shift;; *) break;; esac; done", 'exec "$@"', ""].join("\n"));
    chmodSync(setpriv, 0o755);
    writeFileSync(binary, [
      "#!/bin/sh",
      "printf '%s\\n' \"$*\" >> \"$CMUX_TEST_CALLS\"",
      "case \"$*\" in",
      `  'remote-probe --json') printf '%s\\n' '{"build_identity":"abc123","remote_protocol":12,"version":"0.13.0"}' ;;`,
      `  'remote enroll devices --session cloud --json') printf '%s\\n' '[{"fingerprint":"fp-1","revoked_at_unix":null}]' ;;`,
      "  *) exit 64 ;;",
      "esac",
      "",
    ].join("\n"));
    chmodSync(binary, 0o755);
    try {
      const result = await runChild("/bin/sh", ["-c", cmuxTuiAttachBundleCommand({ readyGate, deviceFingerprint, binary })], {
        env: {
          ...process.env,
          CMUX_TEST_CALLS: callsPath,
          PATH: [fakeBin, process.env.PATH || ""].join(":"),
        },
        timeout: 5_000,
      });
      expect(result.error).toBeUndefined();
      return {
        status: result.status,
        stdout: result.stdout,
        calls: existsSync(callsPath) ? readFileSync(callsPath, "utf8").trim().split("\n") : [],
      };
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  };

  test("a successful readiness exit reads build, devices, and the trusted probe; nothing is minted", async () => {
    const result = await runBundle("exit 0", "fp-new");
    expect(result.status).toBe(0);
    expect(result.calls).toEqual([
      "remote-probe --json",
      "remote enroll devices --session cloud --json",
    ]);
    expect(cmuxTuiAttachBundleCommand({})).not.toContain("remote enroll create");
    const bundle = parseCmuxTuiAttachBundle(result.stdout, "freestyle", "vm-1", "fp-new");
    expect(bundle.daemonBuild).toEqual({ commit: "abc123", remoteProtocol: 12, version: "0.13.0" });
    expect(bundle.enrolled).toBe(false);
    // No cloud daemon runs on the test host, so the probe reports untrusted.
    expect(bundle.trustedCarrier).toBe(false);
  });

  test("a failed readiness exit returns the repair signal without calling the daemon", async () => {
    const result = await runBundle("exit 1");
    expect(result.status).toBe(3);
    expect(result.calls).toEqual([]);
    expect(result.stdout).toBe("");
  });

  test("an enrolled device is recognized so the heal never restarts under it", async () => {
    const result = await runBundle("exit 0", "fp-1");
    expect(result.status).toBe(0);
    const bundle = parseCmuxTuiAttachBundle(result.stdout, "freestyle", "vm-1", "fp-1");
    expect(bundle.enrolled).toBe(true);
  });

  test("rejects a malformed device fingerprint", () => {
    expect(() => cmuxTuiAttachBundleCommand({ deviceFingerprint: "bad fp; rm -rf /" })).toThrow("unexpected shape");
  });

  test("the trusted probe requires the env or flag on the live daemon and a binary that knows the flag", () => {
    const probe = cmuxTuiTrustedListenerProbe();
    expect(probe).toContain("pgrep -f 'cmux-tui server [s]tart'");
    expect(probe).toContain("/proc/$p/environ");
    expect(probe).toContain("'CMUX_TUI_REMOTE_WS_TRUSTED_CARRIER=1'");
    expect(probe).toContain("/proc/$p/cmdline");
    expect(probe).toContain("'--remote-ws-trusted-carrier'");
    // The running binary answers for itself, so a stale install never reads as
    // trusted: an old parser rejects the flag before it reaches --version.
    expect(probe).toContain("\"/proc/$p/exe\" --remote-ws-trusted-carrier --version >/dev/null 2>&1");
    expect(probe).not.toContain("sha256sum");
  });

  test("parses build, enrollment, and the trusted flag from the fenced output; a missing flag is untrusted", () => {
    const parsed = parseCmuxTuiAttachBundle(
      stdoutFor(
        JSON.stringify({ build_identity: "abc123", remote_protocol: 12, version: "0.13.0" }),
        JSON.stringify([{ fingerprint: "fp-2", revoked_at_unix: null }]),
        "1",
      ),
      "freestyle",
      "vm-1",
      "fp-1",
    );
    expect(parsed.daemonBuild).toEqual({ commit: "abc123", remoteProtocol: 12, version: "0.13.0" });
    expect(parsed.enrolled).toBe(false);
    expect(parsed.trustedCarrier).toBe(true);
    expect(parseCmuxTuiAttachBundle(stdoutFor("{}", "[]", "0"), "freestyle", "vm-1").trustedCarrier).toBe(false);
    expect(parseCmuxTuiAttachBundle(stdoutFor("{}", "[]", ""), "freestyle", "vm-1").trustedCarrier).toBe(false);
    expect(parseCmuxTuiAttachBundle("garbage", "freestyle", "vm-1").trustedCarrier).toBe(false);
  });

  test("an enrolled, unrevoked fingerprint counts; a revoked one does not", () => {
    const enrolled = parseCmuxTuiAttachBundle(
      stdoutFor("{}", JSON.stringify([{ fingerprint: "fp-1", revoked_at_unix: null }]), "1"),
      "freestyle", "vm-1", "fp-1",
    );
    expect(enrolled.enrolled).toBe(true);
    expect(enrolled.daemonBuild).toBeNull();
    const revoked = parseCmuxTuiAttachBundle(
      stdoutFor("{}", JSON.stringify([{ fingerprint: "fp-1", revoked_at_unix: 1 }]), "1"),
      "freestyle", "vm-1", "fp-1",
    );
    expect(revoked.enrolled).toBe(false);
  });
});

describe("cmux-tui enrollment approval", () => {
  test("invitation mint errors never include guest output or the invitation URI", async () => {
    const secretUri = "cmux://enroll/eyJzZWNyZXQiOiJtdXN0LW5vdC1sb2cifQ";
    const error = await mintCmuxTuiInvitation(
      async () => ({ exitCode: 1, stdout: secretUri, stderr: `partial output: ${secretUri}` }),
      "freestyle",
      "vm-secret",
    ).catch((caught: unknown) => caught);
    expect(error).toBeInstanceOf(Error);
    expect(String(error)).not.toContain(secretUri);
    expect(String(error)).not.toContain("partial output");
  });

  test("waits for the exact invitation claim before approving", async () => {
    const root = mkdtempSync(join(tmpdir(), "cmux-tui-approve-"));
    const binary = join(root, "cmux-tui");
    const attempts = join(root, "attempts");
    const fakeBin = join(root, "bin");
    mkdirSync(fakeBin, { recursive: true });
    writeFileSync(join(fakeBin, "setpriv"), ["#!/bin/sh", "while [ $# -gt 0 ]; do case \"$1\" in --*) shift;; *) break;; esac; done", 'exec "$@"', ""].join("\n"));
    chmodSync(join(fakeBin, "setpriv"), 0o755);
    writeFileSync(binary, [
      "#!/bin/sh",
      "case \"$*\" in",
      "  'remote enroll pending --session cloud --json')",
      `    if [ -f ${JSON.stringify(attempts)} ]; then printf '%s\\n' '[{"invitation_id":"inv_wait"}]'; else : > ${JSON.stringify(attempts)}; printf '%s\\n' '[]'; fi ;;`,
      "  'remote enroll approve inv_wait --session cloud --json') printf '%s\\n' '{\"fingerprint\":\"device-fingerprint\"}' ;;",
      "  *) exit 64 ;;",
      "esac",
      "",
    ].join("\n"));
    chmodSync(binary, 0o755);
    try {
      const command = cmuxTuiApprovalCommand("inv_wait", binary);
      const result = await runChild("/bin/sh", ["-c", command], {
        env: { ...process.env, PATH: [fakeBin, process.env.PATH || ""].join(":") },
        timeout: 5_000,
      });
      expect(result.status).toBe(0);
      expect(JSON.parse(result.stdout)).toEqual({ fingerprint: "device-fingerprint" });
      expect(existsSync(attempts)).toBe(true);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});
