import { useEffect, useReducer } from "react";
import { TEAM_HEADER } from "@cloud-ts/protocol/ext/auth";
import { HOSTED } from "../mode.ts";
import { scopeTeam } from "../scope.ts";
import { setToken, token } from "./credential.ts";

// The web app's HTTP access. Every area (accounts, GitHub, usage, …) has a small typed module
// beside this one. A route that is not on the server yet answers 404; that becomes
// `unavailable`, which pages show as a plain "not available on this server" state, so the app
// works against any mix of merged workstreams.

export { setToken, token };

export type Result<T> =
  | { ok: true; data: T }
  | {
      ok: false;
      status: number;
      error: string;
      unavailable: boolean;
      unauthorized: boolean;
      /** The refusal's code, when the server named one (refusal.ts). */
      code?: string;
    };

let onUnauthorized: (() => void) | null = null;
export function setUnauthorizedHandler(f: (() => void) | null) {
  onUnauthorized = f;
}

/** Who asks: the team for the hosted app, whose cookie says the rest; the saved credential for the local one. */
function askHeaders(): Record<string, string> {
  if (HOSTED) {
    const team = scopeTeam();
    return team ? { [TEAM_HEADER]: team } : {};
  }
  const t = token();
  return t ? { authorization: `Bearer ${t}` } : {};
}

/** `fetch` for this app's own API. */
export async function apiFetch(path: string, init: Omit<RequestInit, "headers"> & { headers?: Record<string, string> } = {}): Promise<Response> {
  const r = await fetch(path, { ...init, headers: { ...init.headers, ...askHeaders() } });
  if (r.status === 401) onUnauthorized?.();
  return r;
}

export async function request<T>(method: string, path: string, body?: unknown): Promise<Result<T>> {
  let r: Response;
  try {
    r = await apiFetch(path, body === undefined ? { method } : { method, headers: { "content-type": "application/json" }, body: JSON.stringify(body) });
  } catch (e) {
    return { ok: false, status: 0, error: (e as Error).message || "The server did not answer", unavailable: false, unauthorized: false };
  }
  const text = await r.text();
  let j: unknown;
  try {
    j = text ? JSON.parse(text) : {};
  } catch {
    j = undefined;
  }
  if (r.ok && j !== undefined) return { ok: true, data: j as T };
  const said = j as { error?: string; code?: unknown } | undefined;
  const error = said?.error ?? (text.slice(0, 200) || r.statusText);
  // A missing route answers plain "not found"; a missing record answers JSON from its feature.
  const unavailable = r.status === 501 || r.status === 405 || (r.status === 404 && (j === undefined || error.startsWith("unknown action")));
  return { ok: false, status: r.status, error, unavailable, unauthorized: r.status === 401, ...(typeof said?.code === "string" ? { code: said.code } : {}) };
}

export const get = <T>(path: string) => request<T>("GET", path);
export const post = <T>(path: string, body?: unknown) => request<T>("POST", path, body ?? {});
export const put = <T>(path: string, body?: unknown) => request<T>("PUT", path, body ?? {});
export const patch = <T>(path: string, body?: unknown) => request<T>("PATCH", path, body ?? {});
export const del = <T>(path: string) => request<T>("DELETE", path);

// ---------- a tiny stale-while-revalidate cache for page data ----------

type Entry = { result?: Result<unknown>; at: number; loading: boolean; listeners: Set<() => void> };
const entries = new Map<string, Entry>();

function entry(key: string): Entry {
  let e = entries.get(key);
  if (!e) entries.set(key, (e = { at: 0, loading: false, listeners: new Set() }));
  return e;
}

async function load(key: string, loader: () => Promise<Result<unknown>>) {
  const e = entry(key);
  if (e.loading) return;
  e.loading = true;
  const result = await loader();
  e.loading = false;
  e.result = result;
  e.at = Date.now();
  for (const l of e.listeners) l();
}

/** Marks cached data stale and reloads it wherever it is on screen. */
export function invalidate(prefix: string) {
  for (const [key, e] of entries) {
    if (!key.startsWith(prefix)) continue;
    e.at = 0;
    for (const l of e.listeners) l();
  }
}

export type Resource<T> = { data?: T; error?: string; code?: string; unavailable: boolean; loading: boolean; reload: () => void };

/**
 * Page data by key. A revisit paints the last answer at once and refreshes behind it. The
 * shell never waits on this: a page renders its frame first and fills in.
 */
export function useResource<T>(key: string | null, loader: () => Promise<Result<T>>, maxAgeMs = 5_000): Resource<T> {
  const [, bump] = useReducer((n: number) => n + 1, 0);
  useEffect(() => {
    if (!key) return;
    const e = entry(key);
    const check = () => {
      if (Date.now() - e.at > maxAgeMs) void load(key, loader);
      bump();
    };
    e.listeners.add(check);
    check();
    return () => void e.listeners.delete(check);
    // The loader is identified by its key.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [key, maxAgeMs]);
  const e = key ? entries.get(key) : undefined;
  const r = e?.result as Result<T> | undefined;
  return {
    data: r?.ok ? r.data : undefined,
    error: r && !r.ok && !r.unavailable ? r.error : undefined,
    code: r && !r.ok ? r.code : undefined,
    unavailable: !!r && !r.ok && r.unavailable,
    loading: !r,
    reload: () => key && void load(key, loader),
  };
}
