import crypto from "node:crypto";
import { mkdirSync, readFileSync, realpathSync, renameSync, statSync, writeFileSync } from "node:fs";
import os from "node:os";
import path from "node:path";

export type PreloadSentinelConfig = {
  sentinelFile: string;
  runKey: string;
};

type TrackedOutputStat = { rel: string; mtimeMs: number; size: number };

function canonicalPath(p: string): string {
  try {
    return realpathSync(p);
  } catch {
    return path.resolve(p);
  }
}

/**
 * Returns a per-run sentinel config only when the current process belongs to an isolated
 * `run-webviews-tests.sh` invocation with a guaranteed per-run identity. Uses a non-`.json`
 * `.stamp` suffix so CI's `actions/cache` prune (`! -name '*.json' -delete`) never preserves
 * it across runs, and binds the stamp to a unique `runKey` so even a restored stamp cannot
 * match another run. Returns null for standalone `bun test` runs or persistent cache dirs.
 */
export function perRunSentinelConfig(
  env: Record<string, string | undefined> = process.env,
  tmpRoot: string = os.tmpdir(),
): PreloadSentinelConfig | null {
  const timeout = env.CMUX_WEB_TEST_TIMEOUT_MS;
  const cacheDir = env.CMUX_VITE_TRANSFORM_CACHE;
  if (!timeout || !cacheDir || path.basename(cacheDir) !== "vite-transforms") return null;

  const sentinelFile = path.join(cacheDir, ".cmux-preload-generated.stamp");

  if (env.GITHUB_RUN_ID) {
    return {
      sentinelFile,
      runKey: JSON.stringify({
        kind: "gha",
        runId: env.GITHUB_RUN_ID,
        attempt: env.GITHUB_RUN_ATTEMPT ?? "",
        sha: env.GITHUB_SHA ?? "",
        job: env.GITHUB_JOB ?? "",
        shard: env.CMUX_WEB_TEST_SHARD ?? "",
        results: env.CMUX_WEB_TEST_RESULTS ?? "",
        shared: env.CMUX_WEB_TEST_SHARED_SERVERS ?? "",
      }),
    };
  }

  if (env.CMUX_WEB_TEST_SHARED_SERVERS) {
    return {
      sentinelFile,
      runKey: JSON.stringify({
        kind: "shared-servers",
        url: env.CMUX_WEB_TEST_SHARED_SERVERS,
        cacheDir: canonicalPath(cacheDir),
      }),
    };
  }

  // Local / non-GHA `run-webviews-tests.sh` creates `results="$(mktemp -d)"` under tmpdir and sets
  // `CMUX_VITE_TRANSFORM_CACHE="$results/vite-transforms"`. Only trust a direct child directory of
  // tmpdir (never `<tmpdir>/vite-transforms` itself or a persistent directory outside tmpdir).
  const parentDir = path.dirname(path.resolve(cacheDir));
  const canonicalTmp = canonicalPath(tmpRoot);
  const canonicalParent = canonicalPath(parentDir);
  if (path.dirname(canonicalParent) !== canonicalTmp) return null;
  try {
    const st = statSync(canonicalParent);
    if (!st.isDirectory()) return null;
    return {
      sentinelFile,
      runKey: JSON.stringify({
        kind: "tmp-run",
        parent: canonicalParent,
        ino: st.ino,
        birthtimeMs: st.birthtimeMs,
      }),
    };
  } catch {
    return null;
  }
}

export function statTrackedOutputs(rootDir: string, relPaths: readonly string[]): TrackedOutputStat[] | null {
  const out: TrackedOutputStat[] = [];
  for (const rel of relPaths) {
    try {
      const st = statSync(path.join(rootDir, rel));
      if (!st.isFile()) return null;
      out.push({ rel, mtimeMs: st.mtimeMs, size: st.size });
    } catch {
      return null;
    }
  }
  return out;
}

export function sentinelIsCurrent(
  config: PreloadSentinelConfig,
  rootDir: string,
  relPaths: readonly string[],
): boolean {
  try {
    const parsed = JSON.parse(readFileSync(config.sentinelFile, "utf8")) as {
      root?: string;
      runKey?: string;
      outputs?: TrackedOutputStat[];
    };
    if (
      parsed.root !== rootDir ||
      parsed.runKey !== config.runKey ||
      !Array.isArray(parsed.outputs) ||
      parsed.outputs.length !== relPaths.length
    ) {
      return false;
    }
    const expectedByRel = new Map(parsed.outputs.map((entry) => [entry.rel, entry]));
    for (const rel of relPaths) {
      const expected = expectedByRel.get(rel);
      if (!expected) return false;
      const st = statSync(path.join(rootDir, rel));
      if (!st.isFile() || st.mtimeMs !== expected.mtimeMs || st.size !== expected.size) return false;
    }
    return true;
  } catch {
    return false;
  }
}

export function writePerRunSentinel(config: PreloadSentinelConfig, rootDir: string, relPaths: readonly string[]): void {
  const outputs = statTrackedOutputs(rootDir, relPaths);
  if (!outputs) return;
  try {
    mkdirSync(path.dirname(config.sentinelFile), { recursive: true });
    const temp = `${config.sentinelFile}.${process.pid}.${crypto.randomUUID()}`;
    writeFileSync(temp, JSON.stringify({ root: rootDir, runKey: config.runKey, outputs }));
    renameSync(temp, config.sentinelFile);
  } catch {
    // Sentinel writes are best-effort; a failure simply re-runs the checks next time.
  }
}
