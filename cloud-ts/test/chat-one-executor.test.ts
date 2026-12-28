import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { SessionStore } from "../apps/cmux-bridge/src/state.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// Two independent maps under the built-in synthetic local principal. No provider sign-in.
const token = "local-test";
async function joinChat(baseUrl: string, home: string, sessionId: string) {
  let client!: RpcPeer;
  const peer = new RpcPeer((line) => queueMicrotask(() => client.feed(line)));
  client = new RpcPeer((line) => queueMicrotask(() => peer.feed(line)));
  const statePath = join(home, "sessions.json");
  const bridge = new Bridge(peer, {
    baseUrl, token, statePath, agent: "pi", size: "sm", modelLogin: async () => undefined,
    env: { HOME: home, CMUX_CLOUD_V2_GITHUB_LOGIN: "off", CMUX_CLOUD_V2_GIT_IDENTITY: "off", CMUX_CLOUD_V2_HOST: "off" },
  });
  const users: string[] = [];
  client.onNotify = (_, p) => {
    const u = p.update as { sessionUpdate?: string; content?: { text?: string } } | undefined;
    if (u?.sessionUpdate === "user_message_chunk") users.push(u.content?.text ?? "");
  };
  try {
    await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    await client.request("session/load", { sessionId, cwd: home, mcpServers: [] });
    return {
      users,
      thread: new SessionStore(statePath).get(sessionId)?.threadId,
      close: () => bridge.close(),
      cancel: () => client.notify("session/cancel", { sessionId }),
      send: (text: string) => client.request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text }] }),
    };
  } catch (e) {
    bridge.close();
    throw e;
  }
}

// Real sockets and processes. Only the order of gates matters. Wall time is a deadlock guard.
async function until(label: string, ready: () => boolean) {
  for (let end = performance.now() + 10_000; !ready(); await Bun.sleep(5)) {
    if (performance.now() > end) throw new Error(label);
  }
}

test("one Cloud executor across two stores, lost acknowledgement, rejoin, Stop and retry", async () => {
  const dir = tempDir("chat-one-executor");
  const release = Promise.withResolvers<void>();
  let calls = 0;
  const model = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    async fetch() {
      calls++;
      await release.promise;
      return new Response("once");
    },
  });
  const saved = process.env.CLOUD_TS_PI_ACP;
  const log = join(dir, "methods");
  const state = join(dir, "agent");
  process.env.CLOUD_TS_PI_ACP = `env FAKE_ACP_LOG=${log} FAKE_ACP_STATE=${state} OPENAI_BASE_URL=http://127.0.0.1:${model.port} OPENAI_API_KEY=fixture bun ${join(import.meta.dir, "fake-acp.ts")}`;
  const clients: Awaited<ReturnType<typeof joinChat>>[] = [];
  const ack = Promise.withResolvers<void>();
  const first = Promise.withResolvers<void>();
  const both = Promise.withResolvers<void>();
  let stop: (() => void | Promise<void>) | undefined;
  try {
    const app = await start({ port: 0, dataDir: join(dir, "control"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: token });
    stop = () => app.stop();
    const { control } = app;
    const setup = new CloudClient({ baseUrl: app.url, token });
    const observer: Pick<CloudClient, "thread" | "events"> = new CloudClient({ baseUrl: app.url, token });
    const sessionId = `cv2_${crypto.randomUUID()}`;
    const open = async (name: string) => {
      const c = await joinChat(app.url, join(dir, name), sessionId);
      clients.push(c);
      return c;
    };
    // Redeliver every prompt to the actual local machine with the same message ID.
    const connect = control.onMachineOpen.bind(control);
    const dispatches: string[] = [];
    control.onMachineOpen = (id, send, binary, close) => connect(id, (m) => {
      send(m);
      if (m.op === "session.prompt") {
        dispatches.push(m.mid!);
        send(m);
      }
    }, binary, close);
    const { id } = await setup.createThread({ clientRef: sessionId, agent: "pi" });
    await until("ready", () => !!control.getThread(id)?.marks.session_ready);
    const { machineId, acpSessionId } = await observer.thread(id);
    const events = () => app.store.events(id).map(({ ev }) => ev);
    const requests = () => readFileSync(log, "utf8").split("\n").filter((m) => m === "session/prompt").length;
    const a = await open("a");
    const b = await open("b");
    expect([a.thread, b.thread]).toEqual([id, id]);
    expect(await setup.call("GET", "/v1/me")).toMatchObject({ principal: { userId: "local", teamId: "local" } });
    expect((await observer.thread(id)).teamId).toBe("local");

    // Both requests enter before either is admitted. B queues while A's model
    // is waiting. Lose A's HTTP answer after acceptance, independently of delivery.
    const real = control.prompt.bind(control);
    let arrived = 0;
    control.prompt = async (...p) => {
      if (++arrived === 2) both.resolve();
      await both.promise;
      if (p[1] !== "!model") await first.promise;
      const pid = await real(...p);
      if (p[1] === "!model") {
        first.resolve();
        await ack.promise;
        throw new Error("reply lost");
      }
      return pid;
    };
    const lost = a.send("!model");
    const queued = b.send("paint");
    await until("queued behind the model", () => calls > 0 && events().some((e) => e.t === "queue" && e.items.some((q) => q.text === "paint")));
    expect(events().filter((e) => e.t === "queue").at(-1)?.items.map((q) => q.text)).toEqual(["paint"]);
    expect(requests()).toBe(1);
    expect((await observer.events(id)).filter(({ ev }) => ev.t === "turn_start")).toHaveLength(1);
    ack.resolve();
    await expect(lost).rejects.toThrow("reply lost");
    control.prompt = real;
    a.close();
    const back = await open("a");
    expect(back.users).toEqual(["!model", "paint"]);
    expect(requests()).toBe(1);
    release.resolve();
    expect((await queued).stopReason).toBe("end_turn");

    // Alternate senders. A previous writer reconnects as a reader.
    const accepted = ["!model", "paint"];
    let writer = back;
    let reader = b;
    for (const who of ["b", "a", "b"]) {
      reader.close();
      reader = await open(who);
      expect(reader.thread).toBe(id);
      expect(reader.users).toEqual(accepted);
      const text = "turn-" + accepted.length;
      expect((await writer.send(text)).stopReason).toBe("end_turn");
      accepted.push(text);
      await until("reader saw the prompt", () => reader.users.length === accepted.length);
      expect(reader.users).toEqual(accepted);
      [writer, reader] = [reader, writer];
    }

    const running = writer.send("!slow 2000");
    await until("adapter started", () => events().some((e) => e.t === "text" && e.text === "tick0 "));
    const waiting = reader.send("retry");
    await until("retry queued", () => events().some((e) => e.t === "queue" && e.items[0]?.text === "retry"));
    writer.cancel();
    expect((await running).stopReason).toBe("cancelled");
    expect((await waiting).stopReason).toBe("cancelled");
    expect((await reader.send("retry")).stopReason).toBe("end_turn");
    accepted.push("!slow 2000", "retry", "retry");

    const raw = (await observer.events(id)).map(({ ev }) => ev);
    const users = raw.flatMap((e) => e.t === "user" ? [e] : []);
    expect(users.map((e) => e.text)).toEqual(accepted);
    expect(users.every((u) => !!u.id)).toBe(true);
    expect(new Set(users.map((u) => u.id)).size).toBe(accepted.length);
    expect(dispatches).toEqual(users.map((u) => u.id!));
    // The cancelled queue entry never enters the harness. Match every start
    // and end to an accepted ID before counting tool and model work.
    const ran = users.filter((_, i) => i !== accepted.length - 2);
    let index = 0;
    let active = false;
    const tools: string[] = [];
    for (const e of raw) {
      if (e.t === "turn_start") {
        expect(active).toBe(false);
        expect(e.id).toBe(ran[index]!.id);
        active = true;
      }
      if (e.t === "tool" && e.status === "done") {
        expect(active).toBe(true);
        tools.push(ran[index]!.id!);
      }
      if (e.t === "turn_end") {
        expect(active).toBe(true);
        expect(e.stop).toBe(ran[index++]!.text.startsWith("!slow") ? "cancelled" : "end_turn");
        active = false;
      }
    }
    expect(active).toBe(false);
    expect(index).toBe(ran.length);
    expect(calls).toBe(1);
    expect(requests()).toBe(ran.length);
    expect(readFileSync(log, "utf8").split("\n").filter((m) => m === "session/new")).toHaveLength(1);
    expect(JSON.parse(readFileSync(join(state, acpSessionId + ".json"), "utf8")).prompts).toEqual(ran.map((u) => u.text));
    expect(tools).toEqual(ran.filter((u) => !u.text.startsWith("!")).map((u) => u.id!));
    expect(await observer.thread(id)).toMatchObject({ machineId, acpSessionId });
    const other = await setup.createThread({ agent: "pi", clientRef: sessionId + "-other" });
    await until("independent session", () => !!control.getThread(other.id)?.marks.session_ready);
    const separate = await observer.thread(other.id);
    expect(separate.id).not.toBe(id);
    expect(separate.sessionId).not.toBe((await observer.thread(id)).sessionId);
    expect(separate.machineId).not.toBe(machineId);
    expect(separate.acpSessionId).not.toBe(acpSessionId);
  } finally {
    release.resolve();
    both.resolve();
    first.resolve();
    ack.resolve();
    for (const c of clients) c.close();
    await stop?.();
    model.stop(true);
    if (saved === undefined) delete process.env.CLOUD_TS_PI_ACP;
    else process.env.CLOUD_TS_PI_ACP = saved;
    removeDir(dir);
  }
}, 45_000);
