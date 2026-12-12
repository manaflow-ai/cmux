import type { Env } from "./env";

export const ICE_TTL_S = 3600;
/** Deadline for the platform's ICE answer before the hub falls back. */
export const PLATFORM_TURN_TIMEOUT_MS = 4500;

export interface IceServer {
  urls: string[];
  username?: string;
  credential?: string;
}

/** Where the cmux relay ICE comes from (var `TURN_SOURCE`). Unknown or missing: `local`. */
export type TurnSource = "local" | "platform-first" | "platform";

export function turnSource(env: Env): TurnSource {
  const v = env.TURN_SOURCE?.trim();
  return v === "platform-first" || v === "platform" ? v : "local";
}

/**
 * The cmux relay ICE servers for a session (TTL 1 h). cmux-platform runs the one
 * TURN minter; the hub asks it (`POST /v1/relay/ice-servers`) and keeps its own
 * mint only as the fallback until that is removed:
 * - `local`: the hub mints itself (mintLocalTurn).
 * - `platform-first`: ask the platform; on a non-200, a timeout, a bad body or an
 *   empty list, warn and mint locally (which is [] without TURN_KEY_*, also logged).
 * - `platform`: the platform only, [] on any failure.
 * Before all of these: when TURN_SELF_URLS has a URL whose relay has a secret and TURN_SELF_ACCOUNTS
 *   names the user (or is `*`), the hub mints for our own relay (selfTurn) and calls neither
 *   Cloudflare nor the platform.
 * Without the DEVICE_HUB_TURN_TOKEN secret or PLATFORM_TURN_ORIGIN, every mode
 * behaves as `local`. Returns [] when nothing answers; the app then uses direct
 * paths and the user's own relays.
 */
export async function mintTurn(env: Env, opts: { timeoutMs?: number; now?: number; userId?: string } = {}): Promise<IceServer[]> {
  const own = selfTurnFor(env, opts.userId) ? await selfTurn(env, ICE_TTL_S, opts.now) : undefined;
  if (own) return own;
  const source = turnSource(env);
  const origin = platformOrigin(env.PLATFORM_TURN_ORIGIN);
  if (source === "local" || !env.DEVICE_HUB_TURN_TOKEN || !origin) return mintLocalTurn(env);
  const result = await platformTurn(origin, env.DEVICE_HUB_TURN_TOKEN, opts.timeoutMs ?? PLATFORM_TURN_TIMEOUT_MS);
  if (Array.isArray(result)) return result;
  // One string per line (`relay mint: <what> (<reason>)`) so device-hub-logs.py can print it beside
  // the `relay entitlement` lines: a paid session with no relay then names its cause in the logs.
  console.warn(`relay mint: platform failed (${result.reason})`);
  if (source === "platform") return [];
  return mintLocalTurn(env);
}

/** Whether USER_ID is one TURN_SELF_ACCOUNTS names (`*`: every user; empty or unset: nobody). */
export function selfTurnFor(env: Env, userId: string | undefined): boolean {
  const names = (env.TURN_SELF_ACCOUNTS ?? "").split(",").map((a) => a.trim()).filter(Boolean);
  return names.includes("*") || (!!userId && names.includes(userId));
}

/**
 * The Worker secret that holds HOST's own-relay secret: `TURN_SELF_SECRET_` plus the host
 * uppercased, every non-alphanumeric as `_` (relay-a.example.net:
 * TURN_SELF_SECRET_RELAY_A_EXAMPLE_NET). One secret per relay, so each relay keeps the
 * secret it generated and adding a region puts one new name without touching the others (a
 * Worker secret cannot be read back, so one JSON of every relay would have to be rewritten whole).
 */
export function selfTurnSecretName(host: string): string {
  return `TURN_SELF_SECRET_${host.toUpperCase().replace(/[^A-Z0-9]/g, "_")}`;
}

/** The host of a turn:/turns: URL (`turns:h:443?transport=tcp`, `turn:[::1]:3478`), lowercased. */
export function turnUrlHost(url: string): string {
  const rest = url.replace(/^turns?:/, "").split("?")[0] ?? "";
  const v6 = /^\[([^\]]+)\]/.exec(rest);
  return (v6 ? v6[1]! : rest.split(":")[0]!).toLowerCase();
}

/** HOST's own-relay secret: its per-relay secret, else TURN_SELF_SECRET, else none. */
export function selfTurnSecret(env: Env, host: string): string | undefined {
  const own = (env as unknown as Record<string, unknown>)[selfTurnSecretName(host)];
  return (typeof own === "string" && own) || env.TURN_SELF_SECRET || undefined;
}

/** The accepted own-relay URLs (turn:/turns: whose host has a secret), or undefined when none is. */
export function selfTurnUrls(env: Env): string[] | undefined {
  const urls = (env.TURN_SELF_URLS ?? "").split(",").map((u) => u.trim())
    .filter((u) => /^turns?:/.test(u) && !!selfTurnSecret(env, turnUrlHost(u)));
  return urls.length ? urls : undefined;
}

/**
 * Our own TURN relays (RFD 0088; eturnal `credentials: ephemeral`, coturn `use-auth-secret`):
 * the TURN REST scheme, the same as cmux-next-ios/backend/src/ice.ts `selfTurn`. Username
 * `<expiry unix s>:cmux`, credential base64 HMAC-SHA1 of it under the relay's secret, so the
 * mint is a local computation with no Cloudflare key and no platform call. One ICE server per
 * secret, in TURN_SELF_URLS order: each relay checks the credential under its own secret
 * (selfTurnSecret). A URL whose host has no secret is dropped. Off (undefined) when no URL is left.
 */
export async function selfTurn(env: Env, ttl: number, now = Date.now()): Promise<IceServer[] | undefined> {
  const urls = selfTurnUrls(env);
  if (!urls) return undefined;
  const groups = new Map<string, string[]>();
  for (const u of urls) {
    const secret = selfTurnSecret(env, turnUrlHost(u))!;
    const group = groups.get(secret);
    if (group) group.push(u);
    else groups.set(secret, [u]);
  }
  const username = `${Math.floor(now / 1000) + ttl}:cmux`;
  const enc = new TextEncoder();
  const out: IceServer[] = [];
  for (const [secret, group] of groups) {
    const key = await crypto.subtle.importKey("raw", enc.encode(secret), { name: "HMAC", hash: "SHA-1" }, false, ["sign"]);
    const sig = new Uint8Array(await crypto.subtle.sign("HMAC", key, enc.encode(username)));
    out.push({ urls: group, username, credential: btoa(String.fromCharCode(...sig)) });
  }
  return out;
}

function platformOrigin(value: string | undefined): string | null {
  if (!value) return null;
  try {
    const u = new URL(value.trim());
    return u.protocol === "https:" ? u.origin : null;
  } catch {
    return null;
  }
}

async function platformTurn(origin: string, token: string, timeoutMs: number): Promise<IceServer[] | { reason: string }> {
  let res: Response;
  try {
    res = await fetch(`${origin}/v1/relay/ice-servers`, {
      method: "POST",
      headers: { authorization: `Bearer ${token}`, "content-type": "application/json" },
      body: JSON.stringify({ ttlSeconds: ICE_TTL_S }),
      signal: AbortSignal.timeout(timeoutMs),
    });
  } catch (err) {
    const name = err instanceof Error ? err.name : "";
    return { reason: name === "TimeoutError" || name === "AbortError" ? "timeout" : "network" };
  }
  if (res.status !== 200) {
    let code = "";
    try {
      const b = (await res.json()) as { error?: unknown };
      if (typeof b?.error === "string") code = ` ${b.error.slice(0, 64)}`;
    } catch {
      // Not JSON; the status says enough.
    }
    return { reason: `status ${res.status}${code}` };
  }
  let body: unknown;
  try {
    body = await res.json();
  } catch {
    return { reason: "bad body" };
  }
  const ice = parsePlatformIce(body);
  if (!ice) return { reason: "bad body" };
  if (ice.length === 0) return { reason: "empty ice" };
  return ice;
}

/** `{ice: [{urls: string[], username?: string, credential?: string}]}`, strictly; null otherwise. */
export function parsePlatformIce(body: unknown): IceServer[] | null {
  if (!body || typeof body !== "object") return null;
  const list = (body as { ice?: unknown }).ice;
  if (!Array.isArray(list)) return null;
  const out: IceServer[] = [];
  for (const item of list) {
    if (!item || typeof item !== "object" || Array.isArray(item)) return null;
    const s = item as Record<string, unknown>;
    if (!Array.isArray(s.urls) || s.urls.length === 0 || !s.urls.every((u) => typeof u === "string" && u.length > 0)) return null;
    if (s.username !== undefined && typeof s.username !== "string") return null;
    if (s.credential !== undefined && typeof s.credential !== "string") return null;
    const server: IceServer = { urls: [...(s.urls as string[])] };
    if (typeof s.username === "string") server.username = s.username;
    if (typeof s.credential === "string") server.credential = s.credential;
    out.push(server);
  }
  return out;
}

/**
 * The hub's own mint: Cloudflare Realtime TURN credentials (TTL 1 h). The
 * fallback while the platform minter rolls out. Returns [] when TURN_KEY_ID /
 * TURN_KEY_API_TOKEN are not configured or the API fails.
 */
export async function mintLocalTurn(env: Env): Promise<IceServer[]> {
  if (!env.TURN_KEY_ID || !env.TURN_KEY_API_TOKEN) {
    console.warn("relay mint: none (no local key)");
    return [];
  }
  try {
    const res = await fetch(`https://rtc.live.cloudflare.com/v1/turn/keys/${encodeURIComponent(env.TURN_KEY_ID)}/credentials/generate-ice-servers`, {
      method: "POST",
      headers: { authorization: `Bearer ${env.TURN_KEY_API_TOKEN}`, "content-type": "application/json" },
      body: JSON.stringify({ ttl: ICE_TTL_S }),
    });
    if (!res.ok) throw new Error(`turn ${res.status}`);
    const body = (await res.json()) as { iceServers?: unknown };
    const list = Array.isArray(body.iceServers) ? body.iceServers : body.iceServers ? [body.iceServers] : [];
    const out: IceServer[] = [];
    for (const item of list) {
      if (!item || typeof item !== "object") continue;
      const s = item as Record<string, unknown>;
      const urls = (Array.isArray(s.urls) ? s.urls : [s.urls]).filter((u): u is string => typeof u === "string");
      if (urls.length === 0) continue;
      const server: IceServer = { urls };
      if (typeof s.username === "string") server.username = s.username;
      if (typeof s.credential === "string") server.credential = s.credential;
      out.push(server);
    }
    return out;
  } catch (err) {
    console.error(`relay mint: local failed (${err instanceof Error ? err.message : String(err)})`);
    return [];
  }
}
