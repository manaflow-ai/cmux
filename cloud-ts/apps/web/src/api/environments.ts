import type { MachineSize, RepoRef } from "@cloud-ts/protocol";
import { del, get, post, put } from "./http.ts";

// Environments: a repo plus a setup script, built into a snapshot new threads boot from.
// Owned by the environments/repos workstream.
//
// Expected routes:
//   GET    /v1/environments            -> { environments: Environment[] }
//   POST   /v1/environments            EnvironmentInput -> { environment }
//   PUT    /v1/environments/:id        EnvironmentInput -> { environment }
//   DELETE /v1/environments/:id        -> { ok }
//   POST   /v1/environments/:id/build  -> { environment }   (rebuild the snapshot)

export type Environment = {
  id: string;
  name: string;
  repo: RepoRef | null;
  setup: string;
  size: MachineSize;
  status: "new" | "building" | "ready" | "failed";
  error?: string | null;
  snapshotId?: string | null;
  builtAt?: number | null;
  updatedAt: number;
};
export type EnvironmentInput = { name: string; repo?: RepoRef | null; setup?: string; size?: MachineSize };

export const list = () => get<{ environments: Environment[] }>("/v1/environments");
export const create = (b: EnvironmentInput) => post<{ environment: Environment }>("/v1/environments", b);
export const update = (id: string, b: EnvironmentInput) => put<{ environment: Environment }>(`/v1/environments/${id}`, b);
export const remove = (id: string) => del<{ ok: boolean }>(`/v1/environments/${id}`);
export const build = (id: string) => post<{ environment: Environment }>(`/v1/environments/${id}/build`);
