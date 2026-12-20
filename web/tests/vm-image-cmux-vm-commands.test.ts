import { describe, expect, test } from "bun:test";
import { copyFileSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import os from "node:os";
import net from "node:net";
import path from "node:path";
import { aptUpdateCommand } from "../scripts/cmux-vm-image/apt-update";
import * as bake from "../scripts/cmux-vm-image/bake";
import { cmuxTuiSourceFromLock, GUEST_DIR } from "../scripts/cmux-vm-image/bake";
import {
  aptDebFetchCommand,
  aptLocalInstallCommand,
  aptPins,
  CURRENT_BIN,
  profileCommand,
  programInstallCommand,
  readInputsLock,
  storeEntry,
  UBUNTU_ARCHIVE,
  PINNED_MIRROR,
  pinnedFetchCommand,
  sq,
} from "../scripts/cmux-vm-image/lock";
import { imageLeftoversCommand, programChecksCommand, programProblems, rolesOffFontsOnCommand, secretScanCommand, storeCommandPathSnippet } from "../scripts/cmux-vm-image/smoke";
import { daemonHoldCommand, daemonUptimeProblems, forcedRebindCommand, legacyErrorFilter } from "../scripts/cmux-vm-image/daemon-uptime";
import { GH_SHIM } from "../scripts/cmux-vm-image/github-auth";
import { runChild } from "./helpers/run-child";
import { CMUX_CLOUD_HOME, CMUX_TUI_LEGACY_HOME } from "../services/vms/drivers/cmuxTuiDaemon";

/** Apt fetch runs with our edge bucket off (CMUX_PINNED_MIRROR=""), so a test never reaches the network. */
const NO_EDGE = { PATH: "/usr/bin:/bin", CMUX_PINNED_MIRROR: "" };

const lock = readInputsLock();

async function bashSyntax(script: string): Promise<void> {
  const result = await runChild("bash", ["-n"], { input: script, timeout: 20_000 });
  expect(result.stderr).toBe("");
  expect(result.status).toBe(0);
}

describe("cmux VM image guest commands", () => {
  test("every store install command parses and verifies digest and size", async () => {
    for (const program of lock.programs) {
      const command = programInstallCommand(program);
      expect(command).toContain(`printf '%s  %s\\n' ${program.sha256}`);
      expect(command).toContain(`= ${program.size}`);
      expect(command).toContain(`mv ${storeEntry(program.sha256)}.partial ${storeEntry(program.sha256)}`);
      await bashSyntax(command);
    }
    expect(programInstallCommand(lock.programs.find((p) => p.name === "agent-desktop")!)).toContain("grep -qx");
  });

  test("the profile links every command into generation 1 and flips current with one rename", async () => {
    const command = profileCommand(lock);
    expect(command).toContain("mv -T /opt/cmux/.current-new /opt/cmux/current");
    expect(command).toContain(`ln -s ${storeEntry(lock.programs.find((p) => p.name === "cmux-tui")!.sha256)}/cmux-tui /opt/cmux/profiles/1/bin/acpmux`);
    await bashSyntax(command);
  });

  test("smoke scans and program checks parse", async () => {
    await bashSyntax(secretScanCommand());
    await bashSyntax(programChecksCommand(lock));
  });

  test("daemon uptime, forced rebind and image leftover commands parse", async () => {
    await bashSyntax(daemonHoldCommand());
    await bashSyntax(forcedRebindCommand());
    await bashSyntax(imageLeftoversCommand());
    // Existence only: the leftover scan never reads or prints a sign-in file's contents.
    expect(imageLeftoversCommand()).not.toMatch(/\b(cat|head -c|grep [^|]*credentials)\b/);
  });

  // Rolls 45541312694 and 45561599772 failed the smoke on an unbound VM's refusal line, which names no migration.
  test("daemon uptime journal filter: the migration refusal matches, other refusals do not", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "uptime-journal-"));
    try {
      const log = path.join(dir, "journal.log");
      writeFileSync(log, [
        "cmux-host: cloud: auto-session machine: refused vm.unbound",
        "cmux-host: carrier ticket: refused vm.unbound in 4 ms",
        "cmux-host: session host started",
        "previous remote daemon authorization state requires explicit migration; verify that no legacy cmux-tui process remains",
      ].join("\n") + "\n");
      const result = await runChild("bash", ["-c", legacyErrorFilter(log)], { timeout: 20_000 });
      expect(result.stdout.trim().split("\n")).toEqual([
        "previous remote daemon authorization state requires explicit migration; verify that no legacy cmux-tui process remains",
      ]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  // Bake run 41701438675 passed with a session host that crash-looped after any rebind (cmux#34128).
  test("daemon uptime parsing: a crash loop, a fence without auth/ and the migration error fail", () => {
    const up = "pid=812\nalive=1\npid-after=812";
    expect(daemonUptimeProblems(up)).toEqual([]);
    expect(daemonUptimeProblems("pid=\nalive=0\npid-after=")).toEqual(["no session host at the start of the hold"]);
    expect(daemonUptimeProblems("pid=812\nalive=0\npid-after=901")).toEqual(["session host 812 did not stay up 60 s (now 901)"]);
    const crashLoop = [
      "pid=812",
      "alive=0",
      "pid-after=",
      "fence-without-auth=/home/cmux/.local/state/cmux/remote/sessions/Y2xvdWQ/",
      "legacy-error=cmux-tui: previous remote daemon authorization state requires explicit migration; verify that no legacy cmux-tui process remains",
      "host-exit=cmux-host: session host 2840 exited after 94 ms",
    ].join("\n");
    expect(daemonUptimeProblems(crashLoop)).toHaveLength(4);
  });

  test("program check parsing: exit code, store path and version", () => {
    // gh resolves to the GitHub shim, which runs the store's gh (3ebb4a8145d9, github-auth.ts).
    const resolves = (command: string) => (command === "gh" ? GH_SHIM : `${CURRENT_BIN}/${command}`);
    const ok = lock.programs.flatMap((p) => Object.keys(p.bin).map((c) => `${c} 0 ${resolves(c)} :: ${p.expect ?? "x"} ok`)).join("\n");
    expect(programProblems(lock, ok)).toEqual([]);
    const bad = ok.replace(`claude 0 ${CURRENT_BIN}/claude`, "claude 127 /usr/local/bin/claude");
    expect(programProblems(lock, bad)).toEqual([`claude: exit 127: ${lock.programs.find((p) => p.name === "claude")!.expect} ok`, `claude: resolves to /usr/local/bin/claude, expected ${CURRENT_BIN}/claude`]);
  });

  test("a user-local alias of the store's own binary reports as the current profile entry", async () => {
    // Bake 41401002175: ~/.local/bin/acpmux (the canonical user unit's path, cmux#31337/#31886) comes
    // first on the login PATH and points through ~/.cmux/bin/cmux-tui at the store's cmux-tui.
    const root = mkdtempSync(path.join(os.tmpdir(), "cmux-vm-alias-"));
    try {
      const store = path.join(root, "store", "cmux-tui");
      const current = path.join(root, "current", "bin");
      const local = path.join(root, "home", ".local", "bin");
      for (const dir of [path.dirname(store), current, local, path.join(root, "home", ".cmux", "bin"), path.join(root, "other")]) mkdirSync(dir, { recursive: true });
      writeFileSync(store, "#!/bin/sh\n", { mode: 0o755 });
      symlinkSync(store, path.join(current, "acpmux"));
      symlinkSync(store, path.join(current, "cmux-tui"));
      symlinkSync(path.join(current, "cmux-tui"), path.join(root, "home", ".cmux", "bin", "cmux-tui"));
      symlinkSync(path.join(root, "home", ".cmux", "bin", "cmux-tui"), path.join(local, "acpmux"));
      writeFileSync(path.join(root, "other", "claude"), "#!/bin/sh\n", { mode: 0o755 });
      writeFileSync(path.join(current, "claude"), "#!/bin/sh\n", { mode: 0o755 });
      const lookup = async (command: string) => {
        const script = `PATH=${local}:${path.join(root, "other")}:${current}:/usr/bin:/bin; ${storeCommandPathSnippet(command, current)}; printf '%s' "$p"`;
        return (await runChild("bash", ["-c", script], { timeout: 20_000 })).stdout;
      };
      expect(await lookup("acpmux")).toBe(path.join(current, "acpmux"));
      // A different file ahead of the store is still reported where it is.
      expect(await lookup("claude")).toBe(path.join(root, "other", "claude"));
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("the daemon source comes from the lock, not a manifest fetch", () => {
    const source = cmuxTuiSourceFromLock(lock);
    expect(source.commit).toMatch(/^[0-9a-f]{40}$/);
    expect(source.url).toContain(source.commit);
    expect(source.hookUrl).toContain(source.commit);
  });

  test("guest python helpers parse", async () => {
    for (const file of readdirSync(GUEST_DIR).filter((f) => f.endsWith(".py"))) {
      const result = await runChild("python3", ["-c", "import ast, sys; ast.parse(open(sys.argv[1]).read())", path.join(GUEST_DIR, file)], { timeout: 20_000 });
      expect(result.status).toBe(0);
    }
  });
});

describe("Freestyle key by path", () => {
  test("FREESTYLE_API_KEY_FILE is read and trimmed; empty or absent fails closed", async () => {
    const { freestyleApiKey } = await import("../scripts/cmux-vm-image/guest");
    const { mkdtempSync, writeFileSync } = await import("node:fs");
    const { tmpdir } = await import("node:os");
    const { join } = await import("node:path");
    const dir = mkdtempSync(join(tmpdir(), "fs-key-"));
    writeFileSync(join(dir, "k"), "fake-key-value\n");
    writeFileSync(join(dir, "empty"), "\n");
    expect(freestyleApiKey({ FREESTYLE_API_KEY_FILE: join(dir, "k") })).toBe("fake-key-value");
    expect(freestyleApiKey({ FREESTYLE_API_KEY: "direct", FREESTYLE_API_KEY_FILE: join(dir, "k") })).toBe("direct");
    expect(() => freestyleApiKey({ FREESTYLE_API_KEY_FILE: join(dir, "empty") })).toThrow(/empty/);
    expect(() => freestyleApiKey({})).toThrow(/FREESTYLE_API_KEY_FILE/);
  });
});

// Bake run 41018544354 (2026-10-30): snapshot.ubuntu.com answered 503 for every InRelease. `apt-get update`
// still exited 0 (warnings only), apt-cache then knew none of the pins, and the bake failed on the first
// pin alphabetically ("no size for acl=..."), which read like a bad lock.
describe("cmux VM image apt index", () => {
  test("an index outage falls back to the archive on the first failed snapshot update", async () => {
    expect(bake.APT_UPDATE_COMMAND).toContain("timeout 90s apt-get update -q --error-on=any");
    expect(bake.APT_UPDATE_COMMAND).not.toContain("then exit 0");
    expect(bake.APT_UPDATE_COMMAND).not.toContain("for attempt");
    expect(bake.APT_UPDATE_COMMAND).not.toContain("sleep 5");
    // The fallback is bounded by a stall (30 s with no bytes), not by a total a slow link overruns (roll 45961450781).
    expect(bake.APT_UPDATE_COMMAND).toContain("timeout 300s apt-get -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30 update -q --error-on=any");
    expect(bake.APT_UPDATE_COMMAND).not.toContain("timeout 60s");
    expect(bake.APT_UPDATE_COMMAND).toContain("falling back to archive.ubuntu.com/security.ubuntu.com");
    const payload = bake.APT_UPDATE_COMMAND.match(/printf %s ([A-Za-z0-9+/=]+) \| base64 -d/)?.[1];
    expect(payload).toBeDefined();
    const fallbackSources = Buffer.from(payload!, "base64").toString("utf8");
    expect(fallbackSources).toContain("archive.ubuntu.com/ubuntu");
    expect(fallbackSources).toContain("security.ubuntu.com/ubuntu");
    await bashSyntax(bake.APT_UPDATE_COMMAND);
    expect(bake.APT_UPDATE_COMMAND).toBe(aptUpdateCommand({ log: "/tmp/apt-update.log", sources: "/etc/apt/sources.list.d/ubuntu.sources", saved: "/tmp/ubuntu.sources.snapshot" }));
  });

  test("download batches are sized from the lock's .debs, and every missing pin is named at once", () => {
    const pins = { acl: "2.3.2-1build1.1", curl: "8.5.0-2ubuntu10.16", git: "1:2.43.0-1ubuntu7.4" };
    const deb = (size: number) => ({ path: "pool/main/a/acl/acl_2.3.2-1build1.1_amd64.deb", sha256: "0".repeat(64), size });
    expect(() => bake.aptDownloadBatches(pins, {})).toThrow(
      "apt.ubuntu.debs has no .deb for 3 of 3 locked pins (acl=2.3.2-1build1.1, curl=8.5.0-2ubuntu10.16, git=1:2.43.0-1ubuntu7.4)",
    );
    expect(() => bake.aptDownloadBatches(pins, { "acl=2.3.2-1build1.1": deb(1), "git=1:2.43.0-1ubuntu7.4": deb(1) })).toThrow("no .deb for 1 of 3 locked pins (curl=8.5.0-2ubuntu10.16)");
    const all = Object.fromEntries(Object.entries(pins).map(([n, v]) => [`${n}=${v}`, deb(10)]));
    expect(bake.aptDownloadBatches(pins, all)).toHaveLength(1);
    expect(bake.aptDownloadBatches(pins, all, 15).map((b) => b.pins.length)).toEqual([1, 1, 1]);
  });

  // Image roll 44263286356 (2026-11-18): batch 3 of 5 (13 debs, 6.3 MB) hit the guest's 5-minute exec cap on a slow
  // mirror (status 124) and failed the bake; the fetch keeps every verified .deb, so a second run finishes the batch.
  test("a download batch that fails is run again, keeping what it fetched, up to APT_FETCH_ATTEMPTS times", async () => {
    const vm = {} as Parameters<typeof bake.fetchAptBatch>[1];
    const fakeLog = (failures: number) => {
      const calls: string[] = [];
      const lines: string[] = [];
      return {
        calls,
        lines,
        log: (line: string) => void lines.push(line),
        step: async (_vm: unknown, label: string) => {
          calls.push(label);
          if (calls.length <= failures) throw new Error(`step ${label} failed`);
          return "debs 13: kept 9, archive 4, snapshot 0";
        },
      };
    };
    const once = fakeLog(1);
    await bake.fetchAptBatch(once, vm, "apt-ubuntu-download-3-of-5", "fetch");
    expect(once.calls).toEqual(["apt-ubuntu-download-3-of-5", "apt-ubuntu-download-3-of-5-try-2"]);
    expect(once.lines.join("\n")).toContain("apt-ubuntu-download-3-of-5 failed (try 1 of 3)");

    const never = fakeLog(99);
    await expect(bake.fetchAptBatch(never, vm, "apt-ubuntu-download-3-of-5", "fetch")).rejects.toThrow("step apt-ubuntu-download-3-of-5-try-3 failed");
    expect(never.calls).toHaveLength(bake.APT_FETCH_ATTEMPTS);
    expect(bake.APT_FETCH_ATTEMPTS).toBe(3);
  });

  // Image roll 46099659860 (2026-11-28): the npm prefill (13-16 s on a usual bake) hit status 124 at 293 s on a slow
  // builder and failed the roll. It now runs again, and a run again keeps the tarballs the cache already verified.
  test("the npm prefill that fails is run again, keeping its cache, up to NPM_PREFILL_ATTEMPTS times", async () => {
    const vm = {} as Parameters<typeof bake.prefillNpmCache>[1];
    const fakeLog = (failures: number) => {
      const calls: Array<{ label: string; command: string; timeoutMs?: number }> = [];
      const lines: string[] = [];
      return {
        calls,
        lines,
        log: (line: string) => void lines.push(line),
        step: async (_vm: unknown, label: string, command: string, timeoutMs?: number) => {
          calls.push({ label, command, timeoutMs });
          if (calls.length <= failures) throw new Error(`step ${label} failed`);
          return "npm-cache-mb 171";
        },
      };
    };
    const once = fakeLog(1);
    await bake.prefillNpmCache(once, vm);
    expect(once.calls.map((c) => c.label)).toEqual(["npm-cache-prefill", "npm-cache-prefill-try-2"]);
    expect(once.calls[0].command).toContain("rm -rf /tmp/cmux-npm-prefill /home/cmux/.npm/_cacache");
    expect(once.calls[1].command).toContain("rm -rf /tmp/cmux-npm-prefill && ");
    expect(once.calls[1].command).not.toContain("rm -rf /tmp/cmux-npm-prefill /home/cmux/.npm/_cacache");
    expect(once.calls[1].command).toContain("-gt 300");
    expect(once.calls.every((c) => c.timeoutMs === 290_000)).toBe(true);
    expect(once.lines.join("\n")).toContain("npm-cache-prefill failed (try 1 of 3)");

    const never = fakeLog(99);
    await expect(bake.prefillNpmCache(never, vm)).rejects.toThrow("step npm-cache-prefill-try-3 failed");
    expect(never.calls).toHaveLength(3);
  });

  // Image rolls 45109809346 and 45113664312 (2026-11-23): GitHub release downloads ran at about 100 KB/s, and
  // store-codex (109 MB) hit the guest's 5-minute exec cap (status 124) twice. A store install now continues its
  // partial download on the next run, skips a whole one, and drops a whole file with the wrong sha256.
  test("a store install resumes its download and is run again up to STORE_FETCH_ATTEMPTS times", async () => {
    const codex = lock.programs.find((p) => p.name === "codex")!;
    const dl = `/tmp/cmux-dl/${codex.sha256}`;
    const command = programInstallCommand(codex);
    expect(command).toContain(`test "$(stat -c %s ${dl} 2>/dev/null)" = ${codex.size} || `);
    expect(command).toContain(`|| curl -fsSL --retry 3 -C - -o ${dl} ${sq(codex.url)}; }`);
    expect(command).toContain(`sha256sum -c --quiet - || { rm -f ${dl}; false; }`);
    expect(command).not.toContain(`rm -f ${dl} ${dl}.tgz ${dl}.sums && mkdir`);

    const vm = {} as Parameters<typeof bake.installStoreProgram>[1];
    const calls: string[] = [];
    const lines: string[] = [];
    const L = {
      log: (line: string) => void lines.push(line),
      step: async (_vm: unknown, label: string) => {
        calls.push(label);
        if (calls.length <= 3) throw new Error(`step ${label} failed`);
        return "store codex 0.160.0 443961079";
      },
    };
    await bake.installStoreProgram(L, vm, "store-codex", command);
    expect(calls).toEqual(["store-codex", "store-codex-try-2", "store-codex-try-3", "store-codex-try-4"]);
    expect(lines.join("\n")).toContain("store-codex failed (try 1 of 6); running it again, keeping the part it downloaded");

    const never = { ...L, step: async (_vm: unknown, label: string) => { throw new Error(`step ${label} failed`); } };
    await expect(bake.installStoreProgram(never, vm, "store-codex", command)).rejects.toThrow("step store-codex-try-6 failed");
    expect(bake.STORE_FETCH_ATTEMPTS).toBe(6);
  });

  // RFD 0056 part 3: a pinned file comes from the edge copy under its sha256 first and the origin URL after; a whole
  // file makes no request, and CMUX_PINNED_MIRROR="" skips the edge.
  test("a pinned fetch tries the edge by sha256, falls back to the origin, and skips both for a whole file", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "pinned-fetch-"));
    try {
      const bin = path.join(dir, "bin");
      mkdirSync(bin);
      // Fake curl: logs its URL; the edge answers only when EDGE_OK=1, the origin always writes 4 bytes.
      // Like curl, a -S in its flags prints the error: an edge miss is expected and must stay quiet.
      writeFileSync(path.join(bin, "curl"), `#!/bin/bash
out=""; url=""; loud=0
while [ $# -gt 0 ]; do case "$1" in -o) out="$2"; shift 2;; -C|--connect-timeout|--retry) shift 2;; -*S*) loud=1; shift;; -*) shift;; *) url="$1"; shift;; esac; done
echo "$url" >> "${dir}/log"
case "$url" in ${PINNED_MIRROR}/*) [ "\${EDGE_OK:-0}" = 1 ] || { [ $loud = 1 ] && echo "curl: (22) The requested URL returned error: 404" >&2; exit 22; };; esac
printf abcd > "$out"
`, { mode: 0o755 });
      const sha = "a".repeat(64);
      const dest = path.join(dir, "dl");
      const command = pinnedFetchCommand(dest, sha, 4, "https://origin.example/file");
      await bashSyntax(command);
      const run = async (env: Record<string, string>) => {
        rmSync(path.join(dir, "log"), { force: true });
        const result = await runChild("bash", ["-c", command], { timeout: 20_000, env: { ...process.env, PATH: `${bin}:${process.env.PATH}`, ...env } });
        expect(result.status).toBe(0);
        expect(result.stderr).toBe("");
        return readFileSync(path.join(dir, "log"), "utf8").trim().split("\n");
      };
      expect(await run({ EDGE_OK: "1" })).toEqual([`${PINNED_MIRROR}/${sha}`]);
      rmSync(dest);
      expect(await run({})).toEqual([`${PINNED_MIRROR}/${sha}`, "https://origin.example/file"]);
      rmSync(dest);
      expect(await run({ CMUX_PINNED_MIRROR: "" })).toEqual(["https://origin.example/file"]);
      rmSync(path.join(dir, "log"), { force: true });
      writeFileSync(path.join(dir, "log"), "");
      const whole = await runChild("bash", ["-c", command], { timeout: 20_000, env: { ...process.env, PATH: `${bin}:${process.env.PATH}` } });
      expect(whole.status).toBe(0);
      expect(readFileSync(path.join(dir, "log"), "utf8")).toBe("");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  // Image roll 45126299464 (2026-11-23): the bake and smoke passed, and the sbom step hit the guest's 5-minute exec
  // cap (status 124) because syft's 29 MB download from GitHub releases ran at about 100 KB/s. syft now downloads in
  // its own resumed step, run again like a store program, before the scan.
  test("syft downloads in its own resumed step: a whole file is kept, a partial one continues, a bad one is removed", async () => {
    const syft = lock.tools.syft;
    const command = bake.syftFetchCommand(syft, "/tmp/cmux-out-syft");
    expect(command).toContain(`test "$(stat -c %s /tmp/cmux-out-syft/syft.tgz 2>/dev/null)" = ${syft.size} || `);
    expect(command).toContain(`${PINNED_MIRROR}}/${syft.sha256}"; }`);
    expect(command).toContain(`|| curl -fsSL --retry 3 -C - -o /tmp/cmux-out-syft/syft.tgz ${sq(syft.url)}; }`);
    expect(command).toContain(`${syft.sha256} /tmp/cmux-out-syft/syft.tgz | sha256sum -c --quiet - || { rm -f /tmp/cmux-out-syft/syft.tgz; false; }`);
    expect(command).toContain("tar -xzf /tmp/cmux-out-syft/syft.tgz -C /tmp/cmux-out-syft syft");
    await bashSyntax(command);
  });

  // Bake run 43932356313 (2026-11-16): the snapshot's index update hit its cap, the archive fallback had replaced
  // ca-certificates 20260816ubuntu0.24.04.1 with .2, and the system layer failed with "apt index has no size".
  test("the Ubuntu closure is fetched by content (archive, then the dated snapshot) and installed with no index", async () => {
    const lock = readInputsLock();
    const { ubuntu } = lock.apt;
    const pin = `ca-certificates=${ubuntu.packages["ca-certificates"]}`;
    const deb = ubuntu.debs[pin]!;
    const fetch = aptDebFetchCommand(ubuntu.debs, [pin], ubuntu.uri, bake.APT_DEB_DIR);
    const archiveUrl = `'http://archive.ubuntu.com/ubuntu/${deb.path}'`;
    const snapshotUrl = `'${ubuntu.uri}${deb.path}'`;
    expect(fetch).toContain(`${deb.sha256} ${deb.size} ${archiveUrl} ${snapshotUrl}`);
    expect(fetch).toContain("sha256sum -c --quiet -");
    expect(fetch).not.toContain("apt-get");
    expect(() => aptDebFetchCommand(ubuntu.debs, ["ca-certificates=0"], ubuntu.uri, bake.APT_DEB_DIR)).toThrow("apt.ubuntu.debs has no .deb for ca-certificates=0");
    await bashSyntax(fetch);
    const install = aptLocalInstallCommand(ubuntu.debs, aptPins(ubuntu.packages), bake.APT_DEB_DIR, "/tmp/apt.log");
    expect(install).toContain("-o Dir::Etc::sourcelist=/dev/null");
    expect(install).toContain(`'${bake.APT_DEB_DIR}/${deb.path.split("/").pop()}'`);
    expect(install).not.toMatch(/'[a-z0-9.+-]+=[^']+'/);
    await bashSyntax(install);
  });

  // Bake run 43939465959: #44696 bakes openbox (role display-wm) with the agent tools, and smoke still refused it.
  test("smoke refuses openbox only on an image without the agent tools", async () => {
    const command = rolesOffFontsOnCommand();
    expect(command).toContain("{ test -x /opt/cmux/agent-tools/bin/cmux-cua || ! command -v openbox >/dev/null; }");
    // Roll 3641: #56284 bakes ffmpeg, and smoke still refused it.
    expect(command).toContain("command -v ffprobe >/dev/null");
    expect(command).not.toContain("! command -v ffmpeg");
    await bashSyntax(command);
  });

  test("the fetch keeps a file with the locked sha256, takes the next mirror when one fails, and fails when none serves it", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "apt-deb-fetch-"));
    try {
      const body = "a locked deb";
      const sha256 = createHash("sha256").update(body).digest("hex");
      writeFileSync(path.join(dir, "served.deb"), body);
      const deb = { path: "pool/main/x/x/x_1_all.deb", sha256, size: body.length };
      // The archive URL cannot answer here; the snapshot is a file:// mirror of the pool file.
      mkdirSync(path.join(dir, "mirror/pool/main/x/x"), { recursive: true });
      writeFileSync(path.join(dir, "mirror/pool/main/x/x/x_1_all.deb"), body);
      const run = async (snapshot: string, debs = { "x=1": deb }) => {
        const command = aptDebFetchCommand(debs, ["x=1"], snapshot, path.join(dir, "out")).replaceAll(UBUNTU_ARCHIVE, `file://${dir}/no-archive/`);
        return runChild("sh", ["-c", command], { timeout: 20_000, env: NO_EDGE });
      };
      const fetched = await run(`file://${dir}/mirror/`);
      expect(fetched.status).toBe(0);
      expect(fetched.stdout).toContain("debs 1: kept 0, edge 0, archive 0, snapshot 1");
      expect(readFileSync(path.join(dir, "out/x_1_all.deb"), "utf8")).toBe(body);
      const kept = await run(`file://${dir}/nowhere/`);
      expect(kept.stdout).toContain("debs 1: kept 1, edge 0, archive 0, snapshot 0");
      rmSync(path.join(dir, "out"), { recursive: true });
      const wrong = await run(`file://${dir}/mirror/`, { "x=1": { ...deb, sha256: "f".repeat(64) } });
      expect(wrong.status).not.toBe(0);
      expect(wrong.stdout).toContain("no mirror served x=1 with its locked sha256");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }, 60_000);

  /** Locked debs under `dir/mirror`, served as the file:// snapshot. */
  function lockedDebs(dir: string, names: string[]) {
    const debs: Record<string, { path: string; sha256: string; size: number }> = {};
    for (const name of names) {
      const body = `deb ${name}`;
      const rel = `pool/main/${name}/${name}_1_all.deb`;
      mkdirSync(path.join(dir, "mirror", path.dirname(rel)), { recursive: true });
      writeFileSync(path.join(dir, "mirror", rel), body);
      debs[`${name}=1`] = { path: rel, sha256: createHash("sha256").update(body).digest("hex"), size: body.length };
    }
    return debs;
  }

  /** A mirror that accepts the TCP connection and never answers, the way a stalled archive looks to curl. */
  async function stalledMirror(): Promise<{ url: string; close: () => void }> {
    const sockets = new Set<net.Socket>();
    const server = net.createServer((socket) => {
      sockets.add(socket);
      socket.on("error", () => {});
    });
    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    const { port } = server.address() as net.AddressInfo;
    return { url: `http://127.0.0.1:${port}/`, close: () => { for (const s of sockets) s.destroy(); server.close(); } };
  }

  const fastBounds = { connectSec: 2, stallSec: 2, budgetSec: 240 };

  // Roll 46240902473 (2026-11-29): archive.ubuntu.com did not answer, each .deb spent about 60 s on it before the
  // snapshot, and the first batch ran past the 300 s exec cap three times.
  test("an archive that refuses the connection is asked last for the rest of the build", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "apt-deb-dead-archive-"));
    try {
      const debs = lockedDebs(dir, ["a", "b", "c"]);
      // Port 9 on loopback refuses the connection: curl exit 7, the way an unreachable archive fails.
      const command = aptDebFetchCommand(debs, ["a=1", "b=1", "c=1"], `file://${dir}/mirror/`, path.join(dir, "out")).replaceAll(UBUNTU_ARCHIVE, "http://127.0.0.1:9/");
      await bashSyntax(command);
      const started = Date.now();
      const fetched = await runChild("sh", ["-c", command], { timeout: 20_000, env: NO_EDGE });
      expect(fetched.status).toBe(0);
      expect(fetched.stdout).toContain("debs 3: kept 0, edge 0, archive 0, snapshot 3, stalled mirror: archive");
      expect(Date.now() - started).toBeLessThan(15_000);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }, 30_000);

  // Rolls 46240902473 and 46242423982 (2026-11-29): apt-ubuntu-download-1-of-5 (13 debs, 2.2 MB) hit the 300 s exec
  // cap three times with no output; curl's --retry 2 --speed-time 60 spent about 180 s on each stalled URL.
  test("a mirror that connects and stalls costs one stall cap, once, across batches and runs again", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "apt-deb-stalled-archive-"));
    const archive = await stalledMirror();
    try {
      const debs = lockedDebs(dir, ["a", "b", "c", "d"]);
      const out = path.join(dir, "out");
      const run = (pins: string[]) => {
        const command = aptDebFetchCommand(debs, pins, `file://${dir}/mirror/`, out, fastBounds).replaceAll(UBUNTU_ARCHIVE, archive.url);
        return runChild("sh", ["-c", command], { timeout: 30_000, env: NO_EDGE });
      };
      let started = Date.now();
      const first = await run(["a=1", "b=1", "c=1"]);
      expect(first.status).toBe(0);
      expect(first.stdout).toContain("debs 3: kept 0, edge 0, archive 0, snapshot 3, stalled mirror: archive");
      // One 2 s stall for the first .deb; b and c go to the snapshot first.
      expect(Date.now() - started).toBeLessThan(6_000);
      expect(Date.now() - started).toBeGreaterThanOrEqual(1_900);
      // The next batch (its own step) starts on the snapshot: no stall at all.
      started = Date.now();
      const next = await run(["a=1", "d=1"]);
      expect(next.status).toBe(0);
      expect(next.stdout).toContain("debs 2: kept 1, edge 0, archive 0, snapshot 1, stalled mirror: archive");
      expect(Date.now() - started).toBeLessThan(1_500);
    } finally {
      archive.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 60_000);

  test("with every mirror stalled the step stops itself at its budget and prints the per-URL log", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "apt-deb-stalled-both-"));
    const archive = await stalledMirror();
    const snapshot = await stalledMirror();
    try {
      const debs = lockedDebs(dir, ["a", "b"]);
      const command = aptDebFetchCommand(debs, ["a=1", "b=1"], snapshot.url, path.join(dir, "out"), { connectSec: 2, stallSec: 2, budgetSec: 7 }).replaceAll(UBUNTU_ARCHIVE, archive.url);
      await bashSyntax(command);
      const started = Date.now();
      const stopped = await runChild("sh", ["-c", command], { timeout: 30_000, env: NO_EDGE });
      expect(stopped.status).toBe(1);
      expect(Date.now() - started).toBeLessThan(10_000);
      expect(stopped.stdout).toContain("stopped at the 7 s budget before a=1; a run again keeps the verified .debs");
      expect(stopped.stdout).toMatch(/apt-deb: 000 127\.0\.0\.1 connect [0-9.]+s total [0-9.]+s/);
      expect(stopped.stdout).toContain("apt-deb: the archive stalled or did not answer (curl 28)");
    } finally {
      archive.close();
      snapshot.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 30_000);

    // 2026-11-29: Ubuntu's archive stopped answering the bake host (rolls 46240902473, 46242423982), so every .deb is
  // asked of our own edge bucket by sha256 first, and Ubuntu's mirrors only for a copy the edge lacks.
  test("each .deb comes from our edge copy by sha256 first, and a missing or stalled edge falls back to the mirrors", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "apt-deb-edge-"));
    const stalled = await stalledMirror();
    try {
      const debs = lockedDebs(dir, ["a", "b", "c"]);
      // The edge holds a and b under their sha256; c is not mirrored yet (a 404 there, per file).
      mkdirSync(path.join(dir, "edge"));
      for (const name of ["a", "b"]) writeFileSync(path.join(dir, "edge", debs[`${name}=1`]!.sha256), `deb ${name}`);
      const command = (out: string) => aptDebFetchCommand(debs, ["a=1", "b=1", "c=1"], `file://${dir}/mirror/`, path.join(dir, out), fastBounds).replaceAll(UBUNTU_ARCHIVE, "http://127.0.0.1:9/");
      expect(command("out")).toContain(`\${CMUX_PINNED_MIRROR:-${PINNED_MIRROR}}/$sha`);
      await bashSyntax(command("out"));
      const fromEdge = await runChild("sh", ["-c", command("out")], { timeout: 20_000, env: { PATH: "/usr/bin:/bin", CMUX_PINNED_MIRROR: `file://${dir}/edge` } });
      expect(fromEdge.status).toBe(0);
      expect(fromEdge.stdout).toContain("debs 3: kept 0, edge 2, archive 0, snapshot 1, stalled mirror: archive");
      // An edge that connects and stalls is marked once and asked last: the snapshot serves all three.
      const started = Date.now();
      const stalledEdge = await runChild("sh", ["-c", command("out2")], { timeout: 20_000, env: { PATH: "/usr/bin:/bin", CMUX_PINNED_MIRROR: stalled.url.replace(/\/$/, "") } });
      expect(stalledEdge.status).toBe(0);
      expect(stalledEdge.stdout).toContain("debs 3: kept 0, edge 0, archive 0, snapshot 3, stalled mirror: edge archive");
      expect(Date.now() - started).toBeLessThan(8_000);
      // CMUX_PINNED_MIRROR="" turns the edge off: no edge URL is tried.
      const off = await runChild("sh", ["-c", command("out3")], { timeout: 20_000, env: NO_EDGE });
      expect(off.stdout).toContain("debs 3: kept 0, edge 0, archive 0, snapshot 3, stalled mirror: archive");
      expect(off.stdout).not.toContain("/edge/");
    } finally {
      stalled.close();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 60_000);

  test("the image carries the agent sign-in files the Mac app's Cloud sign-in sources", async () => {
    expect(bake.AGENT_SIGN_IN_FILES.map((f) => f.path)).toEqual(["/etc/cmux/agent-auth.sh", "/etc/cmux/claude-onboarding.py"]);
    await bashSyntax(bake.agentSignInCheckCommand());
    const root = mkdtempSync(path.join(os.tmpdir(), "cmux-vm-agent-sign-in-"));
    try {
      mkdirSync(path.join(root, "etc/cmux"), { recursive: true });
      const devbox = path.join(import.meta.dirname, "../services/vms/images/devbox");
      for (const file of bake.AGENT_SIGN_IN_FILES) copyFileSync(path.join(devbox, file.name), path.join(root, file.path));
      const baked = await runChild("sh", ["-c", bake.agentSignInCheckCommand(root)], { timeout: 20_000 });
      expect(baked.stdout).toBe("agent-sign-in-baked\n");
      expect(baked.status).toBe(0);
      rmSync(path.join(root, "etc/cmux/agent-auth.sh"));
      const missing = await runChild("sh", ["-c", bake.agentSignInCheckCommand(root)], { timeout: 20_000 });
      expect(missing.status).not.toBe(0);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });
});

describe("cmux VM image snapshot-ready check", () => {
  const homes = [CMUX_CLOUD_HOME, CMUX_TUI_LEGACY_HOME];
  async function ready(root: string, acpmuxRunning = true, findFails = false) {
    const bin = path.join(root, "stub-bin");
    mkdirSync(bin, { recursive: true });
    writeFileSync(path.join(bin, "systemctl"), "#!/bin/sh\nexit 0\n", { mode: 0o755 });
    writeFileSync(path.join(bin, "pgrep"), `#!/bin/sh\nexit ${acpmuxRunning ? 0 : 1}\n`, { mode: 0o755 });
    // A scan error (an unreadable tree), whoever runs the test: root reads through a chmod 000.
    if (findFails) writeFileSync(path.join(bin, "find"), "#!/bin/sh\necho 'find: Permission denied' >&2\nexit 1\n", { mode: 0o755 });
    return runChild("bash", ["-c", bake.snapshotReadyCommand(root)], {
      env: { PATH: `${bin}:/usr/bin:/bin`, HOME: root },
      timeout: 20_000,
    });
  }

  test("passes with cmux-host and acpmux running and no per-machine file", async () => {
    const root = mkdtempSync(path.join(os.tmpdir(), "snapshot-ready-"));
    try {
      const result = await ready(root);
      expect(result.stdout).toContain("snapshot-ready");
      expect(result.status).toBe(0);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("refuses a snapshot without acpmux running", async () => {
    const root = mkdtempSync(path.join(os.tmpdir(), "snapshot-ready-"));
    try {
      expect((await ready(root, false)).status).not.toBe(0);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  async function refuses(files: string[], message: string) {
    const root = mkdtempSync(path.join(os.tmpdir(), "snapshot-ready-"));
    try {
      for (const file of files) {
        mkdirSync(path.dirname(path.join(root, file)), { recursive: true });
        writeFileSync(path.join(root, file), "{}");
      }
      const result = await ready(root);
      expect({ files, status: result.status === 0 ? "passed" : "refused" }).toEqual({ files, status: "refused" });
      expect(result.stderr).toContain(message);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  }

  test("refuses each per-machine file a clone writes at bind", async () => {
    for (const file of bake.PER_MACHINE_FILES) await refuses([file], `per-machine file in the snapshot: `);
  });

  test("refuses the session host's remote identity and machine secrets", async () => {
    // Under both layouts' homes, so the check refuses whichever one this host's layout selector picks.
    for (const rel of [
      ".local/state/cmux/remote/sessions/c2Vzc2lvbg/auth/identity.json",
      ".local/state/cmux-tui/sessions/machine-id",
      ".local/state/cmux-tui/sessions/resource-effect-pepper",
    ])
      await refuses(
        homes.map((h) => `${h}/${rel}`),
        "per-machine identity in the snapshot",
      );
  });

  test("refuses when the identity tree exists but cannot be scanned (fails closed)", async () => {
    const root = mkdtempSync(path.join(os.tmpdir(), "snapshot-ready-"));
    try {
      for (const h of homes) mkdirSync(path.join(root, h, ".local/state/cmux/remote"), { recursive: true });
      const result = await ready(root, true, true);
      expect(result.status).not.toBe(0);
      expect(result.stderr).toContain("cannot scan");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("refuses an identity tree behind a symlink, which find would not scan", async () => {
    const root = mkdtempSync(path.join(os.tmpdir(), "snapshot-ready-"));
    try {
      const hidden = path.join(root, "elsewhere/sessions/c2Vzc2lvbg/auth");
      mkdirSync(hidden, { recursive: true });
      writeFileSync(path.join(hidden, "identity.json"), "{}");
      for (const h of homes) {
        mkdirSync(path.join(root, h, ".local/state/cmux"), { recursive: true });
        symlinkSync(path.join(root, "elsewhere"), path.join(root, h, ".local/state/cmux/remote"));
      }
      const result = await ready(root);
      expect(result.status).not.toBe(0);
      expect(result.stderr).toContain("is a symlink");
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("runs right before the snapshot, after the page cache warm and before the machine-health arm", () => {
    const source = readFileSync(new URL("../scripts/cmux-vm-image/bake.ts", import.meta.url), "utf8");
    const at = source.indexOf('L.step(vm, "snapshot-ready", snapshotReadyCommand())');
    expect(at).toBeGreaterThan(source.indexOf('"drop-cache-warm-bind-path"'));
    expect(at).toBeLessThan(source.indexOf('L.step(vm, "machine-health-arm"'));
  });

  test("covers the bind's identity receipt (cmux-host identity.rs RECEIPT)", () => {
    expect(bake.PER_MACHINE_FILES).toContain("/var/lib/cmux/install/identity.json");
  });
});

describe("cmux VM image /tmp writer after clean (image roll 42888042827: /tmp/opencode)", () => {
  const source = () => readFileSync(new URL("../scripts/cmux-vm-image/bake.ts", import.meta.url), "utf8");

  test("acpmux stays running: its harness checks finish before clean, the leftover check is last before snapshot-ready", () => {
    const bake_ = source();
    const at = (needle: string) => {
      const i = bake_.indexOf(needle);
      expect({ needle, found: i >= 0 }).toEqual({ needle, found: true });
      return i;
    };
    const loginEnv = at('L.step(vm, "acpmux-login-env"');
    const checks = at('L.step(vm, "acpmux-harness-checks", acpmuxHarnessChecksDoneCommand())');
    const probes = at('L.step(vm, "acpmux-probes-quiet", acpmuxProbesQuietCommand(), acpmuxProbesQuietStepMs())');
    const clean = at('L.step(vm, "clean"');
    const tmpEmpty = at('L.step(vm, "tmp-empty"');
    const warm = at('"drop-cache-warm-bind-path"');
    const writers = at('L.step(vm, "tmp-no-writer", tmpWritersCommand())');
    const ready = at('L.step(vm, "snapshot-ready", snapshotReadyCommand())');
    expect(loginEnv).toBeLessThan(checks);
    expect(checks).toBeLessThan(probes);
    expect(probes).toBeLessThan(clean);
    expect(clean).toBeLessThan(tmpEmpty);
    expect(warm).toBeLessThan(writers);
    expect(writers).toBeLessThan(ready);
    // Nothing runs on the builder between the leftover check and snapshot-ready.
    expect(bake_.slice(writers, ready).match(/L\.step\(/g)?.length).toBe(1);
    // acpmux is never stopped for the snapshot: snapshot-ready still requires it running.
    expect(bake.snapshotReadyCommand()).toContain("pgrep -f '[a]cpmux daemon run'");
    expect(bake_).not.toMatch(/systemctl --user (stop|disable) acpmux/);
  });

  test("the harness-check wait reads acpmux's own completion signal (harness-health.json), not a fixed sleep", () => {
    const refresh = bake.acpmuxLoginEnvRefreshCommand();
    // The saved copy goes before the restart, so its reappearance is this start's finished check.
    expect(refresh).toContain('health="$CMUX_TUI_HOME/.acpmux/harness-health.json"');
    expect(refresh.indexOf('rm -f "$cache" "$health"')).toBeGreaterThanOrEqual(0);
    expect(refresh.indexOf('rm -f "$cache" "$health"')).toBeLessThan(refresh.indexOf("systemctl --user restart acpmux.service"));
    const wait = bake.acpmuxHarnessChecksDoneCommand();
    expect(wait).toContain('"$CMUX_TUI_HOME/.acpmux/harness-health.json"');
    expect(wait).toContain('[ ! -s "$health" ]');
    expect(wait).not.toMatch(/sleep (?!1;)\d/);
    expect(wait).toContain("acpmux's harness check did not finish");
  });

  test("acpmux-login-env warms the login shell, retries the restart, and names the daemon's log on failure (roll 46173290720)", async () => {
    const cmd = bake.acpmuxLoginEnvRefreshCommand();
    const restart = cmd.indexOf("systemctl --user restart acpmux.service");
    // The first login shell's one-time work runs before acpmux's own 3 s read, as acpmux runs it.
    expect(cmd.indexOf('"$login_shell" -l -i -c true')).toBeGreaterThanOrEqual(0);
    expect(cmd.indexOf('"$login_shell" -l -i -c true')).toBeLessThan(restart);
    // Each try removes the cache, restarts, and waits by wall time; a later try is a fresh read.
    expect(cmd).toContain(`while [ "$try" -lt ${bake.ACPMUX_LOGIN_READ_TRIES} ]`);
    expect(bake.ACPMUX_LOGIN_READ_TRIES).toBeGreaterThan(1);
    expect(cmd).toContain("t0=$(date +%s)");
    expect(cmd).toContain('journalctl _SYSTEMD_USER_UNIT=acpmux.service');
    // The exec outlasts the warm shell and every try's restart and wait.
    expect(bake.acpmuxLoginEnvRefreshStepMs()).toBeGreaterThan((60 + bake.ACPMUX_LOGIN_READ_TRIES * (90 + 30)) * 1000);
    expect(source()).toContain('L.step(vm, "acpmux-login-env", acpmuxLoginEnvRefreshCommand(), acpmuxLoginEnvRefreshStepMs())');
    const result = await runChild("bash", ["-n"], { input: cmd, timeout: 20_000 });
    expect(result.stderr).toBe("");
    expect(result.status).toBe(0);
  });

  test("acpmux-probes-quiet is bounded by wall time and its exec outlasts the bound (roll 46067232978)", () => {
    const cmd = bake.acpmuxProbesQuietCommand();
    expect(cmd).toContain("t0=$(date +%s)");
    expect(cmd).toContain("timeout 10 find /proc");
    expect(cmd).not.toMatch(/i=\$\(\(i \+ 1\)\)/);
    expect(bake.acpmuxProbesQuietStepMs()).toBeGreaterThan(120_000 + 2 * 5 * 11_000 + 30_000);
    expect(source()).toContain('L.step(vm, "acpmux-probes-quiet", acpmuxProbesQuietCommand(), acpmuxProbesQuietStepMs())');
  });

  test("acpmux-probes-quiet reads the model lists first, so a restart's deferred probes of kept lists start before it looks", async () => {
    const cmd = bake.acpmuxProbesQuietCommand();
    const read = cmd.indexOf('timeout 30 "$CMUX_TUI_HOME/.local/bin/acpmux" daemon models');
    expect(read).toBeGreaterThan(cmd.indexOf("acpmux-probes-no-service"));
    expect(read).toBeLessThan(cmd.indexOf("t0=$(date +%s)"));
    expect(cmd).toContain(`sleep ${bake.ACPMUX_KEPT_PROBES_SETTLE_S}`);
    expect(cmd).toContain("|| echo"); // a read that fails does not fail the step: the 60 s bound still starts them
    expect(bake.acpmuxProbesQuietCommand(3, "/tmp/x")).not.toContain("daemon models"); // the tests' form has no daemon
    expect(bake.acpmuxProbesQuietStepMs()).toBeGreaterThan((120 + 300 + 30) * 1000);
    const result = await runChild("bash", ["-n"], { input: cmd, timeout: 20_000 });
    expect(result.stderr).toBe("");
    expect(result.status).toBe(0);
  });

  test("waits for acpmux's model probes (cwd in the unattended folder) to exit before clean", async () => {
    const { spawn } = await import("node:child_process");
    const withUnattendedDir = async (prefix: string, fn: (dir: string, run: (limit: number) => ReturnType<typeof runChild>) => Promise<void>) => {
      const dir = mkdtempSync(path.join(os.tmpdir(), prefix));
      const run = (limit: number) => runChild("bash", ["-c", bake.acpmuxProbesQuietCommand(limit, dir)], { timeout: 30_000 });
      try {
        await fn(dir, run);
      } finally {
        rmSync(dir, { recursive: true, force: true });
      }
    };

    // Each case watches its own unattended directory under /proc/*/cwd, so all five run concurrently without interfering.
    await Promise.all([
      withUnattendedDir("acpmux-unattended-idle-", async (_dir, run) => {
        const idle = await run(3);
        expect(idle.stdout).toContain("acpmux-probes-quiet after 0s");
        expect(idle.status).toBe(0);
      }),
      withUnattendedDir("acpmux-unattended-short-", async (dir, run) => {
        // A probe that exits within the bound: the wait returns once it is gone. The probe runs until the test lets it
        // go, 3 s after the wait started, not on its own clock: a `sleep 2` begun before the wait could exit before a
        // loaded runner's first /proc scan reached it (PR run 49076596643 read "after 0s").
        const release = path.join(os.tmpdir(), `acpmux-probe-release-${process.pid}-${Date.now()}`);
        const short = spawn("bash", ["-c", 'while [ ! -e "$1" ]; do sleep 0.1; done', "probe", release], { cwd: dir, stdio: "ignore" });
        const shortGone = new Promise((r) => short.once("exit", r));
        try {
          while (!existsSync(`/proc/${short.pid}/cwd`)) await new Promise((r) => setTimeout(r, 20));
          const waitedRun = run(10);
          await new Promise((r) => setTimeout(r, 3000));
          writeFileSync(release, "");
          await shortGone;
          const waited = await waitedRun;
          expect(waited.status).toBe(0);
          expect(waited.stdout).toMatch(/acpmux-probes-quiet after [1-9]\d*s/);
        } finally {
          short.kill("SIGKILL");
          rmSync(release, { force: true });
        }
      }),
      withUnattendedDir("acpmux-unattended-stuck-", async (dir, run) => {
        // A probe still running at the bound: named, then stopped, and the step passes.
        const stuck = spawn("sleep", ["300"], { cwd: dir, stdio: "ignore" });
        const gone = new Promise((r) => stuck.once("exit", (_code, signal) => r(signal)));
        try {
          await new Promise((r) => setTimeout(r, 200));
          const late = await run(2);
          expect(late.status).toBe(0);
          expect(late.stdout).toContain("model probes still run after 2s; stopping them");
          expect(late.stdout).toContain(`probe pid ${stuck.pid}: sleep 300`);
          expect(late.stdout).toContain("acpmux-probes-quiet after 2s (stopped the rest)");
          expect(await gone).toBe("SIGTERM");
        } finally {
          stuck.kill("SIGKILL");
        }
      }),
      withUnattendedDir("acpmux-unattended-chain-", async (dir, run) => {
        // Probes that start one after another (the daemon's sequence): each one started after a signal is stopped too
        // (roll 46309095889: the next codex probe started after TERM and outlived the single KILL).
        const chain = spawn(
          "bash",
          ["-c", `for k in 1 2 3; do (cd ${JSON.stringify(dir)} && exec sleep 300); done`],
          { cwd: os.tmpdir(), stdio: "ignore", detached: true },
        );
        try {
          await new Promise((r) => setTimeout(r, 300));
          const seq = await run(1);
          expect(seq.stderr).toBe("");
          expect(seq.status).toBe(0);
          expect(seq.stdout).toContain("(stopped the rest)");
        } finally {
          try { process.kill(-chain.pid!, "SIGKILL"); } catch {}
        }
      }),
      withUnattendedDir("acpmux-unattended-deaf-", async (dir, run) => {
        // A probe that ignores TERM is killed too.
        const deaf = spawn("bash", ["-c", "trap '' TERM; sleep 300 & wait"], { cwd: dir, stdio: "ignore" });
        try {
          await new Promise((r) => setTimeout(r, 300));
          const hard = await run(1);
          expect(hard.status).toBe(0);
          expect(hard.stdout).toContain("(stopped the rest)");
        } finally {
          deaf.kill("SIGKILL");
        }
      }),
    ]);
  }, 60_000);

  async function writers(dir: string) {
    return runChild("bash", ["-c", bake.tmpWritersCommand([dir])], { timeout: 30_000 });
  }

  test("tmp-empty removes the bake's scratch and fails naming what is left", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "tmp-empty-"));
    const scratch = path.join(dir, "cmux-out");
    try {
      mkdirSync(scratch);
      const clean = await runChild("bash", ["-c", bake.tmpEmptyCommand([dir], [scratch])], { timeout: 30_000 });
      expect(clean.stdout).toContain("tmp-no-writer");
      expect(clean.status).toBe(0);
      writeFileSync(path.join(dir, "opencode"), "x");
      const left = await runChild("bash", ["-c", bake.tmpEmptyCommand([dir], [scratch])], { timeout: 30_000 });
      expect(left.status).not.toBe(0);
      expect(left.stdout + left.stderr).toContain(`written after clean: ${path.join(dir, "opencode")}`);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("tmp-empty's verdict and the names it prints come from one read (roll 49071227164 failed naming nothing)", async () => {
    // A find that sees nothing on its first call and a file on every later one: a file written between two reads.
    const dir = mkdtempSync(path.join(os.tmpdir(), "tmp-empty-race-"));
    const bin = path.join(dir, "bin");
    const watched = path.join(dir, "tmp");
    const log = path.join(dir, "find.log");
    try {
      mkdirSync(bin);
      mkdirSync(watched);
      const realFind = (await runChild("bash", ["-c", "command -v find"], { timeout: 10_000 })).stdout.trim();
      writeFileSync(
        path.join(bin, "find"),
        `#!/bin/bash\ncase "$1" in ${watched}) echo x >> ${log}; if [ "$(wc -l < ${log})" -gt 1 ]; then echo ${watched}/late; fi; exit 0;; esac\nexec ${realFind} "$@"\n`,
        { mode: 0o755 },
      );
      const result = await runChild("bash", ["-c", `PATH=${bin}:$PATH; ${bake.tmpEmptyCommand([watched], [])}`], { timeout: 30_000 });
      const out = result.stdout + result.stderr;
      // One read: it saw nothing, so it passes; failing would have to name the file it saw.
      expect(readFileSync(log, "utf8").trim().split("\n").length).toBe(1);
      expect({ status: result.status, out }).toEqual({ status: 0, out: expect.stringContaining("tmp-no-writer") });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("passes when nothing was written after clean", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "tmp-writers-"));
    try {
      mkdirSync(path.join(dir, ".freestyle-exec-1"));
      const result = await writers(dir);
      expect(result.stdout).toContain("tmp-no-writer");
      expect(result.status).toBe(0);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("fails naming each leftover's owner, mtime and the processes that hold it open or name it", async () => {
    const dir = mkdtempSync(path.join(os.tmpdir(), "tmp-writers-"));
    const leftover = path.join(dir, "opencode");
    const { spawn } = await import("node:child_process");
    // One process holds the leftover open; another names it on its command line.
    const holder = spawn("bash", ["-c", 'exec 3>>"$1"; exec sleep 300', "holder", leftover], { stdio: "ignore" });
    const namer = spawn("sh", ["-c", "sleep 300; :", "namer", leftover], { stdio: "ignore" });
    try {
      for (let i = 0; i < 50 && !readdirSync(dir).includes("opencode"); i++) await new Promise((r) => setTimeout(r, 50));
      await new Promise((r) => setTimeout(r, 200));
      const result = await writers(dir);
      const out = result.stdout + result.stderr;
      expect(result.status).not.toBe(0);
      expect(out).toContain(`written after clean: ${leftover}`);
      expect(out).toMatch(/owner=\S+:\S+/);
      expect(out).toContain("mtime=");
      expect(out).toContain(`open by pid ${holder.pid}: sleep 300`);
      expect(out).toContain(`named by pid ${namer.pid}:`);
      expect(out).toContain("processes of");
      expect(out).not.toContain("Usage:");
      expect(out.trimEnd().split("\n").at(-1)).toContain(`written after clean: ${leftover}`);
    } finally {
      holder.kill("SIGKILL");
      namer.kill("SIGKILL");
      rmSync(dir, { recursive: true, force: true });
    }
    // The bound is writers()'s own child bound: the scan reads every process on the host.
  }, 30_000);
});
