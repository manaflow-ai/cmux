// How a background command's row (the composer hat, Session Info, summary card, or transcript) opens
// it rendered: the chat's Background tasks panel (BackgroundTasksPanel.tsx), directly in that
// command's Background Task Output view (BackgroundTaskOutputView.tsx), instead of spawning bare
// terminal tabs. Explicit "Open in terminal" stays inside the output view.
//
// The panel is usually another page: the chat's Background tasks tab on its right (backgroundPane.ts),
// which the app only opens or focuses and tells nothing more. So the command to open travels as a
// request in localStorage, the way a chat's presentation reaches its other panes
// (conversation/presentation.ts): the panel's page reads it when it loads (a tab just opened) and on
// the `storage` event (a tab already open); the page that asked hears it at once (a panel kept in its
// own column). A request is stamped with its time: one older than `FOCUS_FRESH_MS` when a panel
// first draws is history (a panel opened later from the ⋯ menu), never acted on.
import { createContext, useEffect, useSyncExternalStore } from "react";
import { isPageHidden, onPageVisibilityChange } from "../../../ui/visibleInterval";

/// What identifies a background command to open in the Background Task Output view: a tool call id,
/// or a structured target carrying toolCallId, processId, and/or task id so daemon-owned or
/// transcript-less commands focus cleanly too.
export type BackgroundTaskTarget = string | { toolCallId?: string; processId?: string; id?: string };

/// Opens the panel on the command identified by `target`. App.tsx provides it; unset (the gallery,
/// Quick Chat), a row falls back to what it opened before.
export const OpenBackgroundTasks = createContext<((target: BackgroundTaskTarget) => void) | undefined>(undefined);

/// A request to open the panel on one command: its chat, its identifiers, and when.
export type BackgroundFocus = {
  sessionId: string;
  toolCallId?: string;
  processId?: string;
  taskId?: string;
  at: number;
};

/// How old a request may be when a panel first draws and still opens it: a just-opened tab loads
/// within this.
export const FOCUS_FRESH_MS = 30_000;

const KEY = "cmux.acpmux.backgroundFocus";
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;

const optionalString = (value: unknown) => (typeof value === "string" && value.length > 0 ? value : undefined);

const parse = (raw: string | null | undefined): BackgroundFocus | undefined => {
  if (!raw) return undefined;
  try {
    const value = JSON.parse(raw) as Partial<BackgroundFocus>;
    if (typeof value.sessionId !== "string" || typeof value.at !== "number") return undefined;
    const toolCallId = optionalString(value.toolCallId);
    const processId = optionalString(value.processId);
    const taskId = optionalString(value.taskId);
    if (!toolCallId && !processId && !taskId) return undefined;
    const out: BackgroundFocus = { sessionId: value.sessionId, at: value.at };
    if (toolCallId) out.toolCallId = toolCallId;
    if (processId) out.processId = processId;
    if (taskId) out.taskId = taskId;
    return out;
  } catch {
    return undefined;
  }
};

let cachedRaw: string | null | undefined;
let cachedParsed: BackgroundFocus | undefined;

const stored = () => {
  try {
    const raw = globalThis.localStorage?.getItem(KEY) ?? null;
    if (raw === cachedRaw) return cachedParsed;
    cachedRaw = raw;
    cachedParsed = parse(raw);
    return cachedParsed;
  } catch {
    return undefined;
  }
};

let current = stored();

const notify = () => {
  if (listeners.size === 0) return;
  listenersSnapshot ??= Array.from(listeners);
  const snapshot = listenersSnapshot;
  for (let i = 0; i < snapshot.length; i += 1) snapshot[i]!();
};

/// Whether a background task matches a focus request (by tool call id, process id, or task id).
export function matchesBackgroundFocus(
  task: { id: string; toolCallId?: string; processId?: string },
  focus: Pick<BackgroundFocus, "toolCallId" | "processId" | "taskId"> | undefined,
): boolean {
  if (!focus) return false;
  if (focus.toolCallId && task.toolCallId === focus.toolCallId) return true;
  if (focus.processId && (task.processId === focus.processId || task.id === focus.processId)) return true;
  if (focus.taskId && (task.id === focus.taskId || task.processId === focus.taskId || task.toolCallId === focus.taskId))
    return true;
  return false;
}

/// Asks the chat's panel, in this page or another, to open on `target`'s command.
export function requestBackgroundFocus(sessionId: string, target: BackgroundTaskTarget, at = Date.now()) {
  const toolCallId = typeof target === "string" ? optionalString(target) : optionalString(target.toolCallId);
  const processId = typeof target === "string" ? undefined : optionalString(target.processId);
  const taskId = typeof target === "string" ? undefined : optionalString(target.id);
  if (!toolCallId && !processId && !taskId) return;
  // Two clicks in the same millisecond still read as two requests.
  const next: BackgroundFocus = {
    sessionId,
    at: Math.max(at, (current?.at ?? 0) + 1),
  };
  if (toolCallId) next.toolCallId = toolCallId;
  if (processId) next.processId = processId;
  if (taskId) next.taskId = taskId;
  current = next;
  try {
    const storage = globalThis.localStorage;
    if (storage) {
      const serialized = JSON.stringify(current);
      storage.setItem(KEY, serialized);
      cachedRaw = serialized;
      cachedParsed = current;
    }
  } catch {
    // Same-page listeners still hear it.
  }
  notify();
}

/// Pulls any newer focus request another page wrote to localStorage without dispatching a `storage`
/// event (for example across separate WKWebViews or while a prewarmed spare was parked). Returns true
/// when `current` advanced.
function refreshFromStorage(): boolean {
  const next = stored();
  if (!next || (current && next.at <= current.at)) return false;
  current = next;
  return true;
}

/// Re-reads the latest cross-page background command focus request and notifies mounted panels when
/// another page wrote a newer request. The App reveals the panel for each request (App.tsx), so a
/// panel needs no read of its own when its page is shown or focused.
export function syncBackgroundFocus(): BackgroundFocus | undefined {
  if (refreshFromStorage()) notify();
  return current;
}

const onStorage = (event: StorageEvent) => {
  if (event.key !== KEY && event.key !== null) return;
  const next = parse(event.newValue);
  if (event.key === KEY && (typeof event.newValue === "string" || event.newValue === null)) {
    cachedRaw = event.newValue;
    cachedParsed = next;
  } else {
    cachedRaw = undefined;
  }
  if (next && current && next.at <= current.at) return;
  current = next;
  notify();
};

let storageListening = false;
let stopStorageVisibility: (() => void) | undefined;

const attachStorage = () => {
  if (storageListening) return;
  storageListening = true;
  globalThis.addEventListener?.("storage", onStorage);
};

const detachStorage = () => {
  if (!storageListening) return;
  storageListening = false;
  globalThis.removeEventListener?.("storage", onStorage);
};

const subscribe = (listener: () => void) => {
  if (listeners.size === 0) {
    stopStorageVisibility = onPageVisibilityChange((hidden) => {
      if (hidden) {
        detachStorage();
      } else {
        attachStorage();
        syncBackgroundFocus();
      }
    });
    if (!isPageHidden()) attachStorage();
  }
  listeners.add(listener);
  listenersSnapshot = null;
  // Sync with anything another tab wrote before this page subscribed.
  refreshFromStorage();
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
    if (listeners.size === 0) {
      stopStorageVisibility?.();
      stopStorageVisibility = undefined;
      detachStorage();
    }
  };
};
const snapshot = () => current;

/// The latest request for chat `sessionId`'s panel, if any. It changes only on a request, so the page
/// draws again only then.
export function useBackgroundFocus(sessionId: string | undefined): BackgroundFocus | undefined {
  // Prewarmed spares subscribe while `sessionId` is undefined; re-check storage as soon as a panel
  // binds to a session so a focus written before adoption takes effect on the first frame.
  if (sessionId !== undefined) refreshFromStorage();
  useEffect(() => {
    if (sessionId !== undefined) syncBackgroundFocus();
  }, [sessionId]);
  const focus = useSyncExternalStore(subscribe, snapshot, snapshot);
  return focus && focus.sessionId === sessionId ? focus : undefined;
}
