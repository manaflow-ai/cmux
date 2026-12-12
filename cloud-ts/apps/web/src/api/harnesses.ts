import type { HarnessInfo, PromptPart } from "@cloud-ts/protocol";
import { get, post } from "./http.ts";

// Harnesses and their pickers (server/control/src/features/harnesses.ts; types in
// packages/protocol/src/chat.ts). The chat view uses the live socket's ops for the thread
// calls (store.ts); these routes are the same calls for code without a socket.
//
// Routes:
//   GET  /v1/harnesses[?machineId=]   -> { harnesses: HarnessInfo[] }   (installed, models, efforts, modes, commands)
//   POST /v1/harnesses/:id/probe      { machineId? } -> { ok }          (start it once so its pickers are known)
//   POST /v1/threads/:id/config       { model?, effort?, mode?, config? } -> { ok }
//   POST /v1/threads/:id/steer        { text, content? } -> { ok, promptId }   (a prompt into the running turn)
//   POST /v1/threads/:id/unqueue      { promptId } -> { ok }
//   POST /v1/threads/:id/permission   { requestId, optionId } -> { ok }
//   POST /v1/threads/:id/answer       { requestId, action, content? } -> { ok }

export type ConfigPatch = { model?: string; effort?: string; mode?: string; config?: Record<string, string> };
export type AnswerAction = "accept" | "decline" | "cancel";

export const list = (machineId?: string) => get<{ harnesses: HarnessInfo[] }>(`/v1/harnesses${machineId ? `?machineId=${encodeURIComponent(machineId)}` : ""}`);
export const probe = (id: string, machineId?: string) => post<{ ok: true }>(`/v1/harnesses/${encodeURIComponent(id)}/probe`, machineId ? { machineId } : {});

export const configure = (threadId: string, patch: ConfigPatch) => post<{ ok: true }>(`/v1/threads/${threadId}/config`, patch);
export const steer = (threadId: string, text: string, content?: PromptPart[]) => post<{ ok: true; promptId: string }>(`/v1/threads/${threadId}/steer`, { text, content });
export const unqueue = (threadId: string, promptId: string) => post<{ ok: true }>(`/v1/threads/${threadId}/unqueue`, { promptId });
export const permission = (threadId: string, requestId: string, optionId: string) => post<{ ok: true }>(`/v1/threads/${threadId}/permission`, { requestId, optionId });
export const answer = (threadId: string, requestId: string, action: AnswerAction, content?: Record<string, unknown>) =>
  post<{ ok: true }>(`/v1/threads/${threadId}/answer`, { requestId, action, content });
