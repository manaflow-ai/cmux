// Each turn's checkpoint diff, read once per session when the changes view or an edited-files
// card asks for it. A failed read is asked again on the next request; an answer that arrives
// after the session changed is dropped.
import { useCallback, useLayoutEffect, useRef, useState } from "react";
import { readTurnCheckpoint, type TurnCheckpointLoad } from "./turnCheckpoint";

/// Reads one turn's checkpoint pair, named by the row that starts the turn.
export type TurnCheckpointRead = (turn: { rowId: string }) => Promise<unknown>;

/// Each chat's answered checkpoints for this page (a few chats): back on a chat, its edited-files
/// card and Changes counts draw from them in the first render instead of the tool-call counts
/// until each turn is read again, which changed the card's numbers and height on every switch
/// (Leo 2026-10-19). A turn's checkpoint pair does not change once read.
const answered = new Map<string, ReadonlyMap<string, TurnCheckpointLoad>>();
const ANSWERED_CHATS = 16;

function remember(sessionId: string, rowId: string, load: TurnCheckpointLoad) {
  const existing = answered.get(sessionId);
  const map = existing ? new Map(existing) : new Map<string, TurnCheckpointLoad>();
  map.set(rowId, load);
  answered.delete(sessionId);
  answered.set(sessionId, map);
  while (answered.size > ANSWERED_CHATS) answered.delete(answered.keys().next().value!);
}

/// Releases remembered checkpoint diffs for off-chat sessions when a page hides, preserving `keepSessionId`.
export function trimTurnCheckpointsForHidden(keepSessionId?: string): number {
  if (answered.size === 0) return 0;
  if (keepSessionId === undefined) {
    const evicted = answered.size;
    answered.clear();
    return evicted;
  }
  let evicted = 0;
  for (const id of answered.keys()) {
    if (id === keepSessionId) continue;
    answered.delete(id);
    evicted += 1;
  }
  return evicted;
}

/// The checkpoints known for `sessionId` before any read on this mount: its answered ones.
const NONE: ReadonlyMap<string, TurnCheckpointLoad> = new Map();
export function rememberedCheckpoints(sessionId: string | undefined): ReadonlyMap<string, TurnCheckpointLoad> {
  if (!sessionId) return NONE;
  const hit = answered.get(sessionId);
  if (!hit) return NONE;
  answered.delete(sessionId);
  answered.set(sessionId, hit);
  return hit;
}

function askedOf(sessionId: string | undefined) {
  const remembered = rememberedCheckpoints(sessionId);
  const out = new Map<string, TurnCheckpointLoad["state"]>();
  if (remembered.size === 0) return out;
  for (const [rowId, load] of remembered) out.set(rowId, load.state);
  return out;
}

type CheckpointVisit = {
  sessionId: string | undefined;
  asked: Map<string, TurnCheckpointLoad["state"]>;
};

function createCheckpointVisitTracker() {
  let current: CheckpointVisit | undefined;
  return {
    forSession(sessionId: string | undefined): CheckpointVisit {
      if (!current || current.sessionId !== sessionId) {
        current = { sessionId, asked: askedOf(sessionId) };
      }
      return current;
    },
  };
}

export function useTurnCheckpoints(read: TurnCheckpointRead | undefined, sessionId: string | undefined) {
  // A mount (or another chat) knows its remembered turns as asked: they are not read again. Each
  // visit to a chat is its own object, so its answers are kept apart from an earlier visit's.
  const [visits] = useState(createCheckpointVisitTracker);
  const visit = visits.forSession(sessionId);
  const committed = useRef(visit);
  useLayoutEffect(() => {
    committed.current = visit;
  }, [visit]);
  // The answers read on one visit. A chat change draws its remembered checkpoints from the render
  // that shows it (below): storing them for the new visit in an effect rendered the pane a second
  // time before the switch's first frame painted (bench/settled-page.bench.ts, chat_switch).
  const [loads, setLoads] = useState<{ visit: CheckpointVisit; map: ReadonlyMap<string, TurnCheckpointLoad> }>(() => ({
    visit,
    map: rememberedCheckpoints(sessionId),
  }));
  const request = useCallback(
    (rowId: string) => {
      if (!read) return;
      const active = committed.current;
      const state = active.asked.get(rowId);
      if (state && state !== "error") return;
      const from = active.sessionId;
      const settle = (load: TurnCheckpointLoad) => {
        // A running turn's checkpoint (incomplete) still changes: only final answers are kept.
        if (from && (load.state === "loaded" || load.state === "missing" || load.state === "unsupported"))
          remember(from, rowId, load);
        if (committed.current !== active) return;
        active.asked.set(rowId, load.state);
        // On this visit's own map: an answer must not join the map the state still holds for the
        // chat before (row ids repeat across chats) or for an earlier visit to this one.
        setLoads((current) => ({
          visit: active,
          map: new Map(current.visit === active ? current.map : rememberedCheckpoints(from)).set(rowId, load),
        }));
      };
      settle({ state: "loading" });
      read({ rowId }).then(
        (value) => settle(readTurnCheckpoint(value)),
        (error: unknown) => settle({ state: "error", message: error instanceof Error ? error.message : undefined }),
      );
    },
    [read],
  );
  // A chat change draws its remembered checkpoints in this render; its first answer stores them.
  const map = loads.visit === visit ? loads.map : rememberedCheckpoints(sessionId);
  /// Undefined for a turn not asked for yet; `unsupported` when the host keeps no checkpoints.
  const get = useCallback(
    (rowId: string): TurnCheckpointLoad | undefined => (read ? map?.get(rowId) : { state: "unsupported" }),
    [read, map],
  );
  return { request, get };
}
