import { describe, expect, test } from "bun:test";
import { FirstTextTiming } from "./cloud-journey";
import { startV2First, V2_PREFIX, type V2Call, v2CallAs, v2ClaimReady, v2CreateThread, v2FirstTextMarks, v2PhasesText, v2Prewarm, v2StartPhases, v2Serves, v2WaitThread, V2Refused } from "./cloud-journey-v2-start";

// A platform API that answers v2 as production does after cmux-platform#3568: v2 served, v1 spare gone.
function fakeApi(o: { v2?: boolean; standby?: string[] } = {}) {
  const calls: string[] = [];
  const states = [...(o.standby ?? ["made", "starting", "ready"])];
  const call: V2Call = async (method, route, body) => {
    calls.push(`${method} ${route}`);
    if (route.startsWith(V2_PREFIX) && o.v2 === false) return { status: 404, body: { error: { code: "cloud_v2.off" } } };
    if (route === `${V2_PREFIX}/v1/capabilities`) return { status: 200, body: { features: { prewarm: true } } };
    if (route === `${V2_PREFIX}/v1/prewarm`) {
      const state = states.length > 1 ? states.shift()! : states[0]!;
      return { status: state === "made" ? 202 : 200, body: { ok: true, state, machineId: "m_standby", size: (body as { size: string }).size } };
    }
    if (method === "POST" && route === `${V2_PREFIX}/v1/threads`) return { status: 200, body: { thread: { id: "t1", machineId: null, status: "starting", marks: {} } } };
    if (route === `${V2_PREFIX}/v1/threads/t1`) return { status: 200, body: { thread: { id: "t1", machineId: "m_standby", status: "ready", marks: { machine_claimed: 40, machine_ready: 900, path: "pool" } } } };
    if (route === "/v1/ops") return { status: 200, body: { value: { id: "m_v1" } } };
    return { status: 404, body: {} };
  };
  return { call, calls };
}

const now = (() => {
  let t = 0;
  return () => (t += 1000);
})();

describe("a v2 start calls as the install's minted token", () => {
  // Run 48221338832: v2 placed the machine with the job's Stack session and the platform answered machine.unauthorized
  // (a cmux access token with a team claim is required), so the start fell back to the cold v1 create.
  const caller = (bearer: string | null, seen: string[]) => ({
    bearer,
    raw: async (method: string, route: string) => {
      seen.push(`${bearer} ${method} ${route}`);
      return { status: 200, body: {} };
    },
  });
  test("the minted install token, when there is one", async () => {
    const seen: string[] = [];
    await v2CallAs(caller("install-token", seen), caller("stack-session", seen))("POST", `${V2_PREFIX}/v1/threads`);
    expect(seen).toEqual([`install-token POST ${V2_PREFIX}/v1/threads`]);
  });
  test("the session only when no token was minted", async () => {
    const seen: string[] = [];
    await v2CallAs(caller(null, seen), caller("stack-session", seen))("GET", `${V2_PREFIX}/v1/capabilities`);
    expect(seen).toEqual([`stack-session GET ${V2_PREFIX}/v1/capabilities`]);
  });
});

describe("the journey's start goes through the v2 standby claim first", () => {
  test("prewarm asks for the selected size", async () => {
    const requests: unknown[] = [];
    const call: V2Call = async (_method, _route, body) => {
      requests.push(body);
      return { status: 200, body: { state: "ready", machineId: "m_standby" } };
    };
    await v2Prewarm(call, { agent: "claude", size: "lg", waitMs: 30_000 });
    expect(requests).toEqual([{ agent: "claude", size: "lg" }]);
  });

  test("a v2 claim is tried first: prewarm, then the thread start, and no v1 machine create", async () => {
    const { call, calls } = fakeApi();
    const v1 = async () => call("POST", "/v1/ops", { op: "cloud.machine.create" });
    const out = await startV2First(async () => {
      await v2Serves(call);
      const standby = await v2Prewarm(call, { agent: "claude", waitMs: 60_000, pause: async () => {}, now });
      const t = await v2CreateThread(call, { agent: "claude", size: "sm", usePool: true });
      const claimed = await v2WaitThread(call, t.id, (x) => Boolean(x.machineId), { budgetMs: 10_000, pause: async () => {} });
      return { standby, claimed };
    }, v1);
    expect(out.via).toBe("v2");
    expect(calls).toEqual([
      `GET ${V2_PREFIX}/v1/capabilities`,
      `POST ${V2_PREFIX}/v1/prewarm`,
      `POST ${V2_PREFIX}/v1/prewarm`,
      `POST ${V2_PREFIX}/v1/prewarm`,
      `POST ${V2_PREFIX}/v1/threads`,
      `GET ${V2_PREFIX}/v1/threads/t1`,
    ]);
    if (out.via !== "v2") throw new Error("unreachable");
    expect(out.value.standby.state).toBe("ready");
    expect(out.value.claimed.machineId).toBe(out.value.standby.machineId!);
  });

  test("v2 refused: the v1 create runs after the v2 ask, with the refusal as its reason", async () => {
    const { call, calls } = fakeApi({ v2: false });
    const out = await startV2First(async () => {
      await v2Serves(call);
      return null;
    }, async (why) => {
      await call("POST", "/v1/ops", { op: "cloud.machine.create" });
      return why;
    });
    expect(out.via).toBe("v1");
    expect(calls).toEqual([`GET ${V2_PREFIX}/v1/capabilities`, "POST /v1/ops"]);
    if (out.via !== "v1") throw new Error("unreachable");
    expect(out.why).toContain("HTTP 404 cloud_v2.off");
  });

  test("--no-v2-start: only the v1 create", async () => {
    const { call, calls } = fakeApi();
    const out = await startV2First(null, async () => call("POST", "/v1/ops", {}));
    expect(out.via).toBe("v1");
    expect(calls).toEqual(["POST /v1/ops"]);
  });

  test("a standby turned off is a refusal, not a wait", async () => {
    const { call } = fakeApi({ standby: ["off"] });
    await expect(v2Prewarm(call, { agent: "claude", waitMs: 60_000, pause: async () => {}, now })).rejects.toBeInstanceOf(V2Refused);
  });

  test("a standby not ready within the bound is still taken: the start is the measure", async () => {
    const { call } = fakeApi({ standby: ["starting"] });
    let t = 0;
    const s = await v2Prewarm(call, { agent: "claude", waitMs: 5_000, pause: async () => {}, now: () => (t += 2_000) });
    expect(s.state).toBe("starting");
    expect(s.asks).toBe(3);
  });
});

describe("v2 marks on the journey's first-text clock", () => {
  test("thread two's marks are placed at its own POST; our_path_ms excludes the model's turn and the journey's stub write", () => {
    const { marks, first_token, stub_ms } = v2FirstTextMarks({
      created: 120,
      claim: { machine_claimed: 50, machine_ready: 1100, path: "pool" },
      claimed: 1150,
      stubbed: 2300,
      startSent: 2310,
      startAnswered: 2400,
      chat: { machine_claimed: 5, machine_ready: 20, session_sent: 30, session_ready: 700, prompt_sent: 31, first_text: 3031 },
    });
    // The 1160 ms from the claim read back to thread two's POST is the stub write: answered, not counted.
    expect(stub_ms).toBe(1160);
    expect(marks).toEqual({ create: 0, created: 120, running: 1100, stub_ready: 1150, session_start: 1150, send: 1150, sent: 1240, session_ready: 1850, first_text: 4181 });
    expect(marks.first_text + stub_ms).toBe(5341);
    expect(first_token).toBe(3000);
    let clock = 0;
    const timing = new FirstTextTiming(() => clock);
    timing.mark("create");
    for (const [k, v] of Object.entries(marks)) timing.at(k, v);
    timing.guest("first_token", first_token);
    clock = 99_999; // at() never reads the clock
    const f = timing.fields();
    expect(f.create_to_first_text_ms).toBe(4181);
    expect(f.our_path_ms).toBe(1181);
    expect(f.model_ms).toBe(3000);
  });

  test("at() before create is ignored, and never overwrites a mark", () => {
    const timing = new FirstTextTiming(() => 0);
    timing.at("running", 5);
    expect(timing.fields()).toEqual({});
    timing.mark("create");
    timing.at("running", 5);
    timing.at("running", 9);
    expect(timing.fields().create_marks_ms).toEqual({ create: 0, running: 5 });
  });
});

describe("v2ClaimReady", () => {
  test("a claim POST that already answers machine_ready is not read back; one that does not is read until ready", async () => {
    const asks: string[] = [];
    const call: V2Call = async (method, route) => {
      asks.push(`${method} ${route}`);
      return { status: 200, body: { thread: { id: "t1", machineId: "m1", status: "running", marks: { machine_ready: 101 } } } };
    };
    const ready = { id: "t1", machineId: "m1", status: "running", marks: { machine_claimed: 40, machine_ready: 101 } };
    expect(await v2ClaimReady(call, ready, { budgetMs: 1000 })).toEqual({ thread: ready, readback: false });
    expect(asks).toEqual([]);
    const placed = { id: "t1", machineId: null, status: "placing", marks: {} };
    const got = await v2ClaimReady(call, placed, { budgetMs: 1000, pause: async () => {} });
    expect([got.readback, got.thread.machineId, asks.length]).toEqual([true, "m1", 1]);
  });
});

describe("thread two's server phases", () => {
  test("names the before-session feature that held a ready-standby start (run 49153033631's shape)", () => {
    const p = v2StartPhases({
      machine_claimed: 0,
      machine_ready: 0,
      session_sent: 118_900,
      prompt_sent: 118_900,
      session_ready: 136_800,
      first_text: 175_600,
      path: "warm",
      before_platform_environment_ms: 15_200,
      before_cv2_prewarm_ms: 103_400,
      before_model_route_ms: 12,
      before_bad_ms: "x",
    });
    expect(p).toEqual({ link_ms: 0, before_ms: 118_900, harness_ms: 17_900, before: { platform_environment: 15_200, cv2_prewarm: 103_400, model_route: 12 }, slowest: "cv2_prewarm" });
    expect(v2PhasesText(p)).toBe("link 0 ms, before session 118900 ms (cv2_prewarm 103400 ms, platform_environment 15200 ms, model_route 12 ms), harness 17900 ms");
  });

  test("missing marks are unknown, not zero", () => {
    const p = v2StartPhases({ machine_ready: 20 });
    expect(p).toEqual({ link_ms: null, before_ms: null, harness_ms: null, before: {}, slowest: null });
    expect(v2PhasesText(p)).toBe("link ?, before session ?, harness ?");
    expect(v2StartPhases(undefined).slowest).toBeNull();
  });
});
