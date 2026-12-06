import type { MachineInfo, MachineSize } from "../index.ts";

// Machine lifecycle: HTTP bodies for snapshots, restore, fork, resize, rename/keep/TTL, caps
// and paused spares. This area has no Ext messages; `ns` is reserved for later use.

export const LIFECYCLE_NS = "lifecycle";

export type SnapshotInfo = {
  id: string;
  machineId: string; // the machine it was taken from (which may be deleted since)
  name: string;
  size: MachineSize;
  teamId: string | null;
  createdAt: number;
  createdBy: string | null;
};

/** `GET /v1/snapshots`, `GET /v1/machines/:id/snapshots` */
export type ListSnapshotsResponse = { snapshots: SnapshotInfo[] };
/** `POST /v1/machines/:id/snapshot` */
export type CreateSnapshotRequest = { name?: string };
export type CreateSnapshotResponse = { snapshot: SnapshotInfo; snapshotId: string };
/** `POST /v1/snapshots/:id/machines`: a new machine from a snapshot. */
export type CreateFromSnapshotRequest = { name?: string; size?: MachineSize };
/** `POST /v1/machines/:id/fork`: a new machine with a copy of this machine's disk. */
export type ForkMachineRequest = { name?: string; size?: MachineSize };
/**
 * `POST /v1/machines/:id/restore`: a machine from the snapshot takes this machine's place
 * (same name, size, keep and TTL; a new id). The original is deleted unless `keepOriginal`.
 */
export type RestoreMachineRequest = { snapshotId: string; keepOriginal?: boolean };
export type MachineResponse = { machine: MachineInfo };
export type RestoreMachineResponse = { machine: MachineInfo; replaced: string | null };
/** `POST /v1/machines/:id/resize` */
export type ResizeMachineRequest = { size: MachineSize };

/**
 * `PATCH /v1/machines/:id`. `keep` exempts the machine from idle pause, until `keepUntil`
 * (or `keepForMs` from now) when given. `ttlAt` (or `ttlMs` from now) deletes the machine
 * at that time. `null` clears a value.
 */
export type PatchMachineRequest = {
  name?: string;
  keep?: boolean;
  keepUntil?: number | null;
  keepForMs?: number | null;
  ttlAt?: number | null;
  ttlMs?: number | null;
  idlePauseMs?: number | null;
};
/** Answer of `PATCH /v1/machines/:id` and `GET /v1/machines/:id/lifecycle`. */
export type MachineLifecycleResponse = { machine: MachineInfo; keepUntil: number | null };

/** Caps for one team; `null` is no limit. */
export type MachineCaps = { maxMachines: number | null; maxRunning: number | null };
/**
 * `GET /v1/limits`; `PUT /v1/teams/:teamId/limits` takes a partial `MachineCaps`, where
 * `null` puts that cap back to the server's default.
 */
export type LimitsResponse = { teamId: string; caps: MachineCaps; usage: { machines: number; running: number } };

/** `GET /v1/spares`: machines waiting for a claim, per size. */
export type SparesResponse = {
  spares: Partial<Record<MachineSize, { running: number; paused: number; warming: number; wantPaused: number }>>;
};
