import { expect } from "bun:test";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cloudCommand } from "../apps/cmux-bridge/src/cli-cloud.ts";
import { MoveRegistry, type MoveEntry, movePaths } from "../apps/cmux-bridge/src/moves.ts";
import { type Plane, afterAll, beforeAll, start, test } from "./plane.ts";
import { tmp } from "./repo-fixture.ts";
import { removeDir } from "./tmp.ts";

// `cloud send` to a chat that moved from this computer: it goes to the thread the chat is on now, and to none when the
// record of the move cannot be read. Two real chats of a control plane on the local driver.

const TOKEN = "tok-moved-send";
const dir = tmp("cloud-ts-moved-send-");
const keptEcho = process.env.ECHO_TOKEN_MS;
let app: Plane;
let first: string;
let second: string;

beforeAll(async () => {
  process.env.ECHO_TOKEN_MS = "1";
  app = await start({ port: 0, dataDir: join(dir, "control"), pool: {}, warmAgents: "", idlePauseMs: 0, development: false, apiToken: TOKEN });
  const chat = async () => (await cloud("unmoved", ["start-chat", "--prompt", "hello", "--wait", "--timeout", "60"])).json.thread_id as string;
  first = await chat();
  second = await chat();
}, 120_000);

afterAll(async () => {
  await app.stop();
  if (keptEcho === undefined) delete process.env.ECHO_TOKEN_MS;
  else process.env.ECHO_TOKEN_MS = keptEcho;
  removeDir(dir);
});

/** `cloud <words> --json` by a computer whose own state is the folder `computer`. */
async function cloud(computer: string, words: string[]) {
  const out: string[] = [];
  const env = {
    PATH: process.env.PATH,
    HOME: process.env.HOME,
    XDG_CONFIG_HOME: join(dir, "config"),
    CMUX_CLOUD_V2_URL: app.url,
    CMUX_CLOUD_V2_TOKEN: TOKEN,
    CMUX_CLOUD_V2_AGENT: "echo",
    CMUX_CLOUD_V2_STATE: join(dir, computer),
    CMUX_CLOUD_V2_GITHUB_LOGIN: "off",
  };
  const code = await cloudCommand([...words, "--json"], { out: (l) => out.push(l), err: () => {}, env });
  return { code, json: JSON.parse(out.join("\n") || "{}") as Record<string, any> };
}

const registry = (computer: string) => movePaths(join(dir, computer, "sessions.json")).registry;
const entry = (more: Partial<MoveEntry>): MoveEntry => ({ chatId: "mv_1", agent: "claude", agentSessionId: "s", cwd: "/w", local: "acp:one", policy: "manual", place: "cloud", threadId: first, updatedAt: 0, ...more }) as MoveEntry;
/** How often `text` is in each chat. */
const heard = (text: string) => [first, second].map((id) => JSON.stringify(app.store.events(id)).includes(text));

test("a chat that never moved is sent to by its own id, with moves on record and with none", async () => {
  new MoveRegistry(registry("others")).put(entry({ local: "acp:other", threadId: second }));
  for (const computer of ["unmoved", "others"]) {
    const sent = await cloud(computer, ["send", first, `own id ${computer}`, "--wait", "--timeout", "60"]);
    expect(sent.json).toMatchObject({ thread_id: first, sent: true });
    expect(heard(`own id ${computer}`)).toEqual([true, false]);
  }
  // A local chat that never moved is no Cloud chat: the backend says so, and nobody gets the message.
  expect((await cloud("others", ["send", "acp:never", "to nobody"])).code).not.toBe(0);
  expect(heard("to nobody")).toEqual([false, false]);
}, 120_000);

test("a chat that moved is sent to by the id it had here; after a second move, on its new thread", async () => {
  const moves = new MoveRegistry(registry("moved"));
  moves.put(entry({}));
  expect((await cloud("moved", ["send", "acp:one", "moved once", "--wait", "--timeout", "60"])).json).toMatchObject({ thread_id: first });
  expect(heard("moved once")).toEqual([true, false]);
  // Back on this computer: nothing goes to the thread it left.
  moves.put(entry({ place: "local" }));
  const back = await cloud("moved", ["send", "acp:one", "while here"]);
  expect(back.code).toBe(1);
  expect(back.json.code).toBe("chat.not_in_cloud");
  moves.put(entry({ threadId: second }));
  expect((await cloud("moved", ["send", "acp:one", "moved twice", "--wait", "--timeout", "60"])).json).toMatchObject({ thread_id: second });
  expect(heard("moved twice")).toEqual([false, true]);
  expect(heard("while here")).toEqual([false, false]);
}, 120_000);

test("a record that cannot be read, or is half written, sends nothing and says so", async () => {
  const path = registry("damaged");
  mkdirSync(join(dir, "damaged"), { recursive: true });
  const whole = JSON.stringify({ chats: { mv_1: entry({}) }, offers: {} });
  const damaged = {
    "cut off": whole.slice(0, whole.length / 2),
    empty: "",
    "no list": JSON.stringify({ offers: {} }),
    "no thread": JSON.stringify({ chats: { mv_1: entry({ threadId: undefined }) } }),
    "no place": JSON.stringify({ chats: { mv_1: { ...entry({}), place: undefined } } }),
    "no ids": JSON.stringify({ chats: { mv_1: null } }),
  };
  for (const [name, text] of Object.entries(damaged)) {
    writeFileSync(path, text);
    const sent = await cloud("damaged", ["send", "acp:one", `damaged ${name}`]);
    expect([name, sent.code, sent.json.code]).toEqual([name, 1, "chat.move_unreadable"]);
    expect(heard(`damaged ${name}`)).toEqual([false, false]);
    expect(readFileSync(path, "utf8")).toBe(text);
  }
  // The thread itself needs no record.
  expect((await cloud("damaged", ["send", first, "by thread", "--wait", "--timeout", "60"])).json).toMatchObject({ thread_id: first });
}, 120_000);

test("two moved chats under one id are refused, not guessed", async () => {
  const moves = new MoveRegistry(registry("two"));
  moves.put(entry({}));
  moves.put(entry({ chatId: "mv_2", threadId: second }));
  const sent = await cloud("two", ["send", "acp:one", "to which"]);
  expect(sent.code).toBe(2);
  expect(sent.json.code).toBe("chat.ambiguous");
  expect(heard("to which")).toEqual([false, false]);
}, 120_000);
