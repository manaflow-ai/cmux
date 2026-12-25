#!/usr/bin/env bun
// Serves the web client (mac.html) to this person's own devices: cmux Cloud, and nothing of this Mac.
//
//   bun scripts/mac-bridge.mjs --dist DIR --login you@example.com --device NODE_ID \
//     --origin https://NAME.ts.net:8450 --gate FILE [--port 8450] [--theme GHOSTTY_THEME_FILE] \
//     --cloud HELPER --cloud-state DIR --cloud-layout DIR --cloud-page DIR [--mac-socket PATH] \
//     [--account USER_ID --sign-ins FILE [--tagged-device NODE_ID]]
//
// It listens on loopback only, and `tailscale serve --https=8450 http://127.0.0.1:8450/SECRET` puts
// HTTPS and the caller's identity in front. FILE holds SECRET. access.mjs says who gets in.
//
// Cloud comes through that helper (cloudLink.mjs). --cloud-state keeps the web's own Cloud layout;
// --cloud-layout is where the Mac app keeps its own, only read. --cloud-page holds the app's built web
// pages (scripts/cmux-next/build-pages-web.sh), for the Cloud chat's.
//
// --account also asks for a cmux sign-in as that account (`cmux whoami --json`), on top of the rest
// (signIn.mjs). FILE keeps who is signed in, so a restart does not ask again.
// --tagged-device lets in a machine that has a Tailscale tag in place of a login; only with --account.
//
// --mac-socket joins the page to a running cmux session too. That is a shell on this Mac for whoever
// holds an allowed device, so it is off unless given here; no page can turn it on. Even then the page
// can send only the commands in macState.mjs.
import { readFileSync, statSync } from "node:fs";
import { connect } from "node:net";
import { join, normalize } from "node:path";
import { parseArgs } from "node:util";
import { Devices, refusal, throughGate } from "./access.mjs";
import { CloudLink } from "./cloudLink.mjs";
import { CLOUD_PAGE, CloudPage } from "./cloudPage.mjs";
import { isCloud, withCloud } from "./cloudState.mjs";
import { SignIn } from "./signIn.mjs";
import {
  CHAT_KINDS,
  allowedCommand,
  chatHost,
  diffState,
  parseTheme,
  projectSidebar,
  projectWorkspace,
  replayOf,
} from "./macState.mjs";

const { values: opts } = parseArgs({
  options: {
    "mac-socket": { type: "string" },
    dist: { type: "string" },
    port: { type: "string", default: "8450" },
    login: { type: "string", multiple: true },
    device: { type: "string", multiple: true },
    "tagged-device": { type: "string", multiple: true, default: [] },
    gate: { type: "string" },
    account: { type: "string" },
    "sign-ins": { type: "string" },
    tailscale: { type: "string", default: "tailscale" },
    origin: { type: "string", multiple: true },
    theme: { type: "string" },
    cloud: { type: "string" },
    "cloud-state": { type: "string" },
    "cloud-layout": { type: "string" },
    "cloud-page": { type: "string" },
  },
});
const stop = (reason) => {
  console.error(`mac-bridge: ${reason}`);
  process.exit(2);
};
if (!opts.dist || !opts.login?.length || !opts.device?.length || !opts.origin?.length || !opts.gate)
  stop("--dist, --login, --device, --origin and --gate are required");
if (!opts.cloud && !opts["mac-socket"]) stop("give --cloud, --mac-socket or both");
if (opts.cloud && !(opts["cloud-state"] && opts["cloud-layout"] && opts["cloud-page"]))
  stop("--cloud needs --cloud-state, --cloud-layout and --cloud-page");
if (statSync(opts.gate).mode & 0o077) stop("the --gate file must be readable by its owner only");
const gate = readFileSync(opts.gate, "utf8").trim();
if (!/^[\w-]{32,}$/.test(gate)) stop("the --gate secret must be 32 or more letters and digits");
if (Boolean(opts.account) !== Boolean(opts["sign-ins"])) stop("--account and --sign-ins go together");
if (opts.account && !/^user_[0-9a-f]{20}$/.test(opts.account)) stop("--account is the ID from `cmux whoami --json`");
if (opts["tagged-device"].length && !opts.account) stop("--tagged-device needs --account");
const signIn = opts.account ? new SignIn({ account: opts.account, file: opts["sign-ins"] }) : null;
const access = {
  logins: opts.login.map((login) => login.toLowerCase()),
  devices: opts.device,
  tagged: opts["tagged-device"],
  origins: opts.origin,
};
const devices = new Devices({ tailscale: opts.tailscale, access });
const macSocket = opts["mac-socket"] ?? null;
const CAPABILITIES = ["conversation-tabs-v1", "agent-session-tabs-v1", "page-tabs-v1", "page-tab-route-v1"];
const REFRESH_MS = 700;
const theme = opts.theme ? parseTheme(readFileSync(opts.theme, "utf8")) : null;

/** One JSON-lines connection to the session socket. */
class Session {
  #next = 1;
  #pending = new Map();
  constructor(onEvent, onClose) {
    this.socket = connect(macSocket);
    let chunks = [];
    this.socket.on("data", (data) => {
      let start = 0;
      for (let end = data.indexOf(10); end !== -1; end = data.indexOf(10, start)) {
        chunks.push(data.subarray(start, end));
        const line = Buffer.concat(chunks).toString("utf8");
        chunks = [];
        start = end + 1;
        if (line) this.#receive(JSON.parse(line), onEvent);
      }
      if (start < data.length) chunks.push(data.subarray(start));
    });
    const ended = () => {
      if (this.closed) return;
      this.closed = true;
      for (const { reject } of this.#pending.values()) reject(new Error("cmux session closed"));
      this.#pending.clear();
      onClose?.();
    };
    this.socket.on("error", ended);
    this.socket.on("close", ended);
  }
  #receive(message, onEvent) {
    const waiting = message.id === undefined ? undefined : this.#pending.get(message.id);
    if (!waiting) return onEvent?.(message);
    this.#pending.delete(message.id);
    if (message.ok) waiting.resolve(message.data ?? message.result);
    else {
      const text = typeof message.error === "string" ? message.error : (message.error?.message ?? "refused");
      waiting.reject(Object.assign(new Error(text), { code: message.error_code, cwd: message.data?.cwd }));
    }
  }
  #send(message) {
    if (this.closed) return Promise.reject(new Error("cmux session closed"));
    return new Promise((resolve, reject) => {
      this.#pending.set(message.id, { resolve, reject });
      this.socket.write(`${JSON.stringify(message)}\n`);
    });
  }
  request(body) {
    return this.#send({ id: this.#next++, ...body });
  }
  operation(operation) {
    return this.#send({
      protocol: "cmux.protocol/2",
      type: "request",
      id: `web-${this.#next++}`,
      operation,
      params: { machine: "current", session: "current" },
    });
  }
  hello(device) {
    return this.request({
      cmd: "set-client-info",
      name: "cmux web",
      kind: "web",
      device_kind: device,
      capabilities: CAPABILITIES,
    });
  }
  close() {
    this.socket.end();
    this.socket.destroy();
  }
}

const viewers = new Set();
let cloudTimer = null;
const cloud = opts.cloud
  ? new CloudLink({
      helper: opts.cloud,
      stateDir: opts["cloud-state"],
      macDir: opts["cloud-layout"],
      changed: () => {
        cloudTimer ??= setTimeout(() => {
          cloudTimer = null;
          show();
        }, 40);
      },
    })
  : null;
/** Whether a command or message is about Cloud: its own commands, and the shared ones by number. */
const forCloud = (cmd, args) =>
  cloud !== null &&
  (cmd?.startsWith("cloud-") || [args?.surface, args?.pane, args?.workspace].some((value) => isCloud(value)));
const titles = new Map();
const asked = new Map();
let shared = null;
/** This Mac's own workspaces; none without --mac-socket. */
let mac = macSocket ? null : { workspaces: [], sidebar: { rows: [], elsewhere: 0 } };
let state = null;
let newChatHost = null;
let refreshTimer = null;
let refreshing = false;
let again = false;

/** One watcher for every page; it runs only while a page is open. */
async function watch() {
  // Without the Mac's socket there is nothing here to watch: Cloud tells of its own changes.
  if (!macSocket || shared) return;
  const session = new Session(
    (event) => {
      if (event.event && event.event !== "output") queueRefresh();
    },
    () => {
      if (shared === session) shared = null;
      for (const viewer of viewers) viewer.push({ t: "link", up: false });
      if (viewers.size) setTimeout(() => viewers.size && void watch(), 1500);
    },
  );
  shared = session;
  try {
    await session.hello("browser");
    session.info = await session.request({ cmd: "identify" });
    await session.request({ cmd: "subscribe" });
    await refresh();
    for (const viewer of viewers) viewer.push({ t: "link", up: true, machine: session.info.machine_name });
  } catch (error) {
    console.error("mac-bridge: session", error.message);
    session.close();
  }
}

/** The Mac's state joined with Cloud's, to every page. */
function show() {
  if (!mac) return;
  cloud?.refresh();
  state = cloud
    ? {
        workspaces: [...mac.workspaces, ...cloud.workspaces],
        sidebar: withCloud(mac.sidebar, cloud.workspaces, { ...cloud.link, closed: cloud.closed }),
      }
    : mac;
  state = { ...state, sidebar: { ...state.sidebar, mac: Boolean(macSocket), signedIn: Boolean(signIn) } };
  for (const viewer of viewers) viewer.sync();
}

function queueRefresh() {
  if (refreshing) again = true;
  else refreshTimer ??= setTimeout(refresh, REFRESH_MS);
}

async function refresh() {
  clearTimeout(refreshTimer);
  refreshTimer = null;
  const session = shared;
  if (!session || refreshing) return void (again = refreshing);
  refreshing = true;
  try {
    const [tree, doc] = await Promise.all([
      session.request({ cmd: "list-workspaces" }),
      session.operation("sidebar.get").catch(() => ({ sections: [], items: [] })),
    ]);
    newChatHost = chatHost(tree);
    const workspaces = tree.workspaces.map((workspace) => projectWorkspace(workspace, titles));
    mac = { workspaces, sidebar: projectSidebar(doc, workspaces, session.info.session_id) };
    show();
  } catch (error) {
    if (!session.closed) console.error("mac-bridge: refresh", error.message);
  } finally {
    refreshing = false;
    if (again) {
      again = false;
      queueRefresh();
    }
  }
}

/** A chat tab keeps no title in the tree; ask for it once a minute, only for the workspace on screen. */
async function learnTitles(key) {
  const workspace = state?.workspaces.find((candidate) => candidate.key === key);
  const chats = (workspace?.screens ?? [])
    .flatMap((s) => s.panes.flatMap((p) => p.tabs))
    .filter((tab) => tab.kind === "chat" && tab.here && !tab.cloud);
  const due = chats.filter((tab) => (asked.get(tab.surface) ?? 0) < Date.now() - 60_000);
  if (!due.length) return;
  const session = new Session();
  let learned = false;
  try {
    await session.hello("browser");
    for (const { surface } of due) {
      asked.set(surface, Date.now());
      const page = await session.request({ cmd: "agent-session-observe", surface, limit: 1 }).catch(() => null);
      const title = page?.session?.title ?? page?.session?.name;
      if (typeof title === "string" && title && titles.get(surface) !== title) {
        titles.set(surface, title);
        learned = true;
      }
    }
  } catch {
    // The tab keeps its harness name.
  }
  session.close();
  if (learned) queueRefresh();
}

class Viewer {
  sent = new Map();
  open = new Map();
  constructor(ws, device) {
    this.ws = ws;
    this.device = device;
    if (!macSocket) return;
    this.control = new Session(null, () => ws.close(1011, "session closed"));
    this.ready = this.control.hello(device);
    this.ready.catch(() => undefined);
  }
  push(message) {
    this.ws.send(JSON.stringify(message), true);
  }
  sync() {
    if (!state) return;
    const diff = diffState(this.sent, state);
    if (diff) this.push(diff);
  }
  async receive(message) {
    const { t, surface } = message;
    if (t === "cmd") return forCloud(message.cmd, message.args) ? this.#cloud(message) : this.#command(message);
    if (forCloud(null, { surface })) return cloud.receive(this, message);
    // Everything below is this Mac.
    if (!macSocket) return;
    if (t === "look") return void learnTitles(message.key);
    if (t === "open") return this.#openTerminal(message);
    if (t === "chat") return this.#openChat(message);
    const session = this.open.get(surface);
    if (!session) return;
    const failed = (error) => this.push({ t: "fail", surface, error: error.message });
    if (t === "in" && typeof message.data === "string")
      session
        .request({ cmd: "send", surface, text: message.data, ...(message.paste ? { paste: true } : {}) })
        .catch(failed);
    else if (t === "size" && message.cols > 0 && message.rows > 0)
      session.request({ cmd: "resize-surface", surface, cols: message.cols, rows: message.rows }).catch(failed);
    else if (t === "say" && typeof message.text === "string")
      session
        .request({ cmd: "agent-session-prompt", surface, prompt_id: crypto.randomUUID(), text: message.text })
        .catch((error) => this.push({ t: "fail", surface, error: error.message, text: message.text }));
    else if (t === "stop") session.request({ cmd: "agent-session-cancel", surface }).catch(failed);
    else if (t === "answer")
      session
        .request({
          cmd: "agent-session-permission",
          surface,
          permission_id: message.permission,
          option_id: message.option,
        })
        .catch(failed);
    else if (t === "shut") {
      this.open.delete(surface);
      session.close();
    }
  }
  async #cloud({ id, cmd, args }) {
    try {
      const data = await cloud.command(cmd, args);
      // The page finds the new surface in the state, so that goes first.
      show();
      this.push({ t: "done", id, data });
    } catch (error) {
      this.push({ t: "done", id, error: error.message });
    }
  }
  async #command({ id, cmd, args }) {
    try {
      if (!macSocket) throw new Error("this command is not available on the web");
      await this.ready;
      const body = allowedCommand(cmd, args, newChatHost);
      if (!body) throw new Error("this command is not available on the web");
      // cmux takes a prompt only from a connection attached to the chat.
      const chat = body.cmd === "agent-session-prompt" ? { surface: body.surface } : null;
      if (chat) await this.control.request({ cmd: "agent-session-attach", ...chat, limit: 1, kinds: CHAT_KINDS });
      const data = await this.control.request(body);
      if (chat) await this.control.request({ cmd: "agent-session-detach", ...chat }).catch(() => undefined);
      await refresh();
      this.push({ t: "done", id, data: { surface: data?.surface } });
    } catch (error) {
      this.push({ t: "done", id, error: error.message, code: error.code, cwd: error.cwd });
    }
  }
  #attach(surface, onEvent) {
    this.open.get(surface)?.close();
    const session = new Session(onEvent, () => {
      if (this.open.get(surface) !== session) return;
      this.open.delete(surface);
      this.push({ t: "ended", surface });
    });
    this.open.set(surface, session);
    return session;
  }
  async #openTerminal({ surface, cols, rows }) {
    const session = this.#attach(surface, (event) => {
      const replay = replayOf(event);
      if (replay) this.push({ t: "vt", surface, replay: true, ...replay });
      else if (event.event === "output") this.push({ t: "vt", surface, data: event.data });
      else if (event.event === "overflow" || event.event === "detached") session.close();
    });
    try {
      await session.hello(this.device);
      const size = cols > 0 && rows > 0 ? { cols, rows } : {};
      await session.request({ cmd: "attach-surface", surface, replay_history_rows: 2000, ...size });
    } catch (error) {
      this.push({ t: "fail", surface, error: error.message });
    }
  }
  async #openChat({ surface, before }) {
    try {
      const old = before ? this.open.get(surface) : null;
      const session =
        old ??
        this.#attach(surface, (event) => {
          if (event.event === "agent-session-record") this.push({ t: "record", surface, record: event.record });
          else if (event.event === "agent-session-permission") this.push({ t: "ask", surface, request: event.request });
          else if (event.event === "agent-session-changed") this.push({ t: "changed", surface, change: event.change });
          else if (event.event === "agent-session-closed") session.close();
        });
      if (!old) await session.hello(this.device);
      const page = await session.request({
        cmd: "agent-session-attach",
        surface,
        limit: 500,
        kinds: CHAT_KINDS,
        ...(before ? { before_seq: before } : {}),
      });
      const { title, status, pendingPermissions } = page.session ?? {};
      this.push({
        t: "page",
        surface,
        older: Boolean(before),
        events: page.events,
        more: page.hasMore === true,
        session: { title, status, pendingPermissions },
      });
    } catch (error) {
      this.push({ t: "fail", surface, error: error.message });
    }
  }
  close() {
    cloud?.leave(this);
    for (const session of this.open.values()) session.close();
    this.open.clear();
    this.control?.close();
  }
}

const HEADERS = {
  "Content-Security-Policy":
    "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self'; frame-src 'self'; manifest-src 'self'; frame-ancestors 'none'; base-uri 'none'",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
  "Cross-Origin-Opener-Policy": "same-origin",
  "Cross-Origin-Resource-Policy": "same-origin",
  "Permissions-Policy": "camera=(), microphone=(), geolocation=()",
};

const cloudPage = opts["cloud-page"] ? new CloudPage(opts["cloud-page"]) : null;
async function cloudFile(request, pathname) {
  const found = await cloudPage?.file(pathname);
  if (!found) return null;
  const headers = { ...HEADERS, ...found.headers };
  if (request.headers.get("if-none-match") === found.tag) return new Response(null, { status: 304, headers });
  if (!request.headers.get("accept-encoding")?.includes("gzip")) return new Response(found.body, { headers });
  found.held.small ??= Bun.gzipSync(found.body);
  return new Response(found.held.small, {
    headers: { ...headers, "Content-Encoding": "gzip", Vary: "Accept-Encoding" },
  });
}

async function file(pathname) {
  const relative = normalize(decodeURIComponent(pathname === "/" ? "/mac.html" : pathname));
  if (relative.includes("..") || relative.includes("\0")) return null;
  const found = Bun.file(join(opts.dist, relative));
  if (!(await found.exists())) return null;
  const immutable = relative.startsWith("/assets/");
  return new Response(found, {
    headers: { ...HEADERS, "Cache-Control": immutable ? "private, max-age=31536000, immutable" : "no-cache" },
  });
}

/** Who came and who was refused, for the person to read later. A flood of refusals is one line a second. */
let noted = "";
function note(what) {
  const line = `${new Date().toISOString().slice(0, 19)}Z ${what}`;
  if (line !== noted) console.log(`mac-bridge: ${line}`);
  noted = line;
}

/** What a request gets from the sign-in; null when it may go on to the page. */
async function signInRequest(request, pathname, from, session) {
  const json = ({ state, link, cookie }, status = 200) =>
    Response.json(
      { state, link },
      { status, headers: { ...HEADERS, "Cache-Control": "no-store", ...(cookie ? { "Set-Cookie": cookie } : {}) } },
    );
  const cookie = request.headers.get("cookie");
  if (pathname === "/sign-in/state") return json({ state: session ? "done" : "out" }, session ? 200 : 401);
  if (request.method === "POST" && ["/sign-in/start", "/sign-in/poll", "/sign-out"].includes(pathname)) {
    // Only this page may ask. SameSite does not tell this port from another.
    if (!access.origins.includes(request.headers.get("origin"))) return new Response("not allowed", { status: 403 });
    if (pathname === "/sign-out") {
      const { id, cookie: cleared } = signIn.end(cookie, from.id);
      for (const viewer of viewers) if (id && viewer.ws.data.session === id) viewer.ws.close(4401, "signed out");
      note(`signed out on ${from.name}`);
      return json({ state: "out", cookie: cleared });
    }
    const answer = pathname === "/sign-in/start" ? await signIn.start(from.id) : await signIn.poll(cookie, from.id);
    if (answer.state !== "waiting") note(`sign-in on ${from.name}: ${answer.state}`);
    return json(answer);
  }
  if (session) return null;
  // Signed out: the page that asks, and the scripts, styles and icon of the web client. They hold nothing of anyone's.
  if (request.method === "GET" && pathname === "/") return (await file("/signin.html")) ?? json({ state: "out" }, 401);
  if (request.method === "GET" && /^\/(assets\/[\w.-]+|terminal-icon\.svg)$/.test(pathname)) return null;
  return json({ state: "out" }, 401);
}
// A quiet page is let go too when its sign-in ends.
if (signIn)
  setInterval(() => {
    for (const { ws } of viewers) if (!signIn.alive(ws.data.session)) ws.close(4401, "signed out");
  }, 30_000);

const server = Bun.serve({
  hostname: "127.0.0.1",
  port: Number(opts.port),
  async fetch(request, self) {
    const { headers } = request;
    const upgrade = headers.get("upgrade")?.toLowerCase() === "websocket";
    const pathname = throughGate(new URL(request.url).pathname, gate);
    const asked = {
      host: headers.get("host"),
      login: headers.get("tailscale-user-login"),
      origin: headers.get("origin"),
      upgrade,
    };
    const refused = pathname === null ? "gate" : refusal(asked, access);
    const found = refused ? null : await devices.find(headers.get("x-forwarded-for"));
    // Serve names a login exactly when the device has one.
    const from = found && found.tagged === !asked.login ? found : null;
    if (!from) {
      note(`refused ${refused ?? `device ${headers.get("x-forwarded-for")}`}`);
      return new Response("This device may not use this cmux.\n", { status: 403 });
    }
    const session = signIn?.find(headers.get("cookie"), from.id);
    if (signIn) {
      const answer = await signInRequest(request, pathname, from, session);
      if (answer) return answer;
    }
    if (upgrade && pathname === "/session") {
      const device = /iPhone/.test(headers.get("user-agent") ?? "") ? "iphone" : "browser";
      const joined = self.upgrade(request, { data: { device, from: from.name, session } });
      return joined ? undefined : new Response("upgrade failed", { status: 400 });
    }
    if (request.method !== "GET") return new Response("not allowed", { status: 405 });
    if (pathname.startsWith(CLOUD_PAGE))
      return (await cloudFile(request, pathname)) ?? new Response("not found", { status: 404 });
    return (await file(pathname).catch(() => null)) ?? new Response("not found", { status: 404 });
  },
  websocket: {
    perMessageDeflate: true,
    idleTimeout: 120,
    maxPayloadLength: 1 << 20,
    backpressureLimit: 64 << 20,
    open(ws) {
      note(`opened by ${ws.data.from}`);
      const viewer = new Viewer(ws, ws.data.device);
      ws.data.viewer = viewer;
      viewers.add(viewer);
      if (theme) viewer.push({ t: "theme", theme });
      if (shared?.info) viewer.push({ t: "link", up: true, machine: shared.info.machine_name });
      if (macSocket) viewer.sync();
      else show();
      void watch();
      cloud?.start();
      queueRefresh();
    },
    message(ws, raw) {
      if (signIn && !signIn.alive(ws.data.session)) return ws.close(4401, "signed out");
      try {
        void ws.data.viewer
          .receive(JSON.parse(raw))
          .catch((error) => console.error("mac-bridge: message", error.message));
      } catch {
        ws.close(1003, "bad message");
      }
    },
    close(ws) {
      note(`closed by ${ws.data.from}`);
      viewers.delete(ws.data.viewer);
      ws.data.viewer.close();
      if (!viewers.size) {
        shared?.close();
        shared = null;
        cloud?.stop();
      }
    },
  },
});
console.log(`mac-bridge: http://127.0.0.1:${server.port}`);
