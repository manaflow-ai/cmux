/// <reference types="bun" />
import { existsSync, readFileSync } from "node:fs";
import type { ImpactedTest, TestTier } from "./graph";

export type SrptOrderMode = "distance-srpt" | "srpt" | "alpha";

const TIER_RANK: Record<TestTier, number> = {
  unit: 0,
  jsdom: 1,
  browser: 2,
  "dev-server": 3,
  alone: 4,
};

const TIER_BASE_MS: Record<TestTier, number> = {
  unit: 120,
  jsdom: 1_500,
  browser: 15_000,
  "dev-server": 45_000,
  alone: 120_000,
};

export function loadDurationManifest(manifestPath: string): Map<string, number> {
  const durations = new Map<string, number>();
  if (!existsSync(manifestPath)) return durations;
  try {
    const raw = JSON.parse(readFileSync(manifestPath, "utf8")) as Record<string, unknown>;
    for (const [file, seconds] of Object.entries(raw)) {
      if (typeof seconds === "number" && Number.isFinite(seconds) && seconds >= 0 && seconds < 86_400) {
        durations.set(file, Math.max(10, Math.round(seconds * 1000)));
      }
    }
  } catch {
    // Ignore unreadable manifest; fall back to tier + size heuristic.
  }
  return durations;
}

export function estimateTestMs(test: ImpactedTest, durations?: Map<string, number>): number {
  const recorded = durations?.get(test.testPath);
  if (recorded !== undefined) return recorded;
  const sizePenalty = Math.min(4_000, Math.round(test.bytes / 16));
  return TIER_BASE_MS[test.tier] + sizePenalty;
}

/**
 * Shortest Remaining Processing Time (SRPT / Smith's Rule) ordering for fail-fast execution.
 *
 * - `distance-srpt` (default): keeps fast tiers strictly ahead of slow browser/dev-server tiers,
 *   runs directly edited tests (distance 0) first within their tier, then orders shortest-first
 *   (SRPT) with closer import hops and lexicographic path as deterministic tie-breakers.
 * - `srpt`: pure shortest estimated duration first across all tiers.
 * - `alpha`: deterministic lexicographic order.
 */
export function orderTestsSrpt(
  tests: ImpactedTest[],
  options: { mode?: SrptOrderMode; durations?: Map<string, number> } = {},
): ImpactedTest[] {
  const mode: SrptOrderMode = options.mode ?? "distance-srpt";
  const withEstimates = tests.map((t) => ({
    ...t,
    estimatedMs: estimateTestMs(t, options.durations),
  }));

  if (mode === "alpha") {
    return withEstimates.sort((a, b) => a.testPath.localeCompare(b.testPath));
  }

  if (mode === "srpt") {
    return withEstimates.sort(
      (a, b) =>
        a.estimatedMs - b.estimatedMs ||
        TIER_RANK[a.tier] - TIER_RANK[b.tier] ||
        a.distance - b.distance ||
        a.testPath.localeCompare(b.testPath),
    );
  }

  // distance-srpt: fast tiers first, directly edited tests (distance 0) first within tier, then shortest-first.
  return withEstimates.sort((a, b) => {
    const tierDiff = TIER_RANK[a.tier] - TIER_RANK[b.tier];
    if (tierDiff !== 0) return tierDiff;
    const directDiff = (a.distance === 0 ? 0 : 1) - (b.distance === 0 ? 0 : 1);
    if (directDiff !== 0) return directDiff;
    const estDiff = a.estimatedMs - b.estimatedMs;
    if (estDiff !== 0) return estDiff;
    const distDiff = a.distance - b.distance;
    if (distDiff !== 0) return distDiff;
    return a.testPath.localeCompare(b.testPath);
  });
}

/**
 * Expected time to detect a uniformly random failing test in an ordered schedule
 * (cumulative wait time average: Smith's Rule minimizes this exact objective).
 */
export function expectedMeanTimeToFailureMs(ordered: ImpactedTest[]): number {
  if (ordered.length === 0) return 0;
  let prefix = 0;
  let sum = 0;
  for (const item of ordered) {
    prefix += item.estimatedMs;
    sum += prefix;
  }
  return Math.round(sum / ordered.length);
}
