import type { AcpmuxSnapshot } from "../model";

export type RaceTarget = { harness: string; model?: string; effort?: string };
export type RaceCandidate = {
  id: string;
  target: RaceTarget;
  sessionId?: string;
  state: "pending" | "running" | "completed" | "failed" | "discarded";
  cwd?: string;
  reply?: string;
  error?: string;
};
export type RaceRecord = {
  id: string;
  parent: string;
  prompt: string;
  state: "running" | "reviewing" | "completed" | "failed" | "cancelled";
  candidates: RaceCandidate[];
  reviewerSessionId?: string;
  winnerId?: string;
  reason?: string;
  cleanupPending?: boolean;
  createdAt: number;
  updatedAt: number;
};
export type RaceStart = {
  parent: string;
  prompt: string;
  candidates: RaceTarget[];
  reviewer: RaceTarget;
};

export type RaceClient = {
  startRace(request: RaceStart): Promise<RaceRecord>;
  getRace(parent: string, raceId: string): Promise<RaceRecord>;
  getRaceStats(parent: string): Promise<unknown>;
  listRaces(parent: string): Promise<RaceRecord[]>;
  cancelRace(parent: string, raceId: string): Promise<RaceRecord>;
  watchRaces(listener: (race: RaceRecord) => void): () => void;
};

/**
 * Merge a race update, keeping a live record that changed while an authoritative
 * fetch was in flight. Equal timestamps are valid because the daemon reports
 * millisecond time, so an equal fetch must still win when no live update arrived.
 */
export function newerRace(
  previous: RaceRecord | undefined,
  next: RaceRecord,
  fromFetch = false,
  liveUpdateDuringFetch = false,
): RaceRecord {
  return previous?.id === next.id &&
    (previous.updatedAt > next.updatedAt ||
      (fromFetch && liveUpdateDuringFetch && previous.updatedAt === next.updatedAt))
    ? previous
    : next;
}

export function raceChoices(catalog: AcpmuxSnapshot["catalog"]): { key: string; label: string; target: RaceTarget }[] {
  return catalog.flatMap((harness) => {
    if (
      harness.pickable === false ||
      (harness.unavailable && !harness.probeFailed) ||
      (harness.folder && harness.folder.state !== "enabled")
    )
      return [];
    return harness.models
      .filter((model) => !model.unavailable)
      .map((model) => ({
        key: JSON.stringify([harness.id, model.id]),
        label: `${harness.name} · ${model.name ?? model.id}`,
        target: { harness: harness.id, model: model.id },
      }));
  });
}
