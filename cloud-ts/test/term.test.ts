import { afterAll, beforeAll, expect, test } from "bun:test";
import { join } from "node:path";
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

test("a build finishes without a viewer and the same shell and preview continue", async () => {
  expect(app.driver.name).toBe("local");
  const termId = crypto.randomUUID();
  const base = `${app.url}/v1/machines/${machineId}`;
  const file = (ext: string, body?: string) => fetch(`${base}/files/content?path=${termId}.${ext}`, {
    method: body === undefined ? "GET" : "PUT", body, keepalive: false, signal: AbortSignal.timeout(3000),
  });
  const read = async (ext: string) => {
    const res = await file(ext);
    expect(res.status).toBe(200);
    return res;
  };
  const source = `
    import { appendFileSync } from "node:fs";
    const run: string = "${termId}";
    appendFileSync(run + ".effects", "executed:" + run + "\\n");
    const sha256 = Bun.SHA256.hash(await Bun.file(import.meta.path).arrayBuffer(), "hex");
    console.log("2:" + run + ":" + sha256);
  `;
  expect((await file("ts", source)).status).toBe(200);
  const ready = Promise.withResolvers<{ port: number; boot: string }>();
  const preview = Bun.spawn([process.execPath, join(import.meta.dir, "preview-server.ts"), "0"], {
    ipc: (message) => ready.resolve(message), timeout: 25_000,
  });
  preview.exited.then(() => ready.reject(new Error("preview exited before listening")));
  let c = client();
  try {
    const { port, boot } = await ready.promise;
    expect(boot).toMatch(/^[0-9a-f-]{36}$/);
    const visit = async (n: number) => {
      const r = await fetch(`${base}/preview/${port}`, { keepalive: false, signal: AbortSignal.timeout(3000) });
      expect([r.status, await r.text(), r.headers.get("x-boot"), r.headers.get("x-visits")])
        .toEqual([200, "same page", boot, String(n)]);
    };
    const script = `
      stty -echo -opost
      id=$CLOUD_TS_TERM_ID
      bun "$1" "$$"
      bun "$id.js"
      read challenge
      echo "3:$$:$id:$challenge"
      exit 7
    `;
    const cmd = ["/bin/sh", "-ec", script, "build", join(import.meta.dir, "continuation-build.ts")];
    const a = viewer(c, { termId, create: { cmd } });
    await until(() => a.text.includes("\n"));
    const [, pid, builder] = a.text.split(":");
    expect(pid).toMatch(/^\d+$/);
    expect(builder).toMatch(/^\d+$/);
    expect(a.text).toBe(`1:${pid}:${builder}:${termId}\n`);
    await visit(1);
    const seen = a.s.next;
    c.close();
    const info = async () => {
      const { terms } = await app.control.ctx.requestMachine<{ terms: TermInfo[] }>(machineId, "term", "list");
      return terms.find((t) => t.termId === termId)!;
    };
    // A test barrier in the disposable local machine directory. No second terminal client drives the build.
    await until(async () => (await info()).viewers === 0);
    const detached = await info();
    expect([detached.viewers, detached.head, detached.createdAt]).toEqual([0, seen, a.s.info!.createdAt]);
    await Bun.write(join(detached.cwd, termId + ".go"), "");
    const length = `2:${termId}:`.length + 64 + 1;
    await until(async () => {
      const t = await info();
      return t.head >= seen + length || t.exited;
    });
    const finished = await info();
    expect([finished.viewers, finished.exited, finished.head]).toEqual([0, false, seen + length]);

    expect(a.s.next).toBe(seen);
    const start = performance.now();
    c = client();
    const b = viewer(c, { termId, create: false });
    b.s.next = seen;
    await until(() => b.text.includes("\n"));
    const firstLineMs = performance.now() - start;
    const artifact = await (await read("js")).arrayBuffer();
    const sha256 = Bun.SHA256.hash(artifact, "hex");
    expect(new TextDecoder().decode(artifact)).toContain(termId);
    expect(await (await read("json")).json()).toEqual({ run: termId, pid: Number(builder), sha256 });
    const line = `2:${termId}:${sha256}\n`;
    expect([b.resets, b.text, b.s.next]).toEqual([0, line, finished.head]);
    expect(b.s.info?.createdAt).toBe(detached.createdAt);
    await visit(2);
    expect(preview.exitCode).toBeNull();
    const challenge = crypto.randomUUID();
    b.s.write(challenge + "\n");
    await until(() => b.exit !== undefined);
    expect([b.exit, b.text]).toEqual([7, line + `3:${pid}:${termId}:${challenge}\n`]);
    expect(await (await read("effects")).text()).toBe(`${termId}\nexecuted:${termId}\n`);
    console.log("Local continuation", JSON.stringify({
      machineId, termId, shellPid: pid, buildPid: builder, previewPid: preview.pid, boot, sha256,
      outputSha256: Bun.SHA256.hash(a.text + b.text, "hex"), firstLineMs,
    }));
  } finally {
    c.close();
    preview.kill();
    await preview.exited;
  }
}, 30_000);

// Both cases use the same machine-facing requests. Only the negative control replaces
// the listener while the terminal has no viewer. Local processes share the host kernel.
for (const mode of ["keep", "replace"]) {
  test(`machine-owned preview across a detached build: ${mode} the listener`, async () => {
    expect(app.driver.name).toBe("local");
    const termId = crypto.randomUUID();
    const base = `${app.url}/v1/machines/${machineId}`;
    const request = async (path: string, body?: string) => {
      const r = await fetch(base + path, {
        method: body === undefined ? "GET" : "PUT", body, keepalive: false,
        redirect: "error", signal: AbortSignal.timeout(3000),
      });
      if (!r.ok) throw new Error(`${path}: ${r.status}`);
      return r;
    };
    const file = (ext: string) => `/files/content?path=${termId}.${ext}`;
    const put = async (ext: string, text: string) => {
      const result = await (await request(file(ext), text)).json();
      expect(result).toMatchObject({ ok: true, size: Buffer.byteLength(text) });
    };
    const info = async () => {
      const { terms } = await (await request("/terminals")).json() as { terms: TermInfo[] };
      return terms.find((t) => t.termId === termId)!;
    };
    for (const [ext, name] of Object.entries({
      "preview.ts": "preview-server.ts", "build.ts": "continuation-build.ts", "run.ts": "continuation-workload.ts",
    })) await put(ext, await Bun.file(join(import.meta.dir, name)).text());
    await put("ts", `
      import { appendFileSync } from "node:fs";
      import release from "./${termId}.go" with { type: "text" };
      const run: string = "${termId}";
      appendFileSync(run + ".effects", "executed:" + run + "\\n");
      console.log("2:" + run + ":" + release + ":" + Bun.SHA256.hash(await Bun.file(import.meta.path).arrayBuffer(), "hex"));
    `);

    let c = client();
    let exited = false;
    try {
      const script = 'stty -echo -opost; bun "$CLOUD_TS_TERM_ID.run.ts" "$$" "$1"; echo "4:$$"; exit 7';
      const a = viewer(c, { termId, create: { cmd: ["/bin/sh", "-ec", script, "build", mode] } });
      await until(() => a.text.endsWith(termId + "\n") || a.exit !== undefined);
      const [, port, pid, boot, shell, builder] =
        /^preview:(\d+):(\d+):([0-9a-f-]{36})\n1:(\d+):(\d+):/.exec(a.text)!;
      expect(a.text).toBe(`preview:${port}:${pid}:${boot}\n1:${shell}:${builder}:${termId}\n`);
      const visit = async () => {
        const r = await request("/preview/" + port);
        expect([r.status, await r.text()]).toEqual([200, "same page"]);
        return { boot: r.headers.get("x-boot"), visits: r.headers.get("x-visits") };
      };
      const initial = await visit();
      expect(initial).toEqual({ boot: boot!, visits: "1" });
      const seen = a.s.next;
      expect(seen).toBe(Buffer.byteLength(a.text));
      c.close();
      await until(async () => (await info()).viewers === 0);
      expect(await info()).toMatchObject({ head: seen, viewers: 0, exited: false });
      // Import the release as text at build time. The bundle must contain a value
      // that only becomes available through Files after the viewer disconnects.
      const release = crypto.randomUUID();
      await put("go", release);
      const head = seen + `2:${termId}:${release}:`.length + 64 + 1;
      await until(async () => {
        const t = await info();
        return t.head >= head || t.exited;
      });
      expect(await info()).toMatchObject({ head, viewers: 0, exited: false });

      c = client();
      const b = viewer(c, { termId, create: false });
      b.s.next = seen;
      await until(() => b.text.includes("\n"));
      const bytes = await (await request(file("js"))).arrayBuffer();
      const sha256 = Bun.SHA256.hash(bytes, "hex");
      const artifact = new TextDecoder().decode(bytes);
      expect(artifact).toContain(termId);
      expect(artifact).toContain(release);
      expect(await (await request(file("json"))).json()).toEqual({ run: termId, pid: Number(builder), sha256 });
      const line = `2:${termId}:${release}:${sha256}\n`;
      expect([b.resets, b.s.next, b.text]).toEqual([0, head, line]);
      expect(b.s.info?.createdAt).toBe(a.s.info!.createdAt);

      const page = await visit();
      const challenge = crypto.randomUUID();
      b.s.write(challenge + "\n");
      await until(() => b.exit !== undefined);
      exited = true;
      const current = /\n3:\d+:(\d+):/.exec(b.text)![1];
      expect([b.exit, b.text]).toEqual([7, line + `3:${builder}:${current}:${page.boot}:${challenge}\n4:${shell}\n`]);
      const survived = current === pid && page.boot === boot && page.visits === "2";
      expect(survived).toBe(mode === "keep");
      if (mode === "replace") {
        expect(page.boot).not.toBe(boot);
        expect(page.visits).toBe("1");
      }
      expect(await (await request(file("effects"))).text()).toBe(`${termId}\nexecuted:${termId}\n`);
      console.log("Machine continuation", JSON.stringify({
        machineId, termId, shell, builder, seen, head, sha256, port, survived,
        before: { pid, ...initial }, after: { pid: current, ...page },
      }));
    } finally {
      c.close();
      if (!exited) await fetch(`${base}/terminals/${termId}`, { method: "DELETE", signal: AbortSignal.timeout(3000) });
    }
  }, 30_000);
}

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
