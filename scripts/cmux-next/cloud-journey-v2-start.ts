// The journey's start through Cloud v2 (cloud-ts/server/control, served by the cmux-platform Worker under
// /v1/cloud/v2): ask for the warm standby (POST /v1/prewarm), wait for it, then start a chat (POST /v1/threads),
// which takes that standby (control.ts place: a feature's placeThread for a paused one, claimPooled for one that
// runs). cmux-platform#3568 retired the v1 spare with Cloud v1, so the v1 create the journey made was cold on every
// production run (our_path_ms p50 42424 ms against 3000 on 2026-12-08). The v1 create stays as the fallback when v2
// refuses (not served, off, no prewarm, a sign-in it does not take) or a part of the v2 start does not work.
//
// The model stub: the standby is the platform's while it waits (its teamId is null, so the person's exec on it is a
// 404), and the model route's env wins over a start's own ANTHROPIC_BASE_URL (model-route.ts beforeSessionStart).
// Claude Code reads ~/.claude/settings.json when its process starts for a session, so the stub is set up once the
// claim made the machine the team's, and the chat that is measured is a session started on it after that: thread
// one takes the standby (create, claim, machine ready), the stub is written (as in the v1 leg, inside the window),
// and thread two starts on that machine with the prompt (session start, first text).

export const V2_PREFIX = "/v1/cloud/v2";
export const V2_SIZE = "sm";

export type V2Answer = { status: number; body: any };
/** One call to the platform API (Api.raw): method, route, body, timeout. */
export type V2Call = (method: string, route: string, body?: unknown, timeoutMs?: number) => Promise<V2Answer>;
export type V2Marks = Partial<Record<"received" | "machine_claimed" | "machine_ready" | "session_sent" | "session_ready" | "prompt_sent" | "first_text" | "turn_end", number>> & { path?: string };
export type V2Thread = { id: string; machineId: string | null; status: string; marks: V2Marks };

/** A caller of the platform API (the journey's Api): its raw call and the bearer it sends. */
export type V2Api = { raw: (method: string, route: string, body?: unknown, timeoutMs?: number) => Promise<V2Answer>; bearer?: string | null };

/**
 * Who a v2 start calls as: the install's minted cmux access token (it carries a team claim), as the cmux app's own v2
 * calls do. v2 makes a chat's machine through the platform's chat-machine route with the caller's own bearer, and
 * that route refuses a Stack session such as the CI job's OIDC sign-in ("machine.unauthorized: a cmux access token
 * with a team claim is required", run 48221338832, 2026-12-09), so every production stub run fell back to the cold v1
 * create. With no minted token the session is used, and v2's refusal names why in "start via".
 */
export function v2CallAs(install: V2Api, session: V2Api): V2Call {
  const api = install.bearer ? install : session;
  return (method, route, body, timeoutMs) => api.raw(method, route, body, timeoutMs);
}

/** v2 said no, or is not there: the reason, for the step's detail and the fallback. */
export class V2Refused extends Error {}

const route = (r: string) => `${V2_PREFIX}${r}`;
const short = (v: unknown) => JSON.stringify(v ?? null).slice(0, 200);
const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

function refusedBy(a: V2Answer, what: string): V2Refused | null {
  if (a.status >= 200 && a.status < 300) return null;
  const code = a.body?.error?.code ?? a.body?.code ?? a.body?.error ?? "";
  return new V2Refused(`${what}: HTTP ${a.status} ${typeof code === "string" ? code : short(code)}`.trim());
}

/** Whether this deployment serves v2 starts with a standby (GET /v1/capabilities features.prewarm). */
export async function v2Serves(call: V2Call): Promise<void> {
  const c = await call("GET", route("/v1/capabilities"), undefined, 15_000);
  const no = refusedBy(c, "GET /v1/capabilities");
  if (no) throw no;
  if (c.body?.features?.prewarm !== true) throw new V2Refused(`v2 serves no prewarm (features ${short(c.body?.features)})`);
}

export type V2Standby = { machineId: string | null; state: string; waited_ms: number; asks: number };

/**
 * Asks for the standby and asks again (each ask also keeps it, STANDBY_MS) until it answers ready or the bound runs
 * out. Outside the create -> first text window, as the app's prewarm is: it is sent when a draft opens.
 */
export async function v2Prewarm(call: V2Call, o: { agent: string; size?: string; waitMs: number; pollMs?: number; now?: () => number; pause?: (ms: number) => Promise<void> }): Promise<V2Standby> {
  const now = o.now ?? Date.now;
  const pause = o.pause ?? sleep;
  const t0 = now();
  let asks = 0;
  for (;;) {
    asks++;
    const a = await call("POST", route("/v1/prewarm"), { size: o.size ?? V2_SIZE, agent: o.agent }, 30_000);
    const no = refusedBy(a, "POST /v1/prewarm");
    if (no) throw no;
    const state = String(a.body?.state ?? "");
    if (state === "off" || state === "refused" || state === "failed") throw new V2Refused(`POST /v1/prewarm: state ${state}${a.body?.reason ? ` (${a.body.reason})` : ""}`);
    const machineId = typeof a.body?.machineId === "string" ? a.body.machineId : null;
    if (state === "ready" || now() - t0 >= o.waitMs) return { machineId, state, waited_ms: now() - t0, asks };
    await pause(o.pollMs ?? 2_000);
  }
}

export async function v2CreateThread(call: V2Call, req: Record<string, unknown>): Promise<V2Thread> {
  const a = await call("POST", route("/v1/threads"), req, 60_000);
  const no = refusedBy(a, "POST /v1/threads");
  if (no) throw no;
  const t = a.body?.thread;
  if (!t?.id) throw new V2Refused(`POST /v1/threads: no thread in ${short(a.body)}`);
  return t as V2Thread;
}

/**
 * The claimed thread with its machine ready: the POST's own answer when it already says so (a ready standby is placed
 * before POST /v1/threads answers: run 48254714492's server marks read machine_ready 101 ms into a 579 ms POST), else
 * read until it does. `readback` says which: the GET it skips was 350 ms of that run's first-text clock.
 */
export async function v2ClaimReady(call: V2Call, claim: V2Thread, o: { budgetMs: number; pollMs?: number; now?: () => number; pause?: (ms: number) => Promise<void> }): Promise<{ thread: V2Thread; readback: boolean }> {
  const ready = (t: V2Thread) => Boolean(t.machineId) && t.marks?.machine_ready !== undefined;
  if (ready(claim)) return { thread: claim, readback: false };
  return { thread: await v2WaitThread(call, claim.id, ready, o), readback: true };
}

/** Reads the thread until `done` holds; an errored thread, or the bound, ends it. */
export async function v2WaitThread(call: V2Call, id: string, done: (t: V2Thread) => boolean, o: { budgetMs: number; pollMs?: number; now?: () => number; pause?: (ms: number) => Promise<void> }): Promise<V2Thread> {
  const now = o.now ?? Date.now;
  const pause = o.pause ?? sleep;
  const t0 = now();
  for (;;) {
    const a = await call("GET", route(`/v1/threads/${id}`), undefined, 15_000);
    const no = refusedBy(a, `GET /v1/threads/${id}`);
    if (no) throw no;
    const t = a.body?.thread as V2Thread;
    if (done(t)) return t;
    if (t.status === "error") throw new Error(`thread ${id} errored: ${await v2LastError(call, id)}`);
    if (now() - t0 >= o.budgetMs) throw new Error(`thread ${id} still ${t.status} after ${o.budgetMs} ms (marks ${short(t.marks)})`);
    await pause(o.pollMs ?? 150);
  }
}

async function v2LastError(call: V2Call, id: string): Promise<string> {
  const a = await call("GET", route(`/v1/threads/${id}/events?since=0`), undefined, 15_000).catch(() => null);
  const ev = (a?.body?.events ?? []).map((e: any) => e?.ev).filter((e: any) => e?.t === "error").pop();
  return ev ? `${ev.code ? `${ev.code}: ` : ""}${String(ev.message ?? "").slice(0, 240)}` : "no error event";
}

/** The assistant's text of the thread so far, and whether its turn ended. */
export async function v2Reply(call: V2Call, id: string): Promise<{ text: string; ended: boolean; error: string | null }> {
  const a = await call("GET", route(`/v1/threads/${id}/events?since=0`), undefined, 15_000);
  const no = refusedBy(a, `GET /v1/threads/${id}/events`);
  if (no) throw no;
  let text = "";
  let ended = false;
  let error: string | null = null;
  for (const e of a.body?.events ?? []) {
    const ev = e?.ev;
    if (ev?.t === "text") text += String(ev.text ?? "");
    if (ev?.t === "turn_end") ended = true;
    if (ev?.t === "error") error = String(ev.message ?? "error");
  }
  return { text, ended, error };
}

/** A command on a v2 machine (POST /v1/machines/:id/exec), in the journey's Exec shape. */
export function v2Exec(call: V2Call, machineId: string): (command: string, timeoutMs?: number) => Promise<{ code: number; stdout: string; stderr: string }> {
  return async (command, timeoutMs = 120_000) => {
    const a = await call("POST", route(`/v1/machines/${machineId}/exec`), { cmd: ["bash", "-c", command] }, timeoutMs);
    const no = refusedBy(a, `POST /v1/machines/${machineId}/exec`);
    if (no) throw new Error(no.message);
    return { code: Number(a.body?.code ?? -1), stdout: String(a.body?.stdout ?? ""), stderr: String(a.body?.stderr ?? "") };
  };
}

/** Writes a file on the v2 machine through exec (no v1 fs/write: a v2 id is not a platform machine id). */
export async function v2WriteFile(run: ReturnType<typeof v2Exec>, filePath: string, data: Buffer): Promise<void> {
  const q = (s: string) => `'${s.replace(/'/g, `'\\''`)}'`;
  // One exec per 64 KiB of base64, so each command stays well under the kernel's argument size.
  const b64 = data.toString("base64");
  const chunk = 65_536;
  for (let i = 0; i < Math.max(1, Math.ceil(b64.length / chunk)); i++) {
    const part = b64.slice(i * chunk, (i + 1) * chunk);
    const r = await run(`mkdir -p "$(dirname ${q(filePath)})" && printf %s ${q(part)} ${i ? ">>" : ">"} ${q(`${filePath}.b64`)}`, 60_000);
    if (r.code !== 0) throw new Error(`write ${filePath}: exit ${r.code} ${r.stderr.slice(-200)}`);
  }
  const r = await run(`base64 -d ${q(`${filePath}.b64`)} > ${q(filePath)} && rm -f ${q(`${filePath}.b64`)} && chmod 644 ${q(filePath)}`, 60_000);
  if (r.code !== 0) throw new Error(`write ${filePath}: exit ${r.code} ${r.stderr.slice(-200)}`);
}

export async function v2Delete(call: V2Call, threads: string[], machine: string | null): Promise<string[]> {
  const out: string[] = [];
  for (const id of threads) {
    await call("POST", route(`/v1/threads/${id}/cancel`), {}, 15_000).catch(() => null);
    const d = await call("DELETE", route(`/v1/threads/${id}`), undefined, 15_000).catch((e) => ({ status: 0, body: String(e) }));
    out.push(`thread ${d.status}`);
  }
  if (machine) {
    const d = await call("POST", route(`/v1/machines/${machine}/delete`), {}, 60_000).catch((e) => ({ status: 0, body: String(e) }));
    out.push(`machine ${d.status}`);
  }
  return out;
}

/**
 * The first-text marks of a v2 start, on the journey's clock (ms since the first thread's POST went out): the server's
 * marks are ms since it received each thread's POST, so a mark of thread two is placed at its own POST's send.
 *
 * The clock stops from the claim (`claimed`: the claimed thread read back with machine_ready) to thread two's POST
 * (`startSent`): in that gap the journey writes its own model stub onto the machine through v2 exec (5054 ms in run
 * 48236763459), a step a user's start never has. The gap is answered as stub_ms, so the full wall time is
 * first_text + stub_ms. Everything else stays in: the claim POST, the wait for machine_ready, thread two's POST, the
 * session start and the first text.
 */
export function v2FirstTextMarks(o: { created: number; claim: V2Marks; claimed: number; stubbed: number; startSent: number; startAnswered: number; chat: V2Marks }): { marks: Record<string, number>; first_token: number | null; stub_ms: number } {
  const stub_ms = Math.max(0, o.startSent - o.claimed);
  const at = (ms: number) => Math.round(ms - stub_ms);
  const marks: Record<string, number> = { create: 0, created: o.created };
  if (o.claim.machine_ready !== undefined) marks.running = Math.round(o.claim.machine_ready);
  // The stub is ready when the clock starts again: on the clock it takes no time.
  marks.stub_ready = Math.round(o.claimed);
  marks.session_start = at(o.startSent);
  marks.send = at(o.startSent);
  marks.sent = at(o.startAnswered);
  if (o.chat.session_ready !== undefined) marks.session_ready = at(o.startSent + o.chat.session_ready);
  if (o.chat.first_text !== undefined) marks.first_text = at(o.startSent + o.chat.first_text);
  const first_token = o.chat.first_text !== undefined && o.chat.prompt_sent !== undefined ? Math.round(o.chat.first_text - o.chat.prompt_sent) : null;
  return { marks, first_token, stub_ms };
}

/** One v2 start's own split, from the server's marks of the thread that carried the prompt (ms since its POST). */
export type V2StartPhases = {
  /** machine_ready - machine_claimed: the wait for the machine's link. */
  link_ms: number | null;
  /** session_sent - machine_ready: every feature's work before the session (control.ts place, beforeSessionStart). */
  before_ms: number | null;
  /** session_ready - session_sent: the harness answering session.start on the machine. */
  harness_ms: number | null;
  /** Each feature's own time before the session (cmux-cloud-v2 startOrder.ts timedBefore, `before_<feature>_ms`). */
  before: Record<string, number>;
  /** The feature that took longest, when one took any time. */
  slowest: string | null;
};

const num = (v: unknown): number | null => (typeof v === "number" && Number.isFinite(v) && v >= 0 ? Math.round(v) : null);
const span = (a: unknown, b: unknown): number | null => {
  const x = num(a);
  const y = num(b);
  return x === null || y === null ? null : Math.max(0, y - x);
};

/**
 * Where thread two's time went before its first text. The journey kept only session_ready and first_text, so a pool
 * start on a ready standby whose prompt went out 119 s after its POST (run 49153033631, 2026-12-13) named no phase:
 * its machine was ready at 0 ms, so the time was the features' before the session, and the server's marks already
 * say which one (`before_<feature>_ms`), but the journey dropped them.
 */
export function v2StartPhases(chat: Record<string, unknown> | null | undefined): V2StartPhases {
  const m = chat ?? {};
  const before: Record<string, number> = {};
  for (const [k, v] of Object.entries(m)) {
    const hit = /^before_([A-Za-z0-9_]{1,64})_ms$/.exec(k);
    const ms = num(v);
    if (hit && ms !== null) before[hit[1]!] = ms;
  }
  let slowest: string | null = null;
  for (const [k, v] of Object.entries(before)) if (slowest === null || v > before[slowest]!) slowest = k;
  return {
    link_ms: span(m.machine_claimed, m.machine_ready),
    before_ms: span(m.machine_ready, m.session_sent),
    harness_ms: span(m.session_sent, m.session_ready),
    before,
    slowest,
  };
}

/** The phases in one line for the journey's step detail. */
export function v2PhasesText(p: V2StartPhases): string {
  const ms = (v: number | null) => (v === null ? "?" : `${v} ms`);
  const hooks = Object.entries(p.before)
    .sort((a, b) => b[1] - a[1])
    .map(([k, v]) => `${k} ${v} ms`)
    .join(", ");
  return `link ${ms(p.link_ms)}, before session ${ms(p.before_ms)}${hooks ? ` (${hooks})` : ""}, harness ${ms(p.harness_ms)}`;
}

/**
 * The journey's start order: the v2 start first, the v1 create only when v2 refused or did not finish. `v2` answers
 * what it measured, or throws; `v1` is the cold create the journey always had.
 */
export async function startV2First<A, B>(v2: (() => Promise<A>) | null, v1: (why: string) => Promise<B>): Promise<{ via: "v2"; value: A } | { via: "v1"; value: B; why: string }> {
  if (!v2) return { via: "v1", value: await v1("v2 start off (--no-v2-start)"), why: "v2 start off (--no-v2-start)" };
  try {
    return { via: "v2", value: await v2() };
  } catch (e) {
    const why = String((e as Error)?.message ?? e).slice(0, 300);
    return { via: "v1", value: await v1(why), why };
  }
}
