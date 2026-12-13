import type { RepoRef, ThreadInfo } from "@cloud-ts/protocol";
import { del, get, patch, post, put } from "./http.ts";

// The web workstream's own features (server/control/src/features/{projects,activity,knowledge}.ts).

// ---------- projects ----------

export type Project = { id: string; name: string; repo: RepoRef | null; createdAt: number; threadCount: number; workingCount: number; lastActiveAt: number };

export const projects = {
  list: () => get<{ projects: Project[] }>("/v1/projects"),
  create: (b: { name?: string; repo?: RepoRef }) => post<{ project: Project }>("/v1/projects", b),
  rename: (id: string, name: string) => patch<{ project: Project }>(`/v1/projects/${id}`, { name }),
  remove: (id: string) => del<{ ok: boolean }>(`/v1/projects/${id}`),
  moveThread: (threadId: string, projectId: string | null) => post<{ thread: ThreadInfo }>(`/v1/threads/${threadId}/project`, { projectId }),
};

// ---------- activity ----------

export type ActivityKind = "thread.created" | "turn.finished" | "turn.cancelled" | "permission.requested" | "thread.error";
export type ActivityItem = {
  id: number;
  ts: number;
  kind: ActivityKind;
  threadId: string | null;
  machineId: string | null;
  actor: string | null;
  title: string;
  detail: string | null;
};

export const activity = {
  list: (before?: number, limit = 50) => get<{ items: ActivityItem[]; nextBefore: number | null }>(`/v1/activity?limit=${limit}${before ? `&before=${before}` : ""}`),
};

// ---------- knowledge and skills ----------

export type KnowledgeKind = "doc" | "skill";
export type KnowledgeItem = {
  id: string;
  kind: KnowledgeKind;
  name: string;
  slug: string;
  description: string;
  body: string;
  enabled: boolean;
  createdAt: number;
  updatedAt: number;
  updatedBy: string | null;
};
export type KnowledgeInput = { kind?: KnowledgeKind; name?: string; description?: string; body?: string; enabled?: boolean };

export const knowledge = {
  list: (kind: KnowledgeKind) => get<{ items: KnowledgeItem[] }>(`/v1/knowledge?kind=${kind}`),
  preview: () => get<{ context: string; files: string[] }>("/v1/knowledge/preview"),
  create: (b: KnowledgeInput) => post<{ item: KnowledgeItem }>("/v1/knowledge", b),
  update: (id: string, b: KnowledgeInput) => put<{ item: KnowledgeItem }>(`/v1/knowledge/${id}`, b),
  remove: (id: string) => del<{ ok: boolean }>(`/v1/knowledge/${id}`),
};
