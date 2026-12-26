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

export type V2WakeKind = "short" | "long";
/** One wake by a message. `ms`: from the message's POST to its answer read here. `server_ms`: the same on the control plane's clock, with no road to it. */
export type V2Wake = { kind: V2WakeKind; answered: boolean; ms: number; accepted_ms?: number; server_ms?: number; memory_kept?: boolean; paused_again?: number; why?: string };

/** How long each kind of pause is held. A machine that slept longer may take longer to wake, so the two are kept apart. */
export const V2_WAKE_HOLD_MS: Record<V2WakeKind, number> = { short: 5_000, long: 150_000 };

/** How far back a machine is asked about a round: its hold, and 40 s for what comes before and after it. */
const wakeWindowS = (kind: V2WakeKind): number => V2_WAKE_HOLD_MS[kind] / 1000 + 40;
/** The beat of the clock loop below: slower over a long hold, so its file stays under 500 lines. */
const WAKE_BEAT_MS: Record<V2WakeKind, number> = { short: 100, long: 500 };
/**
 * The guest's own clock across a pause: a loop that writes both of its clocks once a beat, for the whole window. A machine
 * that slept shows one long step between two lines, one that never slept shows none. Started before the pause, read after it.
 */
export const v2WakeClock = (kind: V2WakeKind): string => `setsid bash -c 'for i in $(seq ${(wakeWindowS(kind) * 1000) / WAKE_BEAT_MS[kind]}); do read -r up _ < /proc/uptime; echo "$(date +%s%3N) $up"; sleep ${WAKE_BEAT_MS[kind] / 1000}; done > /tmp/journey-wake-clock' </dev/null >/dev/null 2>&1 &`;
/** Those lines, then what the machine's agent did with its link and what cmux-host saw of the pause. The agent's lines are counts and times by its own rule; of cmux-host's only the time is taken. */
export const v2WakeFacts = (kind: V2WakeKind): string => [
  "cat /tmp/journey-wake-clock",
  "echo ==",
  `{ sudo -n journalctl -u cloud-ts-machine.service -o short-unix --no-pager --since -${wakeWindowS(kind)}s 2>/dev/null || journalctl -u cloud-ts-machine.service -o short-unix --no-pager --since -${wakeWindowS(kind)}s 2>/dev/null; } | sed -nE 's/^([0-9.]+) .*: (link dial=.*)$/\\1 \\2/p' | tail -30`,
  `{ sudo -n journalctl -u cmux-host.service -o short-unix --no-pager --since -${wakeWindowS(kind)}s 2>/dev/null || true; } | grep -iE 'resum|paus|wake|woke' | sed -nE 's/^([0-9.]+) .*/\\1 cmux-host noted a pause or a wake/p' | tail -10`,
].join("; ");
export type V2Slept = { lines: number; slept_ms: number; at_ms: number | null };
/** The longest step between two lines, by whichever clock moved more; `at_ms`: the wall clock after it. Under 500 ms it is a busy machine, not a pause. */
export function v2Slept(out: string, beatMs = WAKE_BEAT_MS.short): V2Slept {
  const ticks = out.split("\n").map((l) => /^(\d{13}) (\d+(?:\.\d+)?)$/.exec(l.trim())).filter((m) => m !== null).map((m) => [Number(m[1]), Number(m[2]) * 1000] as const);
  let [slept, at] = [0, null as number | null];
  for (let i = 1; i < ticks.length; i++) {
    const step = Math.max(ticks[i]![0] - ticks[i - 1]![0], ticks[i]![1] - ticks[i - 1]![1]) - beatMs;
    if (step > slept) [slept, at] = [step, ticks[i]![0]];
  }
  return { lines: ticks.length, slept_ms: slept < 500 ? 0 : Math.round(slept), at_ms: slept < 500 ? null : at };
}
/** Why a machine is not paused, from the machine itself: whether it slept at all, and when its agent dialed. Times are ms from `asked`, on the machine's clock. */
export function v2WakeFactsText(out: string, asked: number, kind: V2WakeKind = "short"): string {
  const [clock, rest = ""] = out.split("\n==\n");
  const slept = v2Slept(clock!, WAKE_BEAT_MS[kind]);
  const from = (ms: number) => `${ms >= asked ? "+" : ""}${Math.round(ms - asked)} ms`;
  const lines = rest.split("\n").map((l) => /^(\d+\.\d+) (link dial=[\w=:. ,-]{0,120}|cmux-host noted a pause or a wake)/.exec(l)).filter((m) => m !== null).map((m) => `${from(Number(m[1]) * 1000)} ${m[2]}`);
  const said = slept.lines < 2 ? "no clock lines: whether it slept is not known" : slept.slept_ms ? `it slept ${slept.slept_ms} ms and ran again at ${from(slept.at_ms!)}` : "it never slept: no gap in its clock";
  return `${said}; ${lines.length ? lines.join("; ") : "no line of its agent"}`;
}

/** The machine was not paused, or not to the end of its hold, when the message was due. */
class NotHeld extends Error {}

/** How often a machine is paused for one wake: 1 to 5. */
export function parseV2WakePauses(value: string): number {
  if (!/^[1-5]$/.test(value)) throw new Error("--v2-wake-pauses takes 1 to 5");
  return Number(value);
}

/** "8,5": how many wakes after a short pause and how many after a long one. */
export function parseV2Wakes(value: string): Record<V2WakeKind, number> {
  const m = /^(\d{1,2}),(\d{1,2})$/.exec(value);
  const [short, long] = [Number(m?.[1]), Number(m?.[2])];
  if (!m || short + long < 1 || short > 20 || long > 6) throw new Error("--v2-wakes takes SHORT,LONG: at most 20 wakes after a short pause and 6 after a long one, as in 8,5");
  return { short, long };
}

/**
 * Pauses a chat's machine and sends the chat a message, again and again: the message wakes the machine. `said` makes
 * each message and the text its answer must hold. A round whose machine did not pause, or did not stay paused, is no
 * wake and throws. With `pauses` over 1 the machine is paused again instead, that often at most for each wake: no
 * message was sent yet, so none is left out. Each one is told (`onPausedAgain`) with what the machine says of it.
 * A message with no answer is a result, and ends the run: what comes after it would not be a wake
 * with nothing else under way.
 */
export async function v2Wakes(call: V2Call, o: {
  thread: string; machine: string; counts: Record<V2WakeKind, number>; said: (n: number) => { prompt: string; answer: string };
  limitMs?: number; deadline?: number; pollMs?: number; now?: () => number; pause?: (ms: number) => Promise<void>; onWake?: (w: V2Wake) => void;
  pauses?: number; onPausedAgain?: (why: string) => void;
}): Promise<V2Wake[]> {
  const now = o.now ?? Date.now;
  const pause = o.pause ?? sleep;
  const run = v2Exec(call, o.machine);
  const ask = async (method: string, r: string, body?: unknown, timeoutMs = 30_000) => {
    const a = await call(method, route(r), body, timeoutMs);
    const no = refusedBy(a, `${method} ${r.replace(/[^/]*_[^/]*/g, ":id")}`);
    if (no) throw no;
    return a.body;
  };
  const events = async (since: number): Promise<Array<{ seq: number; ts: number; ev: any }>> => (await ask("GET", `/v1/threads/${o.thread}/events?since=${since}`))?.events ?? [];
  const bootId = async () => (await run("cat /proc/sys/kernel/random/boot_id", 30_000)).stdout.trim();
  const state = async () => String((await ask("GET", `/v1/machines/${o.machine}`))?.machine?.state ?? "");
  const wakes: V2Wake[] = [];
  let boot = await bootId();
  // A machine that is not paused is asked why before the round throws; what it cannot answer hides nothing.
  let asked = 0;
  const why = async (kind: V2WakeKind) => {
    const facts = await run(v2WakeFacts(kind), 30_000).then((a) => v2WakeFactsText(a.stdout, asked, kind), (e: unknown) => `the machine did not say (${(e as Error).message.slice(0, 120)})`);
    return `from the pause's request on: ${facts}`;
  };
  /** One pause, held: the chat's last event before it. */
  const hold = async (kind: V2WakeKind): Promise<number> => {
    if (o.deadline !== undefined && now() + V2_WAKE_HOLD_MS[kind] > o.deadline) throw new Error(`no time left after ${wakes.length} wakes`);
    const clock = await run(`${v2WakeClock(kind)}\ndate +%s%3N`, 30_000).catch(() => null);
    const [read, readAt] = [Number(clock?.stdout.trim()), now()];
    await pause(3_000); // a command of the platform still open while the machine sleeps is not what this looks at
    const since = (await events(0)).at(-1)?.seq ?? 0;
    asked = (Number.isFinite(read) && read > 0 ? read : readAt) + (now() - readAt); // the request's time on the machine's clock
    try {
      await ask("POST", `/v1/machines/${o.machine}/pause`, {}, 60_000);
    } catch (e) {
      const no = e instanceof V2Refused && e.message.includes("cloud.machine.not_running") ? NotHeld : Error;
      throw new no(`wake ${wakes.length + 1}: the pause was refused: ${(e as Error).message}; the machine is ${(await state().catch(() => "")) || "unread"}; ${await why(kind)}`);
    }
    const paused = await state();
    if (paused !== "paused") throw new NotHeld(`wake ${wakes.length + 1}: the machine is ${paused || "unread"} after its pause; ${await why(kind)}`);
    await pause(V2_WAKE_HOLD_MS[kind]);
    const held = await state();
    if (held !== "paused") throw new NotHeld(`wake ${wakes.length + 1}: the machine did not stay paused (${held || "unread"}); ${await why(kind)}`);
    return since;
  };
  for (const kind of ["short", "long"] as const)
    for (let i = 0; i < o.counts[kind]; i++) {
      let since: number | undefined;
      let again = 0;
      while (since === undefined) {
        try {
          since = await hold(kind);
        } catch (e) {
          if (!(e instanceof NotHeld) || again + 1 >= (o.pauses ?? 1)) throw e;
          again++;
          o.onPausedAgain?.(e.message);
        }
      }
      const { prompt, answer } = o.said(wakes.length + 1);
      const sent = now();
      await ask("POST", `/v1/threads/${o.thread}/prompt`, { text: prompt }, 60_000);
      const wake: V2Wake = { kind, answered: false, ms: 0, accepted_ms: now() - sent, ...(again ? { paused_again: again } : {}) };
      for (;;) {
        const got = await events(since);
        wake.ms = now() - sent;
        let text = "";
        const last = got.find((e) => e.ev?.t === "text" && (text += String(e.ev.text ?? "")).includes(answer));
        if (last) {
          wake.answered = true;
          wake.server_ms = last.ts - got[0]!.ts;
          break;
        }
        const error = got.find((e) => e.ev?.t === "error");
        if (error || wake.ms >= (o.limitMs ?? 90_000)) {
          wake.why = error ? `error: ${String(error.ev.message ?? "").slice(0, 160)}` : `no answer in ${wake.ms} ms`;
          break;
        }
        await pause(o.pollMs ?? 100);
      }
      if (wake.answered) {
        const after = await bootId();
        wake.memory_kept = after === boot;
        boot = after;
      }
      wakes.push(wake);
      o.onWake?.(wake);
      if (!wake.answered) return wakes;
    }
  return wakes;
}

/** What the wakes say, a line for each kind: numbers only. */
export function v2WakesText(wakes: V2Wake[]): string {
  const of = (xs: number[]) => {
    const s = [...xs].sort((a, b) => a - b);
    const mid = s.length % 2 ? s[(s.length - 1) / 2]! : (s[s.length / 2 - 1]! + s[s.length / 2]!) / 2;
    return `median ${Math.round(mid)} ms, slowest ${s.at(-1)} ms`;
  };
  return (["short", "long"] as const).flatMap((kind) => {
    const all = wakes.filter((w) => w.kind === kind);
    const good = all.filter((w) => w.answered);
    if (!all.length) return [];
    const lost = all.find((w) => !w.answered)?.why;
    return [`${kind} (paused ${V2_WAKE_HOLD_MS[kind] / 1000} s): ${good.length} of ${all.length} answered` +
      (good.length ? `, ${of(good.map((w) => w.ms))}; on the server's clock ${of(good.map((w) => w.server_ms ?? 0))}; memory kept in ${good.filter((w) => w.memory_kept).length}` : "") + (all.some((w) => w.paused_again) ? `; not held paused, and paused again: ${all.reduce((n, w) => n + (w.paused_again ?? 0), 0)} times` : "") + (lost ? `; ${lost}` : "")];
  }).join(". ");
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
