import type { DevicePollError, DevicePollResponse, DeviceStartResponse, SessionResponse } from "@cloud-ts/protocol/ext/auth";
import { TEAM_HEADER } from "@cloud-ts/protocol/ext/auth";
import { CloudClient, CloudError } from "./index.ts";

// CLI sign-in: ask for a code, show it, poll until the person approves it in a browser.

export type DeviceSignInOpts = {
  baseUrl: string;
  clientName?: string;
  /** Show the person the code and the page to open (and open a browser if you can). */
  onCode: (c: { userCode: string; verificationUrl: string; expiresInSec: number }) => void;
  fetch?: typeof fetch;
  signal?: AbortSignal;
  /** Poll interval override in ms (default: what the server asks for). */
  intervalMs?: number;
};

export class SignInError extends Error {
  constructor(readonly code: DevicePollError | "aborted" | "failed") {
    super(code === "access_denied" ? "sign-in was denied" : code === "expired_token" ? "the code expired" : `sign-in ${code}`);
  }
}

/** Resolves with an API token (send it as `Authorization: Bearer`) once the person approves. */
export async function deviceSignIn(o: DeviceSignInOpts): Promise<DevicePollResponse> {
  const f = o.fetch ?? fetch;
  const post = (path: string, body: unknown) =>
    f(`${o.baseUrl}${path}`, { method: "POST", headers: { "content-type": "application/json" }, body: JSON.stringify(body), signal: o.signal });
  const started = await post("/v1/auth/device", { clientName: o.clientName });
  if (!started.ok) throw new SignInError("failed");
  const d = (await started.json()) as DeviceStartResponse;
  o.onCode({ userCode: d.userCode, verificationUrl: d.verificationUrl, expiresInSec: d.expiresInSec });
  const wait = o.intervalMs ?? d.intervalSec * 1000;
  const end = Date.now() + d.expiresInSec * 1000;
  while (Date.now() < end) {
    await new Promise((r) => setTimeout(r, wait));
    if (o.signal?.aborted) throw new SignInError("aborted");
    const r = await post("/v1/auth/device/token", { deviceCode: d.deviceCode });
    const j = (await r.json().catch(() => ({}))) as DevicePollResponse & { error?: DevicePollError };
    if (r.ok) return j;
    if (j.error !== "authorization_pending") throw new SignInError(j.error ?? "failed");
  }
  throw new SignInError("expired_token");
}

export type PasswordSession = SessionResponse & {
  /** Calls the API as the signed-in person; `team` (an id) acts in another of their teams. */
  client(team?: string): CloudClient;
  /** Signs the session out on the server. */
  end(): Promise<void>;
};

/**
 * Signs in (or up) with an email and password and keeps the web session's cookie in memory.
 * Some calls need the person and not a token acting for them: making a team, minting a token,
 * approving a device code. Throws CloudError with the server's status and message.
 */
export async function passwordSession(o: {
  baseUrl: string;
  email: string;
  password: string;
  signup?: boolean;
  name?: string;
  fetch?: typeof fetch;
}): Promise<PasswordSession> {
  const f = o.fetch ?? fetch;
  const r = await f(`${o.baseUrl}/v1/auth/${o.signup ? "signup" : "login"}`, {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ email: o.email, password: o.password, ...(o.signup && o.name ? { name: o.name } : {}) }),
  });
  const j = (await r.json().catch(() => ({}))) as SessionResponse & { error?: string };
  if (!r.ok) throw new CloudError(r.status, j.error ?? r.statusText);
  const cookie = (r.headers.getSetCookie?.() ?? [r.headers.get("set-cookie") ?? ""]).map((c) => c.split(";")[0]!.trim()).find((c) => c.includes("=") && !c.endsWith("="));
  if (!cookie) throw new CloudError(502, "the server sent no session");
  const withCookie = (team?: string) =>
    ((input: string | URL | Request, init?: RequestInit) => {
      const headers = new Headers(init?.headers);
      headers.set("cookie", cookie);
      if (team) headers.set(TEAM_HEADER, team);
      return f(input, { ...init, headers });
    }) as typeof fetch;
  return {
    user: j.user,
    team: j.team,
    client: (team) => new CloudClient({ baseUrl: o.baseUrl, fetch: withCookie(team) }),
    end: async () => void (await withCookie()(`${o.baseUrl}/v1/auth/logout`, { method: "POST" }).catch(() => {})),
  };
}
