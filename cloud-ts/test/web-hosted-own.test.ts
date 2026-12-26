import { afterAll, afterEach, beforeAll, beforeEach, expect, test } from "bun:test";
import { copyFileSync, mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { HOSTED_MODE } from "../apps/web/scripts/build-hosted.ts";
import type { DeviceKey, KeyStore } from "../apps/web/src/hosted/own/key.ts";
import type * as Hosted from "./hosted/entry.ts";
import { FakeMac, type MacOptions, type Pair, pair } from "./hosted/mac.ts";

// A person's own Macs on the hosted page. The page's code, its compiled client and its WebCrypto
// key are the real ones, in two "tabs" (two copies of the page's modules over one storage). The
// host, the relay and the Mac are stand-ins: hosted/mac.ts does the Mac's end of the encryption.

const ORIGIN = "https://cloud.example.test";
const MACHINE = "machine_00000000-0000-4000-8000-000000000001";
const ANN = { user: { id: "user.a", email: "ann@example.test", name: "Ann" }, teams: [{ id: "t1", name: "One", personal: false }], defaultTeam: "t1" };

class Kept {
  m = new Map<string, string>();
  get length() {
    return this.m.size;
  }
  key = (i: number) => [...this.m.keys()][i] ?? null;
  getItem = (k: string) => this.m.get(k) ?? null;
  setItem = (k: string, v: string) => void this.m.set(k, v);
  removeItem = (k: string) => void this.m.delete(k);
}
class Socket {
  static circuits: Socket[] = [];
  readyState = 0;
  binaryType = "";
  onopen?: () => void;
  onclose?: (e: { code: number }) => void;
  onmessage?: (e: { data: unknown }) => void;
  mac: FakeMac | null = null;
  readonly url: string;
  constructor(url: string | URL) {
    this.url = String(url);
    if (!this.url.includes("/v1/own/")) return;
    Socket.circuits.push(this);
    setTimeout(() => dialed(this));
  }
  send(data: unknown) {
    if (data instanceof Uint8Array) void this.mac?.hear(data).catch((e: unknown) => faults.push(e));
  }
  close() {
    this.readyState = 3;
  }
  /** The other end closed it. */
  drop(code: number) {
    if (this.readyState === 3) return;
    this.readyState = 3;
    this.onclose?.({ code });
  }
  serve(o: MacOptions) {
    this.readyState = 1;
    const say = (record: Uint8Array<ArrayBuffer>) => this.readyState === 1 && this.onmessage?.({ data: record.slice().buffer });
    this.mac = new FakeMac(macKey, { say, close: (code) => this.drop(code) }, o);
    this.onopen?.();
  }
}
class Keys implements KeyStore {
  m = new Map<string, DeviceKey>();
  get = async (user: string) => this.m.get(user);
  put = async (key: DeviceKey) => void this.m.set(key.user, key);
  clear = async (but?: string) => {
    for (const user of [...this.m.keys()]) if (user !== but) this.m.delete(user);
  };
}

let one: typeof Hosted;
let two: typeof Hosted;
let dir = "";
let macKey: Pair;
let keys: Keys;
let local: Kept;
let asked: { url: string; method: string; headers: Record<string, string>; body?: string }[] = [];
let commands: Record<string, unknown>[] = [];
let faults: unknown[] = [];
let went: string[] = [];
let known: string[] = [];
/** The host's answer to a browser that asks to be added, when it is no. */
let refusal: { status: number; code: string } | null = null;
let dialed: (s: Socket) => void;

const TREE = {
  workspaces: [
    {
      id: 7,
      name: "api",
      title: null,
      screens: [{ panes: [{ id: 1, tabs: [{ surface: 4, kind: "pty", name: "zsh", dead: false }, { surface: 5, kind: "browser", name: "Docs", dead: false }, { surface: 6, kind: "pty", name: "old", dead: true }] }, { id: 2, dead: true }] }],
    },
  ],
};
const b64 = (s: string) => Buffer.from(s).toString("base64");
/** The session's answers, and a shell that repeats what is typed. */
const command: MacOptions["command"] = (m, mac) => {
  commands.push(m);
  const ok = (data: unknown = {}) => mac.say({ id: m.id, ok: true, data });
  switch (m.cmd) {
    case "identify":
      return ok({ capabilities: ["attach-initial-size", "view-attachment-lease-v1", "view-attachment-detach-v1"] });
    case "list-workspaces":
      return ok(TREE);
    case "attach-surface":
      mac.say({ event: "vt-state", surface: m.surface, cols: 100, rows: 30, data: b64("$ ") });
      return ok({ lease: "lease-1" });
    case "send":
      ok();
      return mac.say({ event: "output", surface: m.surface, data: m.bytes });
    default:
      return ok();
  }
};
const serve = (s: Socket) => s.serve({ admits: (browser) => known.includes(browser), command });

const NAMES = ["fetch", "WebSocket", "localStorage", "sessionStorage", "location"];
const real = new Map(NAMES.map((k) => [k, Object.getOwnPropertyDescriptor(globalThis, k)]));
const stub = (name: string, value: unknown) => Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });
const until = async (what: string, is: () => boolean, ms = 8_000) => {
  for (const end = Date.now() + ms; !is(); await new Promise((r) => setTimeout(r, 5))) if (Date.now() > end) throw new Error(`never: ${what}; faults: ${faults.map(String).join("; ")}`);
};

beforeAll(async () => {
  dir = mkdtempSync(join(tmpdir(), "web-own-"));
  const r = await Bun.build({ entrypoints: [resolve(import.meta.dir, "hosted/entry.ts")], target: "bun", outdir: dir, ...HOSTED_MODE });
  if (!r.success) throw new Error(r.logs.join("\n"));
  copyFileSync(join(dir, "entry.js"), join(dir, "second.js"));
  one = (await import(join(dir, "entry.js"))) as typeof Hosted;
  two = (await import(join(dir, "second.js"))) as typeof Hosted;
  macKey = await pair();
}, 60_000);
afterAll(() => {
  if (dir) rmSync(dir, { recursive: true, force: true });
  for (const [k, d] of real) {
    if (d) Object.defineProperty(globalThis, k, d);
    else delete (globalThis as Record<string, unknown>)[k];
  }
});
afterEach(() => {
  one.session.end();
  two.session.end();
});
beforeEach(() => {
  [asked, commands, faults, went, known, Socket.circuits] = [[], [], [], [], [], []];
  dialed = serve;
  refusal = null;
  keys = new Keys();
  for (const tab of [one, two]) tab.ownKey.useKeyStore(keys);
  stub("localStorage", (local = new Kept()));
  stub("sessionStorage", new Kept());
  stub("location", { origin: ORIGIN, pathname: "/", search: "", replace: (to: string) => void went.push(to) });
  stub("WebSocket", Socket);
  stub("fetch", async (url: string | URL, init: { method?: string; headers?: Record<string, string>; body?: unknown } = {}) => {
    const at = String(url);
    if (/\.wasm[^/]*\.gz$/.test(at)) return new Response(readFileSync(join(dir, readdirSync(dir).find((f) => /^cmux_remote_web_bg.*\.gz$/.test(f))!)));
    asked.push({ url: at, method: init.method ?? "GET", headers: { ...init.headers }, ...(typeof init.body === "string" ? { body: init.body } : {}) });
    if (at === "/auth/me") return Response.json(ANN);
    if (at === "/v1/own/device") {
      if (refusal) return Response.json({ error: "no", code: refusal.code }, { status: refusal.status });
      const { public_key } = JSON.parse(String(init.body)) as { public_key: string };
      known.push(public_key);
      return Response.json({ machine: "machine_browser" });
    }
    return Response.json(at.endsWith("/v1/threads") ? { threads: [] } : at.endsWith("/v1/machines") ? { machines: [] } : { ok: true });
  });
});

const machine = () => ({ machine: MACHINE, name: "Ann's Mac", host: "mac", platform: "macos", peer_key: Buffer.from(macKey.raw).toString("base64"), last_heartbeat: 1 });
/** A tab of Ann's with this browser added, and its link to the Mac. */
async function opened(tab: typeof Hosted) {
  const actions = tab.session.begin(ANN, "t1", () => tab.session.end());
  if (!keys.m.size) expect(await tab.own.addBrowser("user.a", "Browser on Test")).toEqual({ k: "added" });
  const link = tab.ownMac.macLink(machine());
  await until("the Mac opens", () => link.state.k === "open");
  return { actions, link };
}
/** What the other tab's browser tells it after a sign-out in the first one. */
const hears = (tab: typeof Hosted) => tab.session.onElsewhere({ key: tab.account.ACCOUNT_KEY, newValue: local.getItem(tab.account.ACCOUNT_KEY) });

test("the list, a connection and one terminal, over the page's own encrypted client", async () => {
  const { link } = await opened(one);
  const dial = new URL(Socket.circuits[0]!.url);
  expect([dial.protocol, dial.pathname, dial.searchParams.get("as")]).toEqual(["wss:", `/v1/own/machines/${MACHINE}/connect`, "user.a"]);
  expect(Buffer.from(dial.searchParams.get("device")!, "base64url").toString("base64")).toBe(known[0]!);
  expect(link.workspaces).toEqual([{ id: 7, name: "api", terminals: [{ surface: 4, title: "zsh" }] }]);
  const seen: unknown[] = [];
  const view = link.view(4, { cols: 80, rows: 24 }, {
    data: (bytes) => void seen.push(new TextDecoder().decode(bytes)),
    reset: () => void seen.push("reset"),
    grid: (cols, rows) => void seen.push([cols, rows]),
    state: (s) => void seen.push(s),
  });
  await until("the terminal is drawn", () => seen.includes("$ "));
  view.write("ls\r");
  await until("the shell answers", () => seen.includes("ls\r"));
  expect(seen).toEqual(["connecting", "reset", [100, 30], "attached", "$ ", "ls\r"]);
  await view.resize(90, 20);
  view.detach();
  await until("the view is let go", () => commands.some((c) => c.cmd === "detach-attached-view"));
  const sent = commands.filter((c) => /attach|resize|send/.test(String(c.cmd))).map(({ id: _, ...c }) => c);
  expect(sent).toEqual([
    { cmd: "attach-surface", surface: 4, cols: 80, rows: 24 },
    { cmd: "send", surface: 4, bytes: b64("ls\r") },
    { cmd: "resize-attached-view", surface: 4, cols: 90, rows: 20, lease: "lease-1" },
    { cmd: "detach-attached-view", surface: 4, lease: "lease-1" },
  ]);
  expect(faults).toEqual([]);
});

test("the device key cannot be read by a script, and only its public half is sent", async () => {
  await opened(one);
  const key = keys.m.get("user.a")!;
  expect(key.privateKey.extractable).toBe(false);
  for (const format of ["pkcs8", "jwk", "raw"] as const) await expect(crypto.subtle.exportKey(format as "pkcs8", key.privateKey)).rejects.toThrow();
  expect(asked.filter((a) => a.url.startsWith("/v1/own/")).map((a) => [a.method, a.url, a.body])).toEqual([
    ["POST", "/v1/own/device", JSON.stringify({ public_key: known[0], name: "Browser on Test" })],
  ]);
});

test("signing out in one tab ends a circuit that another tab holds, and removes the key and the browser", async () => {
  const first = await opened(one);
  const second = await opened(two);
  const [mine, others] = Socket.circuits as [Socket, Socket];
  expect([mine.readyState, others.readyState]).toEqual([1, 1]);
  const over = first.actions.signOut();
  expect(mine.readyState).toBe(3); // at once, before any answer
  expect(local.getItem(one.account.ACCOUNT_KEY)).toBeNull(); // the other tab is told at once too
  hears(two);
  expect(others.readyState).toBe(3);
  await over;
  expect(keys.m.size).toBe(0);
  const last = asked.filter((a) => a.method === "POST").slice(-2);
  expect(last.map((a) => a.url)).toEqual(["/v1/own/device/revoke", "/auth/sign-out"]);
  expect(last[0]).toMatchObject({ body: JSON.stringify({ public_key: known[0] }), headers: { "x-cmux-web-user": "user.a" } });
  expect(second.link.workspaces).toBeNull();
  expect(await second.link.ask("list-workspaces").catch((e: Error) => e.message)).toBe("disconnected");
  await new Promise((r) => setTimeout(r, 700));
  expect(Socket.circuits).toHaveLength(2); // nobody dials again
});

test("a sign-out keeps no key also when the server does not answer", async () => {
  const { actions } = await opened(one);
  stub("fetch", async () => {
    throw new Error("offline");
  });
  expect(await actions.signOut()).toBe(false);
  expect(keys.m.size).toBe(0);
  expect(Socket.circuits.every((s) => s.readyState === 3)).toBe(true);
});

test("the host's end of a session stops the page: it dials no more, and a session that only ran out keeps the key", async () => {
  const { link } = await opened(one);
  Socket.circuits[0]!.drop(4401);
  await new Promise((r) => setTimeout(r, 700));
  expect(link.state.k).toBe("lost");
  expect(Socket.circuits).toHaveLength(1);
  expect(asked.some((a) => a.url === "/auth/me")).toBe(true);
  one.session.end();
  await new Promise((r) => setTimeout(r, 5));
  expect(keys.m.size).toBe(1);
});

test("right after it was added, the browser waits for the Mac to learn of it, and then opens", async () => {
  let dials = 0;
  // First the host has no route to the Mac for this browser, then the Mac does not know it yet.
  dialed = (s) => (++dials === 1 ? s.drop(1006) : s.serve({ admits: () => dials > 2, command }));
  one.session.begin(ANN, "t1", () => {});
  await one.own.addBrowser("user.a", "Browser");
  const link = one.ownMac.macLink(machine());
  const seen = new Set<string>();
  link.subscribe(() => void seen.add(link.state.k));
  await until("the Mac opens", () => link.state.k === "open", 12_000);
  expect([...seen]).toEqual(["waiting", "open"]);
  expect(dials).toBe(3);
}, 15_000);

test("a Mac with browsers off, and something else in place of the Mac, are told in words", async () => {
  one.session.begin(ANN, "t1", () => {});
  await one.own.addBrowser("user.a", "Browser");
  dialed = (s) => s.serve({ admits: () => true, command, service: '{"ok":false,"reason":"consent_required","error":"signed-in browsers are off"}' });
  const off = one.ownMac.macLink(machine());
  await until("a refusal", () => off.state.k === "refused");
  expect(one.macWords(off.state)).toEqual({ title: "Signed-in browsers are off on this Mac.", text: "Turn them on in cmux on that Mac. This page opens by itself." });
  one.ownMac.closeMacs();
  dialed = serve;
  const other = one.ownMac.macLink({ ...machine(), peer_key: known[0]! });
  await until("another refusal", () => other.state.k === "refused");
  expect(other.state).toMatchObject({ code: "wrong_key" });
  expect(Socket.circuits.at(-1)!.mac!.browser).toBe(""); // it never heard who called
  expect(commands).toEqual([]);
});

test("a dropped connection comes back with its terminal", async () => {
  const { link } = await opened(one);
  const states: string[] = [];
  link.view(4, { cols: 80, rows: 24 }, { data: () => {}, state: (s) => void states.push(s) });
  await until("the terminal is drawn", () => states.includes("attached"));
  Socket.circuits[0]!.drop(1006);
  await until("it is drawn again", () => states.filter((s) => s === "attached").length === 2);
  expect(states).toEqual(["connecting", "attached", "disconnected", "attached"]);
});

/** A chat on the Mac: its records by number, and what the session answers for it. */
function chatting() {
  const records: { id: string; role: string; text: string; created_at: number }[] = [];
  const add = (role: string, text: string, created_at = records.length) => void records.push({ id: String(records.length + 1), role, text, created_at });
  const answers: { send: Record<string, unknown> } = { send: { ok: true, data: { accepted: true } } };
  dialed = (s) =>
    s.serve({
      admits: (browser) => known.includes(browser),
      command: (m, mac) => {
        if (m.cmd === "identify") return mac.say({ id: m.id, ok: true, data: { capabilities: ["cloud_chat_relay.v1"] } });
        if (m.cmd === "mobile-chat-send") {
          commands.push(m);
          return mac.say({ id: m.id, ...answers.send });
        }
        if (m.cmd !== "mobile-chat-history") return command(m, mac);
        commands.push(m);
        if (m.session_id !== "s1") return mac.say({ id: m.id, ok: false, error: "unknown session", error_code: "acpmux_refused" });
        const after = Number(m.after_seq ?? 0);
        const before = Number(m.before_seq ?? Number.POSITIVE_INFINITY);
        const some = records.filter((r) => Number(r.id) > after && Number(r.id) < before);
        const messages = m.after_seq === undefined ? some.slice(-Number(m.limit)) : some.slice(0, Number(m.limit));
        mac.say({ id: m.id, ok: true, data: { session_id: "s1", messages, next_cursor: null } });
      },
    });
  return { add, answers };
}
const texts = (items: { k: string; text?: string; pending?: boolean }[]) => items.map((i) => [i.pending ? "pending" : i.k, i.text]);

test("a chat opens at its newest messages, shows older ones, and follows what is new", async () => {
  const { add } = chatting();
  add("user", "first");
  add("assistant", "one");
  add("user", "second");
  for (let i = 0; i < 1_300; i++) add("assistant", "x");
  const { link } = await opened(one);
  expect(one.ownChats.hasChats(link)).toBe(true);
  const view = new one.ownChats.ChatView(link, "s1", () => {});
  await until("the chat is read", () => view.loaded);
  // Five pages of a long answer hold no prompt, and the rest is one click away.
  expect([view.items.length, view.items[0]!.k, view.more]).toEqual([1, "text", true]);
  await view.older();
  await view.older();
  expect(texts(view.items.slice(0, 3))).toEqual([["user", "first"], ["text", "one"], ["user", "second"]]);
  expect([(view.items[3] as { text: string }).text.length, view.more]).toEqual([1_300, false]);
  add("user", "third");
  add("assistant", "new");
  await view.poll();
  expect(texts(view.items.slice(-2))).toEqual([["user", "third"], ["text", "new"]]);
  view.close();
  expect(commands.find((c) => c.cmd === "mobile-chat-history")).toMatchObject({ session_id: "s1", limit: 200, kinds: ["user_message", "agent_message_chunk"] });
  expect(faults).toEqual([]);
});

test("a prompt shows at once, and becomes the chat's own message; one that is refused or lost is told and not sent again", async () => {
  const { add, answers } = chatting();
  add("user", "hello");
  const { link } = await opened(one);
  const view = new one.ownChats.ChatView(link, "s1", () => {});
  await until("the chat is read", () => view.loaded);
  const sends = () => commands.filter((c) => c.cmd === "mobile-chat-send");
  // The same words as an older message are still a new one.
  const sending = view.send("hello");
  expect(texts(view.items)).toEqual([["user", "hello"], ["pending", "hello"]]);
  await sending;
  expect(sends()).toMatchObject([{ session_id: "s1", text: "hello", prompt_id: expect.stringMatching(/^[A-Za-z0-9_-]{1,128}$/) }]);
  add("user", "hello");
  add("assistant", "hi");
  await until("the chat has it", () => view.items.length === 3 && !texts(view.items).some(([k]) => k === "pending"));
  answers.send = { ok: false, error: "text exceeds 64 KiB", error_code: "bad_request" };
  await view.send("long");
  expect(texts(view.items).slice(-2)).toEqual([["pending", "long"], ["note", "Not sent: text exceeds 64 KiB"]]);
  answers.send = { ok: false, error: "acpmux did not acknowledge the prompt", error_code: "timeout" };
  await view.send("maybe");
  expect(texts(view.items).at(-1)![1]).toContain("It can still appear");
  add("user", "maybe");
  await until("it did appear", () => !texts(view.items).some(([k, t]) => k === "pending" && t === "maybe"));
  Socket.circuits[0]!.drop(1006);
  await view.send("lost");
  expect(texts(view.items).at(-1)![1]).toContain("did not confirm");
  await until("the Mac is back", () => link.state.k === "open" && Socket.circuits.length === 2);
  expect(sends()).toHaveLength(3);
  view.close();
});

test("a chat that the Mac does not have is told in words, and the connection stays", async () => {
  chatting();
  const { link } = await opened(one);
  const view = new one.ownChats.ChatView(link, "gone", () => {});
  await until("it is told", () => view.error !== "");
  expect([view.error, link.state.k, Socket.circuits.length]).toEqual(["This chat is not on this Mac now.", "open", 1]);
  view.close();
});

test("the pieces of an answer are joined, and two sentences around a tool are kept apart", () => {
  const say = (seq: number, text: string, at: number) => ({ seq, role: "assistant" as const, text, at });
  const joined = (...m: ReturnType<typeof say>[]) => one.ownChats.toItems(m).map((i) => (i as { text: string }).text);
  expect(joined(say(1, "Let me ", 0), say(2, "look.", 10), say(9, "Found it.", 5_000))).toEqual(["Let me look.\n\nFound it."]);
  expect(joined(say(1, "v1.", 0), say(2, "2 is", 5_000), say(3, " Out", 9_000))).toEqual(["v1.2 is Out"]);
});

test("the chats of a Mac are listed with their state, each with its address", () => {
  const chats = one.ownChats.readChats({ sessions: [{ id: "a/b", title: "Fix it", state: "waiting", updated_at: 1 }, { title: "no id" }, { id: "c", title: "", state: "running", updated_at: null }] });
  expect(chats).toEqual([{ id: "a/b", title: "Fix it", state: "waiting", at: 1 }, { id: "c", title: "Chat", state: "running", at: null }]);
  const html = one.renderToStaticMarkup(one.createElement(one.ChatRows, { machine: MACHINE, chats }));
  expect(html).toContain(`/app/own/${MACHINE}/chats/a%2Fb`);
  expect(html).toContain("waiting for you");
  expect(html).toContain("working");
});

test("an old sign-in adds nothing: the session ends, the person signs in, and the page goes on by itself once", async () => {
  const actions = one.session.begin(ANN, "t1", () => {});
  stub("location", { origin: ORIGIN, pathname: "/app/own", search: "", replace: (to: string) => void went.push(to) });
  refusal = { status: 403, code: "own.sign_in_again" };
  expect(await one.own.addBrowser("user.a", "Browser")).toEqual({ k: "sign-in" });
  expect(keys.m.size).toBe(0); // the refused key is not kept
  one.own.resumeAfterSignIn("user.a");
  expect(await actions.signInAgain()).toBe(true);
  // The session ends before the person leaves: with it alive, the sign-in would send them straight back.
  expect(asked.at(-1)).toMatchObject({ method: "POST", url: "/auth/sign-out" });
  expect(went).toEqual(["/auth/sign-in?return_to=%2Fapp%2Fown"]);
  // Back, as a new page of the same person. Somebody else who signed in instead goes on with nothing.
  expect(two.own.takeResume("user.b")).toBe(false);
  expect(two.own.takeResume("user.a")).toBe(true);
  expect(two.own.takeResume("user.a")).toBe(false);
});

test("a sign-out that fails leaves the page where it is", async () => {
  const actions = one.session.begin(ANN, "t1", () => {});
  stub("fetch", async () => new Response(null, { status: 503 }));
  expect(await actions.signInAgain()).toBe(false);
  expect(went).toEqual([]);
});

test("a refusal is told, and a browser that was removed elsewhere is offered to be added again", async () => {
  one.session.begin(ANN, "t1", () => {});
  refusal = { status: 409, code: "own.too_many" };
  expect(await one.own.addBrowser("user.a", "Browser")).toEqual({ k: "no", error: "no" });
  refusal = null;
  await one.own.addBrowser("user.a", "Browser");
  const key = keys.m.get("user.a")!;
  const old = { ...key, enrolledAt: Date.now() - 120_000 };
  const row = { public_key: known[0]!, name: "Browser", added_at: 1, last_used_at: null };
  expect(one.own.removedHere(undefined, old)).toBe(false);
  expect(one.own.removedHere([row], old)).toBe(false);
  expect(one.own.removedHere([], old)).toBe(true);
  expect(one.own.removedHere([], key)).toBe(false); // the list may be from before it was added
});

test("the browsers are listed with name and last use, and each can be removed", () => {
  const row = (public_key: string, name: string, last_used_at: number | null) => ({ public_key, name, added_at: Date.now(), last_used_at });
  const html = one.renderToStaticMarkup(
    one.createElement(one.Browsers, { user: "user.a", mine: "k1", browsers: [row("k1", "Browser on Mac", Date.now()), row("k2", "Browser on Linux", null)] }),
  );
  expect(html).toContain("Browser on Mac (this browser)");
  expect(html).toContain("last used ");
  expect(html).toContain("added ");
  expect(html.match(/aria-label="Remove /g)).toHaveLength(2);
});

test("while the platform has the feature off, the page says nothing of it", () => {
  const r = { unavailable: false, loading: false, reload: () => {} };
  expect(one.own.ownOn({ ...r, error: "off", code: "own.off" })).toBe(false);
  expect(one.own.ownOn({ ...r, error: "not found", code: "cloud_web.no_route" })).toBe(false);
  expect(one.own.ownOn({ ...r, unavailable: true })).toBe(false);
  expect(one.own.ownOn({ ...r, error: "retry", code: "own.unavailable" })).toBe(true);
  expect(one.own.ownOn({ ...r, data: { machines: [] } })).toBe(true);
});

test("lines come whole, wherever they are cut", () => {
  const lines = new one.Lines(8);
  const push = (s: string) => lines.push(new TextEncoder().encode(s));
  expect([push("ab"), push("c\n\nde\nf"), push("\n")]).toEqual([[], ["abc", "de"], ["f"]]);
  expect(() => push("123456789")).toThrow("too long");
});
