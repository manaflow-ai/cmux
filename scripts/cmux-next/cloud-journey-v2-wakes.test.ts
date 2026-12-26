import { describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { journeyStubScript, wakeSaid } from "./cloud-journey";
import { parseV2WakePauses, parseV2Wakes, V2_PREFIX, type V2Call, v2Slept, v2WakeClock, v2WakeFacts, v2WakeFactsText, v2Wakes, v2WakesText } from "./cloud-journey-v2-start";

// How far the machine's clock is ahead of the plane's below.
const MACHINE_AHEAD = 1_766_730_000_000;

// A v2 plane with one chat on one machine, on a clock of its own: a message to a paused machine wakes it.
function plane(o: { answerMs?: number; mute?: number; wakesItself?: boolean | number; reboots?: boolean; facts?: (asked: number) => string; refuses?: boolean | number } = {}) {
  let t = 1_000_000;
  let state = "running";
  let boot = 1;
  let sent = 0;
  let askedAt = 0;
  const events: Array<{ seq: number; ts: number; at: number; ev: any }> = [];
  const put = (ev: any, at = t) => events.push({ seq: events.length + 1, ts: at, at, ev });
  put({ t: "text", text: "Stub reply n0. The tool printed n0-tool." });
  const pauses: number[] = [];
  const call: V2Call = async (method, route, body: any) => {
    t += 10;
    const r = route.slice(V2_PREFIX.length);
    if (r === "/v1/machines/m_1/exec" && ["short", "long"].some((k) => body.cmd[2].startsWith(v2WakeClock(k as "short")))) return { status: 200, body: { code: 0, stdout: `${MACHINE_AHEAD + t}\n`, stderr: "" } };
    if (r === "/v1/machines/m_1/exec" && ["short", "long"].some((k) => body.cmd[2] === v2WakeFacts(k as "short")) && o.facts) return { status: 200, body: { code: 0, stdout: o.facts(askedAt), stderr: "" } };
    if (r === "/v1/machines/m_1/exec") return { status: 200, body: { code: 0, stdout: `boot-${boot}\n`, stderr: "" } };
    if (r === "/v1/machines/m_1/pause") {
      askedAt = MACHINE_AHEAD + t - 10;
      if (typeof o.refuses === "number" ? o.refuses-- > 0 : o.refuses) return { status: 402, body: { error: "only a running machine can be paused", code: "cloud.machine.not_running" } };
      state = "paused";
      return { status: 200, body: { ok: true } };
    }
    if (method === "GET" && r === "/v1/machines/m_1") return { status: 200, body: { machine: { id: "m_1", state } } };
    if (r === "/v1/threads/t_1/prompt") {
      expect(state).toBe("paused");
      state = "running";
      if (o.reboots) boot++;
      put({ t: "user", text: body.text });
      const n = /journey-wake (\d+)/.exec(body.text)![1]!;
      // In two parts, as a real answer comes.
      if (++sent !== o.mute) for (const text of ["Awake ", `n0 ${n}.`]) put({ t: "text", text }, t + (o.answerMs ?? 200));
      return { status: 200, body: { ok: true } };
    }
    const since = Number(/since=(\d+)/.exec(r)![1]);
    return { status: 200, body: { events: events.filter((e) => e.seq > since && e.at <= t) } };
  };
  const pause = async (ms: number) => {
    t += ms;
    if (ms >= 5_000) {
      pauses.push(ms);
      if (typeof o.wakesItself === "number" ? o.wakesItself-- > 0 : o.wakesItself) state = "running";
    }
  };
  return { o: { thread: "t_1", machine: "m_1", said: wakeSaid("n0"), now: () => t, pause }, call, pauses };
}

describe("wakes by a message", () => {
  test("each is a pause that was held, one message and its own answer", async () => {
    const p = plane();
    const wakes = await v2Wakes(p.call, { ...p.o, counts: { short: 3, long: 2 } });
    expect(p.pauses).toEqual([5_000, 5_000, 5_000, 150_000, 150_000]);
    expect(wakes.map((w) => [w.kind, w.answered, w.server_ms, w.memory_kept])).toEqual([
      ["short", true, 200, true], ["short", true, 200, true], ["short", true, 200, true], ["long", true, 200, true], ["long", true, 200, true],
    ]);
    for (const w of wakes) expect(w.ms).toBeGreaterThanOrEqual(200);
    expect(v2WakesText(wakes)).toContain("short (paused 5 s): 3 of 3 answered, median");
    expect(v2WakesText(wakes)).toContain("long (paused 150 s): 2 of 2 answered");
  });
  test("a message with no answer is a result, and the last one", async () => {
    const p = plane({ mute: 2 });
    const wakes = await v2Wakes(p.call, { ...p.o, counts: { short: 8, long: 5 } });
    expect(wakes.map((w) => w.answered)).toEqual([true, false]);
    expect(wakes[1]!.why).toMatch(/^no answer in 90\d\d\d ms$/);
    expect(v2WakesText(wakes)).toContain("1 of 2 answered");
  });
  test("a machine that did not stay paused counts as no wake", async () => {
    const p = plane({ wakesItself: true });
    expect(v2Wakes(p.call, { ...p.o, counts: { short: 1, long: 0 } })).rejects.toThrow("did not stay paused (running)");
  });
  const ticks = (from: number, sleptAt: number, slept: number) =>
    Array.from({ length: 100 }, (_, i) => from + i * 100 + (from + i * 100 > sleptAt ? slept : 0)).map((ms) => `${ms} ${((ms - from) / 1000 + 50).toFixed(2)}`).join("\n");
  test("a machine that did not stay paused says whether it slept, and when its agent dialed", async () => {
    const slept = plane({ wakesItself: true, facts: (at) => `${ticks(at - 3_000, at + 900, 1_700)}\n==\n${((at + 2_750) / 1000).toFixed(6)} link dial=2 try=1 hello: 90000 ms after the agent began\n` });
    await expect(v2Wakes(slept.call, { ...slept.o, counts: { short: 1, long: 0 } })).rejects.toThrow(/did not stay paused \(running\); from the pause's request on: it slept 1700 ms and ran again at \+2\d\d\d ms; \+2750 ms link dial=2 try=1 hello: 90000 ms after the agent began$/);
    const awake = plane({ wakesItself: true, facts: (at) => `${ticks(at - 3_000, Infinity, 0)}\n==\n` });
    await expect(v2Wakes(awake.call, { ...awake.o, counts: { short: 1, long: 0 } })).rejects.toThrow("it never slept: no gap in its clock; no line of its agent");
  });
  test("a long hold is asked about whole, at a slower beat", async () => {
    // 45 s and 190 s: the hold and 40 s.
    for (const [kind, lines, beat, since] of [["short", 450, 0.1, 45], ["long", 380, 0.5, 190]] as const) {
      expect(v2WakeClock(kind)).toContain(`$(seq ${lines})`);
      expect(v2WakeClock(kind)).toContain(`sleep ${beat};`);
      expect(v2WakeFacts(kind).split(`--since -${since}s`)).toHaveLength(4);
    }
    // It ran again 140 s into the hold; a beat of half a second is no sleep.
    const long = (at: number) => Array.from({ length: 380 }, (_, i) => at - 3_000 + i * 500 + (i > 5 ? 139_000 : 0)).map((ms, i) => `${ms} ${(50 + i / 2).toFixed(2)}`).join("\n");
    const p = plane({ wakesItself: true, facts: (at) => `${long(at)}\n==\n${((at + 139_600) / 1000).toFixed(6)} link dial=2 try=1 opened: 90 ms\n` });
    await expect(v2Wakes(p.call, { ...p.o, counts: { short: 0, long: 1 } })).rejects.toThrow("it slept 139000 ms and ran again at +139000 ms; +139600 ms link dial=2 try=1 opened: 90 ms");
    expect(v2WakeFactsText("1766730000000 10.00\n1766730000500 10.50\n1766730001000 11.00\n==\n", 0, "long")).toContain("it never slept");
  });
  test("a refused pause says what the machine was and did", async () => {
    const p = plane({ refuses: true, facts: (at) => `${ticks(at - 3_000, Infinity, 0)}\n==\n` });
    await expect(v2Wakes(p.call, { ...p.o, counts: { short: 1, long: 0 } })).rejects.toThrow(/^wake 1: the pause was refused: .*not_running.*; the machine is running; .*it never slept/);
  });
  test("either clock shows a sleep, a busy machine is none, and nothing but times leaves the machine", () => {
    expect(v2Slept("1766730000000 10.00\n1766730000100 10.10\n1766730000200 13.20\n")).toEqual({ lines: 3, slept_ms: 3_000, at_ms: 1766730000200 });
    expect(v2Slept("1766730000000 10.00\n1766730000500 10.50\n")).toEqual({ lines: 2, slept_ms: 0, at_ms: null });
    expect(v2WakeFactsText("", 5)).toBe("no clock lines: whether it slept is not known; no line of its agent");
    expect(v2WakeFactsText("x\n==\n1766730000.5 link dial=1 try=1 closed: code 1006, 5 ms after its start <wss://host>\n1766730001.0 secret", 1766730000000)).toBe("no clock lines: whether it slept is not known; +500 ms link dial=1 try=1 closed: code 1006, 5 ms after its start ");
  });
  test("a journey stops at the first machine that did not stay paused, as before", async () => {
    for (const once of [{ wakesItself: 1 }, { refuses: 1 }]) {
      const p = plane(once);
      const again: string[] = [];
      await expect(v2Wakes(p.call, { ...p.o, counts: { short: 2, long: 0 }, onPausedAgain: (why) => again.push(why) })).rejects.toThrow("wake 1: the ");
      expect(again).toEqual([]);
    }
  });
  test("a probe with more pauses goes on, and tells each with what the machine says of it", async () => {
    for (const [awake, said] of [[{ wakesItself: 2 }, "did not stay paused (running)"], [{ refuses: 2 }, "the pause was refused"]] as const) {
      const p = plane({ ...awake, facts: (at) => `${ticks(at - 3_000, Infinity, 0)}\n==\n` });
      const again: string[] = [];
      const wakes = await v2Wakes(p.call, { ...p.o, counts: { short: 2, long: 0 }, pauses: 5, onPausedAgain: (why) => again.push(why) });
      expect(wakes.map((w) => [w.answered, w.paused_again])).toEqual([[true, 2], [true, undefined]]);
      expect(again).toHaveLength(2);
      for (const why of again) {
        expect(why).toContain(said);
        expect(why).toContain("it never slept: no gap in its clock");
      }
      expect(v2WakesText(wakes)).toContain("2 of 2 answered");
      expect(v2WakesText(wakes)).toContain("paused again: 2 times");
    }
  });
  test("a probe's machine that never stays paused is an error after its last pause", async () => {
    const p = plane({ wakesItself: true });
    const again: string[] = [];
    await expect(v2Wakes(p.call, { ...p.o, counts: { short: 1, long: 0 }, pauses: 5, onPausedAgain: (why) => again.push(why) })).rejects.toThrow("did not stay paused (running)");
    expect([p.pauses.length, again.length]).toEqual([5, 4]);
  });
  test("an unanswered message is never tried again", async () => {
    const p = plane({ mute: 1 });
    const wakes = await v2Wakes(p.call, { ...p.o, counts: { short: 2, long: 0 }, pauses: 5 });
    expect(wakes.map((w) => w.answered)).toEqual([false]);
  });
  test("a machine that started anew is told from one that kept its memory", async () => {
    const p = plane({ reboots: true });
    const wakes = await v2Wakes(p.call, { ...p.o, counts: { short: 1, long: 1 } });
    expect(wakes.map((w) => w.memory_kept)).toEqual([false, false]);
  });
  test("it ends before its time is up, and says so", async () => {
    const p = plane();
    expect(v2Wakes(p.call, { ...p.o, counts: { short: 0, long: 3 }, deadline: p.o.now() + 200_000 })).rejects.toThrow("no time left after 1 wakes");
  });
  test("the counts, and what is no count", () => {
    expect(parseV2Wakes("8,5")).toEqual({ short: 8, long: 5 });
    for (const bad of ["", "8", "0,0", "8,9", "21,0", "a,b"]) expect(() => parseV2Wakes(bad)).toThrow("--v2-wakes takes");
  });
  test("how often a machine is paused for one wake", () => {
    expect(parseV2WakePauses("5")).toBe(5);
    for (const bad of ["", "0", "6", "x", "1.5"]) expect(() => parseV2WakePauses(bad)).toThrow("--v2-wake-pauses takes");
  });
  test("the real stub answers that message at once with its number, though the model's time is replayed", async () => {
    const dir = mkdtempSync(path.join(tmpdir(), "wake-stub-"));
    const at = (f: string) => path.join(dir, f);
    writeFileSync(at("script.json"), JSON.stringify(journeyStubScript({ ttft_ms: 6_000 })));
    const stub = Bun.spawn(["python3", path.resolve(import.meta.dir, "../../tests/fixtures/model-stub/model_stub.py"), "--port", "0", "--script", at("script.json"), "--nonce", "n0", "--log", at("log"), "--ready-file", at("ready")], { stdout: "ignore", stderr: "ignore" });
    try {
      for (let i = 0; i < 100 && !(existsSync(at("ready")) && readFileSync(at("ready"), "utf8")); i++) await Bun.sleep(50);
      const { port } = JSON.parse(readFileSync(at("ready"), "utf8"));
      const { prompt, answer } = wakeSaid("n0")(12);
      const t0 = performance.now();
      const r = await fetch(`http://127.0.0.1:${port}/v1/messages`, {
        method: "POST",
        headers: { "content-type": "application/json", "x-api-key": "made-up" },
        // The turns before it are in the chat, as they are after a wake.
        body: JSON.stringify({ model: "m", max_tokens: 9, tools: [{ name: "Bash", input_schema: { type: "object" } }], messages: [{ role: "user", content: "[journey-wake 11] x" }, { role: "assistant", content: "Awake n0 11." }, { role: "user", content: prompt }] }),
      });
      expect(((await r.json()) as any).content[0].text).toBe(answer);
      expect(performance.now() - t0).toBeLessThan(3_000);
    } finally {
      stub.kill();
      rmSync(dir, { recursive: true, force: true });
    }
  }, 20_000);
});
