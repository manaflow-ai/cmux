import { afterAll, beforeAll, expect, spyOn, test } from "bun:test";
import { CloudClient } from "../packages/client/src/index.ts";
import { StreamClient, TermSession, type TermSessionOpts } from "../packages/client/src/streams.ts";
import { STREAM_CHUNK, STREAM_WINDOW, type TermInfo } from "@cloud-ts/protocol/ext/index";
import { start } from "../server/control/src/main.ts";
import { keystrokeLatency } from "../bench/term-latency.ts";
import { removeDir, tempDir } from "./tmp.ts";

const dataDir = tempDir("test-term");
let app: Awaited<ReturnType<typeof start>>;
let machineId: string;

beforeAll(async () => {
  app = await start({ port: 0, dataDir, pool: {}, warmAgents: "", idlePauseMs: 0, development: false });
  const m = await app.control.createMachine({ size: "sm" });
  machineId = m.id;
  await app.control.waitLink(m.id);
}, 60_000); // a real machine process starts here
afterAll(() => {
  app.stop();
  removeDir(dataDir);
});

async function until<T>(f: () => T | Promise<T> | undefined | false | null, ms = 10_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(2);
  }
}

/** A viewer that collects what it is sent. `hold` keeps bytes unacked (a renderer that fell behind). */
function viewer(client: StreamClient, o: Partial<TermSessionOpts> & { termId: string }, hold = false) {
  const v = {
    bytes: [] as number[],
    text: "",
    resets: 0,
    exit: undefined as number | null | undefined,
    received: 0,
    pending: [] as (() => void)[],
    release() {
      for (const d of v.pending.splice(0)) d();
      hold = false;
    },
    s: null as unknown as TermSession,
  };
  const dec = new TextDecoder();
  v.s = new TermSession(
    client,
    { machineId, cols: 80, rows: 24, create: { cmd: ["/bin/sh"] }, ...o },
    {
      data(b, done) {
        v.received += b.length;
        if (v.bytes.length < 1 << 16) v.bytes.push(...b);
        if (v.text.length < 1 << 20) v.text += dec.decode(b, { stream: true });
        if (hold) v.pending.push(done);
        else done();
      },
      reset() {
        v.resets++;
        v.text = "";
        v.bytes = [];
      },
      exit: (code) => (v.exit = code),
    },
  );
  return v;
}

const client = () => new StreamClient({ baseUrl: app.url });

test("a terminal opens in a cwd, echoes over binary frames, resizes and reports its exit", async () => {
  await fetch(`${app.url}/v1/machines/${machineId}/files/mkdir`, { method: "POST", body: JSON.stringify({ path: "proj/sub" }) });
  const c = client();
  const v = viewer(c, { termId: "t-basic", create: { cmd: ["/bin/sh"], cwd: "proj/sub" } });
  v.s.write("pwd; echo sum-$((40+2))\n");
  await until(() => v.text.includes("sum-42"));
  expect(v.text).toContain("/proj/sub");
  expect(v.resets).toBe(1); // the first attach starts from a clean screen
  await v.s.resize(100, 40);
  v.s.write("stty size\n");
  await until(() => v.text.includes("40 100"));
  v.s.write("exit 3\n");
  expect(await until(() => v.exit !== undefined && { code: v.exit })).toEqual({ code: 3 });
  c.close();
});

test("the relay is binary safe", async () => {
  const c = client();
  // Bytes that are not valid UTF-8 and would not survive a text path.
  const v = viewer(c, { termId: "t-bin", create: { cmd: ["/bin/sh", "-c", "printf 'A\\000\\377\\200\\376Z'; sleep 30"] } });
  await until(() => v.bytes.includes(0x5a));
  const at = v.bytes.indexOf(0x41);
  expect(v.bytes.slice(at, at + 6)).toEqual([0x41, 0x00, 0xff, 0x80, 0xfe, 0x5a]);
  await v.s.kill();
  c.close();
});

test("a second viewer gets the scrollback, and both get what follows", async () => {
  const c1 = client();
  const a = viewer(c1, { termId: "t-two" });
  a.s.write("echo first-$((1+1))\n");
  await until(() => a.text.includes("first-2"));
  const c2 = client();
  const b = viewer(c2, { termId: "t-two", create: false });
  await until(() => b.text.includes("first-2"));
  expect(b.resets).toBe(1);
  b.s.write("echo second-$((2+2))\n"); // either viewer can type
  await until(() => a.text.includes("second-4") && b.text.includes("second-4"));
  const list = (await fetch(`${app.url}/v1/machines/${machineId}/terminals`).then((r) => r.json())) as { terms: TermInfo[] };
  expect(list.terms.find((t) => t.termId === "t-two")!.viewers).toBe(2);
  c1.close();
  c2.close();
});

test("a terminal survives its client: reattach resumes at the exact offset, with what was printed meanwhile", async () => {
  const c1 = client();
  const a = viewer(c1, { termId: "t-keep" });
  a.s.write("X=kept; echo ready-$((3+3))\n");
  await until(() => a.text.includes("ready-6"));
  a.s.write("(sleep 0.4; echo late-$((4+4))) &\n");
  await until(() => a.text.includes("sleep 0.4")); // the echo of the command line
  const seen = a.s.next;
  c1.close();
  await until(async () => {
    const l = (await app.control.ctx.requestMachine<{ terms: TermInfo[] }>(machineId, "term", "list")).terms;
    return l.find((t) => t.termId === "t-keep")!.viewers === 0;
  });
  await Bun.sleep(600); // "late" is printed with nobody attached
  const c2 = client();
  const b = viewer(c2, { termId: "t-keep", create: false });
  b.s.next = seen; // what a reconnecting viewer remembers
  await until(() => b.text.includes("late-8"));
  expect(b.resets).toBe(0); // resumed, not replayed
  expect(b.text).not.toContain("ready-6"); // nothing it already had is sent again
  b.s.write("echo $X-$((5+5))\n");
  await until(() => b.text.includes("kept-10")); // same shell, same state
  c2.close();
});

test("a viewer's own socket drop heals: it redials and resumes", async () => {
  const c = client();
  const v = viewer(c, { termId: "t-redial" });
  v.s.write("echo one-$((1+0))\n");
  await until(() => v.text.includes("one-1"));
  (c as unknown as { ws: WebSocket }).ws.close(); // the network drops; the client redials by itself
  await until(() => !c.connected);
  await until(() => c.connected);
  v.s.write("echo two-$((1+1))\n");
  await until(() => v.text.includes("two-2"));
  expect(v.resets).toBe(1);
  expect(v.text.match(/one-1/g)).toHaveLength(1);
  c.close();
});

test("several terminals on one machine survive pause and resume", async () => {
  const c = client();
  const a = viewer(c, { termId: "t-p1" });
  const b = viewer(c, { termId: "t-p2" });
  a.s.write("A=alpha; echo a-$((1+1))\n");
  b.s.write("B=beta; echo b-$((2+2))\n");
  await until(() => a.text.includes("a-2") && b.text.includes("b-4"));
  await app.control.pauseMachine(machineId);
  expect(app.control.getMachine(machineId)!.state).toBe("paused");
  await Bun.sleep(100);
  await app.control.resumeMachine(machineId);
  a.s.write("echo $A-$((3+3))\n");
  b.s.write("echo $B-$((4+4))\n");
  await until(() => a.text.includes("alpha-6") && b.text.includes("beta-8"));
  expect(a.resets + b.resets).toBe(2);
  c.close();
});

test("a parked viewer can resize without waking its machine, then another client opens the same shell once", async () => {
  const first = client();
  const second = client();
  const termId = "t-parked-resize";
  const chat = new CloudClient({ baseUrl: app.url });
  const peek = new CloudClient({ baseUrl: app.url });
  const resume = spyOn(app.driver, "resume");
  const create = spyOn(app.driver, "create");
  const deferred = spyOn(app.control, "sendAwake");
  try {
    const { id } = await chat.createThread({ machineId, agent: "echo", prompt: "one" });
    await until(() => app.control.getThread(id)?.status === "idle");
    const { sessionId, lastSeq } = await chat.thread(id);
    const history = await chat.events(id);
    expect(sessionId).toBeTruthy();
    expect(history.filter(({ ev }) => ev.t === "turn_start")).toHaveLength(1);
    const shellIds = async (c: StreamClient) => (await c.ext<{ terms: TermInfo[] }>("term", "list", { machineId })).terms.map((t) => t.termId).sort();
    // Hold render acknowledgements so a late ACK cannot be mistaken for resize activity.
    const a = viewer(first, { termId }, true);
    a.s.write("kept=inside; echo parked-$((2+3))\n");
    await until(() => a.text.includes("parked-5"));
    const started = a.s.info!.createdAt;
    const shells = await shellIds(first);
    await app.control.pauseMachine(machineId);
    const { lastActiveAt } = app.control.getMachine(machineId)!;
    // Another client previews the published chat. Only opening its terminal below should wake it.
    expect(await peek.thread(id)).toMatchObject({ machineId, sessionId, lastSeq });
    expect(await peek.events(id)).toEqual(history);

    // A layout pass in the web terminal or a SIGWINCH in machine shell. Neither is user input.
    await a.s.resize(100, 30);
    await a.s.resize(110, 35);
    expect(resume).not.toHaveBeenCalled();
    expect(app.control.getMachine(machineId)).toMatchObject({ state: "paused", lastActiveAt });
    expect(deferred).toHaveBeenCalledTimes(2);

    a.s.detach();
    first.close();
    const b = viewer(second, { termId, create: false });
    await until(() => b.text.includes("parked-5"));
    expect(b.s.info).toMatchObject({ termId, createdAt: started });
    b.s.write("echo $kept-$((6*7))\n");
    await until(() => b.text.includes("inside-42"));
    expect(b.text.match(/parked-5/g)).toHaveLength(1);
    expect(resume).toHaveBeenCalledTimes(1);
    expect(create).not.toHaveBeenCalled();
    expect(await shellIds(second)).toEqual(shells);
    expect((await peek.threads()).map((t) => t.id)).toEqual([id]);
    expect(await peek.events(id)).toEqual(history);
    expect(await peek.thread(id)).toMatchObject({ machineId, sessionId, lastSeq, status: "idle" });
    b.s.write("exit\n");
    await until(() => b.exit === 0);
  } finally {
    first.close();
    second.close();
    deferred.mockRestore();
    resume.mockRestore();
    create.mockRestore();
  }
}, 30_000);

test("attaching to a paused machine's terminal resumes the machine", async () => {
  const c = client();
  const a = viewer(c, { termId: "t-wake" });
  a.s.write("echo up-$((6+1))\n");
  await until(() => a.text.includes("up-7"));
  a.s.detach();
  await app.control.pauseMachine(machineId);
  const b = viewer(c, { termId: "t-wake", create: false });
  await until(() => b.text.includes("up-7"));
  expect(app.control.getMachine(machineId)!.state).toBe("ready");
  c.close();
});

test("a viewer that stops rendering holds back only itself (window), then catches up", async () => {
  const c = client();
  const slow = viewer(c, { termId: "t-flood" }, true);
  const fast = viewer(c, { termId: "t-flood", create: false });
  await until(() => slow.s.next >= 0 && fast.s.next >= 0);
  // Printed in pieces that fit in the scrollback, each after the fast one has the last: all at once, a busy computer
  // prints it faster than anyone takes it, the fast viewer skips ahead too, and what it lacks never comes.
  const piece = 1_000_000;
  const total = 6 * piece;
  fast.s.write("stty -echo\n");
  for (let had = fast.received; had < total; had += piece) {
    fast.s.write(`head -c ${piece} /dev/zero | tr '\\0' 'x'\n`);
    await until(() => fast.received >= had + piece);
  }
  // The slow viewer was sent one window and no more, while the fast one got everything.
  expect(slow.received).toBeLessThanOrEqual(STREAM_WINDOW + STREAM_CHUNK);
  expect(slow.received).toBeGreaterThan(STREAM_WINDOW / 2);
  expect(fast.received).toBeGreaterThanOrEqual(total);
  expect(fast.resets).toBe(1);
  slow.release();
  // It fell out of scrollback meanwhile, so it is replayed from what the machine still has.
  await until(() => slow.s.next === fast.s.next);
  expect(slow.resets).toBe(2);
  expect(slow.s.next).toBe(fast.s.next);
  await fast.s.kill();
  c.close();
});

test("a principal of another team cannot reach the machine's terminals", async () => {
  app.control.updateMachine(machineId, { teamId: "team-a" });
  try {
    const sent: unknown[] = [];
    const outsider = { principal: { kind: "user" as const, userId: "u", teamId: "team-b", role: "member" as const }, send: (m: unknown) => sent.push(m) };
    app.control.onClientExt(outsider, { op: "ext", ns: "term", type: "attach", id: "1", body: { machineId, termId: "t-two", chan: 7 } });
    await until(() => sent.length);
    expect(sent[0]).toMatchObject({ type: "attach.result", body: { error: "no such machine" } });
  } finally {
    app.control.updateMachine(machineId, { teamId: null });
  }
});

test("keystroke round trip through the control plane stays in the low milliseconds", async () => {
  const r = await keystrokeLatency(app.url, machineId, 300);
  console.log(`keystroke round trip (client -> control -> machine PTY -> control -> client), n=${r.n}:`);
  console.log(`  binary frames  p50 ${r.binary.p50} ms  p95 ${r.binary.p95} ms  p99 ${r.binary.p99} ms`);
  console.log(`  JSON+base64    p50 ${r.json.p50} ms  p95 ${r.json.p95} ms  p99 ${r.json.p99} ms  (the core term.* ops, for comparison)`);
  expect(r.binary.p50).toBeLessThan(10);
});
