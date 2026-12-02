import { del, get } from "./http.ts";

// GitHub connect. Owned by the GitHub workstream.
//
// Expected routes:
//   GET    /v1/github                       -> GithubStatus
//   GET    /v1/github/repos?q=              -> { repos: GithubRepo[] }   (repos the team's installations can reach)
//   DELETE /v1/github/installations/:id     -> { ok }
// `installUrl` is where the browser goes to connect; the workstream's callback returns to /app/integrations.

export type GithubInstallation = { id: string; account: string; avatarUrl?: string; repoCount?: number; allRepos?: boolean };
export type GithubStatus = { connected: boolean; installUrl?: string; installations: GithubInstallation[] };
export type GithubRepo = { owner: string; name: string; private?: boolean; defaultBranch?: string; pushedAt?: number };

export const status = () => get<GithubStatus>("/v1/github");
export const repos = (q = "") => get<{ repos: GithubRepo[] }>(`/v1/github/repos${q ? `?q=${encodeURIComponent(q)}` : ""}`);
export const disconnect = (id: string) => del<{ ok: boolean }>(`/v1/github/installations/${id}`);
