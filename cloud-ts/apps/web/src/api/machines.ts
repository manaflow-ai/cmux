import type { MachineInfo, MachineSize } from "@cloud-ts/protocol";
import { del, get, patch, post } from "./http.ts";

// Machines. Create, pause, resume, delete, snapshot and exec are core routes today. The
// machine-lifecycle workstream owns the rest.
//
// Core (present):
//   POST /v1/machines                          { size, name } -> { machine }
//   POST /v1/machines/:id/pause|resume|delete  -> { ok }
//   POST /v1/machines/:id/snapshot             -> { snapshotId }
// Expected from machine lifecycle:
//   GET    /v1/machines/:id/snapshots          -> { snapshots: Snapshot[] }
//   POST   /v1/machines/:id/restore            { snapshotId } -> { machine }   (a new machine from the snapshot)
//   DELETE /v1/snapshots/:id                   -> { ok }
//   POST   /v1/machines/:id/resize             { size } -> { machine }
//   PATCH  /v1/machines/:id                    { name?, keep?, ttlAt?, idlePauseMs? } -> { machine }

export type Snapshot = { id: string; machineId?: string; name?: string; createdAt: number; sizeBytes?: number };

export const create = (size: MachineSize, name?: string) => post<{ machine: MachineInfo }>("/v1/machines", { size, name });
export const action = (id: string, a: "pause" | "resume" | "delete") => post<{ ok: boolean }>(`/v1/machines/${id}/${a}`);
export const snapshot = (id: string) => post<{ snapshotId: string }>(`/v1/machines/${id}/snapshot`);
export const snapshots = (id: string) => get<{ snapshots: Snapshot[] }>(`/v1/machines/${id}/snapshots`);
export const restore = (id: string, snapshotId: string) => post<{ machine: MachineInfo }>(`/v1/machines/${id}/restore`, { snapshotId });
export const deleteSnapshot = (id: string) => del<{ ok: boolean }>(`/v1/snapshots/${id}`);
export const resize = (id: string, size: MachineSize) => post<{ machine: MachineInfo }>(`/v1/machines/${id}/resize`, { size });
export const update = (id: string, b: { name?: string; keep?: boolean; ttlAt?: number | null; idlePauseMs?: number | null }) =>
  patch<{ machine: MachineInfo }>(`/v1/machines/${id}`, b);
