import { afterAll, beforeAll, expect, test } from "bun:test";
import { mkdtempSync, realpathSync, rmSync } from "node:fs";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import type { ThreadInfo } from "@cloud-ts/protocol";
import { hostSocketPath } from "../apps/machine/src/ext/host.ts";
import { type HostCallContext, type HostHandle, type HostOperation, authorizeHostCall, serveHost } from "../packages/client/src/host.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import type { HostSocketReply, HostSocketRequest } from "../packages/protocol/src/ext/host.ts";
import { hostFeature } from "../server/control/src/features/host.ts";
import { start } from "../server/control/src/main.ts";

// Host calls end to end over the local driver: a harness on a machine (the fake ACP agent with
// its MCP entry, or a raw caller on the machine's socket) -> control plane -> a client that
// registered as the thread owner's host -> back.

let app: Awaited<ReturnType<typeof start>>;
let client: CloudClient;
let thread: ThreadInfo;
let host: HostHandle;
const tmp = realpathSync(mkdtempSync(join(tmpdir(), "cloud-ts-host-")));
const feature = hostFeature();
const seen: { op: string; params: Record<string, unknown>; ctx: HostCallContext }[] = [];
const aborted: string[] = [];

const operations: Record<string, HostOperation> = {
  "notification.create": {
    description: "Show a notification on the person's computer",
    params: ["title", "body", "workspace"],
    handler: (params, ctx) => {
      seen.push({ op: ctx.operation, params, ctx });
      return { shown: true, title: params.title };
    },
  },
  "count.up": {
    params: ["n"],
    handler: async (params, ctx) => {
      for (let i = 1; i <= Number(params.n); i++) {
        ctx.emit({ i });
        await Bun.sleep(5);
      }
      return { total: params.n };
    },
  },
  "wait.forever": {
    handler: (_p, ctx) =>
      new Promise((_res, rej) => {
        seen.push({ op: ctx.operation, params: {}, ctx });
        ctx.signal.addEventListener("abort", () => {
          aborted.push(ctx.callId);
          rej(new Error("aborted"));
        });
      }),
  },
  "always.fails": {
    handler: () => {
      throw new Error("the disk is full");
    },
  },
};

beforeAll(async () => {
  process.env.CLOUD_TS_CLAUDE_ACP = `bun ${resolve(import.meta.dir, "fake-acp-session.ts")}`;
  app = await start({ port: 0, dataDir: join(tmp, "data"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [feature] });
  client = new CloudClient({ baseUrl: app.url });
  thread = await client.createThread({ agent: "claude", title: "host calls" });
  await until(() => app.control.getThread(thread.id)!.marks.session_ready !== undefined);
  thread = app.control.getThread(thread.id)!;
});
afterAll(() => {
  host?.stop();
  app.stop();
  rmSync(tmp, { recursive: true, force: true });
});

async function until<T>(f: () => T | undefined | false | null, ms = 15_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(5);
  }
}

const events = () => app.store.events(thread.id).map((e) => e.ev);

/** One turn of the fake agent; resolves with its answer. */
async function turn(text: string): Promise<string> {
  const before = events().filter((e) => e.t === "turn_end").length;
  await client.prompt(thread.id, text);
  await until(() => events().filter((e) => e.t === "turn_end").length > before);
  return (events().filter((e) => e.t === "text").at(-1) as { text: string }).text;
}

function machineSocket(machineId = thread.machineId!): string {
  return hostSocketPath(join(tmp, "data", "machines", app.control.providerId(machineId)!), machineId);
}

/** A raw caller on the machine's host-call socket, as any process on the machine could be. */
function raw(req: Omit<Extract<HostSocketRequest, { op: "call" }>, "id" | "op">, sock = machineSocket()) {
  const s = connect(sock);
  const chunks: unknown[] = [];
  const done = new Promise<HostSocketReply>((res) => {
    let buf = "";
    s.on("data", (d) => {
      buf += d;
      let nl: number;
      while ((nl = buf.indexOf("\n")) >= 0) {
        const m = JSON.parse(buf.slice(0, nl)) as HostSocketReply;
        buf = buf.slice(nl + 1);
        if (m.type === "chunk") chunks.push(m.data);
        else res(m);
      }
    });
  });
  s.write(`${JSON.stringify({ id: "r1", op: "call", ...req })}\n`);
  return { done: done.finally(() => s.end()), chunks, cancel: () => s.write(`${JSON.stringify({ id: "r1", op: "cancel" })}\n`), hangUp: () => s.destroy() };
}

const code = (r: HostSocketReply) => (r.type === "error" ? r.error.code : r.type);

test("with no host connected, a call fails at once with host.offline", async () => {
  const t0 = Date.now();
  expect(await turn('hostcall notification.create {"title":"hi"}')).toMatch(/^error: host\.offline: /);
  expect(Date.now() - t0).toBeLessThan(5_000);
  expect(JSON.parse(await turn("hostops"))).toEqual({ online: false, operations: [] });
});

test("the harness's MCP tool reaches an allowed operation on the owner's host, scoped to its thread", async () => {
  host = serveHost(client, { hostId: "mac-1", name: "My Mac", operations });
  await host.ready;
  expect(JSON.parse(await turn('hostcall notification.create {"title":"build done","workspace":"current"}'))).toEqual({ shown: true, title: "build done" });
  const call = seen.at(-1)!;
  expect(call.params).toEqual({ title: "build done", workspace: "current" });
  expect(call.ctx.threadId).toBe(thread.id);
  expect(call.ctx.machineId).toBe(thread.machineId!);
  const ops = JSON.parse(await turn("hostops")) as { online: boolean; operations: { name: string }[] };
  expect(ops.online).toBe(true);
  expect(ops.operations.map((o) => o.name).sort()).toEqual(Object.keys(operations).sort());
  const listed = await client.call<{ hosts: { hostId: string; name: string }[] }>("GET", "/v1/host/hosts");
  expect(listed.hosts.map((h) => [h.hostId, h.name])).toEqual([["mac-1", "My Mac"]]);
});

test("default deny: unlisted operations, unlisted fields, command fields and other objects' ids are refused", async () => {
  const n = seen.length;
  expect(await turn('hostcall terminal.spawn {"title":"x"}')).toMatch(/^error: host\.denied: /);
  expect(await turn('hostcall notification.create {"title":"x","sound":"loud"}')).toMatch(/^error: host\.bad_params: .*sound/);
  expect(await turn('hostcall notification.create {"title":"x","command":"rm -rf ~"}')).toMatch(/^error: host\.bad_params: command/);
  expect(await turn('hostcall notification.create {"title":"x","body":{"initial_command":"sh"}}')).toMatch(/^error: host\.bad_params: initial_command/);
  expect(await turn('hostcall notification.create {"title":"x","workspace":"ws_someone_elses"}')).toMatch(/^error: host\.other_object: /);
  expect(await turn('hostcall notification.create {"title":"x","tab_id":"tab_1"}')).toMatch(/^error: host\.other_object: /);
  expect(await turn('hostcall always.fails {}')).toBe("error: host.failed: the disk is full");
  expect(seen.length).toBe(n); // no handler ran

  // The same checks as a pure function, plus an empty allowlist.
  expect(authorizeHostCall({}, "notification.create", {})?.code).toBe("host.denied");
  expect(authorizeHostCall(operations, "toString", {})?.code).toBe("host.denied");
  expect(authorizeHostCall(operations, "notification.create", { title: "a\u0007b" })?.code).toBe("host.bad_params");
  expect(authorizeHostCall(operations, "notification.create", { title: "ok", workspace: "caller" })).toBeNull();
  expect(authorizeHostCall(operations, "wait.forever", { anything: 1 })?.code).toBe("host.bad_params");
});

test("a raw caller on the machine's socket gets streamed chunks, then the result", async () => {
  const c = raw({ session: thread.sessionId, operation: "count.up", params: { n: 3 } });
  const r = await c.done;
  expect(r).toEqual({ id: "r1", type: "result", result: { total: 3 } });
  expect(c.chunks).toEqual([{ i: 1 }, { i: 2 }, { i: 3 }]);
  // Without a session id, the caller's folder names the session.
  const byCwd = raw({ cwd: join(tmp, "data", "machines", app.control.providerId(thread.machineId!)!, "chats", thread.sessionId, "src"), operation: "count.up", params: { n: 1 } });
  expect(code(await byCwd.done)).toBe("result");
  expect(code(await raw({ session: "s_not_here", operation: "count.up", params: { n: 1 } }).done)).toBe("host.unknown_session");
  expect(code(await raw({ session: thread.sessionId, operation: "Not An Op" }).done)).toBe("host.bad_request");
  expect(code(await raw({ session: thread.sessionId, operation: "count.up", params: { n: "x".repeat(20_000) } }).done)).toBe("host.bad_request");
});

test("a call times out, can be cancelled, and is cancelled when its caller goes away; the host's handler is aborted each time", async () => {
  const t0 = Date.now();
  expect(code(await raw({ session: thread.sessionId, operation: "wait.forever", timeoutMs: 150 }).done)).toBe("host.timeout");
  expect(Date.now() - t0).toBeGreaterThanOrEqual(140);
  await until(() => aborted.length === 1);

  const c = raw({ session: thread.sessionId, operation: "wait.forever" });
  const n = seen.length;
  await until(() => seen.length > n);
  c.cancel();
  expect(code(await c.done)).toBe("host.cancelled");
  await until(() => aborted.length === 2);

  const gone = raw({ session: thread.sessionId, operation: "wait.forever" });
  await until(() => seen.length > n + 1);
  gone.hangUp();
  await until(() => aborted.length === 3);
});

test("a machine can only call for its own threads, and only the owner's host is asked", async () => {
  const other = await app.control.createMachine({ size: "sm" });
  await app.control.waitLink(other.id);
  const n = seen.length;
  // The other machine's own socket knows no such session...
  expect(code(await raw({ session: thread.sessionId, operation: "notification.create", params: { title: "x" } }, machineSocket(other.id)).done)).toBe("host.unknown_session");
  // ...and a machine that lies to the control plane directly is refused there too.
  feature.onMachineExt!(other.id, { op: "ext", ns: "host", type: "call", body: { callId: "forged", sessionId: thread.sessionId, operation: "notification.create", params: { title: "x" } } }, app.control.ctx);
  await Bun.sleep(100);
  expect(seen.length).toBe(n);

  // A host of someone else is never asked for this thread's calls.
  const mine = app.control.getThread(thread.id)!;
  const owner = mine.createdBy;
  mine.createdBy = "someone-else";
  expect(code(await raw({ session: thread.sessionId, operation: "notification.create", params: { title: "x" } }).done)).toBe("host.offline");
  mine.createdBy = owner;
  expect(seen.length).toBe(n);
});

test("when the host goes away mid-call the caller gets host.offline, and every call is logged", async () => {
  const c = raw({ session: thread.sessionId, operation: "wait.forever" });
  const n = seen.length;
  await until(() => seen.length > n);
  host.stop();
  expect(code(await c.done)).toBe("host.offline");
  expect(code(await raw({ session: thread.sessionId, operation: "notification.create", params: { title: "x" } }).done)).toBe("host.offline");

  const log = await client.call<{ calls: { operation: string; status: string; hostId: string | null }[] }>("GET", `/v1/host/calls?thread=${thread.id}`);
  const statuses = new Set(log.calls.map((c) => c.status));
  for (const s of ["ok", "host.offline", "host.denied", "host.bad_params", "host.other_object", "host.failed", "host.timeout", "host.cancelled", "host.bad_request"]) expect(statuses.has(s)).toBe(true);
  expect(log.calls.find((c) => c.status === "ok")!.hostId).toBe("mac-1");
});
