import { describe, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { spawn, spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { CAPTURED_FIRST_TOKEN_TRACE, FirstTextTiming, JOURNEY_STUB_SCRIPT, journeyStubScript, parseStubReplay, firstTextCommand, noReplyError, observeFirstText, tailFacts, probeRow, resolveBackend, transientMachineError, type Step } from "./cloud-journey";

const chunk = (kind = "agent_message_chunk", text = "hello") => ({
  kind,
  msg: { params: { update: { sessionUpdate: kind, content: { type: "text", text } } } },
});

describe("create to streamed first text", () => {
  test("reset starts the clock again at the create that got room: a capacity refusal's wait is not in create_to_first_text_ms", () => {
    let now = 0;
    const t = new FirstTextTiming(() => now);
    t.mark("create");
    now = 45_000;
    t.reset();
    t.mark("create");
    now = 46_000;
    t.mark("created");
    now = 50_000;
    t.mark("first_text");
    expect(t.fields()).toEqual({ create_marks_ms: { create: 0, created: 1_000, first_text: 5_000 }, create_to_first_text_ms: 5_000 });
  });

  test("one monotonic clock, snapshots, and no create time for a reused machine", () => {
    let now = 100;
    const timing = new FirstTextTiming(() => now);
    timing.mark("running");
    expect(timing.fields()).toEqual({});
    timing.mark("create");
    now = 120;
    timing.mark("running");
    const before = timing.fields();
    now = 145;
    timing.mark("first_text");
    now = 190;
    timing.mark("first_text");
    expect(before).toEqual({ create_marks_ms: { create: 0, running: 20 } });
    expect(timing.fields()).toEqual({ create_marks_ms: { create: 0, running: 20, first_text: 45 }, create_to_first_text_ms: 45 });
  });

  test("the observer records text before the turn completes and never rejects unhandled", async () => {
    let now = 0;
    const timing = new FirstTextTiming(() => now);
    timing.mark("create");
    const steps: Step[] = [];
    now = 900;
    await observeFirstText(async () => ({ code: 0, stdout: "@@first-text\n", stderr: "" }), "new-session", 5000, timing, (s) => steps.push(s));
    expect(steps[0].fields?.create_to_first_text_ms).toBe(900);
    expect(steps[0].ms).toBe(0); // overlapping observer is not another sequential duration
    expect(steps[0].status).toBe("pass");
    const missing = new FirstTextTiming(() => now);
    missing.mark("create");
    await observeFirstText(async () => { throw new Error("transport closed"); }, "s", 5000, missing, (s) => steps.push(s));
    expect(steps[1]).toMatchObject({ status: "pass", detail: "measurement unavailable: transport closed" });
    expect(steps[1].fields).not.toHaveProperty("create_to_first_text_ms");
  });

  test("a 503 vm_unavailable observer exec is retried; the text it then sees records no late time", async () => {
    const timing = new FirstTextTiming(() => 0);
    timing.mark("create");
    const steps: Step[] = [];
    const refused = { code: 1, stdout: "", stderr: '{"code":"cloud_client_session.failed","message":"the cmux API refused the command: 503 Service Unavailable vm_unavailable","retryable":false}' };
    const answers = [refused, refused, { code: 0, stdout: "@@first-text 2400 -1\n", stderr: "" }];
    let calls = 0;
    await observeFirstText(async () => answers[calls++], "s", 60_000, timing, (s) => steps.push(s), 1);
    expect(calls).toBe(3);
    expect(steps).toHaveLength(1);
    expect(steps[0].detail).toContain("seen after 2 retried observer exec(s)");
    expect(steps[0].fields).not.toHaveProperty("create_to_first_text_ms");
  });

  test("a non-transient observer error is not retried, and a transient one stops at the budget", async () => {
    const steps: Step[] = [];
    let calls = 0;
    await observeFirstText(async () => { calls++; return { code: 1, stdout: "", stderr: "first turn ended without assistant text" }; }, "s", 60_000, new FirstTextTiming(() => 0), (s) => steps.push(s), 1);
    expect(calls).toBe(1);
    expect(steps[0].detail).toBe("measurement unavailable: first-text observer: exit 1; first turn ended without assistant text");
    let clock = 0;
    calls = 0;
    await observeFirstText(async () => { calls++; clock += 1000; return { code: 1, stdout: "", stderr: "HTTP 502 vm_unavailable" }; }, "s", 3000, new FirstTextTiming(() => 0), (s) => steps.push(s), 1, () => clock);
    expect(calls).toBe(3);
    expect(steps[1].detail).toContain("(after 2 retried exec(s))");
    expect(transientMachineError("503 Service Unavailable")).toBe(true);
    expect(transientMachineError("exit 2 permission")).toBe(false);
  });

  test("the reply timeout names the last refused exec and the stub's request count", () => {
    expect(noReplyError(300_000, "")).toBe("no reply within 300 s; last: ");
    const refused = { code: 1, stdout: "", stderr: "the cmux API refused the command: 503 Service Unavailable vm_unavailable" };
    expect(noReplyError(300_000, "", refused, 0)).toBe("no reply within 300 s; last: ; last exec without an acp wait answer: exit 1 the cmux API refused the command: 503 Service Unavailable vm_unavailable; the model stub logged 0 model request(s): the model was never asked");
    expect(noReplyError(300_000, "", undefined, 2)).toBe("no reply within 300 s; last: ; the model stub logged 2 model request(s)");
    expect(noReplyError(300_000, "", undefined, null)).toContain("the stub's request log could not be read");
  });

  test("the reply timeout names the session's records and why its turn made no text", () => {
    const tail = [
      JSON.stringify({ kind: "session_start", msg: {} }),
      JSON.stringify({ kind: "claude.system.api_retry", msg: { attempt: 1, max_retries: 10, error: "rate_limit" } }),
      JSON.stringify({ kind: "claude.system.api_retry", msg: { attempt: 2, max_retries: 10, error: "authentication_failed" } }),
      "not json",
      JSON.stringify({ kind: "stderr", msg: { text: "401 invalid x-api-key" } }),
    ].join("\n");
    expect(tailFacts(tail)).toBe("claude.system.api_retry: attempt 2/10 authentication_failed; stderr: 401 invalid x-api-key; session records session_start=1 claude.system.api_retry=2 stderr=1");
    // Run 46208856682 (team mode): 13 retries read "attempt 10/14 unknown"; the HTTP status says which hop refused.
    const status = JSON.stringify({ kind: "claude.system.api_retry", msg: { attempt: 10, max_retries: 14, error_status: 502, error: "unknown" } });
    expect(tailFacts(status)).toBe("claude.system.api_retry: attempt 10/14 HTTP 502 unknown; session records claude.system.api_retry=1");
    expect(tailFacts("")).toBe("the session's records could not be read");
    // A real turn writes many kinds; probeRow keeps 300 chars of the reply step, so the retries' cause must lead.
    const busy = [
      ...["created", "host_started", "initialize", "claude.stdin", "response", "status", "user_message", "turn_started", "session/prompt", "claude.system.hook_started", "claude.system.hook_response", "claude.system.session_title_changed", "claude.control_response", "available_commands_update", "claude.command_lifecycle", "turn_queued", "claude.system.init", "session_info_update", "config_option_update", "tools", "claude.system.status", "claude.rate_limit_event"].map((kind) => JSON.stringify({ kind, msg: {} })),
      ...Array.from({ length: 10 }, (_, i) => JSON.stringify({ kind: "claude.system.api_retry", msg: { attempt: i + 1, max_retries: 10, error: "rate_limit" } })),
    ].join("\n");
    const row = probeRow("p", [{ step: "reply", status: "fail", ms: 300_000, detail: noReplyError(300_000, "", undefined, undefined, tailFacts(busy)) }]);
    expect(row.error).toContain("claude.system.api_retry: attempt 10/10 rate_limit");
    expect(noReplyError(300_000, "", undefined, undefined, "session records turn_start=1")).toBe("no reply within 300 s; last: ; session records turn_start=1");
  });

  test("the guest's own times ride the marker into guest_ms; the old bare marker still counts", async () => {
    let now = 0;
    const timing = new FirstTextTiming(() => now);
    timing.mark("create");
    const steps: Step[] = [];
    now = 5000;
    await observeFirstText(async () => ({ code: 0, stdout: "@@first-text 2400 900\n", stderr: "" }), "s", 5000, timing, (s) => steps.push(s));
    expect(steps[0].fields?.guest_ms).toEqual({ first_token: 2400, first_thought: 900 });
    const bare = new FirstTextTiming(() => now);
    bare.mark("create");
    await observeFirstText(async () => ({ code: 0, stdout: "@@first-text 2400 -1\n", stderr: "" }), "s", 5000, bare, (s) => steps.push(s));
    expect(steps[1].fields?.guest_ms).toEqual({ first_token: 2400 });
    bare.guest("harness_spawn", null);
    bare.guest("first_token", 1); // first write wins
    expect(bare.fields().guest_ms).toEqual({ first_token: 2400 });
  });

  test("first text splits into our path and the guest's model term; the stub's replayed ttft rides beside it", async () => {
    let now = 0;
    const timing = new FirstTextTiming(() => now);
    timing.stubReplay(CAPTURED_FIRST_TOKEN_TRACE.ttft_ms);
    timing.mark("create");
    now = 13629;
    const steps: Step[] = [];
    await observeFirstText(async () => ({ code: 0, stdout: "@@first-text 6139 -1\n", stderr: "" }), "s", 5000, timing, (s) => steps.push(s));
    expect(steps[0].fields).toMatchObject({ create_to_first_text_ms: 13629, our_path_ms: 7490, model_ms: 6139, stub_replay_ttft_ms: 6139 });
    // No guest time (an old observer), or a guest time past the runner's (clocks disagree): no split, never a negative.
    const bare = new FirstTextTiming(() => now);
    bare.mark("create");
    now = 20000;
    bare.mark("first_text");
    expect(bare.fields()).not.toHaveProperty("our_path_ms");
    bare.guest("first_token", 30000);
    expect(bare.fields()).not.toHaveProperty("our_path_ms");
    expect(bare.fields()).not.toHaveProperty("stub_replay_ttft_ms");
  });

  test("the stub replay: none keeps the script, captured delays the journey's own turns' first answer only", () => {
    expect(parseStubReplay(undefined)).toBeNull();
    expect(parseStubReplay(" none ")).toBeNull();
    expect(journeyStubScript(null)).toBe(JOURNEY_STUB_SCRIPT);
    expect(parseStubReplay("captured")).toEqual({ ...CAPTURED_FIRST_TOKEN_TRACE });
    expect(parseStubReplay('{"ttft_ms": 4200}')).toEqual({ ttft_ms: 4200 });
    expect(parseStubReplay("/trace.json", () => '{"ttft_ms": 10, "run": "r"}')).toEqual({ ttft_ms: 10, run: "r" });
    expect(() => parseStubReplay('{"ttft_ms": -1}')).toThrow(/whole number/);
    expect(() => parseStubReplay('{"ttft_ms": 1.5}')).toThrow(/whole number/);
    const s = journeyStubScript({ ttft_ms: 6139 }) as unknown as { steps: Array<Record<string, unknown>>; turns: Array<{ match: string; steps: Array<Record<string, unknown>> }> };
    expect(s.steps[0].delay_ms).toBe(6139);
    expect(s.steps[1].delay_ms).toBeUndefined();
    const plain = JOURNEY_STUB_SCRIPT as unknown as typeof s;
    for (const [i, t] of s.turns.entries()) {
      const own = /journey-(read|text)/.test(t.match);
      expect(t.steps[0].delay_ms).toBe(own ? 6139 : plain.turns[i].steps[0].delay_ms);
      expect(t.steps.slice(1).every((x, j) => x.delay_ms === plain.turns[i].steps[j + 1].delay_ms)).toBe(true);
    }
    expect(s.turns.filter((t) => /journey-(read|text)/.test(t.match))).toHaveLength(2);
    // The shared script itself is never changed (zero-to-going and the idle-stub test play it as is).
    expect(plain.steps[0].delay_ms).toBeUndefined();
  });

  test("the model stub accepts the replayed script", () => {
    const dir = mkdtempSync(join(tmpdir(), "stub-replay-"));
    try {
      const file = join(dir, "s.json");
      writeFileSync(file, JSON.stringify(journeyStubScript({ ttft_ms: 6139 })));
      const stub = new URL("../../tests/fixtures/model-stub/model_stub.py", import.meta.url).pathname;
      const r = spawnSync("python3", ["-I", "-c", "import importlib.util,json,sys; s=importlib.util.spec_from_file_location('m', sys.argv[1]); m=importlib.util.module_from_spec(s); s.loader.exec_module(m); m.load_script(sys.argv[2]); print('ok')", stub, file], { encoding: "utf8" });
      expect(r.stderr).toBe("");
      expect(r.stdout.trim()).toBe("ok");
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  function runTail(program: string, budget = 2000) {
    const dir = mkdtempSync(join(tmpdir(), "journey-first-text-"));
    try {
      const bin = join(dir, "tail-fixture");
      writeFileSync(bin, `#!/usr/bin/env python3\nimport json, os, signal, sys, time\n${program}\n`, { mode: 0o755 });
      return spawnSync("bash", ["-c", `c='${bin}'; ${firstTextCommand("fresh-session", budget)}`], { encoding: "utf8", timeout: 5000 });
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  }

  test("streams split JSON and UTF-8, ignores thoughts/tools/empty text, returns before end", () => {
    const ignored = [chunk("agent_thought_chunk"), chunk("tool_call"), chunk("agent_message_chunk", "")];
    const lines = [{ kind: "turn_started" }, ...ignored].map((v) => JSON.stringify(v)).join("\n") + "\n";
    const text = JSON.stringify(chunk("agent_message_chunk", "héllo")) + "\n";
    const result = runTail(`assert sys.argv[1:] == ['acp', 'tail', 'fresh-session', '--since', '0', '--follow']
os.write(1, ${JSON.stringify(lines)}.encode())
data = ${JSON.stringify(text)}.encode()
for b in data: os.write(1, bytes([b]))
time.sleep(10) # a turn whose end must never be awaited`);
    expect(result.status).toBe(0);
    expect(result.stdout.trim()).toMatch(/^@@first-text \d+ -?\d+$/);
    expect(result.stdout).not.toContain("héllo");
  });

  test("follows a session that appears after the observer started (acp tail exits 4 until it exists)", () => {
    const text = JSON.stringify(chunk("agent_message_chunk", "hi"));
    const result = runTail(`n = os.path.join(os.path.dirname(sys.argv[0]), 'n')
k = int(open(n).read()) if os.path.exists(n) else 0
open(n, 'w').write(str(k + 1))
if k < 2: sys.exit(4)
print('{"kind":"turn_started"}', flush=True)
print(${JSON.stringify(text)}, flush=True)
time.sleep(10)`);
    expect(result.status).toBe(0);
    expect(result.stdout.trim()).toMatch(/^@@first-text \d+ -?\d+$/);
  });

  test("follows again a stream that ended after its turn started but before text (runs 46177960997, 46235291578)", () => {
    const text = JSON.stringify(chunk("agent_message_chunk", "I'm on Earth."));
    const result = runTail(`n = os.path.join(os.path.dirname(sys.argv[0]), 'n')
k = int(open(n).read()) if os.path.exists(n) else 0
open(n, 'w').write(str(k + 1))
print('{"kind":"turn_started"}', flush=True)
if k < 2: sys.exit(0)
print(${JSON.stringify(text)}, flush=True)
time.sleep(10)`);
    expect(result.status).toBe(0);
    expect(result.stdout.trim()).toMatch(/^@@first-text \d+ -?\d+$/);
  });

  test("accepts the live session/update shape", () => {
    const live = { method: "session/update", params: chunk().msg.params };
    expect(runTail(`print('{"kind":"turn_started"}', flush=True)\nprint(${JSON.stringify(JSON.stringify(live))}, flush=True)`).stdout.trim()).toMatch(/^@@first-text \d+ -?\d+$/);
  });

  test.each([
    ["EOF without text", "pass", 2000],
    ["text before a turn starts", `print(${JSON.stringify(JSON.stringify(chunk()))}, flush=True)`, 2000],
    ["turn ends without text", `print('{"kind":"turn_result"}', flush=True)`, 2000],
    ["thoughts alone", `print(${JSON.stringify(JSON.stringify(chunk("agent_thought_chunk")))}, flush=True)`, 2000],
    ["hung stream", "time.sleep(10)", 100],
    ["oversized line", "os.write(1, b'x' * 1100000)", 2000],
  ])("%s fails without manufacturing a number", (_name, program, budget) => {
    const result = runTail(program as string, budget as number);
    expect(result.status).not.toBe(0);
    expect(result.stdout).not.toContain("@@first-text");
  });


  test("early failure writes the actual producer envelope consumed by the importer", () => {
    const dir = mkdtempSync(join(tmpdir(), "journey-fail-contract-"));
    try {
      const out = join(dir, "probe.json");
      const result = spawnSync(process.execPath, [join(import.meta.dir, "cloud-journey.ts"),
        "--backend", "prod", "--model", "real", "--sign-in", "invalid", "--probe-out", out,
        "--probe", "cloud-chat-replies-production-real-model"], { encoding: "utf8", timeout: 5000,
        env: { PATH: process.env.PATH, GITHUB_SERVER_URL: "https://github.com", GITHUB_REPOSITORY: "manaflow-ai/cmux", GITHUB_RUN_ID: "10", GITHUB_RUN_ATTEMPT: "1" } });
      expect(result.status).not.toBe(0);
      const actual = JSON.parse(readFileSync(out, "utf8"));
      expect(Number.isFinite(Date.parse(actual.at))).toBe(true);
      const fixture = JSON.parse(readFileSync(join(import.meta.dir, "cloud-journey-failure.fixture.json"), "utf8"));
      // Only the wall-clock timestamp varies; the remaining JSON content matches (formatting may differ).
      expect({ ...actual, at: fixture.at }).toEqual(fixture);
      console.log(`producer failure contract: ${JSON.stringify({ ...actual, at: fixture.at })}`);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });

  test("producer failure fixture matches the shared importer contract", () => {
    // Same canonical-JSON SHA256 as the importer's default fixture test. No opt-in or network.
    const expected = "bc6e49fa64ad47614bc643998a52eccdcd07d208ba737f19225d1d83b28a5a2d";
    const fixture = JSON.parse(readFileSync(join(import.meta.dir, "cloud-journey-failure.fixture.json"), "utf8"));
    const canonical = JSON.stringify(fixture, Object.keys(fixture).sort());
    expect(createHash("sha256").update(canonical).digest("hex")).toBe(expected);
  });

  test.each([
    ["production", undefined, "prod"], ["prod", undefined, "prod"],
    ["development", undefined, "dev"], ["dev", undefined, "dev"],
    ["staging", undefined, "staging"], ["local", undefined, "local"],
    ["preview-123", undefined, "preview-123"],
    ["", "https://fixture.invalid", "custom"],
    ["production", "https://fixture.invalid", "production"],
    ["development", "https://fixture.invalid", "development"],
  ])("failure envelope backend %s agrees with the resolved backend (%s)", (name, api, expected) => {
    const dir = mkdtempSync(join(tmpdir(), "journey-backend-envelope-"));
    try {
      const probe = join(dir, "probe.json");
      const result = spawnSync(process.execPath, [join(import.meta.dir, "cloud-journey.ts"),
        "--backend", name!, ...(api ? ["--api", api] : []), "--sign-in", "invalid", "--probe-out", probe],
        { encoding: "utf8", timeout: 5000, env: { PATH: process.env.PATH } });
      expect(result.status).not.toBe(0);
      expect(resolveBackend(name!, api).name).toBe(expected);
      expect(JSON.parse(readFileSync(probe, "utf8")).backend).toBe(expected);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });

  test.each([
    ["stub", ["--model", "stub"], "stub"],
    ["gateway stub by default", ["--gateway", "machine"], "stub"],
    ["gateway stub explicitly", ["--gateway", "machine", "--gateway-upstream", "stub"], "stub"],
    ["gateway real", ["--gateway", "machine", "--gateway-upstream", "real"], "real"],
    ["backend validation", ["--backend", "unknown"], "real"],
    ["output mkdir", ["--out", "BLOCKED"], "real"],
  ])("failure envelope survives %s", (_name, args, model) => {
    const dir = mkdtempSync(join(tmpdir(), "journey-envelope-"));
    try {
      const probe = join(dir, "probe.json");
      const blocked = join(dir, "not-a-directory");
      writeFileSync(blocked, "file");
      const flags = (args as string[]).map(a => a === "BLOCKED" ? blocked : a);
      const result = spawnSync(process.execPath, [join(import.meta.dir, "cloud-journey.ts"),
        ...flags, ...(flags.includes("--backend") ? [] : ["--backend", "production"]),
        "--sign-in", "invalid", "--probe-out", probe], { encoding: "utf8", timeout: 5000,
        env: { PATH: process.env.PATH } });
      expect(result.status).not.toBe(0);
      const actual = JSON.parse(readFileSync(probe, "utf8"));
      expect(actual.outcome).toBe("fail");
      expect(actual.model).toBe(model);
      expect(actual.backend).toBe(flags.includes("--backend") ? "unknown" : "prod");
      expect(actual).not.toHaveProperty("create_to_first_text_ms");
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });

  test("main handles a second signal while its actual machine deletion is pending", async () => {
    const dir = mkdtempSync(join(tmpdir(), "journey-main-delete-cancel-"));
    let child: ReturnType<typeof spawn> | undefined;
    try {
      const script = join(dir, "cancel.ts");
      const out = join(dir, "out");
      const probe = join(dir, "probe.json");
      writeFileSync(script, `import { main } from ${JSON.stringify(join(import.meta.dir, "cloud-journey.ts"))};
const json = (value: unknown) => new Response(JSON.stringify(value), { status: 200 });
let deletes = 0;
globalThis.fetch = (async (input: string, init: RequestInit = {}) => {
  const url = new URL(String(input));
  const body = init.body ? JSON.parse(String(init.body)) : {};
  if (url.pathname === "/v1/health") return json({ commit: "fixture" });
  if (url.pathname === "/api/v1/auth/password/sign-in") return json({ access_token: "fake-access", refresh_token: "fake-refresh" });
  if (url.pathname === "/v1/auth/challenge") return json({ nonce: "fake-nonce", message_prefix: "fixture:" });
  if (url.pathname === "/v1/auth/token") return json({ access_token: "fake-install-token" });
  if (body.op === "user.ensure") return json({ ok: true, value: { id: "fixture-user" } });
  if (body.op === "install.register") return json({ ok: true, value: { id: "fixture-install", user: "fixture-user" } });
  if (body.op === "cloud.machine.list") return json({ ok: true, value: { machines: [] } });
  if (body.op === "cloud.machine.create") return json({ ok: true, value: { machine: { id: "fixture-machine", status: "creating" } } });
  if (body.op === "cloud.machine.get") {
    console.log("ready for first signal");
    return await new Promise<Response>(() => {});
  }
  if (body.op === "cloud.machine.delete") {
    if (body.params.machine !== "fixture-machine") throw new Error("wrong machine");
    deletes++;
    console.log("delete pending");
    await new Promise<void>(resolve => process.stdin.once("data", () => resolve()));
    console.log("delete completed " + deletes);
    return json({ ok: true, value: {} });
  }
  throw new Error("unexpected fixture request " + url.pathname + " " + body.op);
}) as typeof fetch;
setInterval(() => {}, 1000); // Keep the simulated in-flight fetch alive until main exits.
const done = main(["--api", "https://fixture.invalid", "--model", "stub", "--out", ${JSON.stringify(out)}, "--probe-out", ${JSON.stringify(probe)}]);
// Observe delivery only. main installs and executes the real cleanup/exit handlers.
process.on("SIGTERM", () => console.log("observed SIGTERM"));
process.on("SIGINT", () => console.log("observed SIGINT"));
process.exit(await done);
`);
      child = spawn(process.execPath, [script], { stdio: ["pipe", "pipe", "pipe"],
        env: { PATH: process.env.PATH, CMUX_DOGFOOD_STACK_EMAIL: "fixture@example.invalid", CMUX_DOGFOOD_STACK_PASSWORD: "fixture-password" } });
      let output = "";
      let stderr = "";
      let first = false;
      let second = false;
      let released = false;
      const code = await new Promise<number | null>((resolve, reject) => {
        const timer = setTimeout(() => { child!.kill("SIGKILL"); reject(new Error("main cancel fixture timed out: " + output + stderr)); }, 5000);
        child!.stdout!.on("data", data => {
          output += data.toString();
          if (!first && output.includes("ready for first signal")) { first = true; child!.kill("SIGTERM"); }
          if (!second && output.includes("delete pending")) { second = true; child!.kill("SIGINT"); }
          if (!released && output.includes("observed SIGINT")) { released = true; child!.stdin!.end("finish delete"); }
        });
        child!.stderr!.on("data", data => { stderr += data.toString(); });
        child!.on("error", error => { clearTimeout(timer); reject(error); });
        child!.on("close", code => { clearTimeout(timer); resolve(code); });
      });
      expect(code).toBe(143);
      expect(output).toContain("observed SIGTERM");
      expect(output).toContain("observed SIGINT");
      expect(output).toContain("delete completed 1");
      const result = JSON.parse(readFileSync(join(out, "journey.json"), "utf8"));
      expect(result.steps.filter((s: Step) => s.step === "delete (cleanup)" && s.status === "pass")).toHaveLength(1);
      expect(JSON.parse(readFileSync(probe, "utf8")).outcome).toBe("fail");
    } finally {
      if (child && child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("cancellation during observer finalization keeps cleanup installed", async () => {
    const dir = mkdtempSync(join(tmpdir(), "journey-cancel-"));
    try {
      const script = join(dir, "cancel.ts");
      writeFileSync(script, `import { finishJourney } from ${JSON.stringify(join(import.meta.dir, "cloud-journey.ts"))};
let cleaned = false;
const cleanup = async () => { cleaned = true; };
const onSignal = () => { if (!cleaned) process.exit(3); console.log("cancel-clean"); process.exit(0); };
process.on("SIGTERM", onSignal);
process.on("SIGINT", onSignal);
setInterval(() => {}, 1000); // an outstanding exec keeps the real journey alive
const observer = new Promise<void>(() => {});
const done = finishJourney(cleanup, observer, onSignal);
setTimeout(() => console.log("waiting"), 0);
await done;
`);
      const child = spawn(process.execPath, [script], { stdio: ["ignore", "pipe", "pipe"] });
      const output: string[] = [];
      let signalled = false;
      const code = await new Promise<number | null>((resolve, reject) => {
        const timer = setTimeout(() => { child.kill("SIGKILL"); reject(new Error("cancel fixture timed out")); }, 5000);
        child.stdout.on("data", (data) => { output.push(data.toString()); if (!signalled && output.join("").includes("waiting")) { signalled = true; child.kill("SIGTERM"); } });
        child.on("error", reject);
        child.on("close", (code) => { clearTimeout(timer); resolve(code); });
      });
      expect(code).toBe(0);
      expect(output.join("")).toContain("cancel-clean");
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });

  test.each(["user_message_chunk", "user_message_chunk.replay", "agent_message_chunk.replay", "subagent_message_chunk", "subagent metadata"])("ignores %s even with assistant-shaped payload", (kind) => {
    const event: any = { ...chunk(), kind };
    if (kind === "subagent metadata") {
      event.kind = "agent_message_chunk";
      event.msg.params._meta = { acpmux: { subagent: "child" } };
    }
    const result = runTail(`print('{"kind":"turn_started"}', flush=True)\nprint(${JSON.stringify(JSON.stringify(event))}, flush=True)\nprint('{"kind":"turn_result"}', flush=True)`);
    expect(result.status).not.toBe(0);
    expect(result.stdout).not.toContain("@@first-text");
  });

  test("skips an oversized line and resumes on the next assistant chunk", () => {
    const result = runTail(`print('{"kind":"turn_started"}', flush=True)\nos.write(1, b'x' * 1100000 + b'\\n')\nprint(${JSON.stringify(JSON.stringify(chunk()))}, flush=True)`);
    expect(result.status).toBe(0);
    expect(result.stdout.trim()).toMatch(/^@@first-text \d+ -?\d+$/);
  });

  test("preserves completion ms; either leg exports first-text fields under its model", () => {
    const steps: Step[] = [
      { step: "send chat", status: "pass", ms: 800, detail: "" },
      { step: "first text", status: "pass", ms: 0, detail: "", fields: { create_marks_ms: { create: 0, first_text: 10000 }, create_to_first_text_ms: 10000 } },
      { step: "reply", status: "pass", ms: 4200, detail: "" },
    ];
    const real = probeRow("old-probe", steps, undefined, new Date(), { backend: "prod", model: "real" });
    expect(real).toMatchObject({ ms: 5000, create_to_first_text_ms: 10000, model: "real", backend: "prod" });
    const stub = probeRow("old-probe", steps, undefined, new Date(), { backend: "prod", model: "stub" });
    expect(stub.ms).toBe(5000);
    expect(stub).toMatchObject({ create_to_first_text_ms: 10000, model: "stub", backend: "prod" });
    expect(probeRow("p", steps.slice(0, 1))).not.toHaveProperty("create_to_first_text_ms");
  });
});

describe("every chat start waits for an owner machine before session_start", () => {
  // Run 45791887919 (prod, claude stub, --home-chat reserved): the reserved start skipped the wait, the machine's
  // vm-kind still read the image's team, and agent-auth.sh sent the stub's turn to CodeRouter instead of the stub.
  test("the reserved home start and the acp start both run ownerKindStep, then mark session_start", () => {
    const src = readFileSync(join(import.meta.dir, "cloud-journey.ts"), "utf8");
    const reserved = src.indexOf('} else if (homeChat === "reserved") {');
    const acp = src.indexOf("let promptedWithStart = false;");
    expect(reserved).toBeGreaterThan(-1);
    expect(acp).toBeGreaterThan(reserved);
    const reservedBranch = src.slice(reserved, src.indexOf("let reservedChat", reserved));
    // The owner read runs beside the pool read and the login wait (Promise.all), still before session_start.
    const wait = reservedBranch.indexOf("ownerKindStep()");
    expect(wait).toBeGreaterThan(-1);
    expect(reservedBranch.indexOf('J.firstText.mark("session_start")')).toBeGreaterThan(wait);
    // The acp start reads the owner kind inside the start's own exec (startAfterOwnerKind, cmux#66513), falling back
    // to ownerKindStep's wait: the session still starts only on an owner machine, in one trip.
    const acpBranch = src.slice(src.lastIndexOf("} else {", acp), acp);
    expect(acpBranch).toContain("startAfterOwnerKind(firstTextExec, command, 120_000, ownerKindStep,");
  });
});
