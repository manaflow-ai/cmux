import { describe, expect, test } from "bun:test";
import { copyFileSync, mkdtempSync, readFileSync, rmSync } from "node:fs";
import { createServer, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import path from "node:path";
import {
  CLAUDE_RELEASES_BASE,
  compareVersions,
  parseArgs,
  syncAwaitingRebake,
} from "../../images/cmux-vm/pin-claude";
import { parseInputsLock } from "../scripts/cmux-vm-image/lock";
import {
  devboxAgentPins,
  devboxSourceDigest,
  readDevboxAwaitingRebake,
  readDevboxDockerfile,
  readImageManifest,
} from "../scripts/devbox-image-common";
import { runChild } from "./helpers/run-child";

const repoRoot = path.resolve(import.meta.dirname, "../..");
const script = path.join(repoRoot, "images/cmux-vm/pin-claude.ts");

async function serve(files: Record<string, string>): Promise<{ server: Server; port: number }> {
  const server = createServer((req, res) => {
    const key = new URL(req.url ?? "/", "http://127.0.0.1").pathname.replace(/^\//, "");
    const body = files[key];
    if (body === undefined) {
      res.writeHead(404).end("not found");
      return;
    }
    res.writeHead(200, { "content-length": String(Buffer.byteLength(body)) });
    res.end(body);
  });
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  return { server, port: (server.address() as AddressInfo).port };
}

async function runPin(
  files: Record<string, string>,
  extraArgs: string[],
  opts: { withDockerfile?: boolean } = {},
) {
  const dir = mkdtempSync(path.join(tmpdir(), "pin-claude-"));
  const { server, port } = await serve(files);
  try {
    const lock = path.join(dir, "inputs.lock.json");
    copyFileSync(path.join(repoRoot, "images/cmux-vm/inputs.lock.json"), lock);
    const args = [script, "--lock", lock, ...extraArgs];
    const dockerfile = path.join(dir, "Dockerfile");
    const awaiting = path.join(dir, "awaiting-rebake.json");
    if (opts.withDockerfile !== false) {
      copyFileSync(path.join(repoRoot, "web/services/vms/images/devbox/Dockerfile"), dockerfile);
      copyFileSync(path.join(repoRoot, "web/services/vms/images/awaiting-rebake.json"), awaiting);
      args.push("--dockerfile", dockerfile, "--awaiting", awaiting);
    } else {
      args.push("--no-dockerfile");
    }
    const result = await runChild("bun", args, {
      env: { ...process.env, CLAUDE_RELEASES_URL: `http://127.0.0.1:${port}` },
      timeout: 25_000,
    });
    return {
      ...result,
      lockText: readFileSync(lock, "utf8"),
      dockerfileText: opts.withDockerfile !== false ? readFileSync(dockerfile, "utf8") : "",
      awaitingRows: opts.withDockerfile !== false ? readDevboxAwaitingRebake(awaiting) : [],
    };
  } finally {
    server.closeAllConnections();
    server.close();
    rmSync(dir, { recursive: true, force: true });
  }
}

describe("pin-claude.ts", () => {
  test("compareVersions compares numeric x.y.z tuples and refuses non-exact versions", () => {
    expect(compareVersions("2.1.299", "2.1.335")).toBeLessThan(0);
    expect(compareVersions("2.1.335", "2.1.335")).toBe(0);
    expect(compareVersions("2.1.1000", "2.1.999")).toBeGreaterThan(0);
    expect(compareVersions("2.2.0", "2.1.999")).toBeGreaterThan(0);
    for (const bad of ["2.1.335-rc.1", "2.1.335.1", "latest", "2.1"]) {
      expect(() => compareVersions(bad, "2.1.335")).toThrow(/non-exact/);
      expect(() => compareVersions("2.1.335", bad)).toThrow(/non-exact/);
    }
  });

  test("parseArgs rejects unknown flags, --flag=value, missing values, and conflicting options", () => {
    expect(() => parseArgs(["--latest", "--lock=/tmp/other.json"])).toThrow(/unknown argument/);
    expect(() => parseArgs(["--latest", "--wrtie"])).toThrow(/unknown argument/);
    expect(() => parseArgs(["--latest", "--dockerfile", "--write"])).toThrow(/requires a value/);
    expect(() => parseArgs(["--latest", "--version"])).toThrow(/requires a value/);
    expect(() => parseArgs(["--latest", "--version", "2.1.335"])).toThrow(/usage:/);
    expect(() => parseArgs(["--version", "2.1.335", "--channel", "stable"])).toThrow(/--channel cannot be combined/);
    expect(() => parseArgs(["--latest", "--dockerfile", "/tmp/D", "--no-dockerfile"])).toThrow(/--no-dockerfile cannot be combined/);
    expect(() => parseArgs(["--latest", "--channel", "nightly"])).toThrow(/latest or stable/);
  });

  test("syncAwaitingRebake settles entries to empty when Dockerfile matches manifest", () => {
    const dockerfile = readDevboxDockerfile();
    const digest = devboxSourceDigest("desktop", dockerfile, 3);
    const fakeManifest = {
      schemaVersion: 1 as const,
      images: [
        {
          provider: "freestyle" as const,
          kind: "desktop" as const,
          defaultForKind: true,
          version: "v-test",
          imageId: "sh-0000000000000000000000000000test",
          envVar: "FREESTYLE_SANDBOX_SNAPSHOT",
          defaultForLocalDev: false,
          cmuxdRemoteCommit: "none",
          repoCommit: "abc",
          builtAt: "2026-12-01T00:00:00Z",
          builderScriptVersion: "deadbeef",
          agentToolResolvedVersions: {},
          validationStatus: "passed" as const,
          devboxSource: { layers: "desktop" as const, digest, schema: 3 as const },
        },
      ],
    };
    const existing = [{ layers: "desktop" as const, schema: 3, baked: digest.slice(0, 12), current: "a".repeat(64) }];
    expect(syncAwaitingRebake(existing, fakeManifest, dockerfile)).toEqual([]);
  });

  test("--latest --write updates lock, Dockerfile, and awaiting-rebake atomically", async () => {
    const version = "2.9.999";
    const checksum = "b".repeat(64);
    const size = 420_000_000;
    const files = {
      latest: `${version}\n`,
      [`${version}/manifest.json`]: JSON.stringify({
        version,
        platforms: { "linux-x64": { binary: "claude", checksum, size } },
      }),
    };
    const got = await runPin(files, ["--latest", "--write"]);
    expect(got.status).toBe(0);
    const summary = JSON.parse(got.stdout);
    expect(summary.unchanged).toBe(false);
    expect(summary.wrote).toBe(true);
    expect(summary.to).toEqual({
      version,
      url: `${CLAUDE_RELEASES_BASE}/${version}/linux-x64/claude`,
      sha256: checksum,
      size,
    });
    expect(summary.dockerfileUpdated).toBe(true);
    expect(summary.awaitingRebakeUpdated).toBe(true);

    const claude = parseInputsLock(got.lockText).programs.find((p) => p.name === "claude")!;
    expect(claude.version).toBe(version);
    expect(claude.expect).toBe(version);
    expect(claude.sha256).toBe(checksum);
    expect(claude.size).toBe(size);
    expect(claude.url).toBe(`${CLAUDE_RELEASES_BASE}/${version}/linux-x64/claude`);

    const dockerfileClaude = devboxAgentPins(got.dockerfileText).find((p) => p.pkg === "@anthropic-ai/claude-code")!;
    expect(dockerfileClaude.version).toBe(version);

    expect(got.awaitingRows.length).toBeGreaterThan(0);
    const manifest = readImageManifest();
    for (const row of got.awaitingRows) {
      expect(row.current).toBe(devboxSourceDigest(row.layers, got.dockerfileText, row.schema));
      expect(
        manifest.images.some(
          (entry) =>
            entry.provider === "freestyle" &&
            entry.defaultForKind &&
            entry.devboxSource?.layers === row.layers &&
            (entry.devboxSource?.schema ?? 1) === row.schema &&
            entry.devboxSource?.digest.startsWith(row.baked),
        ),
      ).toBe(true);
    }
  }, 30_000);

  test("--channel stable --no-dockerfile --write updates only the lock", async () => {
    const version = "2.9.990";
    const checksum = "a".repeat(64);
    const size = 405_000_000;
    const files = {
      stable: `${version}\n`,
      [`${version}/manifest.json`]: JSON.stringify({
        version,
        platforms: { "linux-x64": { binary: "claude", checksum, size } },
      }),
    };
    const got = await runPin(files, ["--latest", "--channel", "stable", "--write"], { withDockerfile: false });
    expect(got.status).toBe(0);
    const summary = JSON.parse(got.stdout);
    expect(summary.wrote).toBe(true);
    expect(summary.dockerfileUpdated).toBe(false);
    expect(summary.awaitingRebakeUpdated).toBe(false);
    expect(parseInputsLock(got.lockText).programs.find((p) => p.name === "claude")?.version).toBe(version);
  }, 30_000);

  test("dry run without --write plans the update without editing files", async () => {
    const version = "2.9.998";
    const checksum = "c".repeat(64);
    const size = 410_000_000;
    const files = {
      [`${version}/manifest.json`]: JSON.stringify({
        version,
        platforms: { "linux-x64": { binary: "claude", checksum, size } },
      }),
    };
    const beforeLock = readFileSync(path.join(repoRoot, "images/cmux-vm/inputs.lock.json"), "utf8");
    const got = await runPin(files, ["--version", version]);
    expect(got.status).toBe(0);
    const summary = JSON.parse(got.stdout);
    expect(summary.unchanged).toBe(false);
    expect(summary.wrote).toBe(false);
    expect(got.lockText).toBe(beforeLock);
  }, 30_000);

  test("reports unchanged when already on the target version and sha256", async () => {
    const current = parseInputsLock(readFileSync(path.join(repoRoot, "images/cmux-vm/inputs.lock.json"), "utf8"))
      .programs.find((p) => p.name === "claude")!;
    const files = {
      latest: `${current.version}\n`,
      [`${current.version}/manifest.json`]: JSON.stringify({
        version: current.version,
        platforms: { "linux-x64": { binary: "claude", checksum: current.sha256, size: current.size } },
      }),
    };
    const got = await runPin(files, ["--latest", "--write"]);
    expect(got.status).toBe(0);
    const summary = JSON.parse(got.stdout);
    expect(summary.unchanged).toBe(true);
    expect(summary.wrote).toBe(false);
  }, 30_000);

  test("refuses downgrades unless --allow-downgrade is passed", async () => {
    const version = "2.0.1";
    const files = {
      [`${version}/manifest.json`]: JSON.stringify({
        version,
        platforms: { "linux-x64": { binary: "claude", checksum: "d".repeat(64), size: 123456 } },
      }),
    };
    const refused = await runPin(files, ["--version", version, "--write"]);
    expect(refused.status).not.toBe(0);
    expect(refused.stderr).toContain("refusing to downgrade");

    const allowed = await runPin(files, ["--version", version, "--allow-downgrade", "--write"]);
    expect(allowed.status).toBe(0);
    expect(parseInputsLock(allowed.lockText).programs.find((p) => p.name === "claude")?.version).toBe(version);
  }, 30_000);

  test("refuses a malformed manifest, null JSON, or version mismatch without writing", async () => {
    const version = "2.9.997";
    const beforeLock = readFileSync(path.join(repoRoot, "images/cmux-vm/inputs.lock.json"), "utf8");

    const badChecksum = await runPin(
      {
        [`${version}/manifest.json`]: JSON.stringify({
          version,
          platforms: { "linux-x64": { binary: "claude", checksum: "not-hex", size: 123456 } },
        }),
      },
      ["--version", version, "--write"],
    );
    expect(badChecksum.status).not.toBe(0);
    expect(badChecksum.stderr).toContain("invalid linux-x64 checksum");
    expect(badChecksum.lockText).toBe(beforeLock);

    const nullBody = await runPin(
      { [`${version}/manifest.json`]: "null" },
      ["--version", version, "--write"],
    );
    expect(nullBody.status).not.toBe(0);
    expect(nullBody.stderr).toContain("expected JSON object");
    expect(nullBody.lockText).toBe(beforeLock);

    const mismatch = await runPin(
      {
        [`${version}/manifest.json`]: JSON.stringify({
          version: "2.9.996",
          platforms: { "linux-x64": { binary: "claude", checksum: "e".repeat(64), size: 123456 } },
        }),
      },
      ["--version", version, "--write"],
    );
    expect(mismatch.status).not.toBe(0);
    expect(mismatch.stderr).toContain("manifest.version");
    expect(mismatch.lockText).toBe(beforeLock);
  }, 30_000);
});
