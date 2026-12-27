import { expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { Bridge } from "../apps/cmux-bridge/src/bridge.ts";
import { RpcPeer } from "../apps/cmux-bridge/src/rpc.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

async function until(label: string, ok: () => boolean) {
  for (let end = performance.now() + 10_000; !ok(); await Bun.sleep(5))
    if (performance.now() > end) throw new Error(label);
}

test("a retry from a second store after commit cannot repeat the model or tool", () => retry(), 30_000);
for (const stop of ["error", "cancelled"] as const) {
  for (const replay of ["complete", "evicted", "untagged"] as const) {
    test(`retry after ${stop} followed by another success (${replay} end)`, () => retry({ stop, replay }), 30_000);
  }
}

async function retry(loss?: { stop: "error" | "cancelled"; replay: "complete" | "evicted" | "untagged" }) {
  const dir = tempDir("submit");
  const saved = process.env.CLOUD_TS_PI_ACP;
  const release = Promise.withResolvers<void>();
  const committed = join(dir, "effects");
  let calls = 0;
  const model = Bun.serve({
    hostname: "127.0.0.1", port: 0,
    fetch() {
      calls++;
      return new Response("once");
    },
  });
  const bridges: Bridge[] = [];
  let stop: (() => void | Promise<void>) | undefined;
  try {
    process.env.CLOUD_TS_PI_ACP = `env FAKE_ACP_STATE=${dir} FAKE_ACP_LOG=${dir}/adapter.log FAKE_ACP_EFFECT=${committed} OPENAI_BASE_URL=http://127.0.0.1:${model.port} OPENAI_API_KEY=fixture bun ${join(import.meta.dir, "fake-acp.ts")}`;
    const app = await start({ port: 0, dataDir: join(dir, "control"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, features: [] });
    stop = () => app.stop();
    const client = new CloudClient({ baseUrl: app.url });
    const sessionId = `cv2_${crypto.randomUUID()}`;
    let link!: ReturnType<typeof app.control.onMachineOpen>;
    const receive = app.control.onMachineMessage.bind(app.control);
    // Hold the first end and every subsequent frame in wire order.
    const held: Parameters<typeof receive>[] = [];
    let holdEnd = true;
    app.control.onMachineMessage = (machine, socket, msg) => {
      if (holdEnd && (held.length || (msg.op === "session.event" && msg.ev.t === "turn_end"))) {
        held.push([machine, socket, msg]);
        return;
      }
      // Older machines sent ends without a prompt ID.
      if (loss?.replay === "untagged" && msg.op === "session.event" && msg.ev.t === "turn_end") {
        msg = { ...msg, ev: { t: "turn_end", stop: msg.ev.stop } };
      }
      receive(machine, socket, msg);
      if (msg.op === "hello") link = socket;
    };
    const { id, sessionId: machineSession } = await client.createThread({ clientRef: sessionId, agent: "pi" });
    const events = () => app.store.events(id).map(({ ev }) => ev);
    await until("ready", () => !!app.control.getThread(id)?.marks.session_ready);
    const open = async (name: string) => {
      let ui!: RpcPeer;
      const peer = new RpcPeer((line) => queueMicrotask(() => ui.feed(line)));
      ui = new RpcPeer((line) => queueMicrotask(() => peer.feed(line)));
      const home = join(dir, name);
      const bridge = new Bridge(peer, {
        baseUrl: app.url, agent: "pi", size: "sm", statePath: join(home, "sessions.json"),
        env: { HOME: home, CMUX_CLOUD_V2_GITHUB_LOGIN: "off", CMUX_CLOUD_V2_GIT_IDENTITY: "off", CMUX_CLOUD_V2_HOST: "off" },
        modelLogin: async () => undefined,
      });
      bridges.push(bridge);
      await ui.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
      await ui.request("session/load", { sessionId, cwd: home, mcpServers: [] });
      return {
        close: () => bridge.close(),
        send: (promptId: string, text = "!model") => ui.request("session/prompt", {
          sessionId, prompt: [{ type: "text", text }], _meta: { acpmux: { promptId } },
        }),
      };
    };
    const a = await open("a");
    const real = app.control.prompt.bind(app.control);
    app.control.prompt = async (...args) => {
      await real(...args);
      await release.promise;
      throw new Error("ack lost");
    };
    if (loss) {
      const stopReason = loss.stop;
      const gap = loss.replay === "evicted";
      const text = stopReason === "error" ? "!fail" : "!slow 2000";
      const first = a.send("lost", text);
      if (stopReason === "cancelled") {
        await until("adapter running", () => events().some((e) => e.t === "text" && e.text === "tick0 "));
        await client.cancel(id);
      }
      await until("lost end", () => held.length > 0);
      expect(held[0]![2]).toMatchObject({ op: "session.event", ev: { t: "turn_end", stop: stopReason } });
      release.resolve();
      await expect(first).rejects.toThrow("ack lost");
      a.close();
      app.control.prompt = real;

      const later = gap ? "!model burst" : "!model";
      const { promptId } = await client.prompt(id, later, { submissionId: "later" });
      await until("second end", () => held.some(([, , m]) => m.op === "session.event" && m.ev.t === "turn_end" && m.ev.stop === "end_turn"));
      expect(held.some(([, , m]) => m.op === "session.event" && m.ev.t === "turn_start" && m.ev.id === promptId)).toBe(true);
      // Discard the held frames. Only the machine's own bounded replay can
      // restore them. A long reply evicts both the first end and second start.
      holdEnd = false;
      const old = link;
      old.close!();
      await until("replayed", () => link !== old && events().some((e) => e.t === "turn_end" && e.stop === "end_turn"));
      expect(events().filter((e) => e.t === "turn_start")).toHaveLength(gap ? 1 : 2);
      expect(events().filter((e) => e.t === "turn_end")).toHaveLength(gap ? 1 : 2);
      const b = await open("b");
      const retried = b.send("lost", text);
      if (loss.replay !== "complete") await expect(retried).rejects.toThrow("already accepted");
      else if (stopReason === "error") await expect(retried).rejects.toThrow("failed");
      else expect(await retried).toMatchObject({ stopReason: "cancelled" });
      if (loss.replay === "untagged") await expect(b.send("later", later)).rejects.toThrow("already accepted");
      else expect(await b.send("later", later)).toMatchObject({ stopReason: "end_turn" });
      expect(events().filter((e) => e.t === "user")).toHaveLength(2);
      expect(readFileSync(join(dir, "adapter.log"), "utf8").split("\n").filter((m) => m === "session/prompt")).toHaveLength(2);
      expect(calls).toBe(1);
      expect(readFileSync(committed, "utf8")).toBe("once\n");
      return;
    }
    const first = a.send("submit-1");
    await until("committed before HTTP answer", () => held.length > 0);
    expect(readFileSync(committed, "utf8")).toBe("once\n");
    release.resolve();
    await expect(first).rejects.toThrow("ack lost");
    a.close();
    app.control.prompt = real;
    const b = await open("b");
    await expect(b.send("submit-1")).rejects.toThrow("already accepted");
    expect(events().filter((e) => e.t === "turn_end")).toHaveLength(0);
    expect(calls).toBe(1);
    expect(readFileSync(committed, "utf8")).toBe("once\n");
    holdEnd = false;
    for (const frame of held) receive(...frame);
    expect(await b.send("submit-1")).toMatchObject({ stopReason: "end_turn" });
    expect(calls).toBe(1);
    expect(readFileSync(committed, "utf8")).toBe("once\n");
    expect(await b.send("submit-2")).toMatchObject({ stopReason: "end_turn" });
    expect(calls).toBe(2);
    expect(readFileSync(committed, "utf8")).toBe("once\nonce\n");
    const ids = events().flatMap((e) => e.t === "user" ? [e.id] : []);
    expect(ids).toHaveLength(2);
    expect(new Set(ids).size).toBe(2);
    expect(events().flatMap((e) => e.t === "turn_start" ? [e.id] : [])).toEqual(ids);
    await expect(b.send("submit-1", "different")).rejects.toThrow("different prompt");

    // A dropped machine acknowledgement can bring the same delivery back.
    // Once its ID has fallen out of the bounded history, absence is ambiguous.
    // The next ordinary prompt serves as a barrier behind the late frame.
    expect(link.epoch).toBeTruthy();
    link.send({ op: "session.cancel", sessionId: "unused", drop: Array.from({ length: 501 }, (_, i) => `drop-${i}`) });
    link.send({ op: "session.prompt", sessionId: machineSession, text: "!model", promptId: ids[0], mid: ids[0], retryEpoch: link.epoch });

    // A running turn has no terminal receipt. A concurrent retry must neither
    // report completion nor queue a second run. Stop also removes a queued send.
    const c = await open("c");
    const running = b.send("busy", "!slow 2000");
    await until("adapter in turn", () => events().some((e) => e.t === "text" && e.text === "tick0 "));
    await expect(c.send("busy", "!slow 2000")).rejects.toThrow("already accepted");
    const accepted = await Promise.all(Array.from({ length: 4 }, () => client.prompt(id, "!model", { submissionId: "queue" })));
    expect(new Set(accepted.map((a) => a.promptId)).size).toBe(1);
    expect(accepted.filter((a) => a.replayFrom !== undefined)).toHaveLength(3);
    await until("one queued", () => events().some((e) => e.t === "queue" && e.items[0]?.id === accepted[0]!.promptId));
    await client.cancel(id);
    expect(await running).toMatchObject({ stopReason: "cancelled" });
    expect(await c.send("busy", "!slow 2000")).toMatchObject({ stopReason: "cancelled" });
    await expect(c.send("queue")).rejects.toThrow("already accepted");
    expect(events().filter((e) => e.t === "user")).toHaveLength(4);
    expect(events().filter((e) => e.t === "turn_start")).toHaveLength(3);
    expect(calls).toBe(2);
    expect(readFileSync(committed, "utf8")).toBe("once\nonce\n");
  } finally {
    release.resolve();
    for (const b of bridges) b.close();
    await stop?.();
    model.stop(true);
    if (saved === undefined) delete process.env.CLOUD_TS_PI_ACP;
    else process.env.CLOUD_TS_PI_ACP = saved;
    removeDir(dir);
  }
}
