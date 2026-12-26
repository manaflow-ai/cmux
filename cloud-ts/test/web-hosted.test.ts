import { afterAll, beforeAll, beforeEach, expect, test } from "bun:test";
import { mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { gunzipSync } from "node:zlib";
import type { StoredEvent, ThreadInfo } from "@cloud-ts/protocol";
import type { Capabilities } from "@cloud-ts/protocol/ext/capabilities";
import { buildHosted, CSP, HOSTED_MODE, type HostedFile, refusedByPolicy } from "../apps/web/scripts/build-hosted.ts";
import { readEvents } from "../apps/web/src/events.ts";
import { FIELD_PAD, fieldEdit } from "../apps/web/src/hosted/ghostty/keys.ts";
import { answer, pasted, QueryScanner } from "../apps/web/src/hosted/ghostty/queries.ts";
import { retryMs } from "../apps/web/src/retry.ts";
import type * as Hosted from "./hosted/entry.ts";

// The hosted web app: one origin for the page and the API, a cookie the page cannot read, one
// account and team at a time. The modules are built as the page is built, and run against stubs.
// There is no DOM here: what a browser does with the page is not tested.

const ORIGIN = "https://cloud.example.test";
let files: HostedFile[] = [];
let app: typeof Hosted;
let dir = "";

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
  static OPEN = 1;
  static all: Socket[] = [];
  readyState = 0;
  sent: string[] = [];
  binaryType = "";
  onopen?: () => void;
  onclose?: (e: { code: number }) => void;
  onmessage?: (e: { data: string }) => void;
  url: string;
  constructor(url: string | URL) {
    this.url = String(url);
    Socket.all.push(this);
  }
  send(s: string) {
    this.sent.push(s);
  }
  close() {
    this.readyState = 3;
  }
  say(m: unknown) {
    this.onmessage?.({ data: JSON.stringify(m) });
  }
}

type Asked = { url: string; method: string; headers: Record<string, string>; body?: string };
let asked: Asked[] = [];
let reply: (a: Asked) => Response = () => Response.json({});
let went: string[] = [];
let local: Kept;
let tab: Kept;

const ANN = {
  user: { id: "user.a", email: "ann@example.test", name: "Ann" },
  teams: [
    { id: "t1", name: "One", personal: false },
    { id: "t2", name: "Ann", personal: true },
  ],
  defaultTeam: "t1",
};
const BEN = { user: { id: "user", email: "ben@example.test", name: "Ben" }, teams: [{ id: "t1", name: "One", personal: false }], defaultTeam: "t1" };
const thread = (id: string, title: string): ThreadInfo => ({ id, title, machineId: "m1", sessionId: "s", agent: "claude", model: null, createdAt: 1, lastSeq: 0, status: "idle", marks: {} });
const caps = (patch: Partial<Capabilities["plan"]> = {}): Capabilities => ({
  surface: "x",
  teamId: "t1",
  plan: { cloud: true, enforced: true, upgrade: null, machines: { max: 3, held: 1 }, ...patch },
  sizes: [
    { id: "sm", vcpu: 2, memGiB: 4, diskGiB: 20, allowed: true },
    { id: "lg", vcpu: 8, memGiB: 16, diskGiB: 80, allowed: false },
  ],
  defaultSize: "sm",
  largestSize: "sm",
  harnesses: [],
  caps: { folderBytes: 1, moveBytes: 1 },
  features: {},
  refusalCodes: [],
});

const NAMES = ["fetch", "WebSocket", "localStorage", "sessionStorage", "location", "matchMedia"];
const real = new Map(NAMES.map((k) => [k, Object.getOwnPropertyDescriptor(globalThis, k)]));
const stub = (name: string, value: unknown) => Object.defineProperty(globalThis, name, { value, configurable: true, writable: true });

beforeAll(async () => {
  files = await buildHosted();
  dir = mkdtempSync(join(tmpdir(), "web-hosted-"));
  const r = await Bun.build({ entrypoints: [resolve(import.meta.dir, "hosted/entry.ts")], target: "bun", outdir: dir, ...HOSTED_MODE });
  if (!r.success) throw new Error(r.logs.join("\n"));
  app = (await import(join(dir, "entry.js"))) as typeof Hosted;
}, 60_000);
afterAll(() => {
  if (dir) rmSync(dir, { recursive: true, force: true });
  for (const [k, d] of real) {
    if (d) Object.defineProperty(globalThis, k, d);
    else delete (globalThis as Record<string, unknown>)[k];
  }
});
beforeEach(() => {
  asked = [];
  went = [];
  Socket.all = [];
  reply = lists;
  stub("localStorage", (local = new Kept()));
  stub("sessionStorage", (tab = new Kept()));
  stub("location", { origin: ORIGIN, pathname: "/t/th1", search: "?token=sekret", replace: (to: string) => void went.push(to) });
  stub("matchMedia", () => ({ matches: false }));
  stub("WebSocket", Socket);
  stub("fetch", async (url: string | URL, init: { method?: string; headers?: Record<string, string>; body?: unknown } = {}) => {
    const a: Asked = { url: String(url), method: init.method ?? "GET", headers: { ...init.headers }, ...(typeof init.body === "string" ? { body: init.body } : {}) };
    asked.push(a);
    return reply(a);
  });
});
const lists = (a: Asked) => {
  if (a.method === "POST" && a.url.endsWith("/v1/threads")) return Response.json({ thread: thread("th2", "New") });
  return Response.json(a.url.endsWith("/v1/threads") ? { threads: [thread("th1", "Ann's chat")] } : a.url.endsWith("/v1/machines") ? { machines: [] } : {});
};
const settle = () => new Promise((r) => setTimeout(r, 5));
const everything = () => JSON.stringify([asked, Socket.all.map((s) => [s.url, s.sent]), [...local.m], [...tab.m]]);
const text = (f: HostedFile) => new TextDecoder().decode(f.bytes);
const scripts = () => files.filter((f) => f.path.endsWith(".js")).map(text).join("\n");

// ---------- the build ----------

test("the build is one page and hashed assets that fit the page's policy", async () => {
  const page = files.find((f) => f.path === "index.html")!;
  expect(files.filter((f) => f !== page && !/^assets\/[\w.-]+-[a-z0-9]{8}\.\w+$/.test(f.path)).map((f) => f.path)).toEqual([]);
  const html = text(page);
  expect(await refusedByPolicy(html, files)).toEqual([]);
  expect(CSP).not.toMatch(/script-src[^;]*'unsafe-(inline|eval)'/);
  expect(html).not.toMatch(/https?:\/\//);
  // Ghostty's renderer goes along as a file, and is not in the first script.
  const wasm = files.find((f) => f.path.endsWith(".gz"))!;
  expect(WebAssembly.validate(gunzipSync(wasm.bytes))).toBe(true);
  const entry = files.find((f) => html.includes(`src="/${f.path}"`))!;
  expect(text(entry)).toContain("What should the agent do?");
  expect(text(entry)).not.toContain("webgl2");
  expect(Bun.gzipSync(entry.bytes).length).toBeLessThan(110_000);
  // xterm.js is only there for a browser without WebGL2, and its styles are in the first sheet.
  const sheet = files.find((f) => html.includes(`href="/${f.path}"`))!;
  expect(text(sheet)).toContain(".xterm-viewport");
});

test("the policy check finds what a browser would refuse", async () => {
  const file = (path: string, s: string): HostedFile => ({ path, type: "", bytes: new Uint8Array(new TextEncoder().encode(s)) });
  const odd = [file("assets/a-1.js", 'new Function("x")'), file("assets/a-1.css", "a{background:url(https://x.test/a.png)}")];
  const bad = await refusedByPolicy('<base href="/"><script>1</script><script src="https://x.test/a.js"></script><link href="//x.test/a.css"><b onclick="1"></b>', odd);
  expect(bad).toHaveLength(7);
});

test("no credential code, no preview link and no route the hosted backend lacks is in the build", () => {
  const js = scripts().replaceAll("/v1/knowledge/preview", ""); // a text, not a machine's port
  for (const gone of ["cloud-ts.token", "/v1/tokens", "/v1/teams", "/v1/auth/", "/v1/environments", "/v1/github/connect", "/v1/github/repos", "/preview", "/probe"]) expect([gone, js.includes(gone)]).toEqual([gone, false]);
});

// ---------- who asks ----------

test("the team and the account are on every request and socket, and a credential in the address goes nowhere", async () => {
  app.session.begin(ANN, "t1", () => {});
  app.streamClient();
  await app.http.get("/v1/capabilities");
  app.store().createThread({ prompt: "hi" });
  await settle();
  const api = asked.filter((a) => a.url.includes("/v1/"));
  expect(api.length).toBeGreaterThanOrEqual(4);
  for (const a of api) {
    expect(a.headers["x-cmux-team"]).toBe("t1");
    expect(a.headers["x-cmux-web-user"]).toBe("user.a");
    expect(a.headers.authorization).toBeUndefined();
  }
  expect(Socket.all.map((s) => s.url)).toEqual(["wss://cloud.example.test/v1/live?team=t1&as=user.a", "wss://cloud.example.test/v1/live?team=t1&as=user.a"]);
  expect(everything()).not.toContain("sekret");
  app.session.end();
});

test("downloads, uploads, file watches, shares and the client's bytes name the account too", async () => {
  app.session.begin(ANN, "t1", () => {});
  await settle();
  asked = [];
  await app.http.apiFetch("/v1/machines/m1/files/content?path=a&download=1");
  await app.http.apiFetch("/v1/machines/m1/files/content?path=a&append=1", { method: "PUT", body: new Blob(["x"]) });
  const stop = app.watchEvents("/v1/machines/m1/files/watch?path=a", () => {});
  await app.shares.shareWith("th1", "user_c", "view");
  await app.shares.stopSharing("th1", "user_c");
  stop();
  await new app.CloudClient({ baseUrl: ORIGIN, team: "t1", as: "user.a" }).raw("PUT", "/v1/x", "y");
  expect(asked).toHaveLength(6);
  for (const a of asked) expect(a.headers).toMatchObject({ "x-cmux-team": "t1", "x-cmux-web-user": "user.a" });
  app.session.end();
});

test("no part of the page asks the API past the functions that name the account", () => {
  const src = resolve(import.meta.dir, "../apps/web/src");
  const direct = (readdirSync(src, { recursive: true }) as string[])
    .filter((f) => /\.tsx?$/.test(f) && /\bfetch\(|new (WebSocket|EventSource|XMLHttpRequest)\b|sendBeacon/.test(readFileSync(join(src, f), "utf8").replace(/\/\/.*|\/\*[^]*?\*\//g, "")))
    .sort();
  // account.ts asks /auth only, wasm.ts an asset, session.ts wraps the client's, shares.ts dials with `as`;
  // files.tsx has the local app's EventSource, and the hosted app reads that stream with watchEvents.
  expect(direct).toEqual(["api/http.ts", "files.tsx", "hosted/account.ts", "hosted/ghostty/wasm.ts", "hosted/session.ts", "hosted/shares.ts"]);
  expect(readFileSync(join(src, "files.tsx"), "utf8")).toMatch(/if \(HOSTED\) stop = watchEvents\(url, changed\);\s+else \{\s+const es = new EventSource/);
});

const OTHER = { error: "Another account is signed in.", code: "cloud_web.other_account" };
const rechecks = () => asked.filter((a) => a.url === "/auth/me").length;

test("another account's cookie: many refusals ask once who is signed in, start again once, and show nothing", async () => {
  app.session.begin(ANN, "t1", () => {});
  await settle();
  asked = [];
  reply = (a) => (a.url === "/auth/me" ? Response.json(BEN) : Response.json(OTHER, { status: 409 }));
  let shown = 0;
  const heard = () => void shown++;
  void app.http.get("/v1/projects").then(heard, heard);
  void app.http.post("/v1/threads/th1/prompt", { text: "x" }).then(heard, heard);
  const stop = app.watchEvents("/v1/machines/m1/files/watch?path=a", heard);
  app.store().createThread({ prompt: "hi" });
  await settle();
  await settle();
  expect(rechecks()).toBe(1);
  expect(went).toEqual(["/"]);
  expect(shown).toBe(0);
  expect(asked.filter((a) => a.url.includes("/v1/"))).toHaveLength(4);
  expect(Socket.all.every((s) => s.readyState === 3)).toBe(true);
  stop();
});

test("a refused dial finds the other account, for the live socket, the terminals and a shared chat", async () => {
  for (const which of ["live", "terminals", "shared"]) {
    Socket.all = [];
    went = [];
    reply = lists;
    app.session.begin(ANN, "t1", () => {});
    if (which === "terminals") app.streamClient();
    const chat = which === "shared" ? new app.shares.SharedChat("shr_1", ORIGIN, () => {}, () => 0) : null;
    await settle();
    const dials = Socket.all.length;
    asked = [];
    reply = (a) => (a.url === "/auth/me" ? Response.json(BEN) : Response.json(OTHER, { status: 409 }));
    Socket.all.at(-1)!.onclose?.({ code: 1006 });
    await settle();
    await settle();
    expect([which, rechecks(), went, Socket.all.length]).toEqual([which, 1, ["/"], dials]);
    chat?.close();
  }
});

test("the live socket asks after each refused dial, not only after the first", async () => {
  app.session.begin(ANN, "t1", () => {});
  await settle();
  reply = () => Response.json(ANN);
  Socket.all[0]!.onclose?.({ code: 1006 });
  await settle();
  expect(went).toEqual([]);
  reply = () => Response.json(BEN);
  Socket.all[0]!.onclose?.({ code: 1006 });
  await settle();
  expect(went).toEqual(["/"]);
});

test("a refusal that the sign-in does not explain is an answer, not a loop; another 409 asks nothing", async () => {
  app.session.begin(ANN, "t1", () => {});
  await settle();
  asked = [];
  reply = (a) => (a.url === "/auth/me" ? Response.json(ANN) : Response.json(OTHER, { status: 409 }));
  expect(await app.http.get("/v1/projects")).toMatchObject({ ok: false, status: 409, code: OTHER.code });
  expect(asked.map((a) => a.url)).toEqual(["/v1/projects", "/auth/me"]);
  reply = () => Response.json({ error: "busy", code: "machine.busy" }, { status: 409 });
  expect(await app.http.get("/v1/projects")).toMatchObject({ ok: false, status: 409, error: "busy" });
  expect(rechecks()).toBe(1);
  expect(went).toEqual([]);
  app.session.end();
});

test("a 401 from any request ends the session: sockets close and nothing more is saved", async () => {
  let out = 0;
  app.session.begin(ANN, "t1", () => {
    out++;
    app.session.end();
  });
  await settle();
  reply = () => Response.json({ error: "sign in" }, { status: 401 });
  const r = await app.http.get("/v1/projects");
  expect(r).toMatchObject({ ok: false, unauthorized: true });
  expect(out).toBe(1);
  expect(Socket.all.every((s) => s.readyState === 3)).toBe(true);
  const before = local.length;
  app.scope.localKv.setItem("cloud-ts.lists", "{}");
  expect(local.length).toBe(before);
});

test("a refusal keeps its code", async () => {
  reply = () => Response.json({ error: "no", code: "cloud_plan_required" }, { status: 402 });
  expect(await app.http.get("/v1/x")).toMatchObject({ ok: false, code: "cloud_plan_required", unavailable: false });
});

test("the way back after a sign-in is a path of this origin, without a credential", () => {
  const to = (pathname: string, search = "") => app.account.returnTo({ pathname, search });
  expect(to("/t/th1")).toBe("/t/th1");
  expect(to("/", "?project=p1&token=sekret")).toBe("/?project=p1");
  for (const bad of ["//evil.test/x", "/\\evil.test", "https://evil.test", "", "/a\nb", "/auth/sign-in", "/auth", "/v1/live", `/${"a".repeat(2000)}`]) expect([bad, to(bad)]).toEqual([bad, "/"]);
  expect(app.account.signInUrl({ pathname: "/t/a", search: "?x=1&y=//evil.test" })).toBe(`/auth/sign-in?return_to=${encodeURIComponent("/t/a?x=1&y=%2F%2Fevil.test")}`);
});

test("half an account is no account", async () => {
  for (const j of [null, {}, { user: { id: "" }, teams: [] }, { user: { id: "u" } }]) expect(app.account.readAccount(j)).toBeNull();
  reply = () => new Response("<html>", { status: 200 });
  expect((await app.account.askAccount()).k).toBe("down");
  reply = () => Response.json({}, { status: 401 });
  expect((await app.account.askAccount()).k).toBe("out");
  reply = () => Response.json(ANN);
  expect(await app.account.askAccount()).toEqual({ k: "in", account: ANN });
});

test("a server that does not say who is signed in leaves a reason and three ways on", async () => {
  const shown = async (status: number, body: unknown) => {
    reply = () => Response.json(body, { status });
    const down = await app.account.askAccount();
    if (down.k !== "down") throw new Error(down.k);
    return app.renderToStaticMarkup(app.createElement(app.DownCard, { down, retry: () => {}, signOut: async () => true }));
  };
  const refused = await shown(503, { error: "x", code: "cloud_web.teams_refused" });
  expect(refused).toContain("did not accept this sign-in");
  expect(refused).toContain("503 cloud_web.teams_refused");
  expect(refused).toContain('class="btn primary block" href="/auth/sign-in?return_to=%2Ft%2Fth1"');
  expect(await shown(503, { code: "cloud_web.teams_unavailable" })).toContain("your teams did not load");
  expect(await shown(503, { code: "cloud_web.sign_in_unavailable" })).toContain("could not be checked");
  expect(await shown(500, { code: "constructor" })).toContain("500 constructor");
  for (const html of [refused, await shown(502, null), await shown(200, {})]) for (const way of ["Try again", "Sign in again", "Sign out"]) expect(html).toContain(`>${way}<`);
  reply = () => new Response("<html>", { status: 502 });
  expect(await app.account.askAccount()).toMatchObject({ k: "down", reason: "502" });
  stub("fetch", async () => Promise.reject(new Error("offline")));
  expect(await app.account.askAccount()).toMatchObject({ k: "down", error: expect.stringContaining("Check your connection") });
});

// ---------- what this browser keeps ----------

test("saved data is named by account and team, also when one id starts another", () => {
  const { scope } = app;
  scope.enterScope(null);
  scope.localKv.setItem("cloud-ts.lists", "x");
  expect(local.length).toBe(0);
  scope.enterScope({ user: "user.a", team: "t1" });
  scope.localKv.setItem("cloud-ts.lists", "ann1");
  app.saveDefaults({ ...app.loadDefaults(), model: "opus" });
  for (const other of [
    { user: "user.a", team: "t2" },
    { user: "user", team: "a.t1" },
    { user: "user", team: "t1" },
  ]) {
    scope.enterScope(other);
    expect(scope.localKv.getItem("cloud-ts.lists")).toBeNull();
    expect(app.loadDefaults().model).toBe("");
  }
  scope.enterScope({ user: "user.a", team: "t1" });
  expect(scope.localKv.getItem("cloud-ts.lists")).toBe("ann1");
  expect(scope.userPrefix("user.a").startsWith(scope.userPrefix("user"))).toBe(false);
  scope.enterScope(null);
});

test("another account that signs in finds nothing of the one before, and the old tab leaves", () => {
  local.setItem("other-app", "stays");
  app.session.begin(ANN, "t1", () => {});
  app.scope.localKv.setItem("cloud-ts.lists", "ann");
  app.scope.sessionKv.setItem("cloud-ts.draft.new", "ann's draft");
  app.account.takeOver(BEN, local, tab);
  expect([...local.m]).toEqual([
    ["other-app", "stays"],
    [app.account.ACCOUNT_KEY, "user"],
  ]);
  expect(tab.length).toBe(0);
  app.session.onElsewhere({ key: "unrelated", newValue: "" });
  app.session.onElsewhere({ key: app.account.ACCOUNT_KEY, newValue: "user.a" });
  expect(went).toEqual([]);
  app.session.onElsewhere({ key: app.account.ACCOUNT_KEY, newValue: "user" });
  expect(went).toEqual(["/"]);
  expect(Socket.all.every((s) => s.readyState === 3)).toBe(true);
});

test("a second tab of the same account tells the first one nothing", () => {
  const heard: [string, string | null][] = [];
  // What a browser tells the other tabs: each value that changed, and each that went.
  const kept = new Kept();
  const { setItem, removeItem } = kept;
  kept.setItem = (k, v) => {
    if (kept.getItem(k) !== v) heard.push([k, v]);
    setItem(k, v);
  };
  kept.removeItem = (k) => {
    heard.push([k, null]);
    removeItem(k);
  };
  app.account.takeOver(ANN, kept, new Kept());
  heard.length = 0;
  app.account.takeOver(ANN, kept, new Kept());
  expect(heard).toEqual([]);
  // Another account is one change, never a removal in between.
  app.account.takeOver(BEN, kept, new Kept());
  expect(heard).toEqual([[app.account.ACCOUNT_KEY, BEN.user.id]]);
});

test("an error page of a proxy is not shown as a message", async () => {
  reply = () => new Response("<!doctype html><title>Internal Server Error</title>", { status: 500 });
  expect(await app.http.request("GET", "/v1/machines")).toMatchObject({ ok: false, status: 500, error: "The server answered 500." });
});

test("a tab that finds another account in the cookie, or its team gone, starts again", async () => {
  for (const now of [BEN, { ...ANN, teams: [ANN.teams[1]!] }]) {
    went = [];
    reply = lists;
    app.session.begin(ANN, "t1", () => {});
    await settle();
    reply = () => Response.json(ANN);
    await app.session.recheck(() => {});
    expect(went).toEqual([]);
    reply = () => Response.json(now);
    await app.session.recheck(() => {});
    expect(went).toEqual(["/"]);
  }
});

test("signing out removes lists, transcripts and drafts first, also when the server does not answer", async () => {
  local.setItem("other-app", "stays");
  const s = app.session.begin(ANN, "t1", () => {});
  app.scope.localKv.setItem("cloud-ts.t.th1", "transcript");
  app.scope.sessionKv.setItem("cloud-ts.draft.th1", "draft");
  await settle();
  let left: string[] = [];
  reply = () => {
    left = [...local.m.keys(), ...tab.m.keys()];
    throw new Error("offline");
  };
  expect(await s.signOut()).toBe(false);
  expect(left).toEqual(["other-app"]);
  expect(went).toEqual([]);
  reply = () => new Response(null, { status: 204 });
  expect(await s.signOut()).toBe(true);
  expect(asked.at(-1)).toMatchObject({ url: "/auth/sign-out", method: "POST" });
  expect(went).toEqual(["/"]);
});

test("a session that ran out keeps the drafts; one that was signed out elsewhere does not", () => {
  local.setItem(app.account.ACCOUNT_KEY, "user.a");
  tab.setItem(`${app.scope.userPrefix("user.a")}t1.cloud-ts.draft.new`, "d");
  app.account.signedOut(local, tab);
  expect(tab.length).toBe(1);
  local.removeItem(app.account.ACCOUNT_KEY);
  app.account.signedOut(local, tab);
  expect(tab.length).toBe(0);
});

test("the team is the one chosen here while the person is in it, and a change starts the page again", () => {
  expect(app.account.chosenTeam(ANN, local)).toBe("t1");
  app.session.begin(ANN, "t1", () => {}).switchTeam("t2");
  expect(went).toEqual(["/"]);
  expect(app.account.chosenTeam(ANN, local)).toBe("t2");
  expect(app.account.chosenTeam(BEN, local)).toBe("t1");
  expect(app.account.chosenTeam({ ...ANN, teams: [ANN.teams[0]!] }, local)).toBe("t1");
  expect(app.account.chosenTeam({ ...ANN, teams: [] }, local)).toBeNull();
});

// ---------- what the page offers ----------

const Slot = () => null;
type El = ReturnType<typeof Hosted.createElement>;
const show = (session: ReturnType<typeof Hosted.session.begin>, el: El) =>
  app.renderToStaticMarkup(app.createElement(app.SessionContext, { value: session }, app.createElement(app.SlotsContext, { value: { Terminal: Slot, Files: Slot, Share: app.ShareButton } }, el)));

test("the shell shows this account's chats and teams, and only pages the backend serves", async () => {
  const session = app.session.begin(ANN, "t1", () => {});
  await settle();
  const html = show(session, app.createElement(app.Shell));
  for (const word of ["Ann&#x27;s chat", "Private to you", "Ann (personal)", "Machines", "Settings"]) expect(html).toContain(word);
  // Sharing stays out of sight until the server says that it has it.
  for (const gone of ["/app/environments", "/app/integrations", "/app/sign-in", "API tokens", "Shared with me"]) expect(html).not.toContain(gone);
  const settings = show(session, app.createElement(app.SettingsPage));
  for (const word of ["ann@example.test", "Sign out", "Clear saved chats"]) expect(settings).toContain(word);
  expect(settings).not.toContain("token");
  app.session.end();
});

test("a new chat says why it cannot start", () => {
  const session = app.session.begin(ANN, "t1", () => {});
  const page = (c: Capabilities) => show(session, app.createElement(app.NewChatPage, { caps: c, blocked: app.capabilities.startRefusal(c) }));
  const none = page(caps({ cloud: false }));
  expect(none).toContain("Cloud needs a plan");
  expect(none).toContain("See plans");
  expect(page(caps({ machines: { max: 3, held: 3 } }))).toContain("All machines of the plan are in use");
  const fine = page(caps());
  expect(fine).not.toContain("refusal");
  expect(fine).toContain("LG (not in the plan)");
  expect(app.capabilities.startRefusal(caps({ enforced: false, machines: { max: 3, held: 9 } }))).toBeUndefined();
  expect(app.capabilities.sizeFor(caps(), "lg")).toBe("sm");
  app.session.end();
});

test("a chat says that it is private, and has no Share button while sharing is off", async () => {
  const session = app.session.begin(ANN, "t1", () => {});
  await settle();
  const html = show(session, app.createElement(app.ThreadPage, { params: { id: "th1" } }));
  expect(html).toContain("Private to you");
  expect(html).not.toContain(">Share<");
  app.session.end();
});

// ---------- a chat shared with a teammate ----------

const shared = (access: "view" | "prompt") => ({ id: "shr_1", title: "Theirs", status: "idle", agent: "claude", model: null, createdAt: 1, lastSeq: 2, share: { owner: "user_b", access, sharedAt: 1 } });
const stored = (seq: number, ev: unknown) => ({ seq, ts: 0, ev }) as StoredEvent;
const openShared = () => {
  const session = app.session.begin(ANN, "t1", () => {});
  Socket.all = [];
  const chat = new app.shares.SharedChat("shr_1", ORIGIN, () => {}, () => 0);
  return { session, chat, ws: () => Socket.all.at(-1)! };
};

test("a shared chat is read live, resumes where it was, sends only pings, and is saved nowhere", async () => {
  const { chat, ws } = openShared();
  expect(ws().url).toBe("wss://cloud.example.test/v1/shared/threads/shr_1/live?since=0&team=t1&as=user.a");
  ws().onopen?.();
  ws().say({ op: "snapshot", threadId: "shr_1", thread: shared("view"), events: [stored(1, { t: "user", text: "hello", id: "p1" }), stored(4, { t: "raw", kind: "shared_prompt", data: { promptId: "p1", user: "user_c" } })] });
  ws().say({ op: "event", threadId: "shr_1", e: stored(6, { t: "text", text: "secret words" }) });
  expect(chat.transcript.items).toMatchObject([
    { k: "user", text: "hello", by: "user_c" },
    { k: "text", text: "secret words" },
  ]);
  const first = ws();
  first.onclose?.({ code: 4408 });
  await settle();
  expect(ws()).not.toBe(first);
  expect(ws().url).toContain("since=6");
  expect(ws().url).toContain("as=user.a");
  expect(Socket.all.flatMap((s) => s.sent)).toEqual([]);
  expect(everything()).not.toContain("secret words");
  chat.close();
  app.session.end();
});

const REFUSED = {
  notShared: () => Response.json({ error: "no such chat", code: "cloud_v2.share.not_found" }, { status: 404 }),
  notMember: () => Response.json({ error: "not a member", code: "cloud_team_switching", platform_code: "team.not_member" }, { status: 403 }),
  sso: () => Response.json({ error: "sign in with SSO", code: "not_signed_in", platform_code: "auth.sso_required" }, { status: 403 }),
};

test("a share that ended, or a team that was left, closes for good and leaves nothing on the screen", async () => {
  // 4403 is the reader or the creator out of the team: only the share over HTTP says which.
  for (const [code, state, answer] of [
    [4404, "ended", REFUSED.sso],
    [4403, "left", REFUSED.notMember],
    [4403, "ended", REFUSED.notShared],
  ] as const) {
    const { chat, ws } = openShared();
    reply = answer;
    ws().onopen?.();
    ws().say({ op: "snapshot", threadId: "shr_1", thread: shared("view"), events: [stored(1, { t: "text", text: "x" })] });
    ws().onclose?.({ code });
    await settle();
    expect(Socket.all).toHaveLength(1);
    expect(chat).toMatchObject({ state, thread: null });
    expect(chat.transcript.items).toEqual([]);
    app.session.end();
  }
});

test("an SSO that ran out asks for the sign-in, at a dial and at a message, and does not dial again", async () => {
  for (const at of ["dial", "message"]) {
    const { session, chat, ws } = openShared();
    ws().onopen?.();
    ws().say({ op: "snapshot", threadId: "shr_1", thread: shared("prompt"), events: [stored(1, { t: "text", text: "x" })] });
    reply = REFUSED.sso;
    if (at === "dial") ws().onclose?.({ code: 4403 });
    else expect(await chat.prompt("hello")).toMatchObject({ code: app.shares.SIGN_IN_AGAIN });
    await settle();
    expect(Socket.all).toHaveLength(1);
    expect(chat).toMatchObject({ state: "sign-in", thread: null });
    expect(chat.transcript.items).toEqual([]);
    stub("location", { origin: ORIGIN, pathname: "/s/shr_1", search: "" });
    const html = show(session, app.createElement(app.SignInAgain));
    expect(html).toContain("Sign in again");
    expect(html).toContain('href="/auth/sign-in?return_to=%2Fs%2Fshr_1"');
    app.session.end();
  }
});

test("a socket that is refused without a word asks over HTTP: gone ends it, anything else tries again", async () => {
  const { chat, ws } = openShared();
  reply = () => Response.json({ error: "try again" }, { status: 503 });
  ws().onclose?.({ code: 1006 });
  await settle();
  expect(Socket.all).toHaveLength(2);
  reply = () => Response.json({ error: "not found" }, { status: 404 });
  ws().onclose?.({ code: 1006 });
  await settle();
  expect(Socket.all).toHaveLength(2);
  expect(chat.state).toBe("ended");
  app.session.end();
});

test("a message to a shared chat goes over HTTP, and one that was refused is taken back", async () => {
  const { chat } = openShared();
  reply = () => Response.json({ promptId: "p9" });
  expect(await chat.prompt("run the tests")).toBeUndefined();
  expect(asked.at(-1)).toMatchObject({ method: "POST", url: "/v1/shared/threads/shr_1/prompt", body: '{"text":"run the tests"}' });
  expect(chat.transcript.items).toHaveLength(1);
  reply = () => Response.json({ error: "view only", code: "share.view_only" }, { status: 403 });
  expect(await chat.prompt("no")).toEqual({ error: "view only", code: "share.view_only" });
  expect(chat.transcript.items).toHaveLength(1);
  chat.close();
  app.session.end();
});

test("what waits in a shared chat waits for its owner, with nothing to press", () => {
  const session = app.session.begin(ANN, "t1", () => {});
  const t = app.transcript.emptyTranscript();
  app.transcript.applyAll(t, [stored(1, { t: "permission", id: "a", title: "Run rm?", options: [] }), stored(2, { t: "question", id: "q", message: "Which one?", fields: [] })]);
  const html = show(session, app.createElement(app.Timeline, { items: t.items, working: true, thread: undefined, loading: false, footer: null }));
  expect(html.split("Waiting for the owner")).toHaveLength(3);
  expect(html).not.toContain("<button");
  app.session.end();
});

test("sharing asks for one person and one access, and sending prompts is a clear yes", async () => {
  const session = app.session.begin(ANN, "t1", () => {});
  await app.shares.shareWith("th/1", "user_b", "view");
  expect(asked.at(-1)).toMatchObject({ method: "PUT", url: "/v1/threads/th%2F1/shares/user_b", body: '{"access":"view"}' });
  await app.shares.stopSharing("th1", "user_b");
  expect(asked.at(-1)).toMatchObject({ method: "DELETE", url: "/v1/threads/th1/shares/user_b" });
  const html = show(session, app.createElement(app.ConfirmPrompt, { name: "Ben", pending: false, error: null, onYes: () => {}, onNo: () => {} }));
  for (const words of ["any command on your machine", "your logins and your plan"]) expect(html).toContain(words);
  expect(show(session, app.createElement(app.ShareForm, { thread: "th1" }))).toContain("password or key that the agent printed");
  app.session.end();
});

// ---------- the terminal ----------

const enc = new TextEncoder();
const COLORS = { background: "#272822", foreground: "#fdfff1", cursor: "#c0c1b5" };
const screen = { cols: 80, rows: 24, cursor: { column: 4, row: 2 }, mode: (m: number) => m === 2004 };

test("the terminal answers a program's questions, wherever the output is cut", () => {
  const out = enc.encode("hi\x1b[31m\x1b]0;a title\x07\x1b[6n\x1b]11;?\x1b\\\x1bPq#0\x1b\\é\x1b[?2004$p\x1b[c");
  const want = ["\x1b[3;5R", "\x1b]11;rgb:2727/2828/2222\x1b\\", "\x1b[?2004;1$y", "\x1b[?62;22c"];
  for (let cut = 0; cut <= out.length; cut++) {
    const s = new QueryScanner();
    const found = [...s.scan(out.subarray(0, cut)), ...s.scan(out.subarray(cut))];
    expect(found.map((q) => answer(q, screen, COLORS)).filter(Boolean)).toEqual(want);
  }
  expect(new QueryScanner().scan(enc.encode("ab\x1b[6ncd"))).toEqual([{ end: 6, body: "6n", kind: "csi" }]);
  // What asks nothing gets nothing, and a string a program never ends costs no memory.
  for (const quiet of ["\x1b[0m", "\x1b]52;c;?\x07", "\x1b]10;#fff\x07", "\x1b[?25h", "plain c 6n"]) expect(new QueryScanner().scan(enc.encode(quiet)).map((q) => answer(q, screen, COLORS)).join("")).toBe("");
  const long = new QueryScanner();
  long.scan(enc.encode(`\x1b]52;c;${"A".repeat(100_000)}`));
  expect(long.scan(enc.encode("\x07\x1b[5n")).map((q) => q.body)).toEqual(["5n"]);
});

test("a paste cannot end its own brackets; a phone's Backspace is a key", () => {
  expect(pasted("a\r\nb\n", false)).toBe("a\rb\r");
  expect(pasted("a\x1b[201~rm\x03\tx", true)).toBe("\x1b[200~a[201~rm\tx\x1b[201~");
  expect(fieldEdit(FIELD_PAD.slice(1), "deleteContentBackward")).toEqual({ key: "Backspace" });
  expect(fieldEdit(`${FIELD_PAD}ls`, "insertText")).toEqual({ text: "ls" });
});

// ---------- connections ----------

test("event streams are read across cuts, and a dropped socket waits longer each time", () => {
  expect(readEvents(": beat\n\ndata: a\n\ndata: b\ndata: c\r\n\r\ndata: d")).toEqual({ data: ["a", "b\nc"], rest: "data: d" });
  expect(retryMs(1)).toBeLessThanOrEqual(400);
  expect(retryMs(4)).toBeGreaterThan(1500);
  expect(retryMs(1000)).toBeLessThanOrEqual(18_750);
});

test("a chat is called private only when its share list was read", () => {
  const tag = (count: number | undefined, failed: boolean) => app.renderToStaticMarkup(app.createElement(app.PrivacyTag, { count, failed }));
  expect(tag(undefined, false)).toBe("");
  expect(tag(undefined, true)).toContain("Sharing not known");
  expect(tag(0, false)).toContain("Private to you");
  expect(tag(2, false)).toContain("Shared with 2");
});
