// The approved plan's scope drift event (`planScopeDrift`, CmuxNextAgentPane): one edit area the
// person can resolve. The host keeps the source of truth and pushes a new value after each action;
// this store only makes an event that arrives before the composer mounts durable.
import { useCallback, useSyncExternalStore } from "react";

export type PlanScopeDrift = { sessionId: string; path: string; area: string };
/** Most settled session scopes and pending edit sets retained in O(1) LRU order; unresolved drift banners are never evicted or rescanned. */
export const MAX_PLAN_SCOPE_SESSIONS = 64;

type ScopeState = { scope: Set<string>; reported: Set<string>; drift?: PlanScopeDrift };
const states = new Map<string, ScopeState>();
/// Only settled (no active drift banner) session ids in LRU order (oldest first) so eviction is O(1).
const settledStates = new Set<string>();
const pendingEdits = new Map<string, Set<string>>();
const listeners = new Set<() => void>();
let listenersSnapshot: (() => void)[] | null = null;
const EMPTY_PATHS: string[] = [];
const LEADING_DOT_SLASH_RE = /^\.\//;
const TRAILING_SLASH_RE = /\/+$/;
const PLAN_FILE_RE = /(?:^|\/)\.claude\/plans\//;
const LEADING_SLASH_RE = /^\/+/;
const PLAN_SCOPE_TOKEN_RE =
  /(?:^|[\s(`'"*])((?:\/|\.\.?\/)?[A-Za-z0-9_.@-]+(?:\/[A-Za-z0-9_.@*~-]+)+\/?|[A-Za-z0-9_.@-]+\.[A-Za-z0-9_-]+)(?=$|[\s)`'"*,.:;])/g;
const TRAILING_GLOB_RE = /\/(?:\*\/?)+$/;

function syncStateRetention(sessionId: string, state: ScopeState): void {
  states.set(sessionId, state);
  settledStates.delete(sessionId);
  if (state.drift !== undefined) return;
  settledStates.add(sessionId);
  while (settledStates.size > MAX_PLAN_SCOPE_SESSIONS) {
    const oldest = settledStates.values().next().value!;
    settledStates.delete(oldest);
    states.delete(oldest);
  }
}

export function planScopeDriftStats(): { states: number; settledStates: number; pendingEdits: number } {
  return { states: states.size, settledStates: settledStates.size, pendingEdits: pendingEdits.size };
}

export function resetPlanScopeDriftForTest(): void {
  states.clear();
  settledStates.clear();
  pendingEdits.clear();
  notify();
}
const notify = () => {
  const size = listeners.size;
  if (size === 0) return;
  if (size === 1) {
    listeners.values().next().value!();
    return;
  }
  let snapshot = listenersSnapshot;
  if (snapshot === null) {
    snapshot = Array.from(listeners);
    listenersSnapshot = snapshot;
  }
  for (let i = 0; i < snapshot.length; i += 1) {
    const listener = snapshot[i]!;
    if (listeners.has(listener)) listener();
  }
};

function pathOf(value: unknown): string | undefined {
  if (typeof value !== "string") return undefined;
  const path = value.replaceAll("\\", "/").replace(LEADING_DOT_SLASH_RE, "").trim();
  return path && path !== "." ? path : undefined;
}

function inScope(path: string, scope: string): boolean {
  const normalizedScope =
    scope.length > 0 && scope.charCodeAt(scope.length - 1) === 47 ? scope.replace(TRAILING_SLASH_RE, "") : scope;
  if (path === normalizedScope || path.startsWith(`${normalizedScope}/`)) return true;
  return (
    !normalizedScope.startsWith("/") && (path.endsWith(`/${normalizedScope}`) || path.includes(`/${normalizedScope}/`))
  );
}

// Claude Code writes its plan here before it asks for approval: the plan's own file is never drift.
function isPlanFile(path: string): boolean {
  return PLAN_FILE_RE.test(path);
}

function areaOf(path: string): string {
  // Absolute ACP locations can have arbitrary workspace prefixes. Use their containing
  // directory as the stable area key so `/Users/a/repo/auth/x.rs` and `/Users/a/repo/auth/y.rs`
  // share one warning without collapsing every absolute location into `Users/`.
  if (path.startsWith("/")) {
    const slash = path.lastIndexOf("/");
    return slash > 0 ? `${path.slice(0, slash)}/` : path;
  }
  const relative = path.replace(LEADING_SLASH_RE, "");
  const slash = relative.indexOf("/");
  return slash < 0 ? relative : `${relative.slice(0, slash)}/`;
}

/** Extract likely file and directory paths from a plan while ignoring prose. */
export function planScopeFromMarkdown(markdown: string): string[] {
  if (!markdown) return [];
  const found = new Set<string>();
  PLAN_SCOPE_TOKEN_RE.lastIndex = 0;
  let match: RegExpExecArray | null;
  while ((match = PLAN_SCOPE_TOKEN_RE.exec(markdown)) !== null) {
    const path = pathOf(match[1]);
    if (!path || path.startsWith("http://") || path.startsWith("https://")) continue;
    found.add(path.replace(TRAILING_GLOB_RE, "/"));
  }
  return [...found];
}

export function approvePlan(sessionId: string, markdown: string | undefined): void {
  if (!sessionId || !markdown?.trim()) return;
  const scope = planScopeFromMarkdown(markdown);
  if (!scope.length) return;
  syncStateRetention(sessionId, { scope: new Set(scope), reported: new Set() });
  const edits = pendingEdits.get(sessionId);
  if (edits) {
    pendingEdits.delete(sessionId);
    observePlanEdit(sessionId, [...edits]);
  }
  notify();
}

export function clearPlanScope(sessionId: string | undefined): void {
  if (!sessionId) return;
  pendingEdits.delete(sessionId);
  settledStates.delete(sessionId);
  if (states.delete(sessionId)) notify();
}

/** Records edit paths even when the permission decision that approves a plan has not arrived yet. */
export function rememberPlanEdit(sessionId: string, paths: readonly string[]): void {
  if (!sessionId || !paths.length) return;
  if (states.has(sessionId)) {
    observePlanEdit(sessionId, paths);
    return;
  }
  const edits = pendingEdits.get(sessionId) ?? new Set<string>();
  for (const path of paths) {
    if (edits.size >= 128) break;
    const normalized = pathOf(path);
    if (normalized && !isPlanFile(normalized)) edits.add(normalized);
  }
  if (edits.size) {
    pendingEdits.delete(sessionId);
    pendingEdits.set(sessionId, edits);
    while (pendingEdits.size > MAX_PLAN_SCOPE_SESSIONS) {
      pendingEdits.delete(pendingEdits.keys().next().value!);
    }
  }
}

/** Notes an edit and returns the first new out-of-scope area. */
export function observePlanEdit(sessionId: string, paths: readonly string[]): PlanScopeDrift | undefined {
  const state = states.get(sessionId);
  if (!state) return undefined;
  syncStateRetention(sessionId, state);
  // One edit names one file, often twice (relative and absolute): any spelling in scope covers it.
  let firstUnreportedPath: string | undefined;
  let firstUnreportedArea: string | undefined;
  for (let i = 0; i < paths.length; i += 1) {
    const path = pathOf(paths[i]);
    if (!path || isPlanFile(path)) continue;
    for (const scope of state.scope) {
      if (inScope(path, scope)) return undefined;
    }
    if (firstUnreportedPath === undefined) {
      const area = areaOf(path);
      if (!state.reported.has(area)) {
        firstUnreportedPath = path;
        firstUnreportedArea = area;
      }
    }
  }
  if (firstUnreportedPath !== undefined && firstUnreportedArea !== undefined) {
    state.reported.add(firstUnreportedArea);
    state.drift = { sessionId, path: firstUnreportedPath, area: firstUnreportedArea };
    settledStates.delete(sessionId);
    notify();
    return state.drift;
  }
  return undefined;
}

/** Paths named by an ACP edit call, preferring the agent's relative spelling for the banner. */
function addEditPath(paths: string[], candidate: unknown): void {
  const path = pathOf(candidate);
  if (path && !paths.includes(path)) paths.push(path);
}

export function editPaths(update: unknown): string[] {
  if (!update || typeof update !== "object") return EMPTY_PATHS;
  const value = update as Record<string, unknown>;
  const paths: string[] = [];
  const locations = value.locations;
  if (Array.isArray(locations)) {
    for (let i = 0; i < locations.length; i += 1) {
      const location = locations[i];
      if (location && typeof location === "object") addEditPath(paths, (location as Record<string, unknown>).path);
    }
  }
  const content = value.content;
  if (Array.isArray(content)) {
    for (let i = 0; i < content.length; i += 1) {
      const item = content[i];
      if (item && typeof item === "object" && (item as Record<string, unknown>).type === "diff")
        addEditPath(paths, (item as Record<string, unknown>).path);
    }
  }
  const rawInput = value.rawInput;
  if (rawInput && typeof rawInput === "object") addEditPath(paths, (rawInput as Record<string, unknown>).file_path);
  return paths;
}

export function keepPlanScopeArea(sessionId: string, area: string): void {
  const state = states.get(sessionId);
  if (!state || !area) return;
  state.scope.add(area.endsWith("/") ? area : `${area}/`);
  state.drift = undefined;
  syncStateRetention(sessionId, state);
  notify();
}

export function dismissPlanScopeDrift(sessionId: string): void {
  const state = states.get(sessionId);
  if (state?.drift) {
    state.drift = undefined;
    syncStateRetention(sessionId, state);
    notify();
  }
}

export function currentPlanScopeDrift(sessionId?: string): PlanScopeDrift | undefined {
  return sessionId ? states.get(sessionId)?.drift : undefined;
}

function subscribe(listener: () => void): () => void {
  listeners.add(listener);
  listenersSnapshot = null;
  return () => {
    if (listeners.delete(listener)) listenersSnapshot = null;
  };
}

export function usePlanScopeDrift(sessionId?: string): PlanScopeDrift | undefined {
  const read = useCallback(() => currentPlanScopeDrift(sessionId), [sessionId]);
  return useSyncExternalStore(subscribe, read, read);
}

/** Native host pushes remain supported for replay/adoption. */
export function setPlanScopeDrift(value: unknown): void {
  if (!value || typeof value !== "object") return;
  const { sessionId, path, area } = value as Record<string, unknown>;
  if (typeof sessionId !== "string" || typeof path !== "string" || typeof area !== "string") return;
  const state = states.get(sessionId) ?? { scope: new Set<string>(), reported: new Set<string>() };
  state.drift = { sessionId, path, area };
  syncStateRetention(sessionId, state);
  notify();
}
