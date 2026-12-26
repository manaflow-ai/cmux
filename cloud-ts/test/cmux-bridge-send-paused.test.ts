import { afterAll, beforeAll, expect, test } from "bun:test";
import { join } from "node:path";
import { cloudCommand } from "../apps/cmux-bridge/src/cli-cloud.ts";
import { MoveRegistry, movePaths } from "../apps/cmux-bridge/src/moves.ts";
import { CloudClient } from "../packages/client/src/index.ts";
import { type OpError, Ops } from "../packages/client/src/ops.ts";
import { LocalDriver } from "../server/control/src/drivers/local.ts";
import type { MachineBoot } from "../server/control/src/drivers/types.ts";
import { start } from "../server/control/src/main.ts";
import { removeDir, tempDir } from "./tmp.ts";

// `cmux chat send CHAT TEXT` to a chat that moved to Cloud, whose machine is paused: the words cmux gives the bridge
// (cmux-tui cli/chat_send/cloud_v2.rs `bridge_words`), a control plane on the local driver, and each wake counted.

class CountingDriver extends LocalDriver {
  wakes = 0;
  override async resume(providerId: string, boot: MachineBoot) {
    this.wakes++;
    return super.resume(providerId, boot);
  }
}

const TOKEN = "tok-send-paused";
const dir = tempDir("send-paused");
const keptEcho = process.env.ECHO_TOKEN_MS;
let app: Awaited<ReturnType<typeof start>>;
let driver: CountingDriver;

async function cloud(words: string[]) {
  const out: string[] = [];
  const env = {
    PATH: process.env.PATH,
    HOME: process.env.HOME,
    XDG_CONFIG_HOME: join(dir, "config"),
    CMUX_CLOUD_V2_URL: app.url,
    CMUX_CLOUD_V2_TOKEN: TOKEN,
    CMUX_CLOUD_V2_AGENT: "echo",
    CMUX_CLOUD_V2_STATE: join(dir, "computer"),
    CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
  };
  const code = await cloudCommand(words, { out: (l) => out.push(l), err: () => {}, env });
  return { code, json: JSON.parse(out.join("\n") || "{}") as Record<string, any> };
}

const send = (text: string) => cloud(["send", "--no-model-login", "--json", "--wait", "--timeout", "60", "--", "acp:one", text]);

beforeAll(async () => {
  process.env.ECHO_TOKEN_MS = "1";
  app = await start({
    port: 0,
    dataDir: join(dir, "control"),
    pool: {},
    warmAgents: "",
    idlePauseMs: 0,
    development: false,
    apiToken: TOKEN,
    driver: (dataDir: string) => (driver = new CountingDriver(`${dataDir}/machines`)),
  });
}, 120_000);
afterAll(async () => {
  await app.stop();
  if (keptEcho === undefined) delete process.env.ECHO_TOKEN_MS;
  else process.env.ECHO_TOKEN_MS = keptEcho;
  removeDir(dir);
});

test("a message to a moved chat wakes its paused machine once, also when two come at the same time", async () => {
  const thread = (await cloud(["start-chat", "--prompt", "hello", "--wait", "--timeout", "60", "--json"])).json.thread_id as string;
  new MoveRegistry(movePaths(join(dir, "computer", "sessions.json")).registry).put({
    chatId: "mv_1", agent: "claude", agentSessionId: "s", cwd: "/w", local: "acp:one", policy: "cloud", place: "cloud", threadId: thread, updatedAt: 1,
  }); // prettier-ignore
  const machine = app.control.getThread(thread)!.machineId!;
  const heard = (text: string) => app.store.events(thread).filter((e) => e.ev.t === "user" && JSON.stringify(e.ev).includes(text)).length;

  await app.control.pauseMachine(machine);
  expect(app.control.getMachine(machine)!.state).toBe("paused");
  let before = driver.wakes;
  expect(await send("one message")).toMatchObject({ code: 0, json: { thread_id: thread, sent: true } });
  expect(driver.wakes).toBe(before + 1);
  expect(heard("one message")).toBe(1);

  await app.control.pauseMachine(machine);
  before = driver.wakes;
  const both = await Promise.all([send("first of two"), send("second of two")]);
  expect(both.map((r) => r.code)).toEqual([0, 0]);
  expect(driver.wakes).toBe(before + 1);
  expect([heard("first of two"), heard("second of two")]).toEqual([1, 1]);
}, 120_000);

test("a refused send says whether Cloud has the prompt", async () => {
  expect(await cloud(["send", "--no-model-login", "--json", "--", "th_none", "hi"])).toMatchObject({ code: 5, json: { code: "chat.not_found", sent: false } });
  const thread = (await cloud(["start-chat", "--prompt", "hello", "--wait", "--timeout", "60", "--json"])).json.thread_id as string;
  // The prompt's own request, answered as `answer` does; every other one goes to Cloud.
  const asked = async (answer: (real: () => Promise<Response>) => Promise<Response>, wait = false) => {
    let after = false;
    const fetching = async (url: string | URL | Request, init?: RequestInit) => {
      if (after) throw new TypeError("fetch failed");
      if (!String(url).endsWith("/prompt")) return fetch(url, init);
      after = wait;
      return answer(() => fetch(url, init));
    };
    const ops = new Ops(new CloudClient({ baseUrl: app.url, token: TOKEN, fetch: fetching as typeof fetch }));
    return ops.chatSend({ thread, text: "hi", wait, timeout_s: 5 }).then(
      () => "sent",
      (e: OpError) => (e.details as { sent?: unknown }).sent,
    );
  };
  const says = (status: number) => async () => Response.json({ error: "no" }, { status });
  expect(await asked(says(409))).toBe(false);
  expect(await asked(says(502))).toBe(null);
  expect(await asked(async (real) => (await real(), Promise.reject(new TypeError("fetch failed"))))).toBe(null);
  // Cloud took it, and then could not be asked for the reply.
  expect(await asked((real) => real(), true)).toBe(true);
}, 120_000);
