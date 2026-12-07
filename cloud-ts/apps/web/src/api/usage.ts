import type { ModelFamily, ModelUsageGroup, ModelUsageGroupBy, ModelUsageResponse, ModelUsageTotals } from "@cloud-ts/protocol/ext/model-route";
import { get, type Result } from "./http.ts";

// Model usage records (server/control/src/features/model-route.ts; bodies in
// packages/protocol/src/ext/model-route.ts).
//
// Routes:
//   GET /v1/model-route/usage?groupBy=thread|user|model|day|machine&since=<ms>&until=<ms>&threadId=&userId=&machineId=&rows=<n>
//         -> { totals, groups, rows? }   (the caller's team; a group's `key` is null for records without one)
//   GET /v1/model-route/status -> { mode, ttlMs, families }
// Models are not listed here: the new-thread pickers take them from GET /v1/harnesses
// (api/harnesses.ts), with the built-in list (catalog.ts) behind it.

export type { ModelUsageGroup, ModelUsageTotals } from "@cloud-ts/protocol/ext/model-route";
export type ModelRouteStatus = { mode: string; ttlMs: number; families: Record<ModelFamily, { routed: boolean; platform: boolean }> };
/** What the usage page shows: the period's totals and the same records grouped three ways. */
export type Usage = {
  totals: ModelUsageTotals;
  byDay: ModelUsageGroup[]; // key: YYYY-MM-DD (UTC), oldest first
  byModel: ModelUsageGroup[];
  byThread: ModelUsageGroup[];
};

export const grouped = (groupBy: ModelUsageGroupBy, since?: number) =>
  get<ModelUsageResponse>(`/v1/model-route/usage?groupBy=${groupBy}${since === undefined ? "" : `&since=${Math.floor(since)}`}`);
export const status = () => get<ModelRouteStatus>("/v1/model-route/status");

/** The last `days` days, from three grouped queries over the same period. */
export async function usage(days = 30, now = Date.now()): Promise<Result<Usage>> {
  const since = now - days * 86_400_000;
  const [day, model, thread] = await Promise.all([grouped("day", since), grouped("model", since), grouped("thread", since)]);
  if (!day.ok) return day;
  if (!model.ok) return model;
  if (!thread.ok) return thread;
  const tokens = (g: ModelUsageGroup) => g.inputTokens + g.outputTokens;
  return {
    ok: true,
    data: {
      totals: day.data.totals,
      byDay: day.data.groups.filter((g) => g.key !== null).sort((a, b) => a.key!.localeCompare(b.key!)),
      byModel: [...model.data.groups].sort((a, b) => tokens(b) - tokens(a)),
      byThread: thread.data.groups.filter((g) => g.key !== null).sort((a, b) => tokens(b) - tokens(a)),
    },
  };
}
