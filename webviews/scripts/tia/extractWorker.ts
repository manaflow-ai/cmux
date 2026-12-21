/// <reference types="bun" />
import { readFile } from "node:fs/promises";
import path from "node:path";
import { isMainThread, parentPort, workerData } from "node:worker_threads";
import { extractRawDependencies, type ImportKind, type TestTier } from "./graph";

export interface TiaWorkerEntry {
  index: number;
  relPath: string;
}

export interface TiaWorkerResult {
  index: number;
  bytes: number;
  tier: TestTier;
  explicitTimeoutSec: number | null;
  untracked: boolean;
  rawDeps: Array<{ specifier: string; kind: ImportKind }>;
}

const READ_BATCH = 64;

export async function extractMissBatch(
  webviewsRoot: string,
  entries: readonly TiaWorkerEntry[],
): Promise<Array<TiaWorkerResult | null>> {
  const results: Array<TiaWorkerResult | null> = Array.from({ length: entries.length }, () => null);
  for (let i = 0; i < entries.length; i += READ_BATCH) {
    const slice = entries.slice(i, i + READ_BATCH);
    const texts = await Promise.all(
      slice.map(async (entry) => {
        try {
          return await readFile(path.join(webviewsRoot, entry.relPath), "utf8");
        } catch {
          return null;
        }
      }),
    );
    for (let j = 0; j < slice.length; j += 1) {
      const text = texts[j];
      if (text === null) continue;
      const entry = slice[j]!;
      const extracted = extractRawDependencies(entry.relPath, text);
      results[i + j] = {
        index: entry.index,
        bytes: Buffer.byteLength(text, "utf8"),
        tier: extracted.tier,
        explicitTimeoutSec: extracted.explicitTimeoutSec,
        untracked: extracted.untracked,
        rawDeps: extracted.specifiers,
      };
    }
  }
  return results;
}

if (!isMainThread && parentPort) {
  const { webviewsRoot, entries } = workerData as {
    webviewsRoot: string;
    entries: TiaWorkerEntry[];
  };
  const results = await extractMissBatch(webviewsRoot, entries);
  parentPort.postMessage(results);
}
