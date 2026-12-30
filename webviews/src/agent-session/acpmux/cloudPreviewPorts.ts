// A Cloud chat's new preview ports, kept per pane view (goal memory-per-chat, paneView.ts): in a
// shared pane document each chat has its own context, known ports and cards, so one chat's app never
// shows in another's. The null view is the page itself, which is every page today.
import { useCallback, useSyncExternalStore } from "react";
import { usePaneView } from "./paneViewStore";

export type CloudPreviewPort = { port: number; process?: string };
export type CloudPreviewContext = { machineID?: string; sessionId?: string; turnId?: string; active: boolean };
type PortEvent = CloudPreviewPort & {
  machineID?: string;
  sessionId?: string;
  turnId?: string;
  state?: string;
  known?: boolean;
  snapshot?: boolean;
  replayed?: boolean;
};

const NONE: readonly CloudPreviewPort[] = [];

type ViewPorts = {
  current: readonly CloudPreviewPort[];
  knownPorts: Set<number>;
  knownByContext: Map<string, Set<number>>;
  unscopedKnown: Set<number>;
  context: CloudPreviewContext | undefined;
  ctxKey: string;
  sessionKey: string;
  pending: unknown[];
};

const byView = new Map<string | null, ViewPorts>();
type ViewSubscribers = { set: Set<() => void>; snapshot: (() => void)[] | null };
/// Readers a view, apart from its ports so a drop or reset keeps them listening.
const listeners = new Map<string | null, ViewSubscribers>();

function portsOf(view: string | null): ViewPorts {
  let state = byView.get(view);
  if (!state) {
    state = {
      current: NONE,
      knownPorts: new Set(),
      knownByContext: new Map(),
      unscopedKnown: new Set(),
      context: undefined,
      ctxKey: "",
      sessionKey: "",
      pending: [],
    };
    byView.set(view, state);
  }
  return state;
}

function wake(view: string | null): void {
  const entry = listeners.get(view);
  if (!entry || entry.set.size === 0) return;
  if (entry.set.size === 1) {
    entry.set.values().next().value!();
    return;
  }
  if (entry.snapshot === null) entry.snapshot = Array.from(entry.set);
  const snapshot = entry.snapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
}

function validPort(value: unknown): value is number {
  return typeof value === "number" && Number.isInteger(value) && value >= 1 && value <= 65535;
}

function field3(item: Record<string, unknown>, a: string, b: string, c: string): string | undefined {
  let value = item[a];
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (trimmed) return trimmed;
  }
  value = item[b];
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (trimmed) return trimmed;
  }
  value = item[c];
  if (typeof value === "string") {
    const trimmed = value.trim();
    if (trimmed) return trimmed;
  }
  return undefined;
}

function parseEvent(value: unknown): PortEvent | undefined {
  if (!value || typeof value !== "object") return undefined;
  const item = value as Record<string, unknown>;
  const data = item.data && typeof item.data === "object" ? (item.data as Record<string, unknown>) : item;
  if (!validPort(data.port)) return undefined;
  const event: PortEvent = { port: data.port };
  if (typeof data.process === "string") {
    const process = data.process.trim();
    if (process) event.process = process;
  }
  const machineID = field3(data, "machineID", "machineId", "machine");
  if (machineID) event.machineID = machineID;
  const sessionId = field3(data, "sessionId", "sessionID", "session");
  if (sessionId) event.sessionId = sessionId;
  const turnId = field3(data, "turnId", "turnID", "turn");
  if (turnId) event.turnId = turnId;
  if (typeof data.state === "string") event.state = data.state;
  if (
    item.known === true ||
    item.snapshot === true ||
    item.replayed === true ||
    data.known === true ||
    data.snapshot === true ||
    data.replayed === true
  ) {
    event.known = true;
  }
  return event;
}

function contextKey(value: CloudPreviewContext | undefined): string {
  if (!value) return "";
  return `${value.machineID ?? ""}\u0000${value.sessionId ?? ""}\u0000${value.turnId ?? ""}`;
}

function machineSessionKey(value: CloudPreviewContext | undefined): string {
  if (!value) return "";
  return `${value.machineID ?? ""}\u0000${value.sessionId ?? ""}`;
}

function matches(event: PortEvent, target: CloudPreviewContext): boolean {
  if (event.machineID && event.machineID !== target.machineID) return false;
  if (event.sessionId && event.sessionId !== target.sessionId) return false;
  if (event.turnId && event.turnId !== target.turnId) return false;
  return true;
}

function remember(state: ViewPorts): void {
  state.knownByContext.set(state.ctxKey, state.knownPorts);
  state.knownByContext.set(state.sessionKey, state.knownPorts);
}

function apply(state: ViewPorts, event: PortEvent, target: CloudPreviewContext): boolean {
  if (!matches(event, target)) return false;
  if (event.state === "down" || event.state === "closed") {
    state.knownPorts.delete(event.port);
    state.unscopedKnown.delete(event.port);
    // A new turn copies the session baseline, so a close must also leave the session's set, or
    // the next turn restores the closed port as known and a reopen shows no card.
    remember(state);
    const cur = state.current;
    if (cur.length > 0) {
      let next: CloudPreviewPort[] | undefined;
      for (let i = 0; i < cur.length; i += 1) {
        const item = cur[i]!;
        if (item.port === event.port) {
          if (!next) next = cur.slice(0, i);
        } else if (next) {
          next.push(item);
        }
      }
      if (next) state.current = next.length > 0 ? next : NONE;
    }
    return false;
  }
  if (event.known === true || !target.active || state.knownPorts.has(event.port)) {
    state.knownPorts.add(event.port);
    remember(state);
    return false;
  }
  state.knownPorts.add(event.port);
  remember(state);
  const card: CloudPreviewPort = event.process ? { port: event.port, process: event.process } : { port: event.port };
  const cur = state.current;
  if (cur.length === 0) {
    state.current = [card];
  } else {
    const next = cur.slice();
    next.push(card);
    state.current = next;
  }
  return true;
}

/// Sets `view`'s chat context (its machine, session, turn and whether it is working).
export function setCloudPreviewContext(next: CloudPreviewContext, view: string | null = null): void {
  const state = portsOf(view);
  const key = contextKey(next);
  const changed = state.ctxKey !== key;
  state.context = next;
  if (changed) {
    const sessKey = machineSessionKey(next);
    state.ctxKey = key;
    state.sessionKey = sessKey;
    state.current = NONE;
    const known = new Set<number>();
    const byCtx = state.knownByContext.get(key);
    if (byCtx) for (const port of byCtx) known.add(port);
    const bySession = state.knownByContext.get(sessKey);
    if (bySession) for (const port of bySession) known.add(port);
    if (state.unscopedKnown.size > 0) for (const port of state.unscopedKnown) known.add(port);
    state.knownPorts = known;
    // Only a turn that knows a port is kept: an empty set says what a missing key does, and every
    // turn of a long chat would otherwise keep one (a 7,000-turn chat held 1,942 empty sets, 0.3 MB,
    // growing with the transcript). A port event or seed stores this set when it gains one.
    if (known.size > 0) state.knownByContext.set(key, known);
  }
  const before = state.current;
  if (state.pending.length > 0) {
    const queued = state.pending;
    state.pending = [];
    for (let i = 0; i < queued.length; i += 1) {
      const event = parseEvent(queued[i]);
      if (event) apply(state, event, next);
    }
  }
  if (changed || before !== state.current) wake(view);
}

/// A port the host saw open for `view`'s chat; true when it is a new card.
export function addCloudPreviewPort(value: unknown, view: string | null = null): boolean {
  const event = parseEvent(value);
  if (!event) return false;
  const state = portsOf(view);
  if (!state.context) {
    state.pending.push(value);
    return false;
  }
  const before = state.current;
  const added = apply(state, event, state.context);
  if (before !== state.current) wake(view);
  return added;
}

/// Ports `view`'s chat already had open: known, so none becomes a card.
export function seedCloudPreviewPorts(values: readonly unknown[], view: string | null = null): void {
  const state = portsOf(view);
  for (let i = 0; i < values.length; i += 1) {
    const event = parseEvent(values[i]);
    if (event) {
      state.knownPorts.add(event.port);
      if (!state.context) state.unscopedKnown.add(event.port);
    }
  }
  if (state.context) remember(state);
}

export function cloudPreviewPorts(view: string | null = null): readonly CloudPreviewPort[] {
  return byView.get(view)?.current ?? NONE;
}

/// Forgets a view that closed, waking its readers with no cards.
export function dropCloudPreviewPorts(view: string): void {
  if (byView.delete(view)) wake(view);
}

/// Tests: how many chat contexts `view` keeps known ports for.
export function cloudPreviewContextsKept(view: string | null = null): number {
  return byView.get(view)?.knownByContext.size ?? 0;
}

/// Tests: forgets every view's ports.
export function resetCloudPreviewPorts(): void {
  if (byView.size === 0) return;
  const views = Array.from(byView.keys());
  byView.clear();
  for (let i = 0; i < views.length; i += 1) wake(views[i]!);
}

export function subscribeCloudPreviewPorts(listener: () => void, view: string | null = null): () => void {
  let entry = listeners.get(view);
  if (!entry) {
    entry = { set: new Set(), snapshot: null };
    listeners.set(view, entry);
  }
  entry.set.add(listener);
  entry.snapshot = null;
  return () => {
    const current = listeners.get(view);
    if (!current) return;
    if (current.set.delete(listener)) current.snapshot = null;
    if (current.set.size === 0) listeners.delete(view);
  };
}

/// React: the calling component's view's new ports.
export function useCloudPreviewPorts(): readonly CloudPreviewPort[] {
  const view = usePaneView();
  // A stable subscribe: a new one each render made React resubscribe on every streamed commit.
  const subscribe = useCallback((listener: () => void) => subscribeCloudPreviewPorts(listener, view), [view]);
  return useSyncExternalStore(
    subscribe,
    () => cloudPreviewPorts(view),
    () => cloudPreviewPorts(view),
  );
}

declare global {
  interface Window {
    /// The old host's script for the `cloudPreviewPort` event (CmuxNextAgentPane AgentPaneView).
    cmuxAcpmuxCloudPreviewPort?: (value: unknown) => void;
  }
}
export function installCloudPreviewPortHook(target: Window): void {
  target.cmuxAcpmuxCloudPreviewPort = (value) => void addCloudPreviewPort(value);
}
if (typeof window !== "undefined") installCloudPreviewPortHook(window);
