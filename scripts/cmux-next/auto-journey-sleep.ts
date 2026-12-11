/**
 * The Mac goes away with no move (auto-journey.ts, AUTO_JOURNEY_SLEEP_TRIES > 0): what AutoCloud does by itself.
 *
 * plans/cmux-next/auto-mode/DESIGN.md "Lease": the holder renews every 10 s and the lease lasts 45 s. When it runs
 * out with work at hand (`needsRun`) the store gives the chat to the owner's Auto machine (`takeover`); an idle chat
 * is `parked`, and the next message makes the machine its holder. When the turn on the machine ends with nothing
 * queued, the store hands the chat back to the standby laptop. Nobody POSTs a move here: the Mac daemon is SIGSTOPped,
 * the way a closed lid or a lost network looks to the store.
 *
 * Each try is one of two kinds, alternating:
 *   busy  a turn is running on the Mac (the stand-in agent sleeps on a `slow` prompt), then the Mac stops
 *   idle  nothing runs, the Mac stops, the chat parks, then the phone sends a message to it
 * and records, from the stop: holder vm:<machine>, the import acked, the first side=vm reply, and after SIGCONT the
 * Mac standing by and the chat coming home. Writes OUT/sleep.json (ids and milliseconds only).
 */
import type { ChildProcess } from "node:child_process";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import path from "node:path";

type View = { id: string; holder: string; epoch: number; version: number; lastSeq: number; standby: string[]; leaseExpiresAt?: number };
type Step = { step: string; status: "pass" | "fail" | "skip"; ms: number; detail: string };

export type SleepCtx = {
  id: string; device: string; machine: string; work: string; tag: string; ranFile: string; out: string;
  daemon: ChildProcess;
  sock: { call: (m: string, p: unknown, timeoutMs?: number) => Promise<any>; notes: any[] };
  store: (method: string, route: string, body?: unknown, timeoutMs?: number) => Promise<{ status: number; body: any }>;
  view: (id: string) => Promise<View>;
  until: (id: string, what: string, want: (v: View) => boolean, budgetMs?: number) => Promise<View>;
  events: (id: string) => Promise<Array<{ seq: number; record: any }>>;
  record: (s: Step) => void;
  sleep: (ms: number) => Promise<unknown>;
};

export type Try = {
  n: number; kind: "busy" | "idle"; ok: boolean; error?: string;
  /** ms from the stop (busy) or from the inbox post (idle, `replyMs`) */
  parkedMs?: number; holderVmMs?: number; ackMs?: number; replyMs?: number; replyFromPostMs?: number;
  wakeStandbyMs?: number; homeMs?: number; home?: "by itself" | "moved by hand" | "never";
  macRanAgain?: boolean; continuation?: string; turnStatus?: string[]; kinds?: string[];
};

const BUDGET = 6 * 60_000;
const ms = (t0: number) => Math.round(performance.now() - t0);
const err = (e: unknown) => String((e as Error)?.message ?? e).slice(0, 400);

/** The stand-in's reply line for a prompt the Mac answered after the stop: the cut turn ran on both sides. */
const macAnswered = (notes: any[], session: string, from: number, prompt: string) =>
  notes.slice(from).some((n) => n.method === "session/update" && n.params?.sessionId === session &&
    n.params.update?.sessionUpdate === "agent_message_chunk" && String(n.params.update.content?.text ?? "").includes(`side=mac prompt=${prompt}`));

async function oneTry(c: SleepCtx, n: number, kind: "busy" | "idle"): Promise<Try> {
  const r: Try = { n, kind, ok: false };
  const pid = c.daemon.pid!;
  let stopped = false;
  try {
    const start = await c.until(c.id, "the Mac holds the chat", (v) => v.holder === c.device, BUDGET);
    const prompt = `sleep-${n} slow`;
    if (kind === "busy") {
      void c.sock.call("session/prompt", { sessionId: c.id, prompt: [{ type: "text", text: prompt }] }, 30 * 60_000).catch(() => {});
      const deadline = performance.now() + 60_000;
      const ran = path.join(c.work, c.ranFile);
      while (!(existsSync(ran) && readFileSync(ran, "utf8").includes(`side=mac prompt=${prompt}`))) {
        if (performance.now() > deadline) throw new Error("the slow turn never started on the Mac");
        await c.sleep(250);
      }
      await c.sleep(12_000); // one renewal (RENEW_MS 10 s) that carries needsRun
    }
    const mark = c.sock.notes.length;
    const t0 = performance.now();
    process.kill(pid, "SIGSTOP");
    stopped = true;
    let tPost = t0;
    if (kind === "idle") {
      await c.until(c.id, "the idle chat parks", (v) => v.holder === "parked" && v.epoch > start.epoch, BUDGET);
      r.parkedMs = ms(t0);
      tPost = performance.now();
      const posted = await c.store("POST", `/${encodeURIComponent(c.id)}/inbox`, { id: `${c.tag}-idle-${n}`, text: `idle-${n}` });
      if (posted.status !== 200) throw new Error(`inbox: HTTP ${posted.status} ${JSON.stringify(posted.body?.error ?? posted.body).slice(0, 200)}`);
    }
    const vm = await c.until(c.id, "the machine becomes holder", (v) => v.holder === `vm:${c.machine}`, BUDGET);
    r.holderVmMs = ms(t0);
    await c.until(c.id, "the machine acks the takeover", (v) => v.epoch !== vm.epoch || (v.leaseExpiresAt ?? 0) > 0, BUDGET);
    r.ackMs = ms(t0);
    for (const deadline = performance.now() + BUDGET; ;) {
      const after = (await c.events(c.id)).filter((e) => e.seq > start.lastSeq);
      const text = after.map((e) => JSON.stringify(e.record)).join("\n");
      if (/side=vm prompt=/.test(text) && /turn_result/.test(text)) {
        r.replyMs = ms(t0);
        if (kind === "idle") r.replyFromPostMs = ms(tPost);
        const line = /side=vm prompt=([^"\\]{0,160})/.exec(text);
        r.continuation = line?.[1];
        r.turnStatus = [...new Set(after.map((e) => e.record?.status).filter((s) => typeof s === "string"))] as string[];
        r.kinds = [...new Set(after.map((e) => String(e.record?.kind ?? e.record?.type ?? e.record?.sessionUpdate ?? "?")))].slice(0, 20);
        break;
      }
      if (performance.now() > deadline) {
        r.turnStatus = [...new Set(after.map((e) => e.record?.status).filter((s) => typeof s === "string"))] as string[];
        throw new Error(`no side=vm reply in ${BUDGET / 1000} s; statuses ${r.turnStatus.join(",") || "none"}: ${text.slice(-300)}`);
      }
      await c.sleep(1000);
    }
    const tWake = performance.now();
    process.kill(pid, "SIGCONT");
    stopped = false;
    await c.until(c.id, "the woken Mac stands by", (v) => v.standby.includes(c.device) || v.holder === c.device, BUDGET);
    r.wakeStandbyMs = ms(tWake);
    try {
      await c.until(c.id, "the chat comes home by itself", (v) => v.holder === c.device && v.epoch > vm.epoch, 4 * 60_000);
      r.home = "by itself";
    } catch {
      const mv = await c.store("POST", `/${encodeURIComponent(c.id)}/move`, { to: "local", device: c.device });
      if (mv.status !== 200) { r.home = "never"; throw new Error(`no handback in 240 s and move local: HTTP ${mv.status}`); }
      await c.until(c.id, "the chat comes home (moved by hand)", (v) => v.holder === c.device && v.epoch > vm.epoch, BUDGET);
      r.home = "moved by hand";
    }
    r.homeMs = ms(tWake);
    await c.sleep(2000);
    r.macRanAgain = kind === "busy" && macAnswered(c.sock.notes, c.id, mark, prompt);
    r.ok = r.home === "by itself" && !r.macRanAgain;
    if (!r.ok) r.error = r.macRanAgain ? "the cut turn finished on the Mac too after wake" : `home ${r.home}`;
  } catch (e) {
    r.error = err(e);
  } finally {
    if (stopped) process.kill(pid, "SIGCONT");
  }
  return r;
}

const stat = (xs: number[]) => {
  const s = [...xs].sort((a, b) => a - b);
  if (!s.length) return "-";
  const q = (p: number) => s[Math.min(s.length - 1, Math.floor(p * s.length))];
  return `p50 ${(q(0.5) / 1000).toFixed(1)} s, max ${(s.at(-1)! / 1000).toFixed(1)} s (n ${s.length})`;
};

/** Runs `tries` tries, alternating busy and idle; returns the rows and a one-line summary per kind. */
export async function sleepTries(c: SleepCtx, tries: number): Promise<{ rows: Try[]; summary: Record<string, string> }> {
  const rows: Try[] = [];
  for (let n = 1; n <= tries; n++) {
    const kind = n % 2 === 1 ? "busy" : "idle";
    const t0 = Date.now();
    const r = await oneTry(c, n, kind);
    rows.push(r);
    c.record({ step: `sleep try ${n} (${kind}): the Mac stops with no move`, status: r.ok ? "pass" : "fail", ms: Date.now() - t0, detail: JSON.stringify(r) });
    writeFileSync(path.join(c.out, "sleep.json"), JSON.stringify(rows, null, 2));
  }
  const summary: Record<string, string> = {};
  for (const kind of ["busy", "idle"] as const) {
    const k = rows.filter((r) => r.kind === kind);
    if (!k.length) continue;
    const pick = (f: (r: Try) => number | undefined) => k.map(f).filter((x): x is number => typeof x === "number");
    summary[`sleep_${kind}`] = `${k.filter((r) => r.ok).length}/${k.length} ok; holder vm ${stat(pick((r) => r.holderVmMs))}; first reply ${stat(pick((r) => r.replyMs))}` +
      (kind === "idle" ? `; parked ${stat(pick((r) => r.parkedMs))}; reply from send ${stat(pick((r) => r.replyFromPostMs))}` : "") +
      `; home after wake ${stat(pick((r) => r.homeMs))}`;
  }
  return { rows, summary };
}
