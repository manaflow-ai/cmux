import { describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { journeyStubScript, wakeSaid } from "./cloud-journey";
import { parseV2Wakes, V2_PREFIX, type V2Call, v2Wakes, v2WakesText } from "./cloud-journey-v2-start";

// A v2 plane with one chat on one machine, on a clock of its own: a message to a paused machine wakes it.
function plane(o: { answerMs?: number; mute?: number; wakesItself?: number; refuses?: number; reboots?: boolean } = {}) {
  let t = 1_000_000;
  let state = "running";
  let boot = 1;
  let sent = 0;
  const events: Array<{ seq: number; ts: number; at: number; ev: any }> = [];
  const put = (ev: any, at = t) => events.push({ seq: events.length + 1, ts: at, at, ev });
  put({ t: "text", text: "Stub reply n0. The tool printed n0-tool." });
  const pauses: number[] = [];
  const call: V2Call = async (method, route, body: any) => {
    t += 10;
    const r = route.slice(V2_PREFIX.length);
    if (r === "/v1/machines/m_1/exec") return { status: 200, body: { code: 0, stdout: `boot-${boot}\n`, stderr: "" } };
    if (r === "/v1/machines/m_1/pause") {
      if (o.refuses && o.refuses-- > 0) return { status: 402, body: { error: { code: "cloud.machine.not_running" } } };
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
      if (o.wakesItself && o.wakesItself-- > 0) state = "running";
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
  test("a machine that did not stay paused gets no message, and is paused again", async () => {
    for (const awake of [{ wakesItself: 2 }, { refuses: 2 }]) {
      const p = plane(awake);
      const wakes = await v2Wakes(p.call, { ...p.o, counts: { short: 2, long: 0 } });
      expect(wakes.map((w) => [w.answered, w.paused_again])).toEqual([[true, 2], [true, undefined]]);
      expect(v2WakesText(wakes)).toContain("2 of 2 answered");
      expect(v2WakesText(wakes)).toContain("paused again 2 times");
    }
  });
  test("one that never stays paused is an error", async () => {
    const p = plane({ wakesItself: 99 });
    await expect(v2Wakes(p.call, { ...p.o, counts: { short: 1, long: 0 } })).rejects.toThrow("did not stay paused (running), 5 times");
    expect(p.pauses.length).toBe(5);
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
