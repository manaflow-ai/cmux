import type { DevicePollError, DevicePollResponse, DeviceStartResponse } from "../../protocol/src/ext/auth.ts";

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
