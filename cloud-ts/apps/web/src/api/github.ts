import type { GithubConnectRequest, GithubConnectResponse, GithubReposResponse, GithubStatus, GithubThreadStatus } from "@cloud-ts/protocol/ext/github";
import { del, get, post, put } from "./http.ts";

// GitHub connect (server/control/src/features/github.ts; bodies in packages/protocol/src/ext/github.ts).
//
// Routes:
//   GET    /v1/github/status[?refresh=1]            -> GithubStatus { configured, connected, appSlug, installations }
//   POST   /v1/github/connect                       { returnTo? } -> { url, state }   (open `url` to install the App)
//   DELETE /v1/github/installations/:id             -> { ok }   (:id is the numeric installation id; forgets it for this team)
//   GET    /v1/github/repos[?q=&installation_id=]   -> { repos: GithubRepo[], truncated }
//   GET    /v1/github/threads/:id                   -> GithubThreadStatus   (which credential serves the thread's repo)
//   PUT    /v1/github/threads/:id/login             { token } -> GithubThreadStatus   ("use my GitHub login", this thread only)
//   DELETE /v1/github/threads/:id/login             -> GithubThreadStatus
// A server with no GitHub App set up answers status with `configured: false`, and connect and
// repos with 503 `{ error, code: "not_configured" }`.

export type { GithubInstallation, GithubRepo, GithubStatus } from "@cloud-ts/protocol/ext/github";

export const status = (refresh = false) => get<GithubStatus>(`/v1/github/status${refresh ? "?refresh=1" : ""}`);
/** Where the browser goes to install the App; GitHub sends it back to `returnTo` (a same-origin path). */
export const connect = (returnTo?: string) => post<GithubConnectResponse>("/v1/github/connect", { returnTo } satisfies GithubConnectRequest);
export const repos = (q = "") => get<GithubReposResponse>(`/v1/github/repos${q ? `?q=${encodeURIComponent(q)}` : ""}`);
export const disconnect = (installationId: number) => del<{ ok: boolean }>(`/v1/github/installations/${installationId}`);
export const threadStatus = (threadId: string) => get<GithubThreadStatus>(`/v1/github/threads/${threadId}`);
/** "Use my GitHub login": the token serves this thread only; the server keeps it in memory, never stored. */
export const carryLogin = (threadId: string, token: string) => put<GithubThreadStatus>(`/v1/github/threads/${threadId}/login`, { token });
export const forgetLogin = (threadId: string) => del<GithubThreadStatus>(`/v1/github/threads/${threadId}/login`);
