import { availableParallelism } from "node:os";

// Next sizes its build workers (page-data collection, static generation) to
// the core count. A shared CI runner slot sees every thread of its host but
// holds only part of its memory, and the kernel OOM-kills `next build`
// (exit 137, or "Next.js build worker exited with code: null and signal:
// SIGKILL" under Playwright's webServer; cmux main runs 47023815895,
// 48163257847, 48253216412). Cap them; NEXT_BUILD_CPUS overrides.
export const MAX_BUILD_WORKERS = 8;

export function buildWorkerCount(
  env: Record<string, string | undefined> = process.env,
  cores: number = availableParallelism(),
): number {
  const override = Number.parseInt(env.NEXT_BUILD_CPUS ?? "", 10);
  if (Number.isFinite(override) && override > 0) return override;
  return Math.max(1, Math.min(MAX_BUILD_WORKERS, cores - 1));
}
