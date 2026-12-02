import type { MachineInfo, MachineSize } from "@cloud-ts/protocol";
import type {
  CreateFromSnapshotRequest,
  CreateSnapshotRequest,
  ForkMachineRequest,
  LimitsResponse,
  ListSnapshotsResponse,
  MachineLifecycleResponse,
  MachineResponse,
  PatchMachineRequest,
  ResizeMachineRequest,
  RestoreMachineRequest,
  RestoreMachineResponse,
} from "@cloud-ts/protocol/ext/lifecycle";
import { del, get, patch, post } from "./http.ts";

// Machines. Create, pause, resume, delete and a bare snapshot are core routes; the rest is the
// machine-lifecycle feature (server/control/src/features/machines-lifecycle.ts; bodies in
// packages/protocol/src/ext/lifecycle.ts).
//
// Core:
//   POST   /v1/machines                          { size, name } -> { machine }
//   POST   /v1/machines/:id/pause|resume|delete  -> { ok }
//   POST   /v1/machines/:id/snapshot             -> { snapshotId }   (without the lifecycle feature)
// Machine lifecycle:
//   POST   /v1/machines/:id/snapshot             { name? } -> { snapshot, snapshotId }
//   GET    /v1/snapshots                         -> { snapshots: SnapshotInfo[] }   (the team's)
//   GET    /v1/machines/:id/snapshots            -> { snapshots: SnapshotInfo[] }
//   DELETE /v1/snapshots/:id                     -> { ok }
//   POST   /v1/snapshots/:id/machines            { name?, size? } -> { machine }   (a new machine from the snapshot)
//   POST   /v1/machines/:id/fork                 { name?, size? } -> { machine }   (a new machine with a copy of the disk)
//   POST   /v1/machines/:id/restore              { snapshotId, keepOriginal? } -> { machine, replaced }
//                                                (the snapshot takes this machine's place under a new id)
//   POST   /v1/machines/:id/resize               { size } -> { machine }
//   GET    /v1/machines/:id/lifecycle            -> { machine, keepUntil }
//   PATCH  /v1/machines/:id                      { name?, keep?, keepUntil?, keepForMs?, ttlAt?, ttlMs?, idlePauseMs? } -> { machine, keepUntil }
//   GET    /v1/limits                            -> { teamId, caps, usage }

export type { SnapshotInfo } from "@cloud-ts/protocol/ext/lifecycle";

export const create = (size: MachineSize, name?: string) => post<{ machine: MachineInfo }>("/v1/machines", { size, name });
export const action = (id: string, a: "pause" | "resume" | "delete") => post<{ ok: boolean }>(`/v1/machines/${id}/${a}`);
/** `snapshotId` is in both answers; `snapshot` only when the lifecycle feature records it. */
export const snapshot = (id: string, name?: string) => post<{ snapshotId: string }>(`/v1/machines/${id}/snapshot`, { name } satisfies CreateSnapshotRequest);
export const snapshots = (id: string) => get<ListSnapshotsResponse>(`/v1/machines/${id}/snapshots`);
export const allSnapshots = () => get<ListSnapshotsResponse>("/v1/snapshots");
export const deleteSnapshot = (id: string) => del<{ ok: boolean }>(`/v1/snapshots/${encodeURIComponent(id)}`);
export const fromSnapshot = (snapshotId: string, b: CreateFromSnapshotRequest = {}) => post<MachineResponse>(`/v1/snapshots/${encodeURIComponent(snapshotId)}/machines`, b);
export const fork = (id: string, b: ForkMachineRequest = {}) => post<MachineResponse>(`/v1/machines/${id}/fork`, b);
/** Replaces the machine with one booted from the snapshot (a new id); the original is deleted unless `keepOriginal`. */
export const restore = (id: string, snapshotId: string, keepOriginal = false) =>
  post<RestoreMachineResponse>(`/v1/machines/${id}/restore`, { snapshotId, keepOriginal } satisfies RestoreMachineRequest);
export const resize = (id: string, size: MachineSize) => post<MachineResponse>(`/v1/machines/${id}/resize`, { size } satisfies ResizeMachineRequest);
export const lifecycle = (id: string) => get<MachineLifecycleResponse>(`/v1/machines/${id}/lifecycle`);
export const update = (id: string, b: PatchMachineRequest) => patch<MachineLifecycleResponse>(`/v1/machines/${id}`, b);
export const limits = () => get<LimitsResponse>("/v1/limits");
