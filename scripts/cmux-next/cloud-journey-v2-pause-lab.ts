/**
 * What wakes a paused Cloud v2 machine that nobody asked for (cloud-journey.ts --v2-pause-lab ROUNDS, staging only).
 *
 * A paused VM is resumed by any packet that arrives for it (cmuxterm-hq docs/handbook/paused-machine-woken-by-inbound-traffic.md).
 * Machines of the run's own are paused one after another (the next is made once the last is deleted), each its own way,
 * and nobody asks them for anything for HOLD_MS:
 *   today    as the platform pauses: the machine is told, its links close, and it is frozen a moment later
 *   settled  told some seconds earlier, so every close is answered at least 2 s before the freeze
 *   cut      told earlier too, then every connection left is ended and no new one can be opened
 *   dialing  no link, but a connection attempt under way: nothing answers its dial until after the freeze
 *   unheard  the announcement gets lost, so the links stay open (the pause goes on all the same)
 *   hung     the machine hears the announcement at once, but its answer hangs for 35 s; the agent, told and not paused,
 *            dials again after 30 s, so a pause that waits for the answer freezes a fresh link
 * A recorder in the machine (cloud-journey-v2-pause-lab.py) holds the packets on both sides of each gap in its clock.
 */
import { readFileSync } from "node:fs";
import path from "node:path";
import { type V2Call, V2_PREFIX, V2_SIZE, v2Exec, v2WriteFile } from "./cloud-journey-v2-start";

export const LAB_VARIANTS = ["today", "settled", "cut", "dialing", "unheard", "hung"] as const;
export type LabVariant = (typeof LAB_VARIANTS)[number];
/** How long a paused machine is left alone. The wakes seen so far came after 1.3 s and after 45 to 50 s. */
export const LAB_HOLD_MS = 90_000;
/** From the recorder's start to the pause's request; the variants that are told earlier need it. */
export const LAB_LEAD_MS = 8_000;
/** A `hung` machine may freeze up to this much later, and is left alone as long as the others from then on. */
export const LAB_HUNG_MS = 40_000;
export const labHoldMs = (variant: LabVariant) => LAB_HOLD_MS + (variant === "hung" ? LAB_HUNG_MS : 0);
const recordS = (variant: LabVariant) => (labHoldMs(variant) + LAB_LEAD_MS) / 1000 + 60;
/** When `cut` lets connections out again: right after the hold, so that our own question can be answered. */
const OPEN_S = (LAB_HOLD_MS + LAB_LEAD_MS) / 1000 + 1;
const GUEST = "/tmp/journey-pause-lab.py";
const OUT = "/tmp/journey-pause-lab.jsonl";

/** The sockets a pause froze with, over a variant's rounds: `program state` and in how many pauses. A dial under way is SYN-SENT. */
export function labOpen(rounds: LabRound[]): Record<string, number> {
  const out: Record<string, number> = {};
  for (const r of rounds) for (const k of Object.keys((r.gaps[0] ?? r.held)?.open ?? {})) out[k] = (out[k] ?? 0) + 1;
  return out;
}

export type LabPacket = { ms: number; dir: "in" | "out"; proto: string; port: number; /** The machine's own port: with `port`, which connection of `links` it belongs to. */ local?: number; flags: string; len: number; peer: string; who: string; /** Since the last packet of the same connection; null at its first one the recorder saw. */ silent_ms?: number | null };
/** One connection as the machine froze. Its peer is named by kind, never by address. */
export type LabLink = { who: string; state: string; local: number; port: number; peer: string; silent_ms: number | null };
export type LabGap = { from_ms: number; to_ms: number; slept_ms: number; open: Record<string, number>; links?: LabLink[]; agents?: number; before: LabPacket[]; after: LabPacket[] };
/** One pause. `gaps`: each sleep that ended before we asked the machine anything, so each is a wake nobody asked for. `asleep`: it slept when we asked. `agents`: the Cloud agents running as it froze; only a pause with exactly one counts. */
export type LabRound = { variant: LabVariant; round: number; refused?: string; error?: string; slept: boolean; asleep: boolean; agents?: number; gaps: LabGap[]; held?: LabGap };

/** `ROUNDS` for every variant, or `ROUNDS:today,hung` for those alone. */
export function parseLabRounds(value: string): { rounds: number; variants: readonly LabVariant[] } {
  const [, rounds, only] = /^(\d{1,2})(?::([a-z,]+))?$/.exec(value) ?? [];
  const n = Number(rounds ?? 0);
  if (n < 1 || n > 10) throw new Error("--v2-pause-lab takes 1 to 10 rounds");
  const names = only?.split(",") ?? [...LAB_VARIANTS];
  const bad = names.find((v) => !LAB_VARIANTS.includes(v as LabVariant));
  if (bad !== undefined || new Set(names).size !== names.length) throw new Error(`--v2-pause-lab takes each of ${LAB_VARIANTS.join(", ")} once`);
  return { rounds: n, variants: names as LabVariant[] };
}

/** The recorder's lines, as a round: the last sleep is ended by our own question (`askedMs`, on the recorder's clock) and is no unasked wake. */
export function labRound(variant: LabVariant, round: number, out: string, askedMs: number): LabRound {
  const all = out.split("\n").flatMap((l) => {
    try {
      const g = JSON.parse(l) as LabGap;
      return typeof g.to_ms === "number" ? [g] : [];
    } catch {
      return [];
    }
  });
  return { variant, round, slept: all.length > 0, asleep: all.some((g) => g.to_ms >= askedMs), agents: all[0]?.agents, gaps: all.filter((g) => g.to_ms < askedMs), held: all.find((g) => g.to_ms >= askedMs) };
}

const packet = (p: LabPacket) => `${p.dir} ${p.proto}${p.port ? `/${p.port}` : ""}${p.flags ? ` ${p.flags}` : ""} ${p.len} B${p.peer ? ` ${p.peer}` : ""}${p.who ? ` ${p.who}` : ""}${p.silent_ms != null ? `, silent ${p.silent_ms} ms before` : ""}`;

/** Per variant: pauses that held, wakes nobody asked for, and the first packet after each. */
export function labText(rounds: LabRound[]): string {
  return LAB_VARIANTS.flatMap((v) => {
    const all = rounds.filter((r) => r.variant === v);
    const many = all.filter((r) => r.slept && r.agents !== 1);
    const ran = all.filter((r) => !r.refused && !r.error && r.slept && r.agents === 1);
    if (!all.length) return [];
    const woke = ran.filter((r) => r.gaps.length);
    const froze = ran.map((r) => (r.gaps[0] ?? r.held!).from_ms - LAB_LEAD_MS).sort((a, b) => a - b);
    const first = woke.map((r) => `${r.gaps[0]!.slept_ms} ms: ${r.gaps[0]!.after.find((p) => p.dir === "in") ? packet(r.gaps[0]!.after.find((p) => p.dir === "in")!) : "no packet seen"}`);
    const lost = all.length - ran.length - many.length;
    return [`${v}: ${woke.length} of ${ran.length} pauses ended by themselves, ${ran.reduce((n, r) => n + r.gaps.length, 0)} wakes${lost ? `, ${lost} rounds without a pause` : ""}${many.length ? `, ${many.length} not counted (agents running: ${many.map((r) => r.agents ?? "?").join(", ")})` : ""}${first.length ? ` (first wake after ${first.join("; ")})` : ""}${froze.length ? `; froze ${froze[0]} to ${froze.at(-1)} ms after it was asked` : ""}; open at the freeze: ${JSON.stringify(labOpen(ran))}`];
  }).join(". ");
}

export async function v2PauseLab(call: V2Call, o: {
  rounds: number; name: string; variants?: readonly LabVariant[]; now?: () => number; pause?: (ms: number) => Promise<void>; onRound?: (r: LabRound) => void; recorder?: Buffer;
}): Promise<LabRound[]> {
  const now = o.now ?? Date.now;
  const pause = o.pause ?? ((ms: number) => new Promise<void>((r) => setTimeout(r, ms)));
  const recorder = o.recorder ?? readFileSync(path.join(import.meta.dir, "cloud-journey-v2-pause-lab.py"));
  const said = (a: { status: number; body: any }) => `HTTP ${a.status} ${JSON.stringify(a.body?.code ?? a.body?.error ?? null).slice(0, 120)}`;
  const one = async (variant: LabVariant): Promise<LabRound[]> => {
    const made = await call("POST", `${V2_PREFIX}/v1/machines`, { size: V2_SIZE, name: `${o.name} ${variant}` }, 180_000);
    const id = String(made.body?.machine?.id ?? made.body?.id ?? "");
    if (!id) throw new Error(`${variant}: no machine: ${said(made)}`);
    const rounds: LabRound[] = [];
    try {
      const run = v2Exec(call, id);
      await v2WriteFile(run, GUEST, recorder);
      for (let round = 1; round <= o.rounds; round++) {
        let r: LabRound = { variant, round, slept: false, asleep: false, gaps: [] };
        try {
          const began = await run(`sudo -n rm -f ${OUT} ${OUT}.pid; sudo -n setsid python3 ${GUEST} ${variant} ${recordS(variant)} ${OPEN_S} ${OUT} </dev/null >/tmp/journey-pause-lab.log 2>&1 & sleep 0.5; sudo -n test -e ${OUT} || cat /tmp/journey-pause-lab.log >&2`, 30_000);
          if (began.stderr.trim()) throw new Error(`the recorder did not start: ${began.stderr.trim().slice(-160)}`);
          const t0 = now() - 500;
          await pause(LAB_LEAD_MS);
          const p = await call("POST", `${V2_PREFIX}/v1/machines/${id}/pause`, {}, 60_000);
          if (p.status >= 300) r.refused = said(p);
          await pause(r.refused ? 1_000 : labHoldMs(variant));
          const asked = now() - t0;
          const out = await run(`sleep 1.5; sudo -n cat ${OUT}; PID=$(sudo -n cat ${OUT}.pid 2>/dev/null) && sudo -n kill -TERM "$PID" || true; for t in iptables ip6tables; do while sudo -n $t -D OUTPUT ! -o lo -p tcp --syn -j REJECT 2>/dev/null || sudo -n $t -D INPUT ! -i lo -p tcp --sport 443 --tcp-flags SYN,ACK SYN,ACK -j DROP 2>/dev/null; do :; done; done`, 90_000);
          r = { ...labRound(variant, round, out.stdout, asked - 300), ...(r.refused ? { refused: r.refused } : {}) };
        } catch (e) {
          r.error = (e as Error).message.slice(0, 200);
        }
        rounds.push(r);
        o.onRound?.(r);
        await pause(3_000);
      }
    } finally {
      await call("POST", `${V2_PREFIX}/v1/machines/${id}/delete`, {}, 60_000).catch(() => null);
      const left = await call("GET", `${V2_PREFIX}/v1/machines/${id}`, undefined, 30_000).catch(() => null);
      console.log(`V2_PAUSE_LAB_DELETED ${variant} ${left?.status ?? "unread"} ${String(left?.body?.machine?.state ?? "")}`);
    }
    return rounds;
  };
  const rounds: LabRound[] = [];
  for (const variant of o.variants ?? LAB_VARIANTS) {
    try {
      rounds.push(...(await one(variant)));
    } catch (e) {
      console.log(`V2_PAUSE_LAB_LOST ${String((e as Error)?.message).slice(0, 200)}`);
    }
  }
  return rounds;
}
