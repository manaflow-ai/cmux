/**
 * Wake-to-first-echo (cloud-journey.ts --wake-echo N, hq#21300): one Cloud machine paused and woken N times by the
 * platform (cloud.machine.pause, a short hold after it reads `paused`, cloud.machine.start). A guest-side probe
 * (wake-echo-probe.py, kept alive across the pauses) marks, on the guest's wall clock, when the guest runs again,
 * when it first reaches the network, when a person-kind client attaches to a terminal of the guest's cmux-tui
 * daemon, and when one typed character's echo comes back. The runner puts the guest's marks on its own clock by an
 * offset (the min-RTT midpoint of a few `date` execs after the wake) and cuts phases, in runner ms:
 *
 *   wake_at       the cloud.machine.start call sent
 *   restore       resumed_at - wake_at              (resumed_at: the probe's first tick after the pause's gap)
 *   net_up        net_up_at - resumed_at            (first successful TCP connect to the platform host's address,
 *                                                    resolved at setup; the name's own resolve is the dns mark)
 *   pty_attach    pty_attach_at - resumed_at        (the daemon is a local unix socket: it runs beside net_up, not
 *                                                    after it, so both count from resumed_at)
 *   echo          echo_at - max(input_at, pty_attach_at)
 *   total         echo_at - wake_at
 *
 * A cycle that fails counts apart (with its cause, causeOf); percentiles are over the cycles that echoed, with n.
 * Before each pause the machine settles out of a transition (pausing, starting) by a deadline, so a cycle never
 * pauses a machine still in flight; the run sets idle_seconds 0 so the platform's own idle pause does not race it.
 */
import { readFileSync } from "node:fs";
import { awaitPaused, percentile } from "./cloud-resume-matrix.ts";

export const PHASES = ["restore", "net_up", "pty_attach", "echo", "total"] as const;
export type Phase = (typeof PHASES)[number];

export const WAKE_DIR = "/tmp/wake-echo";
export const PROBE_SOURCE = () => readFileSync(new URL("./wake-echo-probe.py", import.meta.url), "utf8");

export type Exec = (command: string, timeoutMs?: number) => Promise<{ code: number; stdout: string; stderr: string }>;

export type PauseAnswer = { status: number; body: any };
export type PauseResult = number | { pausedMs: number; warnings?: string[] };

export type GuestMarks = {
  prev_wall?: number; resumed_wall?: number; wall_gap?: number; mono_gap?: number;
  net_up_at?: number; dns_at?: number; conn_at?: number; pty_attach_at?: number; input_at?: number; echo_at?: number; echo_any_at?: number;
  error?: string; marker?: string;
  daemon?: { pid: number | null; start: number | null };
  surface_lost?: Record<string, unknown>;
};

type StartAttempt = { sent_at_ms: number; answered_at_ms: number; http_status: number; machine_status: string | null; timing_ms: Record<string, number> };

export type WakeCycle = {
  i: number;
  ok: boolean;
  error: string;
  at: string;
  paused_ms: number | null;
  answered_ms: number | null;
  first_exec_ms: number | null;
  offset_ms: number | null;
  offset_rtt_ms: number | null;
  offset_pre_ms: number | null;
  /** Round trip of the pre-pause offset's min-RTT sample. */
  offset_pre_rtt_ms?: number | null;
  /** The offset's error (half the min-RTT round trip of the samples used): every mark is +- this on the runner clock. */
  offset_err_ms?: number | null;
  /** Runner-clock ms from wake_at to when the runner read the probe's result: no guest mark can be after it. */
  read_ms?: number | null;
  /** Runner-clock ms from wake_at to each guest mark. */
  marks_ms: Partial<Record<"resumed" | "net_up" | "dns" | "pty_attach" | "input" | "echo" | "echo_any", number>>;
  phases: Partial<Record<Phase, number>>;
  warnings: string[];
  guest: GuestMarks | null;
  state_json: boolean;
  /** Status changes read every 10 s during the hold, ms after the pause answered. */
  hold_status?: { ms: number; status: string }[];
  state_wake: unknown;
  start_retries?: string[];
  start_attempts?: StartAttempt[];
  /**
   * --wake-echo-provider-poll: the provider's own read of the VM (cmux-vm GET /v1/vms/{id}, which reads Freestyle
   * live), sent every N ms from just before the pause until the start answered. Each sample is [sent, answered, state,
   * updatedAt] on the runner clock, ms from wake_at (or from the poll's start, `provider_zero` "poll", when the cycle
   * never reached a wake): the same clock as marks_ms and the pause-did-not-hold stop and resume.
   */
  provider_trace?: ProviderSample[];
  provider_zero?: "wake_at" | "poll";
  /** Runner-clock ms from wake_at to the pause call: where the trace's pause sits. */
  pause_sent_ms?: number;
  /** The guest's stop and resume (ms from wake_at) against the provider's samples around them. */
  provider_at?: ProviderAt;
};

/** [sent ms, answered ms, state, updatedAt] (ms from the trace's zero, runner clock). */
export type ProviderSample = [number, number, string, string];

export type ProviderRead = { state: string; updatedAt?: string };

export type ProviderAt = {
  stopped_ms: number | null;
  resumed_ms: number | null;
  /** The last sample answered before the guest's resume, and the first one sent after it. */
  before_resume: ProviderSample | null;
  after_resume: ProviderSample | null;
  /** Provider samples that read a state other than paused between its first paused read and wake_at. */
  left_paused_before_wake: ProviderSample[];
  /** Samples sent after the guest resumed and answered before wake_at that still read paused. */
  paused_while_guest_ran: ProviderSample[];
};

/**
 * The runner's clock: epoch ms that only move forward (performance.timeOrigin + performance.now()), so an NTP step or
 * slew on the runner during a cycle cannot shift wake_at against the answer, the first exec or the offset samples.
 * Date.now() is the wall clock, which can step backwards: every runner-side mark in a cycle comes from here instead.
 */
export const runnerNow = (): number => performance.timeOrigin + performance.now();

/** Phases from marks already on the runner clock, as ms after wake_at (null: not marked). */
export function phasesOf(m: WakeCycle["marks_ms"]): { phases: Partial<Record<Phase, number>>; warnings: string[] } {
  const phases: Partial<Record<Phase, number>> = {};
  const warnings: string[] = [];
  const { resumed, net_up, pty_attach, input, echo } = m;
  if (resumed !== undefined) phases.restore = resumed;
  if (resumed !== undefined && net_up !== undefined) phases.net_up = net_up - resumed;
  if (resumed !== undefined && pty_attach !== undefined) phases.pty_attach = pty_attach - resumed;
  if (pty_attach !== undefined && echo !== undefined) phases.echo = echo - Math.max(input ?? pty_attach, pty_attach);
  if (echo !== undefined) phases.total = echo;
  for (const [k, v] of Object.entries(phases)) if (v < 0) warnings.push(`${k} ${Math.round(v)} ms is negative (clock offset error)`);
  return { phases, warnings };
}

/**
 * Did the probe's gap end before the start was sent? The marks reach the runner's clock through an offset whose error
 * is at most half the min-RTT sample's round trip (the guest read its clock somewhere inside it), so only a resume
 * earlier than wake_at by more than that is known to be early: the guest ran again before the start (a stall during
 * pausing, or a machine that never paused: run 46160527086 cycle #0, start answered not_paused, resumed -5582 ms). A
 * resume inside the bound is the offset's error, not the wake's (cycle #4 there: -1246 ms at a 1937 ms round trip
 * passed the old fixed -2000 ms bound and was counted as an echo). Without a round trip the old bound stands.
 */
export function earlyResume(resumed: number | undefined, rttMs: number | null | undefined): string {
  if (resumed === undefined) return "";
  const bound = typeof rttMs === "number" && Number.isFinite(rttMs) ? Math.round(rttMs / 2) : 2000;
  return resumed < -bound ? `the probe's gap ended ${-resumed} ms before wake_at, past the clock offset's ${bound} ms error: not this wake` : "";
}

/**
 * Whether a cycle's marks can be a sample at all (artifact 15276659944, run 46158958288 cycle #2: ok with restore
 * -1282 ms and total -1262 ms, and it counted toward the p50/p95 and the wake-on-intent arms). A mark before wake_at
 * inside the offset's error (earlyResume names the ones past it) cannot be told apart from the offset's error, so the
 * wake's length is unknown there: the cycle fails as "timing invalid", in the denominator, its raw signed values kept.
 * The same goes for guest marks out of their own order (one clock, no offset between them), a mark after the runner
 * already read the result, and pre-pause and post-wake offsets that disagree past both errors (the clock moved).
 */
export function timingInvalid(m: WakeCycle["marks_ms"], errMs: number | null | undefined, readMs?: number | null, offsets?: { pre: number | null; preErr: number | null; post: number; postErr: number }): string {
  const e = typeof errMs === "number" && Number.isFinite(errMs) ? Math.round(errMs) : null;
  const bad: string[] = [];
  if (offsets && offsets.pre !== null && offsets.preErr !== null && Math.abs(offsets.post - offsets.pre) > offsets.preErr + offsets.postErr) {
    bad.push(`the guest clock moved ${Math.round(offsets.post - offsets.pre)} ms between the pre-pause and post-wake offsets, past their ${Math.round(offsets.preErr + offsets.postErr)} ms error`);
  }
  for (const k of ["resumed", "net_up", "pty_attach", "input", "echo"] as const) {
    const v = m[k];
    if (typeof v === "number" && v < 0) bad.push(`${k} ${Math.round(v)} ms before wake_at${e === null ? "" : `, inside the offset's ${e} ms error`}`);
  }
  const order: [keyof WakeCycle["marks_ms"], keyof WakeCycle["marks_ms"]][] = [["resumed", "net_up"], ["resumed", "pty_attach"], ["pty_attach", "input"], ["input", "echo"], ["pty_attach", "echo"]];
  for (const [a, b] of order) {
    const x = m[a], y = m[b];
    if (typeof x === "number" && typeof y === "number" && y < x) bad.push(`${b} ${Math.round(y - x)} ms before ${a} on the guest's own clock`);
  }
  if (typeof readMs === "number" && typeof m.echo === "number" && m.echo > readMs + (e ?? 0)) bad.push(`echo at ${Math.round(m.echo)} ms, after the runner read the result at ${Math.round(readMs)} ms`);
  return bad.length ? `timing invalid: ${bad.join("; ")}` : "";
}

/** A failed cycle's cause, so failures group by it: a lost terminal is the daemon's (product), the rest the run's. */
export function causeOf(c: Pick<WakeCycle, "error" | "guest">): string {
  const e = c.error;
  if (c.guest?.surface_lost || /unknown surface/.test(e)) return c.guest?.surface_lost?.same_daemon === false ? "daemon restarted across the wake (product)" : "daemon lost the terminal across the wake (product)";
  if (/before the cycle|not_paused|pause did not land|operation_in_flight|did not settle/.test(e)) return "machine state";
  if (/the pause did not hold/.test(e)) return "pause did not hold (machine)";
  if (/before wake_at\b.*not this wake/.test(e)) return "guest ran before the start (machine or clock)";
  if (/^timing invalid: /.test(e)) return "timing invalid (clock)";
  if (/no probe result|clock offset|^exec: |vm_unavailable/.test(e)) return "guest unreachable";
  if (/guest probe: net|no TCP connect/.test(e)) return "guest network";
  if (/guest probe/.test(e)) return "guest probe";
  if (/cloud\.machine\.start|cloud\.machine\.pause/.test(e)) return "platform op";
  return "other";
}

/**
 * Causes that say the cycle measured no wake at all (the guest never stopped for the hold, or ran again before the
 * start), not that waking is broken: they do not count toward the failure streak, which stops a run whose wakes fail.
 * Run 46176743563 stopped after 3 of 50 cycles on two pauses that did not hold and one early run, so it measured
 * nothing; a run of them still stops at `IDLE_STREAK` in a row.
 */
export const NO_WAKE_CAUSES = new Set(["pause did not hold (machine)", "guest ran before the start (machine or clock)"]);
export const IDLE_STREAK = 8;

/** Whether the run stops after these cycles: `streakMax` counting failures in a row, or IDLE_STREAK of any failure. */
export function streakStop(cycles: Pick<WakeCycle, "ok" | "error" | "guest">[], streakMax: number): string {
  let counting = 0;
  let any = 0;
  for (let k = cycles.length - 1; k >= 0 && !cycles[k]!.ok; k--) {
    any++;
    if (!NO_WAKE_CAUSES.has(causeOf(cycles[k]!))) counting++;
  }
  // counting failures in a row, skipping no-wake ones between them
  if (counting >= streakMax) return `${streakMax} failed cycles in a row`;
  if (any >= IDLE_STREAK) return `${any} cycles in a row measured no wake`;
  return "";
}

/**
 * The guest's tick gaps since the arm (gaps.log lines, guest wall ms): did the guest stop for the hold? A pause that
 * held shows one gap of at least `minGapMs` after `armedAt`. Run 46176743563 cycle #0: the machine read paused in
 * 7.07 s, yet the guest's only gap after the arm was 1112 ms, ending about 5 s before the start, and no result came:
 * the guest ran through the hold, so there was no wake to time. Returns the failure, or "" when a held gap is there
 * or the log cannot say (unread).
 */
const signed = (ms: number) => `${ms >= 0 ? "+" : ""}${Math.round(ms)}`;

/** The process on an outbound packet's local port ("out tcp 169.254.77.2:34652>..."), as the sniffer's ss read it. */
export function senderOf(p: [number, string, string], procs?: Record<string, string>): string {
  if (!procs || p[1] !== "out") return "";
  const port = /:(\d+)>/.exec(p[2])?.[1];
  const who = port ? procs[port] : undefined;
  return who ? ` (${who})` : "";
}

export function pauseHeld(gapsLog: string, armedAt: number | null, minGapMs: number, at?: { offset: number; wakeAt: number }): string {
  if (armedAt === null) return "";
  const gaps: { resumed_wall: number; wall_gap: number; woke_by?: { peer?: string; proc?: string; rcv_after_resume_ms?: number }[] }[] = [];
  for (const line of gapsLog.split("\n")) {
    if (!line.trim().startsWith("{")) continue;
    try {
      const g = JSON.parse(line.trim());
      if (typeof g.resumed_wall === "number" && typeof g.wall_gap === "number" && g.resumed_wall > armedAt) gaps.push(g);
    } catch { /* a torn line */ }
  }
  if (gaps.some((g) => g.wall_gap >= minGapMs)) return "";
  // The sniffer's lines (sniff.log, root, beside the probe): the first packets after each resume, kernel order.
  const sniffs: { resumed_wall: number; pkts: [number, string, string][]; procs?: Record<string, string> }[] = [];
  for (const line of gapsLog.split("\n")) {
    if (!line.trim().startsWith("{")) continue;
    try {
      const g = JSON.parse(line.trim());
      if (typeof g.resumed_wall === "number" && Array.isArray(g.pkts)) sniffs.push(g);
    } catch { /* a torn line */ }
  }
  const top = gaps.reduce<(typeof gaps)[number] | null>((a, g) => (a && a.wall_gap >= g.wall_gap ? a : g), null);
  const longest = top ? Math.round(top.wall_gap) : 0;
  // Where the longest gap sat against the start, runner clock: late to stop (ends after wake_at) or woke early (before).
  const where = top && at
    ? `, stopped ${signed(top.resumed_wall - top.wall_gap - at.offset - at.wakeAt)} and resumed ${signed(top.resumed_wall - at.offset - at.wakeAt)} ms from wake_at`
    : "";
  // The flows that received data as the guest ran again (the probe's ss lastrcv): what woke a machine that reads paused.
  const woke = top?.woke_by?.length
    ? `; data in at the resume: ${top.woke_by.slice(0, 3).map((w) => `${w.peer ?? "?"} ${w.proc ?? ""} ${signed(w.rcv_after_resume_ms ?? 0)} ms`.replace(/\s+/g, " ")).join(", ")}`
    : "";
  const sn = top ? sniffs.find((x) => Math.abs(x.resumed_wall - top.resumed_wall) < 1_500) : undefined;
  const firstOut = sn ? sn.pkts.findIndex((p) => p[1] === "out") : -1;
  const before = sn ? sn.pkts.slice(0, firstOut < 0 ? sn.pkts.length : firstOut).filter((p) => p[1] === "in") : [];
  const sniffed = sn
    ? `; packets after the resume: ${before.length ? `in before any out: ${before.slice(0, 3).map((p) => p[2]).join(" | ")}` : "none in before the guest's first send"}; first: ${sn.pkts.slice(0, 4).map((p) => `${p[1]} ${p[2]}${senderOf(p, sn.procs)}`).join(" | ") || "none in 3 s"}`
    : "";
  return gaps.length
    ? `the pause did not hold: since the arm the guest's longest tick gap was ${longest} ms (${gaps.length} gaps)${where}, under the hold's ${minGapMs} ms${woke}${sniffed}`
    : `the pause did not hold: the guest ticked through the hold with no gap over 1 s since the arm`;
}

/** The ask's bar (lane-10, 11-28): "a slept 2 vCPU/4 GiB Cloud machine resumes to an echoed keystroke, p95 <= 1.0 s". */
export const ACCEPT_P95_MS = 1000;
const OVER = Number.MAX_SAFE_INTEGER;

/**
 * Wake-to-first-echo p95 over every cycle asked, not just the ones that echoed: a failed, invalid or never-run cycle
 * is over the bar (Infinity), so a run with more than 5% of its cycles failed cannot meet it, and n is the asked
 * count. `err_ms` is the largest offset error among the valid samples: the p95 is +- that.
 */
export function acceptance(cycles: WakeCycle[], asked: number | null, targetMs = ACCEPT_P95_MS) {
  const n = Math.max(asked ?? cycles.length, cycles.length);
  const totals = cycles.filter((c) => c.ok && typeof c.phases.total === "number").map((c) => c.phases.total!);
  // A finite stand-in for "over the bar": percentile's sort cannot order two Infinities (Infinity - Infinity is NaN).
  const xs = [...totals, ...Array(n - totals.length).fill(OVER)];
  const raw = xs.length ? percentile(xs, 95) : null;
  const p95 = raw === OVER ? Number.POSITIVE_INFINITY : raw;
  const errs = cycles.filter((c) => c.ok && typeof c.offset_err_ms === "number").map((c) => c.offset_err_ms!);
  const err = errs.length ? Math.max(...errs) : null;
  return { asked: n, valid: totals.length, p95, err_ms: err, target_ms: targetMs, met: p95 !== null && Number.isFinite(p95) && p95 <= targetMs };
}

export function summarize(cycles: WakeCycle[], asked?: number | null) {
  const echoed = cycles.filter((c) => c.ok);
  const row = (p: Phase) => {
    const xs = echoed.map((c) => c.phases[p]).filter((x): x is number => typeof x === "number");
    return { phase: p, n: xs.length, p50: percentile(xs, 50), p95: percentile(xs, 95), max: xs.length ? Math.max(...xs) : null };
  };
  const rows = PHASES.map(row);
  const parts = rows.filter((r) => r.phase !== "total" && r.p95 !== null);
  const biggest = parts.length ? parts.reduce((a, b) => ((b.p95 ?? 0) > (a.p95 ?? 0) ? b : a)).phase : null;
  const causes: Record<string, number> = {};
  for (const c of cycles) if (!c.ok) causes[causeOf(c)] = (causes[causeOf(c)] ?? 0) + 1;
  return { cycles: cycles.length, echoed: echoed.length, failed: cycles.length - echoed.length, rows, biggest, causes, acceptance: acceptance(cycles, asked ?? null) };
}

/**
 * Restore split (goal competitive-agent-computer-beyond, RFD 0167 row 3): restore is the start's answer plus the wait
 * after it until the guest runs. Run 46000366770 (staging, n 13): answer p50 1.11 s, max 7.33 s; after it p50 3.34 s,
 * max 136.79 s, so most of restore came after the platform had answered. `answer` is cloud.machine.start's wall time
 * on the runner (with any retries), `vmapi` and `provider` its Server-Timing (the VM API call and the provider's own ms
 * in it, absent when it did not say), and `after_answer` restore less answer: the provider's resume and the guest's
 * first tick, which no platform stage times.
 */
export const RESTORE_PARTS = ["answer", "vmapi", "provider", "after_answer"] as const;
export type RestorePart = (typeof RESTORE_PARTS)[number];
export function restoreParts(c: Pick<WakeCycle, "ok" | "phases" | "answered_ms" | "start_attempts">): Partial<Record<RestorePart, number>> {
  const out: Partial<Record<RestorePart, number>> = {};
  // A restore under 0 is inside the clock offset's error (earlyResume failed the rest): its split would read the
  // offset, not the wake, so the cycle counts in no part rather than as an after_answer of 0.
  if (!c.ok || typeof c.phases.restore !== "number" || c.phases.restore < 0 || c.answered_ms === null) return out;
  out.answer = c.answered_ms;
  out.after_answer = Math.max(0, c.phases.restore - c.answered_ms);
  const last = c.start_attempts?.at(-1)?.timing_ms;
  if (last && Number.isFinite(last.vmapi)) out.vmapi = last.vmapi;
  if (last && Number.isFinite(last.provider)) out.provider = last.provider;
  return out;
}
export function restoreSplit(cycles: WakeCycle[]) {
  const parts = cycles.map(restoreParts);
  return RESTORE_PARTS.map((part) => {
    const xs = parts.map((p) => p[part]).filter((x): x is number => typeof x === "number");
    return { part, n: xs.length, p50: percentile(xs, 50), p95: percentile(xs, 95), max: xs.length ? Math.max(...xs) : null };
  });
}
export function restoreSplitMarkdown(cycles: WakeCycle[]): string {
  const f = (x: number | null) => (x === null ? "-" : (x / 1000).toFixed(2));
  const lines = ["### Restore split: the start's answer, then the wait until the guest runs", "", "| part | n | p50 | p95 | max |", "|---|---|---|---|---|"];
  for (const r of restoreSplit(cycles)) lines.push(`| ${r.part} | ${r.n} | ${f(r.p50)} | ${f(r.p95)} | ${f(r.max)} |`);
  return `${lines.join("\n")}\n`;
}

/**
 * Wake on intent (cmux#55110, hq#21300): the app starts the wake at the person's intent (focus, a terminal shown, an
 * unlock) instead of at the first key, `lead` ms before that key. The hint changes when the start is sent, never the
 * wake itself, so each measured cycle gives its intent arm too, paired, with no extra machine: on a client-side timer
 * the key lands at wake_at + lead and its echo is seen at echo_at. Before the guest is ready the key waits in the client
 * and echoes at echo_at (key-to-echo = echo - lead); once it is ready the key's echo takes the cycle's own echo phase
 * (echo - input). So key-to-echo = echo - min(input, lead); lead 0 is the baseline (the typing prewarm wakes at the key):
 * echo - 0 = wake-to-first-echo.
 */
/** A prefetch A/B run's cycles carry `arm` (cmux#54915's artifacts); a plain run's cycles are all "off". */
export type PrefetchArm = "off" | "on";
const armOf = (c: WakeCycle): PrefetchArm => ((c as WakeCycle & { arm?: PrefetchArm }).arm ?? "off");
export const INTENT_TARGET_MS = 1000;
/** The leads each table shows: until hq#21300 has the app's own `wake hint outcome ... tag=used ... ms=` lines (the
 *  hint's resume to the first input, which is the lead), a sweep of plausible focus-to-first-key gaps. */
export const INTENT_LEADS_MS = [500, 1000, 2000, 4000];
/** Idle bound of a hint wake nobody used (cmux-cloud-handlers `wake_hint::IDLE_BOUND_MS`). */
export const INTENT_IDLE_BOUND_MS = 30_000;
export function keyToEcho(c: Pick<WakeCycle, "ok" | "marks_ms">, leadMs: number): number | null {
  const { echo, input } = c.marks_ms;
  if (!c.ok || echo === undefined || input === undefined) return null;
  return Math.round(echo - Math.min(input, Math.max(0, leadMs)));
}
/** The four arms (prefetch off/on x hint at lead 0 / `leadMs`) over cycles of a prefetch A/B run, n and p50/p95 each. */
export function intentArms(cycles: WakeCycle[], leadMs: number, targetMs = INTENT_TARGET_MS) {
  const arms = [
    { arm: "baseline", prefetch: "off" as PrefetchArm, lead: 0 },
    { arm: "prefetch", prefetch: "on" as PrefetchArm, lead: 0 },
    { arm: "wake-on-intent", prefetch: "off" as PrefetchArm, lead: leadMs },
    { arm: "both", prefetch: "on" as PrefetchArm, lead: leadMs },
  ];
  return arms.map((a) => {
    const xs = cycles.filter((c) => armOf(c) === a.prefetch).map((c) => keyToEcho(c, a.lead)).filter((x): x is number => x !== null);
    return { ...a, n: xs.length, p50: percentile(xs, 50), p95: percentile(xs, 95), under_target: xs.filter((x) => x <= targetMs).length };
  });
}
/**
 * What one false hint wake (no input within the bound, re-paused) costs, per measured cycle: the wait from the start's
 * answer to running (the bound counts from running), the bound, and the pause until it lands.
 */
export function falseWakeCost(cycles: WakeCycle[]) {
  const xs = cycles.filter((c) => c.ok && typeof c.phases.restore === "number" && c.answered_ms !== null && c.paused_ms !== null)
    .map((c) => Math.max(0, c.phases.restore! - c.answered_ms!) + INTENT_IDLE_BOUND_MS + c.paused_ms!);
  return { n: xs.length, p50: percentile(xs, 50), p95: percentile(xs, 95) };
}
export function intentMarkdown(cycles: WakeCycle[], leadsMs: number[], targetMs = INTENT_TARGET_MS): string {
  const f = (x: number | null) => (x === null ? "-" : (x / 1000).toFixed(2));
  const lines = ["### Wake on intent: key-to-echo by arm (client timer, paired cycles)", "", `Target ${f(targetMs)} s. Lead: the hint's start before the first key.`, "", "| lead | arm | n | p50 | p95 | under target |", "|---|---|---|---|---|---|"];
  for (const lead of leadsMs) for (const a of intentArms(cycles, lead, targetMs)) lines.push(`| ${f(lead)} | ${a.arm} | ${a.n} | ${f(a.p50)} | ${f(a.p95)} | ${a.under_target}/${a.n} |`);
  const cost = falseWakeCost(cycles);
  lines.push("", `A false wake (no input in ${INTENT_IDLE_BOUND_MS / 1000} s) costs ${f(cost.p50)} s awake p50, ${f(cost.p95)} s p95 (n ${cost.n}): wait to running + the bound + the pause.`);
  return `${lines.join("\n")}\n`;
}

/** The deployment the run measured (meta.deploy, read by the journey before and after the cycles), never an API version. */
function deployLines(meta: Record<string, unknown>): string[] {
  const d = meta.deploy as Record<string, { commit: string | null; commit_unavailable: string | null } | undefined> | undefined;
  // An updater swap mid-run is a different product than the one asked about: name it so its cycles are not read as the starting build's.
  const swap = meta.daemon_before && meta.daemon_after && meta.daemon_before !== meta.daemon_after
    ? [`**Updater swap during the run**: daemon ${String(meta.daemon_before)} -> ${String(meta.daemon_after)}; cycles straddle two builds (guest-updater.json has the swap).`] : [];
  if (!d) return ["Serving deploy: not read.", ...swap];
  const one = (k: string) => (d[k]?.commit ? d[k]!.commit!.slice(0, 12) : `unread (${d[k]?.commit_unavailable ?? "not read"})`);
  const lines = [`Serving deploy: platform ${one("platform_before")} before, ${one("platform_after")} after; API ${one("api_before")}. Daemon ${String(meta.daemon_before ?? "?")} at running, ${String(meta.daemon_after ?? "?")} at the end.`];
  return [...lines, ...swap];
}

export function wakeEchoMarkdown(cycles: WakeCycle[], meta: Record<string, unknown>): string {
  const asked = typeof meta.asked === "number" ? meta.asked : null;
  const s = summarize(cycles, asked);
  const a = s.acceptance;
  const f = (x: number | null) => (x === null ? "-" : (x / 1000).toFixed(2));
  const lines = [
    `Machine ${meta.machine ?? "?"}, size ${JSON.stringify(meta.size ?? "?")}. ${s.cycles}${asked !== null && asked !== s.cycles ? ` of ${asked} asked` : ""} cycles: ${s.echoed} echoed, ${s.failed} failed (counted apart). Seconds, runner clock; percentiles over the ${s.echoed} that echoed.`,
    "",
    "| phase | n | p50 | p95 | max |",
    "|---|---|---|---|---|",
    ...s.rows.map((r) => `| ${r.phase === "total" ? "**wake-to-first-echo**" : r.phase} | ${r.n} | ${f(r.p50)} | ${f(r.p95)} | ${f(r.max)} |`),
    "",
    `Acceptance (p95 <= ${f(a.target_ms)} s over all ${a.asked} asked; failed or invalid cycles count over it): p95 ${a.p95 === null ? "-" : Number.isFinite(a.p95) ? `${f(a.p95)} s +- ${f(a.err_ms)} s` : "over the bar (failures past 5%)"}, ${a.valid} valid of ${a.asked}: **${a.met ? "met" : "not met"}**.`,
    ...deployLines(meta),
    "",
    `Biggest phase by p95: **${s.biggest ?? "none"}**. state.json carried a wake block in ${cycles.filter((c) => c.state_wake != null).length} of ${cycles.length} cycles.`,
  ];
  lines.push("", restoreSplitMarkdown(cycles).trimEnd());
  lines.push("", intentMarkdown(cycles, INTENT_LEADS_MS).trimEnd());
  const provider = providerMarkdown(cycles);
  if (provider) lines.push("", provider.trimEnd());
  if (meta.stopped) lines.push("", `Stopped early: ${meta.stopped}.`);
  const bad = cycles.filter((c) => !c.ok);
  if (bad.length) {
    lines.push("", "Failures by cause:", ...Object.entries(s.causes).map(([k, v]) => `- ${k}: ${v}`));
    lines.push("", "Failed cycles:", ...bad.map((c) => `- #${c.i} (${causeOf(c)}): ${c.error}${c.guest?.surface_lost ? ` — evidence ${JSON.stringify(c.guest.surface_lost).slice(0, 600)}` : ""}`));
  }
  const warn = cycles.filter((c) => c.warnings.length);
  if (warn.length) lines.push("", "Warnings:", ...warn.map((c) => `- #${c.i}: ${c.warnings.join("; ")}`));
  return `${lines.join("\n")}\n`;
}

/** The guest's clock minus the runner's from `n` `date` execs: the min-RTT sample's midpoint offset. */
export async function clockOffset(exec: Exec, n = 4): Promise<{ offset: number; rtt: number } | null> {
  let best: { offset: number; rtt: number } | null = null;
  for (let k = 0; k < n; k++) {
    const t0 = runnerNow();
    const r = await exec("date +%s%3N", 30_000).catch(() => null);
    const t1 = runnerNow();
    const g = r && /^\d{13}$/m.exec(r.stdout)?.[0];
    if (!g) continue;
    const s = { offset: Number(g) - (t0 + t1) / 2, rtt: t1 - t0 };
    if (!best || s.rtt < best.rtt) best = s;
  }
  return best;
}

export type WakeEchoDeps = {
  exec: Exec;
  guest: string;
  netHost: string;
  netPort: number;
  /** pause call, then resolves once the machine reads paused (ms from the call to the read). */
  pause: () => Promise<PauseResult>;
  /** cloud.machine.start, answered; resolves with a note per retry it took (startWithRetry). */
  wake: (recordAttempt?: (attempt: StartAttempt) => void) => Promise<void | string[]>;
  status: (timeoutMs?: number) => Promise<string>;
  holdMs: number;
  /** Diagnostic: close outbound 443 links and reject new ones but the API host's while the machine sleeps (probe.py quiet). */
  quiet?: boolean;
  deadlineAt?: number;
  failStreak?: number;
  log: (line: string) => void;
  onCycle: (all: WakeCycle[]) => void;
  /** Why the run stopped before n cycles (failure streak, deadline). */
  onStop?: (why: string) => void;
  settleMs?: number;
  sleep?: (ms: number) => Promise<void>;
  /** Diagnostic (--wake-echo-provider-poll): the provider's own read of the VM, polled every providerPollMs. */
  providerState?: (timeoutMs: number) => Promise<ProviderRead>;
  providerPollMs?: number;
};

const sleepMs = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));
const short = (s: string) => s.replace(/\s+/g, " ").slice(0, 300);

/**
 * Reconcile a pause whose accepted request has no terminal answer by reading the same machine until it is paused.
 * A non-200 answer, including an HTTP 503, remains a failed pause because acceptance was not established.
 */
export async function pauseWithReconciliation(
  request: () => Promise<PauseAnswer>,
  status: () => Promise<string>,
  startedAt: number,
  deadlineMs: number,
  now: () => number = runnerNow,
  wait: (ms: number) => Promise<void> = sleepMs,
): Promise<{ pausedMs: number; warnings?: string[] }> {
  const answer = await request();
  const accepted = answer.status === 200 && answer.body?.ok === true;
  const indeterminate = answer.status === 200 && answer.body?.ok !== true
    && answer.body?.error?.code === "mutation.indeterminate"
    && answer.body?.error?.retryable === true;
  if (!accepted && !indeterminate) {
    const detail = short(JSON.stringify(answer.body?.error ?? answer.body));
    throw new Error(`cloud.machine.pause: HTTP ${answer.status} ${detail}`);
  }
  let pausedMs: number;
  try {
    pausedMs = await awaitPaused(status, startedAt, deadlineMs, now, wait);
  } catch (e) {
    if (indeterminate) {
      throw new Error(`${(e as Error).message} (pause response mutation.indeterminate; status reconciliation failed)`);
    }
    throw e;
  }
  return indeterminate
    ? { pausedMs, warnings: ["pause response mutation.indeterminate; reconciled by machine status"] }
    : { pausedMs };
}

/** Writes the probe to the guest and runs its setup (daemon socket, terminal, dry run). Returns the setup JSON. */
export async function setupProbe(d: Pick<WakeEchoDeps, "exec" | "guest" | "netHost" | "netPort" | "log">): Promise<Record<string, any>> {
  const b64 = Buffer.from(PROBE_SOURCE()).toString("base64");
  const w = await d.exec(`${d.guest}mkdir -p ${WAKE_DIR} && echo ${b64} | base64 -d > ${WAKE_DIR}/probe.py && echo wrote`, 60_000);
  if (!w.stdout.includes("wrote")) throw new Error(`probe write: ${short(w.stderr || w.stdout)}`);
  const r = await d.exec(`${d.guest}python3 ${WAKE_DIR}/probe.py setup ${WAKE_DIR} "$c" ${d.netHost} ${d.netPort} 2>&1`, 120_000);
  const line = /@@setup (\{.*\})/.exec(r.stdout)?.[1];
  if (!line) throw new Error(`probe setup printed no result: ${short(r.stdout + r.stderr)}`);
  const s = JSON.parse(line);
  d.log(`wake-echo setup: ${JSON.stringify(s).slice(0, 1500)}`);
  if (!s.ok) throw new Error(`probe setup failed: ${short(JSON.stringify(s))}`);
  return s;
}

const ENSURE_PROBE = `if ! [ -s ${WAKE_DIR}/pid ] || ! kill -0 "$(cat ${WAKE_DIR}/pid)" 2>/dev/null; then nohup setsid python3 ${WAKE_DIR}/probe.py run ${WAKE_DIR} >> ${WAKE_DIR}/probe.log 2>&1 < /dev/null & echo $! > ${WAKE_DIR}/pid; echo @@started; sleep 1; fi; echo "@@probe $(cat ${WAKE_DIR}/pid)"; if ! [ -s ${WAKE_DIR}/sniff.pid ] || ! sudo -n kill -0 "$(cat ${WAKE_DIR}/sniff.pid)" 2>/dev/null; then sudo -n sh -c 'nohup setsid python3 ${WAKE_DIR}/probe.py sniff ${WAKE_DIR} >> ${WAKE_DIR}/sniff.err 2>&1 < /dev/null & echo $! > ${WAKE_DIR}/sniff.pid' 2>/dev/null || echo "@@nosniff"; fi`;

const STEADY = new Set(["running", "paused"]);

export type StartAnswer = { status: number; body: any };

/**
 * cloud.machine.start until it lands, by a deadline. Run 45481652567 lost 5 of 50 cycles to two refusals that are
 * the platform's to settle, not the guest's: `mutation.indeterminate` (retryable; "retry with the same key": the same
 * key is sent again) and `not_paused` while the machine reads `pausing` right after cloud.machine.get read `paused`
 * (operation_in_flight: wait for it to settle, then a new key). Each retry is a note in the cycle's warnings, and
 * the cycle's wake_at stays the first call's, so the wait counts in restore.
 */
export async function startWithRetry(
  call: (key: string) => Promise<StartAnswer>,
  newKey: () => string,
  status: () => Promise<string>,
  deadlineMs: number,
  sleep: (ms: number) => Promise<void>,
  now: () => number = runnerNow,
): Promise<string[]> {
  const notes: string[] = [];
  const t0 = now();
  let key = newKey();
  for (;;) {
    const r = await call(key);
    if (r.status === 200 && r.body?.ok === true) return notes;
    const err = r.body?.error ?? r.body;
    const what = `cloud.machine.start: HTTP ${r.status} ${short(typeof err === "string" ? err : JSON.stringify(err))}`;
    const code = String(err?.code ?? "");
    const pausing = code === "cloud.machine.not_paused" && err?.details?.state === "pausing";
    const retryable = r.status >= 500 || err?.retryable === true || pausing;
    if (!retryable || now() - t0 >= deadlineMs) throw new Error(notes.length ? `${what} (after ${notes.length} retries: ${notes.join("; ")})` : what);
    notes.push(`${code || `HTTP ${r.status}`} at ${now() - t0} ms`);
    if (pausing) {
      const st = await settle(status, Math.max(1_000, deadlineMs - (now() - t0)), sleep, now);
      if (st === "running") return notes;
      key = newKey();
    } else {
      await sleep(1_000);
    }
  }
}

/** Runs an exec until it answers (the guest can be unreachable for a moment after the machine reads running). */
async function execAnswered(d: WakeEchoDeps, command: string, deadlineMs: number, sleep: (ms: number) => Promise<void>) {
  const end = runnerNow() + deadlineMs;
  for (;;) {
    try {
      return await d.exec(command, 60_000);
    } catch (e) {
      if (runnerNow() >= end) throw e;
      await sleep(1_000);
    }
  }
}

/** Polls the machine's status until it reads running or paused (out of pausing, starting, ...), by a deadline. */
export async function settle(status: (timeoutMs?: number) => Promise<string>, deadlineMs: number, sleep: (ms: number) => Promise<void>, now: () => number = runnerNow): Promise<string> {
  const end = now() + deadlineMs;
  let last = "unread";
  for (;;) {
    last = await status(Math.max(1, end - now())).catch((e: Error) => `unread (${e.message})`);
    if (STEADY.has(last)) return last;
    const remaining = end - now();
    if (remaining <= 0) throw new Error(`machine did not settle: read ${last} ${Math.round(deadlineMs / 1000)} s on`);
    await sleep(Math.min(500, remaining));
  }
}

/** Settles the machine, wakes it when it settled paused, and waits for running. */
async function ensureRunning(d: WakeEchoDeps, sleep: (ms: number) => Promise<void>): Promise<void> {
  const ms = d.settleMs ?? 180_000;
  if ((await settle(d.status, ms, sleep)) === "running") return;
  await d.wake();
  if ((await settle(d.status, ms, sleep)) !== "running") throw new Error("machine read paused after a start");
}

/** At most this many provider samples a cycle: a read that answers at once can't grow the cycle's record without bound. */
export const PROVIDER_SAMPLES_MAX = 2_000;

/**
 * Reads the provider's state one call at a time, each sent `everyMs` after the last was sent (or at once when the
 * last took longer), until stop(). Samples are absolute runner-clock ms; a failed read is recorded as its error.
 */
export function pollProvider(read: (timeoutMs: number) => Promise<ProviderRead>, everyMs: number, sleep: (ms: number) => Promise<void>, now: () => number = runnerNow) {
  const samples: ProviderSample[] = [];
  let stopped = false;
  const startedAt = now();
  const loop = (async () => {
    while (!stopped && samples.length < PROVIDER_SAMPLES_MAX) {
      const sent = now();
      const r = await read(Math.max(1_000, everyMs * 8)).catch((e: unknown): ProviderRead => ({ state: `unread (${short(String((e as Error)?.message ?? e)).slice(0, 120)})` }));
      const answered = now();
      samples.push([sent, answered, r.state, r.updatedAt ?? ""]);
      const wait = everyMs - (answered - sent);
      if (!stopped) await sleep(Math.max(0, wait));
    }
  })();
  return {
    startedAt,
    /** Ends the poll after the read in flight; resolves with every sample. */
    stop: async (): Promise<ProviderSample[]> => { stopped = true; await loop; return samples; },
  };
}

/** Samples moved to ms from `zero`. */
export const providerRel = (samples: ProviderSample[], zero: number): ProviderSample[] =>
  samples.map(([s, a, st, u]) => [Math.round(s - zero), Math.round(a - zero), st, u]);

/** The stop and resume a pauseHeld failure names (ms from wake_at), or nulls. */
export function heldTimes(message: string): { stopped: number | null; resumed: number | null } {
  const m = /stopped ([-+]\d+) and resumed ([-+]\d+) ms from wake_at/.exec(message);
  return m ? { stopped: Number(m[1]), resumed: Number(m[2]) } : { stopped: null, resumed: null };
}

/**
 * Lines the provider's samples (ms from wake_at) up with the guest's stop and resume on the same clock. `errMs` is the
 * guest clock's offset error: a sample counts as after the resume only once it was sent more than errMs past it.
 */
export function providerAt(trace: ProviderSample[], stopped: number | null, resumed: number | null, errMs: number): ProviderAt {
  const firstPaused = trace.findIndex((x) => x[2] === "paused");
  const left = firstPaused < 0 ? [] : trace.slice(firstPaused + 1).filter((x) => x[0] < 0 && x[2] !== "paused" && !x[2].startsWith("unread"));
  const before = resumed === null ? null : [...trace].reverse().find((x) => x[1] < resumed - errMs) ?? null;
  const after = resumed === null ? null : trace.find((x) => x[0] > resumed + errMs) ?? null;
  const ran = resumed === null ? [] : trace.filter((x) => x[0] > resumed + errMs && x[1] < 0 && x[2] === "paused");
  return { stopped_ms: stopped, resumed_ms: resumed, before_resume: before, after_resume: after, left_paused_before_wake: left, paused_while_guest_ran: ran };
}

/** The trace's state changes: "state@sent" for the first sample of each run of one state. */
export function providerChanges(trace: ProviderSample[]): string {
  const out: string[] = [];
  let last = "";
  for (const [sent, , st] of trace) if (st !== last) { out.push(`${st}@${signed(sent)}`); last = st; }
  return out.join(" ");
}

const sampleText = (x: ProviderSample | null) => (x ? `${x[2]} (sent ${signed(x[0])}, answered ${signed(x[1])})` : "none");

/** One line for a cycle's failure or record: what the provider read around the guest's resume. */
export function providerAtText(at: ProviderAt): string {
  if (at.resumed_ms === null) return "";
  return `provider read ${sampleText(at.before_resume)} before the guest's resume at ${signed(at.resumed_ms)} and ${sampleText(at.after_resume)} after it`
    + (at.paused_while_guest_ran.length ? `; ${at.paused_while_guest_ran.length} reads of paused after the resume and before wake_at` : "")
    + (at.left_paused_before_wake.length ? `; left paused before wake_at: ${at.left_paused_before_wake.slice(0, 3).map((x) => `${x[2]}@${signed(x[0])}`).join(" ")}` : "");
}

/** The provider poll's section of the report: per cycle, the guest's stop and resume and the provider's state changes. */
export function providerMarkdown(cycles: WakeCycle[]): string {
  const traced = cycles.filter((c) => c.provider_trace);
  if (!traced.length) return "";
  const at = traced.filter((c) => c.provider_at);
  const left = at.filter((c) => c.provider_at!.left_paused_before_wake.length);
  const ran = at.filter((c) => c.provider_at!.paused_while_guest_ran.length);
  const early = at.filter((c) => c.provider_at!.resumed_ms !== null && c.provider_at!.resumed_ms < 0);
  return [
    "## Provider state through the pause (diagnostic)",
    "",
    "The provider's own read of the VM (cmux-vm GET /v1/vms/{id}, a live Freestyle read), from just before the pause until the start answered. Every time is runner-clock ms from wake_at; the guest's stop and resume are its tick gap on the same clock (+- the offset error).",
    "",
    `- cycles traced: ${traced.length}; guest resumed before wake_at: ${early.length}`,
    `- provider read a state other than paused after paused and before wake_at: ${left.length}${left.length ? ` (#${left.map((c) => c.i).join(", #")})` : ""}`,
    `- provider read paused after the guest resumed, before wake_at: ${ran.length}${ran.length ? ` (#${ran.map((c) => c.i).join(", #")})` : ""}`,
    "",
    "| cycle | ok | pause sent | guest stopped | guest resumed | provider states (state@sent) | around the resume |",
    "|---:|:---:|---:|---:|---:|:---|:---|",
    ...traced.map((c) => `| ${c.i} | ${c.ok ? "yes" : "no"} | ${c.pause_sent_ms === undefined ? "-" : signed(c.pause_sent_ms)} | ${c.provider_at?.stopped_ms == null ? "-" : signed(c.provider_at.stopped_ms)} | ${c.provider_at?.resumed_ms == null ? "-" : signed(c.provider_at.resumed_ms)} | ${providerChanges(c.provider_trace!)}${c.provider_zero === "poll" ? " (from the poll's start)" : ""} | ${c.provider_at ? `${sampleText(c.provider_at.before_resume)} / ${sampleText(c.provider_at.after_resume)}` : "-"} |`),
    "",
  ].join("\n");
}

const marker = (i: number) => "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"[i % 62]!;

export async function runWakeEcho(d: WakeEchoDeps, n: number): Promise<WakeCycle[]> {
  const sleep = d.sleep ?? sleepMs;
  const cycles: WakeCycle[] = [];
  const streakMax = d.failStreak ?? 3;
  for (let i = 0; i < n; i++) {
    if (d.deadlineAt && Date.now() > d.deadlineAt - 150_000) { d.log(`wake-echo: deadline near, stopping after ${i} cycles`); d.onStop?.(`deadline near after ${i} of ${n} cycles`); break; }
    const c: WakeCycle = { i, ok: false, error: "", at: new Date().toISOString(), paused_ms: null, answered_ms: null, first_exec_ms: null, offset_ms: null, offset_rtt_ms: null, offset_pre_ms: null, offset_pre_rtt_ms: null, offset_err_ms: null, read_ms: null, marks_ms: {}, phases: {}, warnings: [], guest: null, state_json: false, state_wake: null };
    cycles.push(c);
    let poll: ReturnType<typeof pollProvider> | null = null;
    let wakeSeen: number | null = null;
    // Stops the provider poll (once) and keeps its samples on the cycle, from wake_at when the cycle reached it.
    const endPoll = async () => {
      if (!poll) return;
      const p = poll;
      poll = null;
      const samples = await p.stop();
      c.provider_zero = wakeSeen === null ? "poll" : "wake_at";
      c.provider_trace = providerRel(samples, wakeSeen ?? p.startedAt);
    };
    try {
      // A machine still pausing (or starting) from the last cycle settles first; one that settled paused is woken.
      await ensureRunning(d, sleep);
      const minGap = Math.max(0, d.holdMs - 500);
      const arm = await execAnswered(d, `${d.guest}rm -f ${WAKE_DIR}/result.${i}.json; echo '{"seq":${i},"marker":"${marker(i)}","min_gap_ms":${minGap}}' > ${WAKE_DIR}/arm; ${ENSURE_PROBE}; echo "@@armed_at $(date +%s%3N)"`, 120_000, sleep);
      if (!arm.stdout.includes("@@probe")) throw new Error(`arm: ${short(arm.stderr || arm.stdout)}`);
      if (d.quiet) {
        const q = await d.exec(`sudo -n python3 ${WAKE_DIR}/probe.py quiet ${d.netHost} 2>&1`, 30_000).catch((e) => ({ stdout: String(e), stderr: "" }));
        const peers = /@@quiet (\{.*\})/.exec(q.stdout)?.[1];
        c.warnings.push(peers ? `quiet: new 443 rejected but the API host and cmux-rd: ${peers}` : `quiet failed: ${short(q.stdout)}`);
      }
      const armedAtRaw = Number(/@@armed_at (\d+)/.exec(arm.stdout)?.[1]);
      const armedAt = Number.isFinite(armedAtRaw) && armedAtRaw > 0 ? armedAtRaw : null;
      // Before the pause, with the guest idle: more samples here lower the min round trip the error comes from.
      const pre = await clockOffset(d.exec, 4);
      c.offset_pre_ms = pre?.offset ?? null;
      c.offset_pre_rtt_ms = pre?.rtt ?? null;
      // Diagnostic: the provider's own read of the VM from just before the pause until the start answers.
      if (d.providerState && d.providerPollMs) poll = pollProvider(d.providerState, d.providerPollMs, sleep);
      const pauseSent = runnerNow();
      const pause = await d.pause();
      if (typeof pause === "number") c.paused_ms = pause;
      else {
        c.paused_ms = pause.pausedMs;
        c.warnings.push(...(pause.warnings ?? []));
      }
      // Run 46236740600: 5 of 8 pauses broke 9-69 s in with no packet in before the guest's first send, and our
      // read paths never start a non-running machine. A read-only status sample every 10 s through the hold shows
      // whether the provider itself reports the machine running again (and when), or still paused while it ticks.
      const holdEnd = runnerNow() + d.holdMs;
      const holdStatus: { ms: number; status: string }[] = [];
      for (let t = runnerNow(); t < holdEnd; t = runnerNow()) {
        await sleep(Math.min(10_000, holdEnd - t));
        if (runnerNow() >= holdEnd - 1_000) break;
        const at = runnerNow();
        const s = await d.status(5_000).catch((e) => `unread (${short(String((e as Error)?.message ?? e))})`);
        const ms = Math.round(at - (holdEnd - d.holdMs));
        if (!holdStatus.length || holdStatus[holdStatus.length - 1]!.status !== s) holdStatus.push({ ms, status: s });
        const left = holdEnd - runnerNow();
        if (left > 0 && left < 10_000) { await sleep(left); break; }
      }
      c.hold_status = holdStatus;
      if (holdStatus.some((h) => h.status !== "paused")) c.warnings.push(`hold status: ${holdStatus.map((h) => `${h.status}@${h.ms}`).join(" ")}`);
      const wakeAt = runnerNow();
      wakeSeen = wakeAt;
      c.pause_sent_ms = Math.round(pauseSent - wakeAt);
      const retries = await d.wake((attempt) => (c.start_attempts ??= []).push(attempt));
      c.answered_ms = Math.round(runnerNow() - wakeAt);
      await endPoll();
      if (retries && retries.length) { c.start_retries = retries; c.warnings.push(`start retried: ${retries.join("; ")}`); }
      // Read the result back: exec polls (the guest may not answer yet) until the probe's file is there.
      const end = wakeAt + 150_000;
      let out = "";
      let heldChecked = false;
      for (;;) {
        const r = await d.exec(`cat ${WAKE_DIR}/result.${i}.json 2>/dev/null; echo; echo "@@done"`, 20_000).catch(() => null);
        if (r && c.first_exec_ms === null) c.first_exec_ms = Math.round(runnerNow() - wakeAt);
        if (r && r.stdout.includes("{")) { out = r.stdout; c.read_ms = Math.round(runnerNow() - wakeAt); break; }
        // The guest answers but no result yet: once it has run 15 s (a 50 ms tick logs any gap at once), a log with
        // no held gap since the arm means the guest never stopped, and waiting out the 150 s finds nothing more.
        if (r && !heldChecked && c.first_exec_ms !== null && runnerNow() - wakeAt > c.first_exec_ms + 15_000) {
          heldChecked = true;
          const gl = await d.exec(`${d.guest}tail -n 50 ${WAKE_DIR}/gaps.log 2>/dev/null; tail -n 12 ${WAKE_DIR}/sniff.log 2>/dev/null; echo "@@gaps"`, 20_000).catch(() => null);
          const again = await d.exec(`cat ${WAKE_DIR}/result.${i}.json 2>/dev/null; echo`, 20_000).catch(() => null);
          if (again && again.stdout.includes("{")) { out = again.stdout; c.read_ms = Math.round(runnerNow() - wakeAt); break; }
          const held = gl && gl.stdout.includes("@@gaps") ? pauseHeld(gl.stdout, armedAt, minGap, c.offset_pre_ms === null ? undefined : { offset: c.offset_pre_ms, wakeAt }) : "";
          if (held && c.provider_trace) {
            const t = heldTimes(held);
            c.provider_at = providerAt(c.provider_trace, t.stopped, t.resumed, Math.round((c.offset_pre_rtt_ms ?? 0) / 2));
          }
          // A warning, not the error: the error is cut at 300 characters, and the sniffer's lines fill it.
          const fs = c.provider_at ? providerAtText(c.provider_at) : "";
          if (fs) c.warnings.push(fs);
          if (held) throw new Error(`${held} (machine read paused in ${c.paused_ms ?? "?"} ms, start answered in ${c.answered_ms} ms)`);
        }
        if (runnerNow() > end) break;
        await sleep(1000);
      }
      if (!out) {
        // The newest lines first: run 46176743563 showed only the oldest gap, cut at 300 chars.
        const tail = await d.exec(`${d.guest}tail -n 3 ${WAKE_DIR}/gaps.log 2>&1 | tac; tail -n 3 ${WAKE_DIR}/probe.log 2>&1`, 20_000).catch(() => null);
        throw new Error(`no probe result 150 s after wake_at (exec first answered ${c.first_exec_ms ?? "never"} ms); newest gaps, then probe log: ${short(tail?.stdout ?? "unread")}`);
      }
      const g: GuestMarks = JSON.parse(out.slice(out.indexOf("{"), out.lastIndexOf("}") + 1));
      c.guest = g;
      const post = await clockOffset(d.exec, 4);
      if (!post) throw new Error("clock offset: no exec answered");
      c.offset_rtt_ms = post.rtt;
      // The guest's wall clock runs straight through a pause (artifact 15276659944: wall_gap == mono_gap in every gap),
      // so the pre-pause samples map post-wake marks too: the one with the smaller round trip is used, and a pair that
      // disagrees past both errors fails the cycle (timingInvalid).
      const off = pre && pre.rtt < post.rtt ? pre : post;
      c.offset_ms = Math.round(off.offset);
      c.offset_err_ms = Math.round(off.rtt / 2);
      if (c.offset_pre_ms !== null && Math.abs(c.offset_pre_ms - off.offset) > 100) c.warnings.push(`guest clock moved ${Math.round(off.offset - c.offset_pre_ms)} ms between pre-pause and post-wake offsets`);
      const rel = (x: number | undefined) => (x === undefined ? undefined : Math.round(x - off.offset - wakeAt));
      const mm = c.marks_ms;
      for (const [k, v] of [["resumed", g.resumed_wall], ["net_up", g.net_up_at], ["dns", g.dns_at], ["pty_attach", g.pty_attach_at], ["input", g.input_at], ["echo", g.echo_at], ["echo_any", g.echo_any_at]] as const) {
        const r = rel(v);
        if (r !== undefined) mm[k] = r;
      }
      if (c.provider_trace) c.provider_at = providerAt(c.provider_trace, null, mm.resumed ?? null, c.offset_err_ms);
      const p = phasesOf(mm);
      c.phases = p.phases;
      c.warnings.push(...p.warnings);
      // The guest ran again before the start was sent: the probe measured a stall, not this wake. Not an echo.
      const early = earlyResume(mm.resumed, off.rtt);
      const st = await d.exec(`cat /run/cmux-vm-agent/state.json 2>/dev/null || sudo -n cat /run/cmux-vm-agent/state.json 2>/dev/null; true`, 20_000).catch(() => null);
      try {
        const sj = st && st.stdout.includes("{") ? JSON.parse(st.stdout.slice(st.stdout.indexOf("{"))) : null;
        c.state_json = sj !== null;
        c.state_wake = sj?.wake ?? null;
      } catch { c.state_json = false; }
      if (early) throw new Error(early);
      const invalid = timingInvalid(mm, c.offset_err_ms, c.read_ms, { pre: pre?.offset ?? null, preErr: pre ? pre.rtt / 2 : null, post: post.offset, postErr: post.rtt / 2 });
      if (invalid) throw new Error(invalid);
      if (g.error) throw new Error(`guest probe: ${g.error}`);
      if (g.echo_at === undefined) throw new Error("the probe marked no echo");
      c.ok = true;
    } catch (e) {
      await endPoll().catch(() => {});
      c.error = short((e as Error).message ?? String(e));
      d.log(`wake-echo #${i} failed: ${c.error}`);
      // The next cycle needs a running machine: bring it back before anything else.
      try {
        await ensureRunning(d, sleep);
      } catch (e2) { d.log(`wake-echo #${i} recovery: ${short((e2 as Error).message ?? String(e2))}`); }
    }
    d.log(`wake-echo #${i}: ${c.ok ? "ok" : "FAIL"} ${JSON.stringify(c.phases)}${c.warnings.length ? ` warnings ${c.warnings.join("; ")}` : ""}`);
    d.onCycle(cycles);
    const stop = streakStop(cycles, streakMax);
    if (stop) { d.log(`wake-echo: ${stop}, stopping`); d.onStop?.(`${stop} after ${cycles.length} of ${n}`); break; }
  }
  if (d.quiet) await d.exec(`sudo -n python3 ${WAKE_DIR}/probe.py unquiet 2>&1`, 30_000).catch(() => null);
  return cycles;
}

export { awaitPaused };

// `bun scripts/cmux-next/cloud-wake-echo.ts intent wake-echo.json... [--lead MS]...`: the wake-on-intent table over runs'
// artifacts (cycles pooled), with no machine.
if (import.meta.main && process.argv[2] === "intent") {
  const args = process.argv.slice(3);
  const leads: number[] = [];
  const files: string[] = [];
  for (let i = 0; i < args.length; i++) if (args[i] === "--lead") leads.push(Number(args[++i])); else files.push(args[i]!);
  const cycles = files.flatMap((f) => (JSON.parse(readFileSync(f, "utf8")).cycles ?? []) as WakeCycle[]);
  process.stdout.write(intentMarkdown(cycles, leads.length ? leads : INTENT_LEADS_MS));
}
