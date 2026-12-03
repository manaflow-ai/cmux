#!/usr/bin/env bun
// Point the cmux VM image lock (and the devbox Dockerfile pin kept in lockstep with it) at one
// published Claude Code release from Anthropic's official release manifest:
//   bun images/cmux-vm/pin-claude.ts --latest [--channel latest|stable] [--write]
//   bun images/cmux-vm/pin-claude.ts --version <x.y.z> [--allow-downgrade] [--write]
//
// Reads only https://downloads.claude.ai/claude-code-releases/<channel> and
// https://downloads.claude.ai/claude-code-releases/<version>/manifest.json (its official linux-x64
// sha256 and byte size). It creates no VM and downloads no 400 MB binary: pinned-files-mirror.yml
// mirrors the new sha256 to the edge bucket and cloud-vm-image-roll.yml bakes, smokes and promotes
// the new snapshot once the pin lands on feat-cmux-next.
//
// Without --write it prints the planned change as JSON. With --write it rewrites the claude entry
// in images/cmux-vm/inputs.lock.json (keeping every other byte identical), keeps
// web/services/vms/images/devbox/Dockerfile's ARG CMUX_IMAGE_CLAUDE_CODE_VERSION in lockstep
// (vm-image-cmux-vm-lock.test.ts), refreshes web/services/vms/images/awaiting-rebake.json when the
// devbox source digest moved (vm-image-manifest.test.ts), and validates the lock with parseInputsLock.
import { existsSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { DEFAULT_LOCK_PATH, parseInputsLock } from "../../web/scripts/cmux-vm-image/lock";
import {
  devboxAwaitingRebakePath,
  devboxDockerfilePath,
  devboxSourceDigest,
  imageManifestPath,
  readDevboxAwaitingRebake,
  readImageManifest,
  rewriteDevboxAgentPins,
  type DevboxAwaitingRebake,
  type DevboxImageKind,
  type DevboxImageManifest,
} from "../../web/scripts/devbox-image-common";

export const CLAUDE_RELEASES_BASE = "https://downloads.claude.ai/claude-code-releases";
export const EXACT_VERSION = /^\d+\.\d+\.\d+$/;
const SHA256 = /^[0-9a-f]{64}$/;
const CHANNELS = new Set(["latest", "stable"]);

export type ClaudePin = {
  readonly version: string;
  readonly url: string;
  readonly sha256: string;
  readonly size: number;
};

export type CliOptions = {
  readonly useLatest: boolean;
  readonly version?: string;
  readonly channel: string;
  readonly lockPath: string;
  readonly skipDockerfile: boolean;
  readonly dockerfilePath: string;
  readonly awaitingPath: string;
  readonly manifestPath: string;
  readonly explicitDockerfile: boolean;
  readonly explicitAwaiting: boolean;
  readonly explicitManifest: boolean;
  readonly allowDowngrade: boolean;
  readonly write: boolean;
};

type ReleaseManifest = {
  readonly version?: unknown;
  readonly platforms?: Readonly<
    Record<
      string,
      {
        readonly binary?: unknown;
        readonly checksum?: unknown;
        readonly size?: unknown;
      }
    >
  >;
};

const USAGE =
  "usage: pin-claude.ts --latest [--channel latest|stable] | --version <x.y.z> [--lock <path>] [--dockerfile <path> | --no-dockerfile] [--awaiting <path>] [--manifest <path>] [--allow-downgrade] [--write]";

export function compareVersions(a: string, b: string): number {
  if (!EXACT_VERSION.test(a) || !EXACT_VERSION.test(b)) {
    throw new Error(`cannot compare non-exact x.y.z versions (${JSON.stringify(a)}, ${JSON.stringify(b)})`);
  }
  const pa = a.split(".").map(Number);
  const pb = b.split(".").map(Number);
  for (let i = 0; i < 3; i++) {
    const diff = pa[i]! - pb[i]!;
    if (diff !== 0) return diff;
  }
  return 0;
}

export function parseArgs(argv: readonly string[]): CliOptions {
  let useLatest = false;
  let version: string | undefined;
  let channel: string | undefined;
  let lockPath = DEFAULT_LOCK_PATH;
  let skipDockerfile = false;
  let dockerfilePath = devboxDockerfilePath;
  let awaitingPath = devboxAwaitingRebakePath;
  let manifestPath = imageManifestPath;
  let explicitDockerfile = false;
  let explicitAwaiting = false;
  let explicitManifest = false;
  let allowDowngrade = false;
  let write = false;

  const takeValue = (flagName: string, index: number): string => {
    const next = argv[index + 1];
    if (next === undefined || next === "" || next.startsWith("--")) {
      throw new Error(`${flagName} requires a value\n${USAGE}`);
    }
    return next;
  };

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i]!;
    switch (arg) {
      case "--latest":
        useLatest = true;
        break;
      case "--version":
        version = takeValue(arg, i);
        i++;
        break;
      case "--channel":
        channel = takeValue(arg, i);
        i++;
        break;
      case "--lock":
        lockPath = takeValue(arg, i);
        i++;
        break;
      case "--no-dockerfile":
        skipDockerfile = true;
        break;
      case "--dockerfile":
        dockerfilePath = takeValue(arg, i);
        explicitDockerfile = true;
        i++;
        break;
      case "--awaiting":
        awaitingPath = takeValue(arg, i);
        explicitAwaiting = true;
        i++;
        break;
      case "--manifest":
        manifestPath = takeValue(arg, i);
        explicitManifest = true;
        i++;
        break;
      case "--allow-downgrade":
        allowDowngrade = true;
        break;
      case "--write":
        write = true;
        break;
      default:
        throw new Error(`unknown argument ${JSON.stringify(arg)}\n${USAGE}`);
    }
  }

  if ((useLatest && version !== undefined) || (!useLatest && version === undefined)) {
    throw new Error(USAGE);
  }
  if (version !== undefined && channel !== undefined) {
    throw new Error(`--channel cannot be combined with --version\n${USAGE}`);
  }
  if (skipDockerfile && explicitDockerfile) {
    throw new Error(`--no-dockerfile cannot be combined with --dockerfile\n${USAGE}`);
  }
  const resolvedChannel = channel ?? "latest";
  if (!CHANNELS.has(resolvedChannel)) {
    throw new Error(`--channel must be latest or stable (got ${JSON.stringify(resolvedChannel)})`);
  }
  return {
    useLatest,
    version,
    channel: resolvedChannel,
    lockPath,
    skipDockerfile,
    dockerfilePath,
    awaitingPath,
    manifestPath,
    explicitDockerfile,
    explicitAwaiting,
    explicitManifest,
    allowDowngrade,
    write,
  };
}

export function rewriteClaudeLockEntry(
  lockText: string,
  pin: ClaudePin,
): { text: string; from: { version: string; sha256: string; size: number }; changed: boolean } {
  if (!EXACT_VERSION.test(pin.version)) {
    throw new Error(`Claude Code version ${JSON.stringify(pin.version)} is not an exact x.y.z release`);
  }
  if (!SHA256.test(pin.sha256)) {
    throw new Error(`invalid claude sha256 ${JSON.stringify(pin.sha256)}`);
  }
  if (!Number.isSafeInteger(pin.size) || pin.size <= 0) {
    throw new Error(`invalid claude size ${String(pin.size)}`);
  }

  const parsedBefore = parseInputsLock(lockText);
  const old = parsedBefore.programs.find((p) => p.name === "claude");
  if (!old) throw new Error("inputs.lock.json: no program claude");

  const programsStart = lockText.indexOf('"programs": [');
  if (programsStart < 0) throw new Error("inputs.lock.json: no programs array");
  const anchor = '\n      "name": "claude",';
  const start = lockText.indexOf(anchor, programsStart);
  const end = start < 0 ? -1 : lockText.indexOf("\n    }", start);
  if (start < 0 || end < 0) throw new Error("inputs.lock.json: no program block for claude");

  const from = { version: old.version, sha256: old.sha256, size: old.size };
  if (old.version === pin.version && old.url === pin.url && old.sha256 === pin.sha256 && old.size === pin.size && old.expect === pin.version) {
    return { text: lockText, from, changed: false };
  }

  const block = lockText.slice(start, end);
  const nextBlock = block
    .replace(/"version": "[^"]*"/, () => `"version": "${pin.version}"`)
    .replace(/"url": "[^"]*"/, () => `"url": "${pin.url}"`)
    .replace(/"sha256": "[^"]*"/, () => `"sha256": "${pin.sha256}"`)
    .replace(/"size": \d+/, () => `"size": ${pin.size}`)
    .replace(/"expect": "[^"]*"/, () => `"expect": "${pin.version}"`);
  const nextText = lockText.slice(0, start) + nextBlock + lockText.slice(end);
  const parsedAfter = parseInputsLock(nextText);
  const updated = parsedAfter.programs.find((p) => p.name === "claude");
  if (
    !updated ||
    updated.version !== pin.version ||
    updated.url !== pin.url ||
    updated.sha256 !== pin.sha256 ||
    updated.size !== pin.size ||
    updated.expect !== pin.version
  ) {
    throw new Error("inputs.lock.json: claude entry did not update to the requested pin");
  }
  return { text: nextText, from, changed: true };
}

/**
 * Recompute awaiting-rebake.json entries for a rewritten devbox Dockerfile against the checked-in
 * manifest so every drifting defaultForKind devboxSource stays excused without leaving stale rows.
 */
export function syncAwaitingRebake(
  existing: readonly DevboxAwaitingRebake[],
  manifest: DevboxImageManifest,
  nextDockerfile: string,
): DevboxAwaitingRebake[] {
  const digests = new Map<string, string>();
  const drifted = new Map<string, DevboxAwaitingRebake>();
  for (const entry of manifest.images) {
    if (entry.provider !== "freestyle" || !entry.defaultForKind || !entry.devboxSource) continue;
    const layers: DevboxImageKind = entry.devboxSource.layers;
    const schema = entry.devboxSource.schema ?? 1;
    const digestKey = `${layers}/${schema}`;
    const current = digests.get(digestKey) ?? devboxSourceDigest(layers, nextDockerfile, schema);
    digests.set(digestKey, current);
    if (entry.devboxSource.digest === current) continue;
    const baked = entry.devboxSource.digest.slice(0, 12);
    const rowKey = `${layers}/${schema}/${baked}`;
    if (!drifted.has(rowKey)) {
      drifted.set(rowKey, { layers, schema, baked, current });
    }
  }
  const ordered: DevboxAwaitingRebake[] = [];
  const emitted = new Set<string>();
  for (const row of existing) {
    const key = `${row.layers}/${row.schema}/${row.baked}`;
    const updated = drifted.get(key);
    if (updated) {
      ordered.push(updated);
      emitted.add(key);
    }
  }
  for (const [key, row] of drifted) {
    if (!emitted.has(key)) ordered.push(row);
  }
  return ordered;
}

export async function fetchClaudePin(
  target: { version?: string; channel: string },
  releasesBase = process.env.CLAUDE_RELEASES_URL?.replace(/\/+$/, "") || CLAUDE_RELEASES_BASE,
): Promise<ClaudePin> {
  let version = target.version;
  if (!version) {
    if (!CHANNELS.has(target.channel)) {
      throw new Error(`--channel must be latest or stable (got ${JSON.stringify(target.channel)})`);
    }
    const channelUrl = `${releasesBase}/${target.channel}`;
    const res = await fetch(channelUrl, { signal: AbortSignal.timeout(30_000) });
    if (!res.ok) throw new Error(`${channelUrl}: HTTP ${res.status}`);
    version = (await res.text()).trim();
  }
  if (!EXACT_VERSION.test(version)) {
    throw new Error(`Claude Code version ${JSON.stringify(version)} is not an exact x.y.z release`);
  }

  const manifestUrl = `${releasesBase}/${version}/manifest.json`;
  const manifestRes = await fetch(manifestUrl, { signal: AbortSignal.timeout(30_000) });
  if (!manifestRes.ok) throw new Error(`${manifestUrl}: HTTP ${manifestRes.status}`);
  const parsed: unknown = await manifestRes.json();
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    throw new Error(`${manifestUrl}: expected JSON object`);
  }
  const manifest = parsed as ReleaseManifest;
  if (manifest.version !== version) {
    throw new Error(`${manifestUrl}: manifest.version ${JSON.stringify(manifest.version)} != ${version}`);
  }
  const linux = manifest.platforms?.["linux-x64"];
  if (!linux || typeof linux !== "object") throw new Error(`${manifestUrl}: missing platforms["linux-x64"]`);
  if (linux.binary !== undefined && linux.binary !== "claude") {
    throw new Error(`${manifestUrl}: unexpected linux-x64 binary ${JSON.stringify(linux.binary)}`);
  }
  const sha256 = typeof linux.checksum === "string" ? linux.checksum.trim().toLowerCase() : "";
  if (!SHA256.test(sha256)) {
    throw new Error(`${manifestUrl}: invalid linux-x64 checksum ${JSON.stringify(linux.checksum)}`);
  }
  const size = typeof linux.size === "number" ? linux.size : Number.NaN;
  if (!Number.isSafeInteger(size) || size <= 0) {
    throw new Error(`${manifestUrl}: invalid linux-x64 size ${JSON.stringify(linux.size)}`);
  }
  return {
    version,
    url: `${CLAUDE_RELEASES_BASE}/${version}/linux-x64/claude`,
    sha256,
    size,
  };
}

/** Write every pending file via same-directory temp + rename, restoring prior contents if any step throws. */
function writeFilesAtomically(updates: readonly { path: string; before: string; after: string }[]): void {
  const temps: string[] = [];
  const committed: Array<{ path: string; before: string }> = [];
  try {
    for (const u of updates) {
      const tmp = `${u.path}.pin-claude.${process.pid}.${temps.length}.tmp`;
      temps.push(tmp);
      writeFileSync(tmp, u.after);
    }
    for (let i = 0; i < updates.length; i++) {
      const u = updates[i]!;
      renameSync(temps[i]!, u.path);
      committed.push({ path: u.path, before: u.before });
    }
  } catch (error) {
    for (const c of committed.reverse()) {
      try {
        writeFileSync(c.path, c.before);
      } catch {
        // Best-effort rollback; preserve the original error.
      }
    }
    for (const tmp of temps) {
      try {
        rmSync(tmp, { force: true });
      } catch {
        // Ignore cleanup errors.
      }
    }
    throw error;
  }
}

async function main(): Promise<void> {
  const opts = parseArgs(process.argv.slice(2));
  const pin = await fetchClaudePin({ version: opts.version, channel: opts.channel });

  const lockBefore = readFileSync(opts.lockPath, "utf8");
  const current = parseInputsLock(lockBefore).programs.find((p) => p.name === "claude");
  if (!current) throw new Error(`${opts.lockPath}: no program claude`);
  if (!opts.allowDowngrade && compareVersions(pin.version, current.version) < 0) {
    throw new Error(`refusing to downgrade claude from ${current.version} to ${pin.version} (pass --allow-downgrade to override)`);
  }

  const lockResult = rewriteClaudeLockEntry(lockBefore, pin);
  const pendingWrites: Array<{ path: string; before: string; after: string }> = [];
  if (lockResult.changed) {
    pendingWrites.push({ path: opts.lockPath, before: lockBefore, after: lockResult.text });
  }

  let dockerfileUpdated = false;
  let dockerfileBefore = "";
  let nextDockerfile = "";
  if (!opts.skipDockerfile) {
    if (!existsSync(opts.dockerfilePath)) {
      throw new Error(`devbox Dockerfile not found at ${opts.dockerfilePath} (pass --no-dockerfile to skip it)`);
    }
    dockerfileBefore = readFileSync(opts.dockerfilePath, "utf8");
    nextDockerfile = rewriteDevboxAgentPins(dockerfileBefore, { "@anthropic-ai/claude-code": pin.version });
    dockerfileUpdated = nextDockerfile !== dockerfileBefore;
    if (dockerfileUpdated) {
      pendingWrites.push({ path: opts.dockerfilePath, before: dockerfileBefore, after: nextDockerfile });
    }
  }

  let awaitingRebakeUpdated = false;
  if (!opts.skipDockerfile) {
    if (opts.explicitAwaiting && !existsSync(opts.awaitingPath)) {
      throw new Error(`awaiting-rebake file not found at ${opts.awaitingPath}`);
    }
    if (opts.explicitManifest && !existsSync(opts.manifestPath)) {
      throw new Error(`image manifest not found at ${opts.manifestPath}`);
    }
    const shouldCheckAwaiting = (dockerfileUpdated || lockResult.changed) && existsSync(opts.awaitingPath) && existsSync(opts.manifestPath);
    if (shouldCheckAwaiting) {
      const awaitingBefore = readFileSync(opts.awaitingPath, "utf8");
      const nextRows = syncAwaitingRebake(readDevboxAwaitingRebake(opts.awaitingPath), readImageManifest(opts.manifestPath), nextDockerfile);
      const nextAwaitingText = `${JSON.stringify(nextRows, null, 2)}\n`;
      awaitingRebakeUpdated = nextAwaitingText !== awaitingBefore;
      if (awaitingRebakeUpdated) {
        pendingWrites.push({ path: opts.awaitingPath, before: awaitingBefore, after: nextAwaitingText });
      }
    }
  }

  const unchanged = pendingWrites.length === 0;
  if (opts.write && !unchanged) {
    writeFilesAtomically(pendingWrites);
  }

  console.log(
    JSON.stringify(
      {
        unchanged,
        wrote: opts.write && !unchanged,
        from: lockResult.from,
        to: pin,
        dockerfileUpdated,
        awaitingRebakeUpdated,
      },
      null,
      2,
    ),
  );
}

if (process.argv[1] !== undefined && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  await main();
}
