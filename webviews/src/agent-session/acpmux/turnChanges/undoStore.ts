// Each card's Undo, kept outside the card so a card scrolled out of the virtual transcript and
// back keeps its state. Keyed by the card's row id; a new session clears nothing it does not own.
import { useSyncExternalStore } from "react";
import { postNative } from "../native";
import { readUndoReply, undoFiles, undoSummary, type EditedFile, type UndoStatus } from "./model";

export type UndoState =
  | { phase: "idle" }
  | { phase: "checking" }
  /// The dry run's answer, shown as "Undo 2 files? 1 file changed since this turn…".
  | { phase: "confirm"; dryRun: ReadonlyMap<string, UndoStatus>; summary: ReturnType<typeof undoSummary> }
  | { phase: "undoing" }
  | { phase: "done"; result: ReadonlyMap<string, UndoStatus> }
  | { phase: "failed" };

/// The host call; tests replace it.
export type UndoCall = (files: ReturnType<typeof undoFiles>, apply: boolean) => Promise<unknown>;
let call: UndoCall = (files, apply) => postNative("turn.undo", { files, apply });
export function setUndoCall(next: UndoCall) {
  call = next;
}

/** Most settled turn-undo card states retained in LRU order; active/confirming cards are never evicted. */
export const MAX_UNDO_STATES = 128;

const IDLE: UndoState = { phase: "idle" };
const CHECKING: UndoState = { phase: "checking" };
const UNDOING: UndoState = { phase: "undoing" };
const FAILED: UndoState = { phase: "failed" };
const states = new Map<string, UndoState>();
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

function notifyListeners(): void {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    for (const listener of listeners) {
      listener();
      return;
    }
  }
  if (listenersSnapshot === null) {
    listenersSnapshot = Array.from(listeners);
  }
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

const subscribeUndo = (listener: () => void) => {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
};

const isActiveUndoPhase = (phase: UndoState["phase"]) =>
  phase === "checking" || phase === "confirm" || phase === "undoing";
function pruneStates() {
  if (states.size <= MAX_UNDO_STATES) return;
  for (const [candidateKey, candidateState] of states) {
    if (states.size <= MAX_UNDO_STATES) break;
    if (isActiveUndoPhase(candidateState.phase)) continue;
    states.delete(candidateKey);
  }
}
function set(key: string, state: UndoState) {
  if (state.phase === "idle") {
    states.delete(key);
  } else {
    states.delete(key);
    states.set(key, state);
    pruneStates();
  }
  notifyListeners();
}

/// Current occupancy of the undo state map, for tests.
export function undoStoreStats(): { entries: number } {
  return { entries: states.size };
}

/// Clears all undo states (tests).
export function resetUndoStoreForTest(): void {
  states.clear();
  notifyListeners();
}

export function useUndoState(key: string): UndoState {
  return useSyncExternalStore(subscribeUndo, () => states.get(key) ?? IDLE);
}

/// The Undo click: asks the host what it would do (no write), then waits for the confirmation.
export async function checkUndo(key: string, files: readonly EditedFile[]) {
  set(key, CHECKING);
  try {
    const dryRun = readUndoReply(await call(undoFiles(files), false));
    set(key, { phase: "confirm", dryRun, summary: undoSummary(files, dryRun) });
  } catch {
    set(key, FAILED);
  }
}

/// The confirmation's Undo: only the files the dry run said it would put back.
export async function applyUndo(key: string, files: readonly EditedFile[]) {
  const state = states.get(key);
  if (state?.phase !== "confirm") return;
  const chosen: EditedFile[] = [];
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]!;
    const status = state.dryRun.get(file.path);
    if (status === "wouldRevert" || status === "wouldTrash") chosen.push(file);
  }
  set(key, UNDOING);
  try {
    const answer = readUndoReply(await call(undoFiles(chosen), true));
    const result = new Map(state.dryRun);
    for (const [path, status] of answer) result.set(path, status);
    set(key, { phase: "done", result });
  } catch {
    set(key, FAILED);
  }
}

export function cancelUndo(key: string) {
  set(key, IDLE);
}
