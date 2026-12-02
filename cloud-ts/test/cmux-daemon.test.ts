import { afterAll, beforeAll, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { profileToml } from "../apps/cmux-bridge/src/cli.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// The whole path a composer chat takes, minus the page's pixels: a real cmux agent daemon
// (acpmux) with its own home, spoken to in the page's own JSON-RPC, running the bridge as the
// `cloud-v2` harness against a real control plane on the local driver.
//
// Needs an acpmux binary, so it runs only when CMUX_ACPMUX_BIN names one (a built or installed
// cmux app carries it at Contents/Resources/bin/acpmux):
//
//   CMUX_ACPMUX_BIN=".../Contents/Resources/bin/acpmux" bun test test/cmux-daemon.test.ts

const BIN = process.env.CMUX_ACPMUX_BIN;
// Short, straight under /tmp: the daemon's unix socket lives inside. Made only when the test runs.
const dir = BIN ? tempDir("cv2d", { short: true }) : "/nonexistent";
const home = join(dir, "home");
const work = join(dir, "work");
const xdg = join(dir, "xdg");
const sockPath = join(home, "acpmux.sock");
let app: Awaited<ReturnType<typeof start>>;
let daemon: ReturnType<typeof Bun.spawn> | undefined;
const kept = process.env.ECHO_TOKEN_MS;

async function until<T>(f: () => T | undefined | false | Promise<T | undefined | false>, ms = 20_000): Promise<T> {
  const end = Date.now() + ms;
  for (;;) {
    const v = await f();
    if (v) return v;
    if (Date.now() > end) throw new Error("timeout");
    await Bun.sleep(20);
  }
}

function daemonEnv(): Record<string, string> {
  const env: Record<string, string> = {};
  for (const [k, v] of Object.entries(process.env)) if (v !== undefined && !k.startsWith("ACPMUX_")) env[k] = v;
  return { ...env, BUN_OPTIONS: "", XDG_CONFIG_HOME: xdg, ACPMUX_HOME: home, ACPMUX_SOCKET: sockPath };
}

async function startDaemon() {
  daemon = Bun.spawn([BIN!, "daemon", "run"], { cwd: work, env: daemonEnv(), stdin: "ignore", stdout: "ignore", stderr: Bun.file(join(dir, "daemon.log")) });
  await until(() => existsSync(sockPath) && connect().then((c) => (c.close(), true)).catch(() => false));
}

async function stopDaemon() {
  daemon?.kill("SIGTERM");
  await daemon?.exited;
  rmSync(sockPath, { force: true });
}

type Event = { kind: string; dir: string; seq: number; msg: any };

/** A client of the daemon's socket, as the composer page is of its bridge socket. */
async function connect() {
  let next = 1;
  let buf = "";
  const waits = new Map<number, { res: (v: any) => void; rej: (e: Error) => void }>();
  const events: Event[] = [];
  const sock = await Bun.connect({
    unix: sockPath,
    socket: {
      data(_s, d) {
        buf += d.toString();
        let i: number;
        while ((i = buf.indexOf("\n")) >= 0) {
          const line = buf.slice(0, i);
          buf = buf.slice(i + 1);
          if (!line.trim()) continue;
          const m = JSON.parse(line);
          if (m.method === "_acpmux/event") events.push(m.params as Event);
          if (m.id === undefined || m.method !== undefined) continue;
          const w = waits.get(m.id);
          waits.delete(m.id);
          if (m.error) w?.rej(new Error(`${m.error.message} ${JSON.stringify(m.error.data ?? {})}`));
          else w?.res(m.result);
        }
      },
    },
  });
  const request = <T = any>(method: string, params: unknown) =>
    new Promise<T>((res, rej) => {
      const id = next++;
      waits.set(id, { res, rej });
      sock.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    });
  const notify = (method: string, params: unknown) => sock.write(`${JSON.stringify({ jsonrpc: "2.0", method, params })}\n`);
  await request("initialize", { protocolVersion: 1, clientInfo: { name: "cmux-react-agent-pane", version: "1" }, clientCapabilities: {}, _meta: { acpmux: {} } });
  const reply = (list: Event[] = events) =>
    list
      .filter((e) => e.kind === "agent_message_chunk")
      .map((e) => e.msg.params.update.content.text as string)
      .join("");
  const prompt = (sessionId: string, text: string) =>
    request<{ stopReason: string }>("session/prompt", { sessionId, prompt: [{ type: "text", text }], _meta: { acpmux: { promptId: crypto.randomUUID() } } });
  return { request, notify, events, reply, prompt, close: () => sock.end() };
}

beforeAll(async () => {
  if (!BIN) return;
  process.env.ECHO_TOKEN_MS = "15";
  // `pi` on the machine is the full fake adapter (pickers, permission cards with their details).
  process.env.CLOUD_TS_PI_ACP = `bun ${join(import.meta.dir, "fake-acp.ts")}`;
  process.env.FAKE_ACP_STATE = join(dir, "fake-acp");
  for (const d of [home, work, join(xdg, "cmux-next", "harnesses"), join(xdg, "cmux", "harnesses")]) mkdirSync(d, { recursive: true });
  app = await start({ port: 0, dataDir: join(dir, "control"), pool: { sm: 1 }, warmAgents: "", idlePauseMs: 0, development: false });
  // What `cmux-cloud-v2 enable` writes, into this daemon's own harness folder.
  for (const name of ["cmux-next", "cmux"]) {
    const file = join(xdg, name, "harnesses", "cloud-v2.toml");
    writeFileSync(file, profileToml({ url: app.url, agent: "echo", state: join(dir, "state"), debug: join(dir, "bridge.log") }));
    chmodSync(file, 0o600);
  }
  await startDaemon();
}, 60_000);

afterAll(async () => {
  if (!BIN) return;
  await stopDaemon();
  app.stop();
  if (kept === undefined) delete process.env.ECHO_TOKEN_MS;
  else process.env.ECHO_TOKEN_MS = kept;
  delete process.env.CLOUD_TS_PI_ACP;
  delete process.env.FAKE_ACP_STATE;
  removeDir(dir);
});

test.skipIf(!BIN)(
  "a chat on the cloud-v2 harness runs through the cmux agent daemon: start, stream, follow-up, queue, cancel, reopen",
  async () => {
    const page = await connect();
    const before = app.control.listThreads().length;

    // The catalog the page's pickers read names the harness.
    const catalog = await page.request<{ harnesses: { id?: string; name?: string }[] }>("_acpmux/harnesses", {});
    expect(JSON.stringify(catalog)).toContain("cloud-v2");

    // Start: a session on the harness, then the first prompt.
    const made = await page.request<{ sessionId: string }>("session/new", { cwd: work, mcpServers: [], _meta: { acpmux: { harness: "cloud-v2" } } });
    const sessionId = made.sessionId;
    await page.request("_acpmux/attach", { sessionId, eventStream: true });
    expect(app.control.listThreads().length).toBe(before);
    expect((await page.prompt(sessionId, "Reply with exactly: streamed from the cloud")).stopReason).toBe("end_turn");
    expect(page.reply()).toBe("streamed from the cloud");
    expect(app.control.listThreads().length).toBe(before + 1);
    const thread = app.control.listThreads()[0]!;
    // Only the person's words reach the machine, not this computer's context blocks.
    expect(app.store.events(thread.id)[0]!.ev).toEqual({ t: "user", text: "Reply with exactly: streamed from the cloud", id: expect.any(String) });

    // Follow-up.
    page.events.length = 0;
    expect((await page.prompt(sessionId, "Reply with exactly: and again")).stopReason).toBe("end_turn");
    expect(page.reply()).toBe("and again");

    // Queue and steer. The daemon holds a queued prompt until the turn ends. A steer it passes on
    // at once (the bridge says it takes steers): the machine interrupts the running turn for it
    // (echo cannot take one into a turn), and the chat's prompt goes on through the steered one.
    page.events.length = 0;
    const slow = page.prompt(sessionId, `Reply with exactly: ${Array.from({ length: 200 }, (_, i) => `a${i}`).join(" ")}`);
    await until(() => page.reply().length > 0);
    const queued = page.prompt(sessionId, "Reply with exactly: queued turn");
    const steered = page.request<{ stopReason: string }>("session/prompt", {
      sessionId,
      prompt: [{ type: "text", text: "Reply with exactly: steered turn" }],
      _meta: { acpmux: { promptId: crypto.randomUUID(), steer: true } },
    });
    const ends = await Promise.all([slow, queued, steered].map((p) => p.then((r) => r.stopReason, (e: Error) => `error: ${e.message}`)));
    expect(ends).toEqual(["end_turn", "end_turn", "end_turn"]);
    expect(page.reply()).toEndWith("steered turnqueued turn");
    expect(page.reply()).not.toContain("a199");
    const log = app.store.events(thread.id).map((e) => e.ev);
    const said = log.filter((e) => e.t === "user");
    expect(said.slice(-2)).toMatchObject([{ text: "Reply with exactly: steered turn", steer: true }, { text: "Reply with exactly: queued turn" }]);
    expect(log.filter((e) => e.t === "turn_end").slice(-3).map((e) => (e as { stop: string }).stop)).toEqual(["cancelled", "end_turn", "end_turn"]);

    // A permission ask: made by the agent on the machine, it reaches the daemon as the harness's own
    // request and the daemon's answer reaches the machine. (A script's chat starts in a mode the daemon
    // answers for; in the app the same request draws the card, and the person's click is the answer.)
    const cards = await connect();
    const chat = (await cards.request<{ sessionId: string }>("session/new", { cwd: work, mcpServers: [], _meta: { acpmux: { harness: "cloud-v2" } } })).sessionId;
    await cards.request("_acpmux/attach", { sessionId: chat, eventStream: true });
    // The model id names the agent the machine runs.
    await cards.request("session/set_model", { sessionId: chat, modelId: "pi/default" });
    expect((await cards.prompt(chat, "!perm")).stopReason).toBe("end_turn");
    expect(cards.events.map((e) => e.kind)).toContain("tool_call");
    // The card has the tool call's own details and the harness's own option kinds.
    const ask = cards.events.find((e) => e.kind === "session/request_permission")!;
    expect(ask.msg.params).toMatchObject({
      toolCall: { toolCallId: "perm1", title: "Write secret.txt", kind: "edit", content: [{ type: "diff", path: "secret.txt" }] },
      options: [{ optionId: "allow", kind: "allow_once" }, { optionId: "always", kind: "allow_always" }, { optionId: "reject", kind: "reject_once" }],
    });
    expect(cards.reply()).toMatch(/^perm:(allow|always)$/);
    expect(app.control.listThreads()[0]!.agent).toBe("pi");
    cards.close();

    // Reopen after the daemon restarted: the chat's history is there, and it goes on in the
    // same thread on the same machine.
    await stopDaemon();
    await startDaemon();
    const again = await connect();
    const attached = await again.request<{ events: Event[] }>("_acpmux/attach", { sessionId, eventStream: true });
    const shown = again.reply(attached.events);
    expect(shown).toStartWith("streamed from the cloudand again");
    again.events.length = 0;
    expect((await again.prompt(sessionId, "Reply with exactly: after the restart")).stopReason).toBe("end_turn");
    expect(again.reply()).toBe("after the restart");
    expect(app.control.listThreads().length).toBe(before + 2);
    expect(app.control.getThread(thread.id)!.machineId).toBe(thread.machineId);
    again.close();
  },
  90_000,
);
