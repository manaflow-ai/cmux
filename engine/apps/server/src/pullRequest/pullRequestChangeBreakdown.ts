import type { PullRequestChangeBreakdown } from "@cmux-engine/contracts";
import { summarizeChangedFiles } from "@cmux-engine/shared/changedFileKind";
import type { ProviderFileStats } from "@cmux-engine/source-control-core/server/PullRequestProvider";

export function toChangeBreakdown(stats: ProviderFileStats): PullRequestChangeBreakdown {
  if (stats.truncated) return null;
  return summarizeChangedFiles(stats.files);
}
