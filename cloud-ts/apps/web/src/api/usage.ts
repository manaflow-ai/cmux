import { get } from "./http.ts";

// Model usage records. Owned by the model-route workstream.
//
// Expected routes:
//   GET /v1/usage?days=30 -> Usage     (the caller's team)
//   GET /v1/models        -> { models: ModelEntry[] }   (what the new-thread pickers offer)

export type UsageCount = { requests: number; inputTokens: number; outputTokens: number; cachedTokens?: number; credits?: number };
export type Usage = {
  totals: UsageCount;
  byDay: ({ day: string } & UsageCount)[]; // day: YYYY-MM-DD, oldest first
  byModel: ({ model: string } & UsageCount)[];
  byThread?: ({ threadId: string; title?: string } & UsageCount)[];
  byUser?: ({ userId: string; name?: string } & UsageCount)[];
  limit?: { credits: number; resetsAt?: number } | null;
};
export type ModelEntry = { agent: string; id: string; label: string; efforts?: string[]; default?: boolean };

export const usage = (days = 30) => get<Usage>(`/v1/usage?days=${days}`);
export const models = () => get<{ models: ModelEntry[] }>("/v1/models");
