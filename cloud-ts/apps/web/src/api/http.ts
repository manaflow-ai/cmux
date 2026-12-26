import { useEffect, useReducer } from "react";
import { TEAM_HEADER } from "@cloud-ts/protocol/ext/auth";
import { HOSTED } from "../mode.ts";
import { scopeTeam, scopeUser } from "../scope.ts";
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

/** The host's answer when its cookie is not of the account this page was opened for. */
const OTHER_ACCOUNT = "cloud_web.other_account";
let askWho: (() => Promise<boolean>) | null = null;
/** `f` asks who is signed in now. It answers true when this page is over: it starts again, or shows the sign-in. */
export function setAccountCheck(f: (() => Promise<boolean>) | null) {
  askWho = f;
}
/** A socket was refused or dropped. A browser does not say why, and another account can be the reason. */
export const doubtAccount = (): void => void askWho?.();

/**
 * What every answer of the API goes through. A 401 ends the session. Another account's cookie makes
 * the page ask who is signed in; when that ends the page, the answer never comes, so nothing shows
 * it as an error and nothing asks again.
 */
export async function checked(r: Response): Promise<Response> {
  if (r.status === 401) onUnauthorized?.();
  if (HOSTED && r.status === 409 && askWho) {
    const said = (await r.clone().json().catch(() => null)) as { code?: unknown } | null;
    if (said?.code === OTHER_ACCOUNT && (await askWho())) return new Promise<never>(() => {});
  }
  return r;
}

/** Who asks: the team and the account for the hosted app, whose cookie says the rest; the saved credential for the local one. */
function askHeaders(): Record<string, string> {
  if (HOSTED) {
    const team = scopeTeam();
    const user = scopeUser();
    return { ...(team ? { [TEAM_HEADER]: team } : {}), ...(user ? { "x-cmux-web-user": user } : {}) };
  }
  const t = token();
  return t ? { authorization: `Bearer ${t}` } : {};
}

/** `fetch` for this app's own API. */
export async function apiFetch(path: string, init: Omit<RequestInit, "headers"> & { headers?: Record<string, string> } = {}): Promise<Response> {
  return checked(await fetch(path, { ...init, headers: { ...init.headers, ...askHeaders() } }));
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
  // A proxy's error page is not a message: its HTML must not be shown as one.
  const error = said?.error ?? ((/^\s*</.test(text) ? `The server answered ${r.status}.` : text.slice(0, 200)) || r.statusText);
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
