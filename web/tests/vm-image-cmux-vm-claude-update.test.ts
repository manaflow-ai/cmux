import { describe, expect, test } from "bun:test";
import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readlinkSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import {
  CLAUDE_UPDATE_ARM_COMMAND,
  CLAUDE_UPDATE_DIR,
  claudeUpdateFiles,
  claudeUpdateInstallCommand,
} from "../scripts/cmux-vm-image/claude-update";
import { runChild } from "./helpers/run-child";

const SCRIPT = path.join(CLAUDE_UPDATE_DIR, "cmux-claude-update");
const INSTALL_SCRIPT = path.join(CLAUDE_UPDATE_DIR, "install.sh");

const sha256 = (text: string) => createHash("sha256").update(text).digest("hex");

function fakeClaude(version: string): string {
  return `#!/bin/sh\necho "${version} (Claude Code)"\n`;
}

async function serve(files: Record<string, string>): Promise<{ server: Server; port: number; hits: string[] }> {
  const hits: string[] = [];
  const server = createServer((req, res) => {
    const key = new URL(req.url ?? "/", "http://127.0.0.1").pathname.replace(/^\//, "");
    hits.push(key);
    const body = files[key];
    if (body === undefined) {
      res.writeHead(404).end("not found");
      return;
    }
    res.writeHead(200, { "content-length": String(Buffer.byteLength(body)) });
    res.end(body);
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { server, port: (server.address() as AddressInfo).port, hits };
}

function makeFakeStore(initialVersion: string) {
  const dir = mkdtempSync(path.join(tmpdir(), "cmux-claude-update-"));
  chmodSync(dir, 0o755);
  const storeRoot = path.join(dir, "opt-cmux");
  const stateRoot = path.join(dir, "state");
  const hostUpdateDir = path.join(dir, "host-self-update");
  const noSelfUpdate = path.join(dir, "no-self-update");
  const procRoot = path.join(dir, "proc");
  mkdirSync(path.join(storeRoot, "store"), { recursive: true });
  mkdirSync(path.join(storeRoot, "profiles/1/bin"), { recursive: true });
  mkdirSync(hostUpdateDir, { recursive: true });
  mkdirSync(procRoot, { recursive: true });

  const initialBody = fakeClaude(initialVersion);
  const initialSha = sha256(initialBody);
  const initialDir = path.join(storeRoot, "store", initialSha);
  mkdirSync(initialDir, { recursive: true });
  const initialBin = path.join(initialDir, "claude");
  writeFileSync(initialBin, initialBody);
  chmodSync(initialBin, 0o555);

  const codexDir = path.join(storeRoot, "store", "a".repeat(64));
  mkdirSync(codexDir, { recursive: true });
  const codexBin = path.join(codexDir, "codex");
  writeFileSync(codexBin, "#!/bin/sh\necho codex\n");
  chmodSync(codexBin, 0o555);

  const storeRootReal = realpathSync(storeRoot);
  symlinkSync(path.join(storeRootReal, "store", initialSha, "claude"), path.join(storeRoot, "profiles/1/bin/claude"));
  symlinkSync(path.join(storeRootReal, "store", "a".repeat(64), "codex"), path.join(storeRoot, "profiles/1/bin/codex"));
  symlinkSync("profiles/1", path.join(storeRoot, "current"));

  return {
    dir,
    storeRoot,
    storeRootReal,
    stateRoot,
    hostUpdateDir,
    noSelfUpdate,
    procRoot,
    initialSha,
    codexDir: path.join(storeRootReal, "store", "a".repeat(64)),
    codexBin: path.join(storeRootReal, "store", "a".repeat(64), "codex"),
  };
}

function baseEnv(env: ReturnType<typeof makeFakeStore>, port: number) {
  return {
    ...process.env,
    CMUX_STORE_ROOT: env.storeRoot,
    CMUX_CLAUDE_STATE_ROOT: env.stateRoot,
    CMUX_HOST_SELF_UPDATE_DIR: env.hostUpdateDir,
    CMUX_NO_SELF_UPDATE_FILE: env.noSelfUpdate,
    CMUX_CLAUDE_RELEASES_URL: `http://127.0.0.1:${port}`,
    CMUX_PROC_ROOT: env.procRoot,
  };
}

describe("cmux-claude-update (running-VM updater)", () => {
  test("scripts parse with sh -n and bake helpers reference expected units", async () => {
    for (const file of [SCRIPT, INSTALL_SCRIPT]) {
      const syntax = await runChild("sh", ["-n", file]);
      expect(syntax.status).toBe(0);
      expect(syntax.stderr).toBe("");
    }

    const files = claudeUpdateFiles();
    expect(files.map((f) => path.basename(f.path)).sort()).toEqual([
      "cmux-claude-update",
      "cmux-claude-update.service",
      "cmux-claude-update.timer",
      "install.sh",
    ]);
    const timer = files.find((f) => f.path.endsWith(".timer"))!.text;
    expect(timer).toContain("OnActiveSec=15min");
    expect(timer).toContain("OnUnitActiveSec=6h");
    expect(timer).not.toMatch(/^OnBootSec=/m);
    const service = files.find((f) => f.path.endsWith(".service"))!.text;
    expect(service).toContain("UMask=0022");
    expect(claudeUpdateInstallCommand()).toContain("sh -n /root/cmux-claude-update/install.sh && sh -n /root/cmux-claude-update/cmux-claude-update");
    expect(claudeUpdateInstallCommand()).toContain("systemd-analyze verify");
    expect(CLAUDE_UPDATE_ARM_COMMAND).toContain("systemctl restart cmux-claude-update.timer");
  });

  test("skips cleanly with zero HTTP requests when no-self-update or CMUX_CLAUDE_SELF_UPDATE=0 is set", async () => {
    const env = makeFakeStore("2.1.317");
    const { server, port, hits } = await serve({});
    try {
      writeFileSync(env.noSelfUpdate, "");
      const r1 = await runChild("sh", [SCRIPT], { env: baseEnv(env, port) });
      expect(r1.status).toBe(0);
      expect(hits).toEqual([]);

      rmSync(env.noSelfUpdate);
      const r2 = await runChild("sh", [SCRIPT], {
        env: { ...baseEnv(env, port), CMUX_CLAUDE_SELF_UPDATE: "0" },
      });
      expect(r2.status).toBe(0);
      expect(hits).toEqual([]);
    } finally {
      server.closeAllConnections();
      server.close();
      rmSync(env.dir, { recursive: true, force: true });
    }
  });

  test("upgrades /opt/cmux/current atomically with relative links, respects KEEP_PROFILES=3, /proc/*/exe, and codex", async () => {
    const env = makeFakeStore("2.1.317");
    const versions = ["2.1.335", "2.1.336", "2.1.337", "2.1.338", "2.1.339"] as const;
    const bodies = Object.fromEntries(versions.map((v) => [v, fakeClaude(v)]));
    const shas = Object.fromEntries(versions.map((v) => [v, sha256(bodies[v])]));

    const files: Record<string, string> = { latest: `${versions[0]}\n` };
    for (const v of versions) {
      files[`${v}/manifest.json`] = JSON.stringify({
        version: v,
        platforms: { "linux-x64": { binary: "claude", checksum: shas[v], size: Buffer.byteLength(bodies[v]) } },
      });
      files[`${v}/linux-x64/claude`] = bodies[v];
    }

    const { server, port, hits } = await serve(files);
    const runUpdate = () => runChild("sh", [SCRIPT], { env: baseEnv(env, port) });
    try {
      const check = await runChild("sh", [SCRIPT, "--check-only"], {
        env: { ...process.env, CMUX_STORE_ROOT: env.storeRoot },
      });
      expect(check.status).toBe(0);

      // 1 -> 2 (v0)
      const r1 = await runUpdate();
      expect(r1.status).toBe(0);
      expect(readlinkSync(path.join(env.storeRoot, "current"))).toBe("profiles/2");
      expect(readlinkSync(path.join(env.storeRoot, "current/bin/claude"))).toBe(path.join(env.storeRootReal, "store", shas[versions[0]], "claude"));
      expect(readlinkSync(path.join(env.storeRoot, "current/bin/codex"))).toBe(env.codexBin);
      const ver = await runChild(path.join(env.storeRoot, "current/bin/claude"), ["--version"]);
      expect(ver.stdout.trim()).toBe(`${versions[0]} (Claude Code)`);

      // Idempotent re-run: no binary re-download.
      hits.length = 0;
      const rSame = await runUpdate();
      expect(rSame.status).toBe(0);
      expect(rSame.stdout).toContain("up to date");
      expect(hits).not.toContain(`${versions[0]}/linux-x64/claude`);

      // Pretend PID 4242 still has v1 open via /proc/4242/exe so its store entry survives pruning.
      files.latest = `${versions[1]}\n`;
      expect((await runUpdate()).status).toBe(0); // gen 3 (v1)
      mkdirSync(path.join(env.procRoot, "4242"), { recursive: true });
      symlinkSync(path.join(env.storeRootReal, "store", shas[versions[1]], "claude"), path.join(env.procRoot, "4242/exe"));

      files.latest = `${versions[2]}\n`;
      expect((await runUpdate()).status).toBe(0); // gen 4 (v2)
      files.latest = `${versions[3]}\n`;
      expect((await runUpdate()).status).toBe(0); // gen 5 (v3): KEEP_PROFILES=3 keeps {1, 3, 4, 5}, prunes gen 2 + shas[v0]
      files.latest = `${versions[4]}\n`;
      expect((await runUpdate()).status).toBe(0); // gen 6 (v4): KEEP_PROFILES=3 keeps {1, 4, 5, 6}, prunes gen 3, BUT shas[v1] stays due to /proc/4242/exe!

      expect(readlinkSync(path.join(env.storeRoot, "current"))).toBe("profiles/6");
      expect(existsSync(path.join(env.storeRoot, "profiles/1"))).toBe(true);
      expect(existsSync(path.join(env.storeRoot, "profiles/2"))).toBe(false);
      expect(existsSync(path.join(env.storeRoot, "profiles/3"))).toBe(false);
      expect(existsSync(path.join(env.storeRoot, "profiles/4"))).toBe(true);
      expect(existsSync(path.join(env.storeRoot, "profiles/5"))).toBe(true);
      expect(existsSync(path.join(env.storeRoot, "profiles/6"))).toBe(true);
      expect(existsSync(path.join(env.storeRoot, "store", env.initialSha))).toBe(true);
      expect(existsSync(env.codexDir)).toBe(true);
      expect(existsSync(path.join(env.storeRoot, "store", shas[versions[0]]))).toBe(false);
      expect(existsSync(path.join(env.storeRoot, "store", shas[versions[1]]))).toBe(true);
      expect(existsSync(path.join(env.storeRoot, "store", shas[versions[4]]))).toBe(true);
      expect(lstatSync(path.join(env.storeRoot, "current")).isSymbolicLink()).toBe(true);
    } finally {
      server.closeAllConnections();
      server.close();
      rmSync(env.dir, { recursive: true, force: true });
    }
  });

  test("defers when cmux host pending.json exists, skips on flock contention, and replaces corrupt existing target_entry", async () => {
    const env = makeFakeStore("2.1.330");
    const v2 = "2.1.335";
    const body2 = fakeClaude(v2);
    const sha2 = sha256(body2);
    const files: Record<string, string> = {
      latest: `${v2}\n`,
      [`${v2}/manifest.json`]: JSON.stringify({
        version: v2,
        platforms: { "linux-x64": { binary: "claude", checksum: sha2, size: Buffer.byteLength(body2) } },
      }),
      [`${v2}/linux-x64/claude`]: body2,
    };

    const { server, port } = await serve(files);
    const runUpdate = () => runChild("sh", [SCRIPT], { env: baseEnv(env, port) });
    try {
      // 1. cmux host self-update pending.json defers profile flip cleanly.
      writeFileSync(path.join(env.hostUpdateDir, "pending.json"), JSON.stringify({ from: 1, to: 2 }));
      const rPending = await runUpdate();
      expect(rPending.status).toBe(0);
      expect(rPending.stdout).toContain("pending");
      expect(readlinkSync(path.join(env.storeRoot, "current"))).toBe("profiles/1");
      rmSync(path.join(env.hostUpdateDir, "pending.json"));

      // 2. Concurrent flock contention skips cleanly.
      mkdirSync(env.stateRoot, { recursive: true });
      const lockFile = path.join(env.stateRoot, "update.lock");
      const holder = spawn(
        "python3",
        ["-c", 'import fcntl, sys; f = open(sys.argv[1], "w"); fcntl.flock(f, fcntl.LOCK_EX); print("locked", flush=True); sys.stdin.read()', lockFile],
        { stdio: ["pipe", "pipe", "pipe"] },
      );
      await new Promise<void>((resolve, reject) => {
        holder.stdout.once("data", () => resolve());
        holder.once("error", reject);
      });
      try {
        const rBusy = await runUpdate();
        expect(rBusy.status).toBe(0);
        expect(rBusy.stdout).toContain("already running");
        expect(readlinkSync(path.join(env.storeRoot, "current"))).toBe("profiles/1");
      } finally {
        const exited = new Promise<void>((resolve) => holder.once("exit", () => resolve()));
        holder.stdin.end();
        await exited;
      }

      // 3. Pre-existing corrupt (empty) $target_entry is replaced with the verified binary.
      const corruptDir = path.join(env.storeRoot, "store", sha2);
      mkdirSync(corruptDir, { recursive: true });
      const rRecover = await runUpdate();
      expect(rRecover.status).toBe(0);
      expect(readlinkSync(path.join(env.storeRoot, "current"))).toBe("profiles/2");
      const ver = await runChild(path.join(env.storeRoot, "current/bin/claude"), ["--version"]);
      expect(ver.stdout.trim()).toBe(`${v2} (Claude Code)`);
    } finally {
      server.closeAllConnections();
      server.close();
      rmSync(env.dir, { recursive: true, force: true });
    }
  });

  test("refuses downgrade, bad sha256, and mismatched or substring --version without modifying current profile", async () => {
    const env = makeFakeStore("2.1.335");
    const older = "2.1.300";
    const olderBody = fakeClaude(older);
    const newer = "2.1.34";
    const substringVerBody = fakeClaude("2.1.340");

    const files: Record<string, string> = {
      latest: `${older}\n`,
      [`${older}/manifest.json`]: JSON.stringify({
        version: older,
        platforms: { "linux-x64": { binary: "claude", checksum: sha256(olderBody), size: Buffer.byteLength(olderBody) } },
      }),
      [`${older}/linux-x64/claude`]: olderBody,
      [`${newer}/manifest.json`]: JSON.stringify({
        version: newer,
        platforms: { "linux-x64": { binary: "claude", checksum: "f".repeat(64), size: Buffer.byteLength(substringVerBody) } },
      }),
      [`${newer}/linux-x64/claude`]: substringVerBody,
    };

    const { server, port } = await serve(files);
    const runUpdate = (extra?: Record<string, string>) =>
      runChild("sh", [SCRIPT], { env: { ...baseEnv(env, port), ...extra } });
    try {
      // Downgrade refused cleanly.
      const rDown = await runUpdate();
      expect(rDown.status).toBe(0);
      expect(rDown.stdout).toContain("refusing downgrade");
      expect(readlinkSync(path.join(env.storeRoot, "current"))).toBe("profiles/1");

      // Bad sha256 fails non-zero without touching current.
      files.latest = `${newer}\n`;
      const rBadSha = await runUpdate({ CMUX_CLAUDE_ALLOW_DOWNGRADE: "1" });
      expect(rBadSha.status).not.toBe(0);
      expect(rBadSha.stderr).toContain("download verification failed");
      expect(readlinkSync(path.join(env.storeRoot, "current"))).toBe("profiles/1");

      // Substring version ("2.1.34" inside "2.1.340") fails non-zero without touching current.
      files[`${newer}/manifest.json`] = JSON.stringify({
        version: newer,
        platforms: { "linux-x64": { binary: "claude", checksum: sha256(substringVerBody), size: Buffer.byteLength(substringVerBody) } },
      });
      const rSubVer = await runUpdate({ CMUX_CLAUDE_ALLOW_DOWNGRADE: "1" });
      expect(rSubVer.status).not.toBe(0);
      expect(rSubVer.stderr).toContain("did not match");
      expect(readlinkSync(path.join(env.storeRoot, "current"))).toBe("profiles/1");
    } finally {
      server.closeAllConnections();
      server.close();
      rmSync(env.dir, { recursive: true, force: true });
    }
  });
});
