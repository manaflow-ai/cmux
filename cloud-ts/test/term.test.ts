import { afterAll, beforeAll, expect, spyOn, test } from "bun:test";
import { CloudClient } from "../packages/client/src/index.ts";
import { StreamClient, TermSession, type TermSessionOpts } from "../packages/client/src/streams.ts";
import { ACK, DATA, binParse, streamFrame, streamParse, STREAM_CHUNK, STREAM_WINDOW, type TermInfo } from "@cloud-ts/protocol/ext/index";
import { StreamHub } from "../server/control/src/streams.ts";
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
    errors: [] as string[],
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
      state(state, detail) {
        if (state === "error") v.errors.push(detail!);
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
  // A resize and input can arrive in the same turn. The resize must already be on the wire.
  const request = spyOn(c, "request");
  const sized = v.s.resize(100, 40);
  const issued = request.mock.calls.some(([, type]) => type === "resize");
  request.mockRestore();
  v.s.write("stty size\n");
  await sized;
  expect(issued).toBe(true);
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

for (const { drop, resize } of [
  { drop: false, resize: true },
  { drop: true, resize: true },
  { drop: false, resize: false },
  { drop: true, resize: false },
]) {
  test(`typing wakes a paused shell once ${resize ? "after passive resizes" : "without a resize"} with its link ${drop ? "dropped" : "retained"}`, async () => {
    const c = client();
    const other = client();
    const termId = `t-input-${drop}-${resize}`;
    const incoming = spyOn(app.control, "onClientBin");
    const resume = spyOn(app.driver, "resume");
    try {
      const a = viewer(c, { termId }, true);
      a.s.write("echo ready-$((3+3))\n");
      await until(() => a.text.includes("ready-6"));
      const link = await app.control.waitLink(machineId);
      await app.control.pauseMachine(machineId);
      if (drop) {
        link.close!();
        await until(() => !app.control.isLinked(machineId));
      }
      const activity = app.control.getMachine(machineId)?.lastActiveAt;
      a.release(); // a late output ACK is not input
      await until(() => incoming.mock.calls.some(([, raw]) => binParse(raw)?.payload[0] === ACK));
      if (resize) {
        await a.s.resize(110, 39);
        await a.s.resize(127, 49);
      }
      expect(app.control.getMachine(machineId)?.lastActiveAt).toBe(activity);
      expect(resume).not.toHaveBeenCalled();
      expect(app.control.getMachine(machineId)?.state).toBe("paused");
      a.s.write("answer=rec");
      a.s.write("eived; n=$((n+1)); echo typed-$n; stty size\n");
      await until(() => a.text.includes(resize ? "49 127" : "24 80") && a.text.includes("typed-1"));
      expect(resume).toHaveBeenCalledTimes(1);
      a.s.detach();
      c.close();
      const b = viewer(other, { termId, create: false });
      b.s.write("echo kept-$answer-$n\n");
      await until(() => b.text.includes("kept-received-1"));
      expect(b.s.info!.createdAt).toBe(a.s.info!.createdAt);
      expect(b.text.match(/typed-1/g)).toHaveLength(1);
      expect(resume).toHaveBeenCalledTimes(1);
      b.s.write("exit\n");
      await until(() => b.exit === 0);
    } finally {
      c.close();
      other.close();
      incoming.mockRestore();
      resume.mockRestore();
      await app.control.resumeMachine(machineId);
    }
  }, 30_000);
}

test("a lost key frame, a retry and a late input ACK type the command once in order", async () => {
  const c = client();
  const v = viewer(c, { termId: "t-retry" });
  await until(() => v.s.info);
  const relay = app.control.ctx.sendBinToMachine;
  const receive = app.control.onMachineBin.bind(app.control);
  let sent = 0;
  let delayed: Uint8Array | undefined;
  const send = spyOn(app.control.ctx, "sendBinToMachine").mockImplementation((id, ns, payload, commit) => {
    if (ns === "term" && streamParse(payload)?.kind === DATA && ++sent === 1) return true; // died after send
    return relay(id, ns, payload, commit);
  });
  const ack = spyOn(app.control, "onMachineBin").mockImplementation((id, raw) => {
    const msg = binParse(raw);
    const frame = msg?.ns === "term" && streamParse(msg.payload);
    if (frame && frame.kind === ACK && frame.offset > 0 && !delayed) {
      delayed = new Uint8Array(raw);
      return;
    }
    receive(id, raw);
  });
  try {
    v.s.write("n=$((n+1)); ");
    v.s.write("echo value-$n\n");
    await until(() => delayed && v.text.includes("value-1"));
    expect(sent).toBeGreaterThanOrEqual(4);
    // A request on this socket after the output fences the newer ACK.
    await c.ext("term", "list", { machineId });
    receive(machineId, delayed!);
    v.s.write("echo result-$n\n");
    await until(() => v.text.includes("result-1"));
    expect(v.text.match(/value-1/g)).toHaveLength(1);
    expect(v.errors).toEqual([]);
    v.s.write("exit\n");
    await until(() => v.exit === 0);
  } finally {
    ack.mockRestore();
    send.mockRestore();
    c.close();
  }
}, 15_000);

test("a lost input ACK retries without waking a subsequently paused machine or repeating the line", async () => {
  const c = client();
  const v = viewer(c, { termId: "t-ack" });
  await until(() => v.s.info);
  const receive = app.control.onMachineBin.bind(app.control);
  let lost = false;
  const ack = spyOn(app.control, "onMachineBin").mockImplementation((id, raw) => {
    const msg = binParse(raw);
    if (!lost && msg?.ns === "term" && streamParse(msg.payload)?.kind === ACK) lost = true;
    else receive(id, raw);
  });
  const resume = spyOn(app.driver, "resume");
  const relay = app.control.ctx.sendBinToMachine;
  let sends = 0;
  const send = spyOn(app.control.ctx, "sendBinToMachine").mockImplementation((id, ns, payload, commit) => {
    if (ns === "term" && streamParse(payload)?.kind === DATA) sends++;
    return relay(id, ns, payload, commit);
  });
  try {
    v.s.write("n=$((n+1)); echo done-$n\n");
    await until(() => v.text.includes("done-1"));
    await app.control.pauseMachine(machineId);
    await until(() => sends > 1);
    await c.ext("term", "resize", { machineId, termId: v.s.o.termId, cols: 80, rows: 24, wake: false });
    expect(resume).not.toHaveBeenCalled();
    expect(app.control.getMachine(machineId)?.state).toBe("paused");
    v.s.write("echo count-$n\n");
    await until(() => v.text.includes("count-1"));
    expect(resume).toHaveBeenCalledTimes(1);
    expect(v.text.match(/done-1/g)).toHaveLength(1);
    v.s.write("exit\n");
    await until(() => v.exit === 0);
  } finally {
    resume.mockRestore();
    ack.mockRestore();
    send.mockRestore();
    c.close();
    await app.control.resumeMachine(machineId);
  }
}, 15_000);

for (const detach of [false, true]) {
  test(`keys waiting on a wake do not run after ${detach ? "detach" : "refusal"}`, async () => {
    const c = client();
    const other = client();
    const termId = detach ? "t-cancel" : "t-refuse";
    const v = viewer(c, { termId });
    await until(() => v.s.info);
    await app.control.pauseMachine(machineId);
    const gate = Promise.withResolvers<void>();
    const resume = app.driver.resume.bind(app.driver);
    const wake = spyOn(app.driver, "resume").mockImplementationOnce(async (...args) => {
      await gate.promise;
      if (!detach) throw new Error("wake refused");
      return resume(...args);
    });
    try {
      v.s.write("ran=yes\n");
      await until(() => wake.mock.calls.length);
      if (detach) {
        v.s.detach();
        // A passive resize on this socket is answered after Control has handled detach.
        await c.ext("term", "resize", { machineId, termId, rows: 25, cols: 81, wake: false });
      }
      gate.resolve();
      if (!detach) {
        await until(() => v.errors.length);
        expect(v.errors[0]).toContain("wake refused");
        expect(v.errors[0]).toContain("may not have arrived");
      } else await until(() => app.control.getMachine(machineId)?.state === "ready");
      expect(wake).toHaveBeenCalledTimes(1);
      wake.mockRestore();
      const b = viewer(other, { termId, create: false });
      b.s.write("echo check-${ran:-no}\n");
      await until(() => b.text.includes("check-no"));
      expect(b.text).not.toContain("ran=yes");
      b.s.write("exit\n");
      await until(() => b.exit === 0);
    } finally {
      gate.resolve();
      wake.mockRestore();
      c.close();
      other.close();
      await app.control.resumeMachine(machineId);
    }
  }, 30_000);
}

test("typing during a pause waits for it and wakes the same shell", async () => {
  const c = client();
  const v = viewer(c, { termId: "t-pausing" });
  await until(() => v.s.info);
  const gate = Promise.withResolvers<void>();
  const pause = app.driver.pause.bind(app.driver);
  const pausing = spyOn(app.driver, "pause").mockImplementationOnce(async (...args) => {
    await gate.promise;
    return pause(...args);
  });
  const wake = spyOn(app.control, "wakeForTyping");
  const resume = spyOn(app.driver, "resume");
  const pending = app.control.pauseMachine(machineId);
  try {
    await until(() => pausing.mock.calls.length);
    v.s.write("n=$((n+1)); echo during-$n\n");
    await until(() => wake.mock.calls.length);
    expect(resume).not.toHaveBeenCalled();
    gate.resolve();
    await pending;
    await until(() => v.text.includes("during-1") || v.errors.length > 0);
    expect(v.errors).toEqual([]);
    expect(resume).toHaveBeenCalledTimes(1);
    v.s.write("echo after-$n; exit\n");
    await until(() => v.exit === 0);
    expect(v.text).toContain("after-1");
  } finally {
    gate.resolve();
    await pending;
    pausing.mockRestore();
    wake.mockRestore();
    resume.mockRestore();
    c.close();
    await app.control.resumeMachine(machineId);
  }
}, 15_000);

test("a restored named channel recognizes a retry after a lost ACK without waking or touching the machine", async () => {
  const chan = 42;
  let output = "";
  let confirmed = 0;
  const named = {
    id: "held-viewer", principal: null, send() {},
    sendBin(_ns: string, payload: Uint8Array) {
      const frame = streamParse(payload)!;
      if (frame.kind === ACK) confirmed = frame.offset; // lost on the way to the viewer
      if (frame.kind === DATA) output += new TextDecoder().decode(frame.data);
    },
  };
  const ctx = { ...app.control.ctx, clientById: (id: string) => id === named.id ? named : undefined };
  // A previously installed Control has the channel mapping but no input offset column.
  ctx.sql.exec("CREATE TABLE IF NOT EXISTS stream_peers (ns TEXT, machine_id TEXT, mchan INTEGER, client_id TEXT, cchan INTEGER, PRIMARY KEY (ns, machine_id, mchan)) WITHOUT ROWID");
  let hub = new StreamHub("term", ctx);
  const receive = spyOn(app.control, "onMachineBin").mockImplementation((id, raw) => {
    const msg = binParse(raw);
    if (msg?.ns === "term") hub.onMachineBin(id, msg.payload);
  });
  const resume = spyOn(app.driver, "resume");
  const input = (offset: number, line: string) => hub.onClientBin(named, streamFrame(DATA, chan, offset, new TextEncoder().encode(line)));
  try {
    await hub.openForClient(named, machineId, chan, "attach", {
      termId: "t-persist", create: { cmd: ["/bin/sh"] }, typed: { w: "viewer", from: 0 },
    });
    const command = "n=$((n+1)); echo initial-$n\n";
    input(0, command);
    await until(() => confirmed === command.length && output.includes("initial-1"));
    await app.control.pauseMachine(machineId);
    const activity = app.control.getMachine(machineId)?.lastActiveAt;
    hub = new StreamHub("term", ctx);
    input(0, command);
    expect(resume).not.toHaveBeenCalled();
    expect(app.control.getMachine(machineId)).toMatchObject({ state: "paused", lastActiveAt: activity });
    input(command.length, "echo restored-$n; exit\n");
    await until(() => output.includes("restored-1"));
    expect(resume).toHaveBeenCalledTimes(1);
    expect(output.match(/initial-1/g)).toHaveLength(1);
  } finally {
    hub.onClientClose(named);
    receive.mockRestore();
    resume.mockRestore();
    await app.control.resumeMachine(machineId);
  }
}, 15_000);

for (const cut of ["before dispatch", "before wake", "before persistence", "after persistence without ACK", "during send without ACK", "before ACK"] as const) {
  test(`restoring the relay ${cut} does not confuse receipt with terminal delivery`, async () => {
    const pending = cut === "before dispatch" || cut === "before wake";
    const loseAck = cut.endsWith("ACK");
    const chan = 47;
    let output = "";
    let confirmed = 0;
    const named = {
      id: "restart-viewer", principal: null, send() {},
      sendBin(_ns: string, payload: Uint8Array) {
        const frame = streamParse(payload)!;
        if (frame.kind === ACK) confirmed = frame.offset;
        if (frame.kind === DATA) output += new TextDecoder().decode(frame.data);
      },
    };
    const ctx = { ...app.control.ctx, clientById: (id: string) => id === named.id ? named : undefined };
    let hub = new StreamHub("term", ctx);
    const receive = spyOn(app.control, "onMachineBin").mockImplementation((id, raw) => {
      const msg = binParse(raw);
      if (msg?.ns !== "term") return;
      if (loseAck && streamParse(msg.payload)?.kind === ACK && confirmed === 24) return;
      hub.onMachineBin(id, msg.payload);
    });
    const resume = spyOn(app.driver, "resume");
    const stored = () => ctx.sql.get<{ next_input: number }>("SELECT next_input FROM stream_peers WHERE ns = 'term' AND client_id = ? AND cchan = ?", named.id, chan)?.next_input;
    const input = (offset: number, line: string) => hub.onClientBin(named, streamFrame(DATA, chan, offset, new TextEncoder().encode(line)));
    const next = () => input(24, "n=$((n+1)); echo ok-$n\n");
    try {
      await hub.openForClient(named, machineId, chan, "attach", {
        termId: `t-crash-${cut.replaceAll(" ", "-")}`, create: { cmd: ["/bin/sh"] }, typed: { w: "viewer", from: 0 },
      });
      input(0, "n=0; echo init-$((1+1))\n");
      await until(() => confirmed === 24 && output.includes("init-2"));
      expect(stored()).toBe(24);
      if (pending) await app.control.pauseMachine(machineId);
      if (cut === "before ACK") {
        next(); // handoff completed, but the ACK never reaches Control
      } else if (cut === "before persistence" || cut === "after persistence without ACK") {
        const run = ctx.sql.run.bind(ctx.sql);
        const write = spyOn(ctx.sql, "run").mockImplementation((sql, ...args) => {
          if (!sql.startsWith("UPDATE stream_peers SET next_input")) return run(sql, ...args);
          if (cut === "after persistence without ACK") run(sql, ...args);
          throw new Error("relay interrupted");
        });
        try {
          expect(next).toThrow("relay interrupted");
        } finally {
          write.mockRestore();
        }
        expect(stored()).toBe(loseAck ? 47 : 24);
      } else if (cut === "during send without ACK") {
        const link = await app.control.waitLink(machineId);
        const send = link.sendBin!;
        link.sendBin = (frame) => {
          send(frame);
          throw new Error("relay interrupted");
        };
        try {
          expect(next).toThrow("relay interrupted");
        } finally {
          link.sendBin = send;
        }
      } else {
        const dispatch = ctx.sendBinToMachine;
        ctx.sendBinToMachine = (...args) => {
          if (cut === "before wake") expect(dispatch(...args)).toBe(false);
          throw new Error("relay interrupted");
        };
        expect(next).toThrow("relay interrupted");
        ctx.sendBinToMachine = dispatch;
      }
      hub = new StreamHub("term", ctx);
      if (pending) {
        expect(confirmed).toBe(24);
        expect(stored()).toBe(24);
        next(); // the client still has its unconfirmed bytes
        expect(stored()).toBe(24);
        next(); // another retry while those same bytes wait in memory
        await until(() => confirmed === 47 && output.includes("ok-1"));
        expect(resume).toHaveBeenCalledTimes(1);
      } else {
        // The shell saw the frame even if the relay never got its send result or the ACK.
        await until(() => output.includes("ok-1") && (loseAck || confirmed === 47));
        expect(confirmed).toBe(loseAck ? 24 : 47);
      }
      expect(stored()).toBe(47);
      await app.control.pauseMachine(machineId);
      const activity = app.control.getMachine(machineId)?.lastActiveAt;
      hub = new StreamHub("term", ctx);
      next();
      expect(app.control.getMachine(machineId)).toMatchObject({ state: "paused", lastActiveAt: activity });
      expect(resume).toHaveBeenCalledTimes(pending ? 1 : 0);
      input(47, "echo count-$n; exit\n");
      await until(() => output.includes("count-1"));
      expect(output.match(/ok-1/g)).toHaveLength(1);
    } finally {
      hub.onClientClose(named);
      receive.mockRestore();
      resume.mockRestore();
      await app.control.resumeMachine(machineId);
    }
  }, 15_000);
}

test("reconnecting before the overdue retry tick never types an expired command", async () => {
  const c = client();
  const other = client();
  const termId = "t-expired";
  let now = Date.now();
  // Typing captures its clock when the viewer is made. Advance it only inside the reconnect reply.
  const clock = Date.now;
  const v = (() => {
    Date.now = () => now;
    try {
      return viewer(c, { termId });
    } finally {
      Date.now = clock;
    }
  })();
  await until(() => v.s.info);
  const request = c.request.bind(c);
  const attach = spyOn(c, "request").mockImplementation((ns, type, body, reply) => {
    request(ns, type, body, (answer, err) => {
      if (type === "attach") now += 61_000;
      reply(answer, err);
    });
  });
  const send = spyOn(c, "sendBin").mockImplementationOnce(() => true);
  try {
    v.s.write("stale=1; echo stale-$stale\n");
    expect(streamParse(send.mock.calls[0]![1])?.kind).toBe(DATA);
    (c as unknown as { ws: WebSocket }).ws.close();
    await until(() => v.errors.length > 0 || v.text.includes("stale-1"));
    const b = viewer(other, { termId, create: false });
    b.s.write("echo seen-${stale:-no}; exit\n");
    await until(() => b.exit === 0);
    expect(b.text).not.toContain("stale-1");
    expect(b.text).toContain("seen-no");
    expect(v.errors[0]).toContain("may not have arrived");
  } finally {
    send.mockRestore();
    attach.mockRestore();
    c.close();
    other.close();
  }
}, 15_000);

test("a viewer on older Control asks for a wake before sending the first input, never on resize", async () => {
  const c = client();
  const request = c.request.bind(c);
  let wakes = 0;
  let release!: () => void;
  const requests = spyOn(c, "request").mockImplementation((ns, type, body, reply) => {
    if (type === "wake") {
      wakes++;
      release = () => request(ns, type, body, reply);
      return;
    }
    request(ns, type, body, (answer, err) => {
      if (type === "attach" && answer) delete (answer as { wakeOnInput?: boolean }).wakeOnInput;
      reply(answer, err);
    });
  });
  const sent = spyOn(c, "sendBin");
  try {
    const v = viewer(c, { termId: "t-old-control" });
    await until(() => v.s.info);
    await app.control.pauseMachine(machineId);
    await v.s.resize(110, 39);
    expect(wakes).toBe(0);
    v.s.write("echo old-");
    v.s.write("$((1+2)); exit\n");
    expect(wakes).toBe(1);
    expect(sent.mock.calls.some(([, frame]) => frame[0] === DATA)).toBe(false);
    release();
    await until(() => v.exit === 0);
    expect(v.text.match(/old-3/g)).toHaveLength(1);
  } finally {
    requests.mockRestore();
    sent.mockRestore();
    c.close();
    await app.control.resumeMachine(machineId);
  }
}, 15_000);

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
