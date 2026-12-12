import type { EnvironmentBuild, EnvironmentBuildResponse, EnvironmentCreateRequest, EnvironmentInfo, EnvironmentUpdateRequest } from "@cloud-ts/protocol/ext/env";
import { del, get, patch, post } from "./http.ts";

// Environments: a repo plus a setup script, built into a snapshot new threads boot from
// (server/control/src/features/environments.ts; bodies in packages/protocol/src/ext/env.ts).
//
// Routes:
//   GET    /v1/environments                      -> { environments: EnvironmentInfo[] }
//   POST   /v1/environments                      EnvironmentCreateRequest -> { environment }   (name and repo are required)
//   GET    /v1/environments/:id                  -> { environment }
//   PATCH  /v1/environments/:id                  EnvironmentUpdateRequest -> { environment }
//   DELETE /v1/environments/:id                  -> { ok }
//   POST   /v1/environments/:id/build            -> { build }   (rebuild; answers the running build if there is one)
//   GET    /v1/environments/:id/builds           -> { builds: EnvironmentBuild[] }
//   GET    /v1/environments/:id/builds/:buildId  ?since=<log offset> -> { build, log, logOffset }

export type { EnvironmentBuild, EnvironmentInfo } from "@cloud-ts/protocol/ext/env";

export const list = () => get<{ environments: EnvironmentInfo[] }>("/v1/environments");
export const one = (id: string) => get<{ environment: EnvironmentInfo }>(`/v1/environments/${id}`);
export const create = (b: EnvironmentCreateRequest) => post<{ environment: EnvironmentInfo }>("/v1/environments", b);
export const update = (id: string, b: EnvironmentUpdateRequest) => patch<{ environment: EnvironmentInfo }>(`/v1/environments/${id}`, b);
export const remove = (id: string) => del<{ ok: boolean }>(`/v1/environments/${id}`);
export const build = (id: string) => post<{ build: EnvironmentBuild }>(`/v1/environments/${id}/build`);
export const builds = (id: string) => get<{ builds: EnvironmentBuild[] }>(`/v1/environments/${id}/builds`);
/** A build's status and its log from `since` on; pass `logOffset` back as `since` to tail a running build. */
export const buildLog = (id: string, buildId: string, since = 0) => get<EnvironmentBuildResponse>(`/v1/environments/${id}/builds/${buildId}?since=${since}`);

/** What a row shows for an environment's repo: "owner/name" when known, else its URL. */
export const repoLabel = (e: EnvironmentInfo) => (e.repo.owner && e.repo.name ? `${e.repo.owner}/${e.repo.name}` : e.repo.url);
