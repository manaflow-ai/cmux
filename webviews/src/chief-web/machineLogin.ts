import { signInURL, type LoginAgent, type LoginStart } from "../agent-session/acpmux/cloudAgentLogin";
import { isPageHidden, onPageVisibilityChange } from "../ui/visibleInterval";
import { ExpiredSession } from "./wire";

export type MachineLoginStatus =
  | { waiting: true; harness: LoginAgent; login: LoginStart | null }
  | { signedIn: true; resumed: true };
export type MachineLoginFinish = { signedIn: false } | { signedIn: true; resumed: true };
export interface MachineLoginApi {
  status(run: string, signal: AbortSignal): Promise<MachineLoginStatus>;
  start(run: string, signal: AbortSignal): Promise<LoginStart>;
  finish(run: string, loginId: string, code: string | undefined, signal: AbortSignal): Promise<MachineLoginFinish>;
  cancel(run: string, loginId: string, signal: AbortSignal): Promise<void>;
}
export class MachineLoginError extends Error {
  constructor(
    readonly status: number,
    readonly code?: string,
  ) {
    // Provider errors and submitted codes never become displayed or logged error text.
    super("Machine sign-in failed");
    this.name = "MachineLoginError";
  }
}
const object = (value: unknown): value is Record<string, unknown> =>
  !!value && typeof value === "object" && !Array.isArray(value);
const RUN_ID_RE = /^run_[0-9]{1,15}$/;
const NOOP = () => {};
const NOOP_UNDEF = () => undefined;
const JSON_HEADERS = { "Content-Type": "application/json" };
const invalid = () => new MachineLoginError(502);
function loginOf(value: unknown): LoginStart {
  if (!object(value)) throw invalid();
  const url = signInURL(value.url);
  const loginId = value.loginId;
  if (
    !url ||
    typeof loginId !== "string" ||
    !loginId.trim() ||
    loginId.includes("\r") ||
    loginId.includes("\n") ||
    loginId.includes("\0") ||
    typeof value.needsCode !== "boolean" ||
    (value.userCode !== undefined && typeof value.userCode !== "string") ||
    (value.expiresAtMs !== undefined && (typeof value.expiresAtMs !== "number" || !Number.isFinite(value.expiresAtMs)))
  )
    throw invalid();
  const out: LoginStart = { loginId, url, needsCode: value.needsCode };
  if (typeof value.userCode === "string") out.userCode = value.userCode;
  if (typeof value.expiresAtMs === "number") out.expiresAtMs = value.expiresAtMs;
  return out;
}
async function request(run: string, signal: AbortSignal, body?: Record<string, unknown>): Promise<unknown> {
  if (!RUN_ID_RE.test(run)) throw new MachineLoginError(400, "validation.invalid");
  const controller = new AbortController();
  // Codex device approval may legitimately take sixteen minutes. Other calls remain short.
  const timeoutMs = body?.action === "finish" ? 17 * 60_000 : 30_000;
  const start = Date.now();
  let done = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let unsubscribe = NOOP;
  const finish = () => {
    if (done) return;
    done = true;
    timer = undefined;
    unsubscribe();
    controller.abort();
  };
  const arm = (now = Date.now()) => {
    if (done || timer !== undefined || isPageHidden()) return;
    const remaining = Math.max(0, timeoutMs - Math.max(0, now - start));
    if (remaining === 0) {
      finish();
      return;
    }
    // timeout: abort stalled machine-login request after deadline while visible (hibernates while hidden)
    timer = setTimeout(() => {
      timer = undefined;
      if (!done && !isPageHidden()) finish();
    }, remaining);
  };
  arm(start);
  if (!done) {
    unsubscribe = onPageVisibilityChange((hidden) => {
      if (hidden) {
        if (timer !== undefined) {
          clearTimeout(timer);
          timer = undefined;
        }
        return;
      }
      arm();
    });
  }
  try {
    const init: RequestInit = {
      method: body ? "POST" : "GET",
      credentials: "include",
      cache: "no-store",
      referrerPolicy: "no-referrer",
      signal: AbortSignal.any([signal, controller.signal]),
    };
    if (body) {
      init.headers = JSON_HEADERS;
      init.body = JSON.stringify(body);
    }
    const response = await fetch(`/v1/chief/machine-login/${run}`, init);
    if (response.status === 401) throw new ExpiredSession();
    const envelope: unknown = await response.json().catch(NOOP_UNDEF);
    if (!response.ok || !object(envelope) || envelope.ok !== true) {
      const error = object(envelope) && object(envelope.error) ? envelope.error : undefined;
      throw new MachineLoginError(
        response.ok ? 502 : response.status,
        typeof error?.code === "string" ? error.code : undefined,
      );
    }
    return envelope.value;
  } finally {
    done = true;
    unsubscribe();
    if (timer !== undefined) {
      clearTimeout(timer);
      timer = undefined;
    }
  }
}
export const machineLoginApi: MachineLoginApi = {
  async status(run, signal) {
    const value = await request(run, signal);
    if (!object(value)) throw invalid();
    if (value.signedIn === true && value.resumed === true) return { signedIn: true, resumed: true };
    if (value.waiting === true && (value.harness === "claude" || value.harness === "codex"))
      return {
        waiting: true,
        harness: value.harness,
        login: value.login === null ? null : loginOf(value.login),
      };
    throw invalid();
  },
  async start(run, signal) {
    return loginOf(await request(run, signal, { action: "start" }));
  },
  async finish(run, loginId, code, signal) {
    const payload: Record<string, unknown> = { action: "finish", loginId };
    if (code) payload.code = code;
    const value = await request(run, signal, payload);
    if (object(value) && value.signedIn === false) return { signedIn: false };
    if (object(value) && value.signedIn === true && value.resumed === true) return { signedIn: true, resumed: true };
    throw invalid();
  },
  async cancel(run, loginId, signal) {
    const value = await request(run, signal, { action: "cancel", loginId });
    if (!object(value) || value.cancelled !== true) throw invalid();
  },
};
