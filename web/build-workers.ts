import { availableParallelism } from "node:os";

// Next sizes its build workers (page-data collection, static generation) to
// the core count. On a shared 191-core CI runner that is 191 node processes and
// the kernel OOM-kills `next build` (exit 137, run 47023815895). Cap them;
// NEXT_BUILD_CPUS overrides.
export const MAX_BUILD_WORKERS = 8;

export function buildWorkerCount(
  env: Record<string, string | undefined> = process.env,
  cores: number = availableParallelism(),
): number {
  const override = Number.parseInt(env.NEXT_BUILD_CPUS ?? "", 10);
  if (Number.isFinite(override) && override > 0) return override;
  return Math.max(1, Math.min(MAX_BUILD_WORKERS, cores - 1));
}
