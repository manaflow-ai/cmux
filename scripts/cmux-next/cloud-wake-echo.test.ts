import { expect, test } from "bun:test";
import {
  acceptance,
  causeOf,
  timingInvalid,
  pauseHeld,
  streakStop,
  IDLE_STREAK,
  earlyResume,
  pauseWithReconciliation,
  phasesOf,
  restoreParts,
  restoreSplit,
  runWakeEcho,
  settle,
  startWithRetry,
  summarize,
  wakeEchoMarkdown,
  runnerNow,
  type WakeCycle,
  senderOf,
} from "./cloud-wake-echo.ts";

const cycle = (i: number, ok: boolean, marks: WakeCycle["marks_ms"]): WakeCycle => ({
  i, ok, error: ok ? "" : "boom", at: "", paused_ms: 1, answered_ms: 1, first_exec_ms: 1, offset_ms: 0, offset_rtt_ms: 1, offset_pre_ms: 0,
  marks_ms: marks, phases: phasesOf(marks).phases, warnings: [], guest: null, state_json: false, state_wake: null,
});

test("net_up and pty_attach both count from resumed (they run side by side); echo from max(input, attach)", () => {
  const { phases } = phasesOf({ resumed: 1000, net_up: 1500, pty_attach: 1700, input: 1690, echo: 1750 });
  expect(phases).toEqual({ restore: 1000, net_up: 500, pty_attach: 700, echo: 50, total: 1750 });
  // Run 45475656502's shape: the attach lands before the network is up. Neither phase goes negative.
  const early = phasesOf({ resumed: 1000, net_up: 1080, pty_attach: 1020, input: 1020, echo: 1023 });
  expect(early.phases).toMatchObject({ net_up: 80, pty_attach: 20 });
  expect(early.warnings).toEqual([]);
  // net up before the guest ran again (clock error): negative and warned.
  const odd = phasesOf({ resumed: 1000, net_up: 900, pty_attach: 1100, input: 1100, echo: 1120 });
  expect(odd.phases.pty_attach).toBe(100);
  expect(odd.warnings.length).toBe(1);
});

test("causes: a lost terminal is the product's, counted apart from machine-state failures", () => {
  expect(causeOf({ error: 'guest probe: attach: RuntimeError: attach refused: {"error": "unknown surface 6"}', guest: { surface_lost: { same_daemon: true } } })).toBe("daemon lost the terminal across the wake (product)");
  expect(causeOf({ error: "x", guest: { surface_lost: { same_daemon: false } } })).toBe("daemon restarted across the wake (product)");
  expect(causeOf({ error: "machine read pausing before the cycle", guest: null })).toBe("machine state");
});

test("settle waits out pausing by a deadline", async () => {
  const seq = ["pausing", "pausing", "paused"];
  let t = 0;
  expect(await settle(async () => seq.shift() ?? "paused", 10_000, async (ms) => { t += ms; }, () => t)).toBe("paused");
  await expect(settle(async () => "pausing", 2_000, async (ms) => { t += ms; }, () => t)).rejects.toThrow(/did not settle/);
});

test("a cycle after a pausing read settles, wakes and runs; a failure streak reports a stop", async () => {
  let status = "pausing";
  const reads: string[] = [];
  const stops: string[] = [];
  const cycles = await runWakeEcho({
    exec: async () => ({ code: 1, stdout: "", stderr: "down" }),
    guest: "", netHost: "h", netPort: 443, holdMs: 0, log: () => {}, onCycle: () => {}, onStop: (w) => stops.push(w),
    status: async () => { reads.push(status); const s = status; if (status === "pausing") status = "paused"; return s; },
    pause: async () => 0, wake: async () => { status = "running"; }, sleep: async () => {}, failStreak: 2, settleMs: 1_000,
  }, 5);
  // pausing, then paused: woken, read running, and the cycle goes on (to its arm, which this fake exec fails).
  expect(reads.slice(0, 3)).toEqual(["pausing", "paused", "running"]);
  expect(cycles.length).toBe(2);
  expect(cycles[0]!.error).toMatch(/^arm:/);
  expect(stops).toEqual(["2 failed cycles in a row after 2 of 5"]);
});

test("failed cycles count apart; percentiles over echoed; biggest phase", () => {
  const cs = [cycle(0, true, { resumed: 1000, net_up: 1100, pty_attach: 1200, input: 1200, echo: 1250 }), cycle(1, false, {}), cycle(2, true, { resumed: 3000, net_up: 3100, pty_attach: 3200, input: 3200, echo: 3250 })];
  const s = summarize(cs);
  expect([s.cycles, s.echoed, s.failed, s.biggest]).toEqual([3, 2, 1, "restore"]);
  expect(s.rows.find((r) => r.phase === "total")).toMatchObject({ n: 2, p50: 1250, p95: 3250 });
  expect(wakeEchoMarkdown(cs, { machine: "m" })).toContain("#1 (other): boom");
});

test("start retries an indeterminate answer with the same key, and a pausing refusal after it settles with a new one", async () => {
  let t = 0;
  const sleep = async (ms: number) => { t += ms; };
  let n = 0;
  const keys: string[] = [];
  const answers = [
    { status: 200, body: { ok: false, error: { code: "mutation.indeterminate", retryable: true } } },
    { status: 200, body: { ok: false, error: { code: "cloud.machine.not_paused", retryable: false, details: { state: "pausing" } } } },
    { status: 200, body: { ok: true } },
  ];
  const states = ["pausing", "paused"];
  const notes = await startWithRetry(async (key) => { keys.push(key); return answers.shift()!; }, () => `k${n++}`, async () => states.shift() ?? "paused", 60_000, sleep, () => t);
  expect(keys).toEqual(["k0", "k0", "k1"]);
  expect(notes.length).toBe(2);
  await expect(startWithRetry(async () => ({ status: 200, body: { ok: false, error: { code: "cloud.machine.not_found", retryable: false } } }), () => "k", async () => "paused", 60_000, sleep, () => t)).rejects.toThrow(/not_found/);
});

test("pause reconciliation reads the same machine after an indeterminate answer without a second mutation", async () => {
  let now = 0;
  const states = ["pausing", "paused"];
  let requests = 0;
  const result = await pauseWithReconciliation(
    async () => { requests++; return { status: 200, body: { ok: false, error: { code: "mutation.indeterminate", retryable: true } } }; },
    async () => states.shift() ?? "paused",
    0,
    1000,
    () => now,
    async (ms) => { now += ms; },
  );
  expect(requests).toBe(1);
  expect(result).toEqual({ pausedMs: 500, warnings: ["pause response mutation.indeterminate; reconciled by machine status"] });
});

test("pause reconciliation keeps an indeterminate pause failed when it is still pausing at the deadline", async () => {
  let now = 0;
  let requests = 0;
  await expect(pauseWithReconciliation(
    async () => { requests++; return { status: 200, body: { ok: false, error: { code: "mutation.indeterminate", retryable: true } } }; },
    async () => "pausing",
    0,
    1000,
    () => now,
    async (ms) => { now += ms; },
  )).rejects.toThrow(/pause did not land/);
  expect(requests).toBe(1);
});

test("pause reconciliation surfaces a refusal without reading or mutating again", async () => {
  let reads = 0;
  await expect(pauseWithReconciliation(
    async () => ({ status: 503, body: { ok: false, error: { code: "owner.unreachable", retryable: true } } }),
    async () => { reads++; return "paused"; },
    0,
    1000,
  )).rejects.toThrow(/HTTP 503/);
  expect(reads).toBe(0);
});

test("pause reconciliation does not accept a paused read after the original deadline", async () => {
  let now = 1000;
  await expect(pauseWithReconciliation(
    async () => ({ status: 200, body: { ok: true } }),
    async () => "paused",
    0,
    1000,
    () => now,
    async () => {},
  )).rejects.toThrow(/pause did not land/);
});

test("pause reconciliation rejects a paused read that crosses the deadline", async () => {
  let now = 0;
  await expect(pauseWithReconciliation(
    async () => ({ status: 200, body: { ok: true } }),
    async () => { now = 1001; return "paused"; },
    0,
    1000,
    () => now,
    async () => {},
  )).rejects.toThrow(/pause did not land/);
});

test("pause reconciliation keeps indeterminate evidence when status readback fails", async () => {
  let now = 0;
  await expect(pauseWithReconciliation(
    async () => ({ status: 200, body: { ok: false, error: { code: "mutation.indeterminate", retryable: true } } }),
    async () => { now = 1001; throw new Error("owner unreachable"); },
    0,
    1000,
    () => now,
    async () => {},
  )).rejects.toThrow(/mutation\.indeterminate.*status reconciliation failed/);
});

test("a probe gap that ended before wake_at fails the cycle as the harness's, never counted as an echo", () => {
  expect(causeOf({ error: "the probe's gap ended 9517 ms before wake_at: not this wake", guest: null })).toBe("guest ran before the start (machine or clock)");
});

test("wake on intent: the key lands lead ms after the wake; before ready it waits for echo, after it takes the echo phase", async () => {
  const { keyToEcho, intentArms, falseWakeCost, intentMarkdown } = await import("./cloud-wake-echo.ts");
  const c = { ...cycle(0, true, { resumed: 3000, pty_attach: 3400, input: 3400, echo: 3450 }), arm: "off" as const, answered_ms: 1000, paused_ms: 2000 };
  c.phases = { ...c.phases, restore: 3000 };
  // Baseline: the typing prewarm wakes at the key: wake-to-first-echo.
  expect(keyToEcho(c, 0)).toBe(3450);
  // A key 1 s after the hint waits for the guest: 2.45 s.
  expect(keyToEcho(c, 1000)).toBe(2450);
  // A key after the guest is ready sees only the echo phase.
  expect(keyToEcho(c, 5000)).toBe(50);
  expect(keyToEcho({ ...c, ok: false }, 1000)).toBeNull();
  const on = { ...c, i: 1, arm: "on" as const, marks_ms: { ...c.marks_ms, echo: 2450, input: 2400 } };
  const arms = intentArms([c, on], 1000);
  expect(arms.map((a) => [a.arm, a.n, a.p50])).toEqual([["baseline", 1, 3450], ["prefetch", 1, 2450], ["wake-on-intent", 1, 2450], ["both", 1, 1450]]);
  // Wait to running (3 - 1 s) + the 30 s bound + the 2 s pause.
  expect(falseWakeCost([c]).p50).toBe(34000);
  expect(intentMarkdown([c, on], [1000])).toContain("| 1.00 | both | 1 | 1.45 | 1.45 | 0/1 |");
  expect(wakeEchoMarkdown([c, on], {})).toContain("Wake on intent");
});

test("restore splits into the start's answer and the wait after it; failed cycles and unanswered starts count nowhere", () => {
  const ok = { ...cycle(0, true, { resumed: 4965, net_up: 5034, pty_attach: 5003, input: 5003, echo: 5007 }), answered_ms: 1626,
    start_attempts: [{ sent_at_ms: 0, answered_at_ms: 1626, http_status: 200, machine_status: "starting", timing_ms: { vmapi: 1610, total: 1610 } }] };
  expect(restoreParts(ok)).toEqual({ answer: 1626, after_answer: 3339, vmapi: 1610 });
  const prov = { ...ok, start_attempts: [{ ...ok.start_attempts[0]!, timing_ms: { vmapi: 900, provider: 450 } }] };
  expect(restoreParts(prov)).toMatchObject({ vmapi: 900, provider: 450 });
  expect(restoreParts({ ...ok, ok: false })).toEqual({});
  expect(restoreParts({ ...ok, answered_ms: null })).toEqual({});
  const rows = restoreSplit([ok, cycle(1, false, {})]);
  expect(rows.find((r) => r.part === "after_answer")).toMatchObject({ n: 1, p50: 3339 });
  expect(rows.find((r) => r.part === "provider")).toMatchObject({ n: 0, p50: null });
});

test("a resume before wake_at is early only past the clock offset's error, half the round trip (run 46160527086)", () => {
  // Cycle #0: -5582 ms at a 2184 ms round trip (start answered not_paused): the guest ran before the start.
  expect(earlyResume(-5582, 2184)).toContain("not this wake");
  expect(causeOf({ error: earlyResume(-5582, 2184), guest: null })).toBe("guest ran before the start (machine or clock)");
  // Cycle #4: -1246 ms at 1937 ms: past the 969 ms error, so not an echo (the old fixed -2000 ms bound counted it).
  expect(earlyResume(-1246, 1937)).toContain("969 ms error");
  // Inside the error, or after wake_at: the offset's error, not an early resume.
  expect(earlyResume(-300, 800)).toBe("");
  expect(earlyResume(788, 796)).toBe("");
  expect(earlyResume(undefined, 800)).toBe("");
  // No round trip read: the old bound.
  expect(earlyResume(-1999, null)).toBe("");
  expect(earlyResume(-2001, null)).toContain("2000 ms error");
});

test("a restore under 0 (inside the offset's error) counts in no part of the split", () => {
  const neg = { ...cycle(0, true, { resumed: -300, net_up: -200, pty_attach: -250, input: -250, echo: -247 }), answered_ms: 551 };
  expect(restoreParts(neg)).toEqual({});
  expect(restoreSplit([neg]).find((r) => r.part === "after_answer")).toMatchObject({ n: 0, p50: null });
});

test("a pause held shows a gap of the hold since the arm; run 46176743563 cycle #0 shows none (the machine's)", () => {
  const armedAt = 1_000_000;
  const old = JSON.stringify({ resumed_wall: armedAt - 60_000, wall_gap: 13_550 });
  const short = JSON.stringify({ resumed_wall: armedAt + 3_000, wall_gap: 1_112 });
  // The 13.55 s gap is an older cycle's: only gaps after the arm count, and the newest is 1.1 s, under 4500 ms.
  expect(pauseHeld([old, short].join("\n"), armedAt, 4_500)).toMatch(/did not hold.*longest tick gap was 1112 ms \(1 gaps\), under the hold's 4500 ms/);
  expect(causeOf({ error: pauseHeld(short, armedAt, 4_500), guest: null })).toBe("pause did not hold (machine)");
  expect(pauseHeld(old, armedAt, 4_500)).toMatch(/no gap over 1 s since the arm/);
  // A held pause, a torn line, or no arm time (unread): no failure.
  expect(pauseHeld([short, "{torn", JSON.stringify({ resumed_wall: armedAt + 9_000, wall_gap: 6_000 })].join("\n"), armedAt, 4_500)).toBe("");
  expect(pauseHeld(short, null, 4_500)).toBe("");
  // With the clock offset and wake_at: where the gap sat against the start (guest = runner + offset).
  expect(pauseHeld(short, armedAt, 4_500, { offset: 500, wakeAt: armedAt + 3_000 })).toContain("stopped -1612 and resumed -500 ms from wake_at");
  // Run 46208581520 (120 s hold): the guest ran again 3.4 s after it stopped; the probe names the flow that got data then.
  const woken = JSON.stringify({ resumed_wall: armedAt + 3_000, wall_gap: 3_362, woke_by: [{ peer: "10.0.0.1:443", proc: 'users:(("cmuxd",pid=7,fd=9))', rcv_after_resume_ms: -40 }] });
  expect(pauseHeld(woken, armedAt, 119_500)).toContain('data in at the resume: 10.0.0.1:443 users:(("cmuxd",pid=7,fd=9)) -40 ms');
  // The sniffer's line for that resume: an inbound packet ahead of the guest's first send is the waker.
  const sniffed = JSON.stringify({ resumed_wall: armedAt + 3_100, gap_ms: 3_300, pkts: [[0, "in", "tcp 1.2.3.4:443>10.0.0.2:5000 len 60 P eth0"], [1, "out", "tcp 10.0.0.2:5000>1.2.3.4:443 len 52 eth0"]] });
  expect(pauseHeld([woken, sniffed].join("\n"), armedAt, 119_500)).toContain("in before any out: tcp 1.2.3.4:443>10.0.0.2:5000 len 60 P eth0");
  const own = JSON.stringify({ resumed_wall: armedAt + 3_100, gap_ms: 3_300, pkts: [[0, "out", "tcp 10.0.0.2:5000>169.254.169.254:80 len 60 S eth0"]] });
  expect(pauseHeld([woken, own].join("\n"), armedAt, 119_500)).toContain("none in before the guest's first send");
});

test("no-wake cycles do not count toward the failure streak; a long run of them still stops", () => {
  const f = (error: string) => ({ ok: false, error, guest: null });
  const nohold = f("the pause did not hold: x");
  const early = f(earlyResume(-5582, 2184));
  const down = f("no probe result 150 s after wake_at");
  // Run 46176743563: two pauses that did not hold and one early run stopped it at 3 of 50; now it goes on.
  expect(streakStop([nohold, early, nohold], 3)).toBe("");
  // Counting failures in a row stop it, skipping no-wake ones between them; a success resets.
  expect(streakStop([down, nohold, down, early, down], 3)).toBe("3 failed cycles in a row");
  expect(streakStop([down, down, { ok: true, error: "", guest: null }, down], 3)).toBe("");
  expect(streakStop(Array(IDLE_STREAK).fill(nohold), 3)).toBe(`${IDLE_STREAK} cycles in a row measured no wake`);
});

test("a mark before wake_at inside the offset's error is timing invalid, never an echo (artifact 15276659944 cycle #2)", () => {
  // Cycle #2 there: ok with restore -1282 ms and total -1262 ms. Inside a 1400 ms error it is still no sample.
  const m2 = { resumed: -1282, net_up: -1179, pty_attach: -1265, input: -1265, echo: -1262 };
  const bad = timingInvalid(m2, 1400, 4520);
  expect(bad).toMatch(/^timing invalid: resumed -1282 ms before wake_at, inside the offset's 1400 ms error/);
  expect(bad).toContain("echo -1262 ms before wake_at");
  expect(causeOf({ error: bad, guest: null })).toBe("timing invalid (clock)");
  // A small negative inside the error is invalid too: the sign is the offset's, the wake's length unknown.
  expect(timingInvalid({ resumed: -5, echo: 400 }, 50, 2000)).toMatch(/resumed -5 ms/);
  // Positive, in order, read after the echo: valid.
  expect(timingInvalid({ resumed: 300, net_up: 350, pty_attach: 320, input: 320, echo: 330 }, 50, 2000)).toBe("");
  // Guest marks out of their own order (one clock, no offset between them).
  expect(timingInvalid({ resumed: 300, pty_attach: 250, input: 250, echo: 260 }, 50, 2000)).toContain("pty_attach -50 ms before resumed");
  // An echo the runner had not read yet when it read the result: the offset is wrong.
  expect(timingInvalid({ resumed: 300, echo: 3000 }, 50, 2000)).toContain("after the runner read the result");
  // Offsets that disagree past both errors: the clock moved.
  expect(timingInvalid({ resumed: 300, echo: 400 }, 50, 2000, { pre: 0, preErr: 50, post: 500, postErr: 60 })).toContain("guest clock moved 500 ms");
  expect(timingInvalid({ resumed: 300, echo: 400 }, 50, 2000, { pre: 0, preErr: 50, post: 100, postErr: 60 })).toBe("");
});

test("a fake guest resuming inside the offset's error fails timing invalid; a later resume echoes; summaries take only the valid one", async () => {
  const OFF = 7_000; // guest wall clock ahead of the runner's
  const RTT = 100; // every date exec takes at least this, so the offset's error is >= 50 ms
  const resumeAt = [-20, 300]; // runner ms from wake_at, per cycle
  let wakeAt = 0;
  let seq = -1;
  const exec = async (cmd: string) => {
    if (cmd.includes("@@armed_at")) { seq++; return { code: 0, stdout: `@@probe ok\n@@armed_at ${Date.now() + OFF}`, stderr: "" }; }
    if (cmd === "date +%s%3N") { await new Promise((r) => setTimeout(r, RTT)); return { code: 0, stdout: String(Date.now() - RTT / 2 + OFF), stderr: "" }; }
    if (cmd.includes(`result.${seq}.json`)) {
      // As a real probe: the result is there only once its echo has happened.
      if (Date.now() < wakeAt + resumeAt[seq]! + 35) return { code: 0, stdout: "\n@@done", stderr: "" };
      const g = wakeAt + OFF + resumeAt[seq]!;
      return { code: 0, stdout: JSON.stringify({ seq, resumed_wall: g, wall_gap: 5000, mono_gap: 5000, net_up_at: g + 40, pty_attach_at: g + 30, input_at: g + 30, echo_at: g + 35 }) + "\n@@done", stderr: "" };
    }
    return { code: 0, stdout: "", stderr: "" };
  };
  const cycles = await runWakeEcho({
    exec, guest: "", netHost: "h", netPort: 443, holdMs: 0, log: () => {}, onCycle: () => {},
    status: async () => "running", pause: async () => 0, wake: async () => { wakeAt = Date.now(); }, sleep: (ms) => new Promise((r) => setTimeout(r, Math.min(ms, 10))), failStreak: 3,
  }, 2);
  expect(cycles[1]!.error).toBe("");
  expect(cycles.map((c) => c.ok)).toEqual([false, true]);
  expect(causeOf(cycles[0]!)).toBe("timing invalid (clock)");
  // Raw signed values stay as diagnostics, not clamped.
  expect(cycles[0]!.phases.restore!).toBeLessThan(0);
  expect(cycles[0]!.offset_err_ms!).toBeGreaterThanOrEqual(RTT / 2);
  expect(cycles[1]!.phases.restore!).toBeGreaterThan(200);
  const s = summarize(cycles, 2);
  expect(s.rows.find((r) => r.phase === "total")!.n).toBe(1);
  expect(s.causes).toEqual({ "timing invalid (clock)": 1 });
  expect(s.acceptance).toMatchObject({ asked: 2, valid: 1, met: false });
});

test("acceptance is p95 over every asked cycle: failed, invalid or unrun cycles count over the bar", () => {
  const ok = (i: number, total: number) => ({ ...cycle(i, true, { resumed: 100, echo: total }), offset_err_ms: 40 });
  const bad = (i: number) => cycle(i, false, { resumed: -1282, echo: -1262 });
  // Attempt 2's shape: 3 echoed of 50 asked, one of them invalid. Not met, whatever the 3 read.
  const a2 = acceptance([ok(0, 1440), bad(1), ok(2, 2907)], 50);
  expect(a2).toMatchObject({ asked: 50, valid: 2, met: false });
  expect(a2.p95).toBe(Number.POSITIVE_INFINITY);
  // 50 valid under the bar: met, +- the largest offset error.
  const all = Array.from({ length: 50 }, (_, i) => ok(i, 600 + i * 5));
  expect(acceptance(all, 50)).toMatchObject({ asked: 50, valid: 50, met: true, err_ms: 40, p95: 600 + 47 * 5 });
  // 2 failed of 50 (4%) leave p95 on a real sample; 3 failed (6%) push it over.
  expect(acceptance([...all.slice(0, 48), bad(48), bad(49)], 50).met).toBe(true);
  expect(acceptance([...all.slice(0, 47), bad(47), bad(48), bad(49)], 50).met).toBe(false);
  // The markdown says it, and names an unread deploy rather than an API version.
  const md = wakeEchoMarkdown([ok(0, 900)], { asked: 50, machine: "vm_x" });
  expect(md).toContain("1 valid of 50: **not met**");
  expect(md).toContain("Serving deploy: not read.");
  const md2 = wakeEchoMarkdown([ok(0, 900)], { asked: 1, deploy: { platform_before: { commit: "a803e20f0000ffff", commit_unavailable: null }, api_before: { commit: null, commit_unavailable: "/v1/health names 0.1.0, not a deploy commit" } } });
  expect(md2).toContain("platform a803e20f0000 before, unread (not read) after; API unread (/v1/health names 0.1.0, not a deploy commit)");
  expect(md2).toContain("p95 0.90 s +- 0.04 s, 1 valid of 1: **met**");
  expect(md2).not.toContain("Updater swap");
  const md3 = wakeEchoMarkdown([ok(0, 900)], { asked: 1, daemon_before: "c6cd14b", daemon_after: "d788eb8" });
  expect(md3).toContain("**Updater swap during the run**: daemon c6cd14b -> d788eb8");
});

test("runnerNow only moves forward and sits on the epoch", () => {
  const a = runnerNow();
  const b = runnerNow();
  expect(b).toBeGreaterThanOrEqual(a);
  expect(Math.abs(a - Date.now())).toBeLessThan(60_000);
});

test("senderOf names the process on an outbound packet's local port", () => {
  expect(senderOf([3, "out", "tcp 169.254.77.2:34652>172.67.222.87:443 len 52 eth0"], { "34652": "cmux-tui" })).toBe(" (cmux-tui)");
  expect(senderOf([3, "in", "tcp 172.67.222.87:443>169.254.77.2:34652 len 52 eth0"], { "34652": "cmux-tui" })).toBe("");
  expect(senderOf([3, "out", "tcp 169.254.77.2:1>x:443"], undefined)).toBe("");
});

test("pollProvider reads one at a time every N ms until stopped, and keeps a failed read as its error", async () => {
  const { pollProvider, providerRel } = await import("./cloud-wake-echo.ts");
  let t = 0;
  const reads = ["running", "pausing", "paused"];
  let n = 0;
  const p = pollProvider(async () => {
    t += 40;
    if (n++ === 3) throw new Error("HTTP 429");
    return { state: reads.shift() ?? "paused", updatedAt: "u" };
  }, 250, async (ms) => { t += ms; await Promise.resolve(); }, () => t);
  for (let k = 0; k < 40 && n < 6; k++) await Promise.resolve();
  const samples = await p.stop();
  expect(samples.length).toBeGreaterThanOrEqual(5);
  // Each sent 250 ms after the last was sent: a 40 ms read waits 210.
  expect(samples.slice(0, 3).map((s) => [s[0], s[1], s[2]])).toEqual([[0, 40, "running"], [250, 290, "pausing"], [500, 540, "paused"]]);
  expect(samples[3]![2]).toMatch(/^unread \(HTTP 429\)/);
  expect(providerRel(samples.slice(0, 1), 1000)).toEqual([[-1000, -960, "running", "u"]]);
});

test("providerAt lines the provider's reads up with the guest's resume on one clock", async () => {
  const { providerAt, providerAtText, heldTimes } = await import("./cloud-wake-echo.ts");
  const trace: [number, number, string, string][] = [
    [-6000, -5950, "running", ""], [-5000, -4950, "paused", ""], [-4000, -3950, "paused", ""], [-3000, -2950, "paused", ""],
    [-2000, -1950, "paused", ""], [-1000, -950, "unread (HTTP 500)", ""], [100, 150, "running", ""],
  ];
  const t = heldTimes("the pause did not hold: since the arm the guest's longest tick gap was 1200 ms (3 gaps), stopped -5400 and resumed -3500 ms from wake_at, under");
  expect(t).toEqual({ stopped: -5400, resumed: -3500 });
  const at = providerAt(trace, t.stopped, t.resumed, 20);
  expect(at.before_resume).toEqual([-4000, -3950, "paused", ""]);
  expect(at.after_resume).toEqual([-3000, -2950, "paused", ""]);
  // Freestyle said paused twice while the guest ran; it never left paused before wake_at (the unread is not a state).
  expect(at.paused_while_guest_ran.length).toBe(2);
  expect(at.left_paused_before_wake).toEqual([]);
  expect(providerAtText(at)).toBe("provider read paused (sent -4000, answered -3950) before the guest's resume at -3500 and paused (sent -3000, answered -2950) after it; 2 reads of paused after the resume and before wake_at");
  // The other shape: the provider itself leaves paused before any start was sent.
  const left = providerAt([[-3000, -2950, "paused", ""], [-2000, -1950, "running", ""]], -4000, -2100, 20);
  expect(left.left_paused_before_wake.map((x) => x[2])).toEqual(["running"]);
  expect(left.paused_while_guest_ran).toEqual([]);
  expect(heldTimes("no times here")).toEqual({ stopped: null, resumed: null });
});

test("a provider poll runs from before the pause until the start answers, and the report lists it", async () => {
  let wakeAt = 0;
  let seq = -1;
  const exec = async (cmd: string) => {
    if (cmd.includes("@@armed_at")) { seq++; return { code: 0, stdout: `@@probe ok\n@@armed_at ${Date.now()}`, stderr: "" }; }
    if (cmd === "date +%s%3N") return { code: 0, stdout: String(Date.now()), stderr: "" };
    if (cmd.includes(`result.${seq}.json`)) {
      const g = wakeAt + 300;
      return { code: 0, stdout: JSON.stringify({ seq, resumed_wall: g, wall_gap: 5000, mono_gap: 5000, net_up_at: g + 40, pty_attach_at: g + 30, input_at: g + 30, echo_at: g + 35 }) + "\n@@done", stderr: "" };
    }
    return { code: 0, stdout: "", stderr: "" };
  };
  let state = "running";
  let reads = 0;
  const cycles = await runWakeEcho({
    exec, guest: "", netHost: "h", netPort: 443, holdMs: 0, log: () => {}, onCycle: () => {},
    status: async () => "running",
    pause: async () => { await new Promise((r) => setTimeout(r, 60)); state = "paused"; await new Promise((r) => setTimeout(r, 60)); return 120; },
    wake: async () => { wakeAt = Date.now(); state = "running"; },
    sleep: (ms) => new Promise((r) => setTimeout(r, Math.min(ms, 10))),
    providerState: async () => { reads++; return { state }; }, providerPollMs: 20,
  }, 1);
  const c = cycles[0]!;
  expect(c.provider_zero).toBe("wake_at");
  expect(c.pause_sent_ms!).toBeLessThan(-100);
  expect(c.provider_trace!.length).toBeGreaterThanOrEqual(3);
  expect(c.provider_trace!.some((x) => x[2] === "paused" && x[0] < 0)).toBe(true);
  expect(c.provider_at).toBeDefined();
  // The poll ended with the cycle: no reads after the run.
  const after = reads;
  await new Promise((r) => setTimeout(r, 80));
  expect(reads).toBe(after);
  expect(wakeEchoMarkdown(cycles, { machine: "m" })).toContain("## Provider state through the pause (diagnostic)");
});
