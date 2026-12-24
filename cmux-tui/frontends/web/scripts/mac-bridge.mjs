#!/usr/bin/env bun
// Serves the Mac web client (mac.html) to this person's own tailnet devices and joins it to one
// running cmux session over its Unix socket.
//
//   bun scripts/mac-bridge.mjs --socket PATH --dist DIR --login you@example.com \
//     --origin https://NAME.ts.net:8450 [--port 8450] [--theme GHOSTTY_THEME_FILE] [--acpmux PATH] \
//     [--cloud HELPER --cloud-state DIR --cloud-layout DIR]
//
// It listens on loopback only; `tailscale serve --https=8450 http://127.0.0.1:8450` puts HTTPS and
// the caller's identity in front. Terminals are full shell access, so a request without an allowed
// login is refused, and the page can send only the commands in macState.mjs.
//
// With --acpmux, `/app/` is that acpmux daemon's own browser agent pane, passed through unchanged:
// its token, Host and Origin rules (`websocket.allowedHosts`, `allowedOrigins`) and its email
// sign-in all still hold.
//
// With --cloud, the sidebar gets a Cloud section through that helper (cloudLink.mjs). --cloud-state
// keeps the web's own Cloud layout; --cloud-layout is where the Mac app keeps its own, only read.
import { execFile } from "node:child_process";
import { readFileSync } from "node:fs";
import { connect } from "node:net";
import { join, normalize } from "node:path";
import { parseArgs } from "node:util";
import { CloudLink } from "./cloudLink.mjs";
import { isCloud, withCloud } from "./cloudState.mjs";
import {
  CHAT_KINDS,
  admits,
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
    socket: { type: "string" },
    dist: { type: "string" },
    port: { type: "string", default: "8450" },
    login: { type: "string", multiple: true },
    origin: { type: "string", multiple: true },
    theme: { type: "string" },
    acpmux: { type: "string" },
    cloud: { type: "string" },
    "cloud-state": { type: "string" },
    "cloud-layout": { type: "string" },
  },
});
if (!opts.socket || !opts.dist || !opts.login?.length || !opts.origin?.length) {
  console.error("mac-bridge: --socket, --dist, --login and --origin are required");
  process.exit(2);
}
if (opts.cloud && !(opts["cloud-state"] && opts["cloud-layout"])) {
  console.error("mac-bridge: --cloud needs --cloud-state and --cloud-layout");
  process.exit(2);
}
const access = { logins: opts.login.map((login) => login.toLowerCase()), origins: opts.origin };
const CAPABILITIES = ["conversation-tabs-v1", "agent-session-tabs-v1", "page-tabs-v1", "page-tab-route-v1"];
const REFRESH_MS = 700;
const theme = opts.theme ? parseTheme(readFileSync(opts.theme, "utf8")) : null;

/** One JSON-lines connection to the session socket. */
class Session {
  #next = 1;
  #pending = new Map();
  constructor(onEvent, onClose) {
    this.socket = connect(opts.socket);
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

/** The daemon's browser-pane link, asked each time: a restart moves its port, a rotation its token. */
function paneLink() {
  return new Promise((resolve) => {
    if (!opts.acpmux) return resolve(null);
    execFile(opts.acpmux, ["web", "--app", "--no-open", "--json"], { timeout: 10_000 }, (error, stdout) => {
      try {
        const url = new URL(JSON.parse(stdout).url);
        resolve({ base: url.host, token: new URLSearchParams(url.hash.slice(1)).get("token") });
      } catch {
        console.error("mac-bridge: no acpmux pane link", error?.code ?? "");
        resolve(null);
      }
    });
  });
}
let paneBase = null;
async function paneHost(fresh = false) {
  if (fresh || !paneBase) paneBase = (await paneLink())?.base ?? null;
  return paneBase;
}

/** The pane's big scripts, compressed once: acpmux serves them bare, to its own machine. */
const packed = new Map();
function pack(key, bytes) {
  let small = packed.get(key);
  if (!small) {
    small = Bun.gzipSync(bytes);
    // A new acpmux build names its files anew; only the newest few stay.
    if (packed.size >= 40) packed.delete(packed.keys().next().value);
    packed.set(key, small);
  }
  return small;
}

async function paneFile(request, url) {
  for (const fresh of [false, true]) {
    const base = await paneHost(fresh);
    if (!base) break;
    const answer = await fetch(`http://${base}${url.pathname}${url.search}`, {
      headers: { host: request.headers.get("host") ?? "" },
      redirect: "manual",
    }).catch(() => null);
    if (!answer) continue;
    const headers = new Headers({ "Content-Security-Policy": "frame-ancestors 'self'" });
    for (const name of ["content-type", "cache-control", "referrer-policy", "x-content-type-options"])
      if (answer.headers.has(name)) headers.set(name, answer.headers.get(name));
    // `?h=` is the file's own content hash, so that address never changes what it holds.
    const hashed = answer.ok && url.searchParams.has("h");
    if (hashed) headers.set("cache-control", "private, max-age=31536000, immutable");
    if (!hashed || !request.headers.get("accept-encoding")?.includes("gzip"))
      return new Response(answer.body, { status: answer.status, headers });
    headers.set("content-encoding", "gzip");
    headers.set("vary", "Accept-Encoding");
    return new Response(pack(`${url.pathname}${url.search}`, new Uint8Array(await answer.arrayBuffer())), { headers });
  }
  return new Response("The agent pane is not available.\n", { status: 502 });
}

/** The pane's socket: opened to the daemon first, so its refusal is the browser's refusal. */
async function paneSocket(request, self) {
  const protocols = (request.headers.get("sec-websocket-protocol") ?? "").split(",").map((p) => p.trim());
  const headers = { Host: request.headers.get("host") ?? "", Origin: request.headers.get("origin") ?? "" };
  for (const fresh of [false, true]) {
    const base = await paneHost(fresh);
    if (!base) break;
    const early = [];
    const upstream = new WebSocket(`ws://${base}/app/ws`, { protocols: protocols.filter(Boolean), headers });
    upstream.binaryType = "nodebuffer";
    upstream.onmessage = ({ data }) => early.push(data);
    const opened = await new Promise((resolve) => {
      upstream.onopen = () => resolve(true);
      upstream.onerror = upstream.onclose = () => resolve(false);
    });
    if (!opened) continue;
    const answered = upstream.protocol ? { "Sec-WebSocket-Protocol": upstream.protocol } : {};
    if (self.upgrade(request, { data: { upstream, early }, headers: answered })) return undefined;
    upstream.close();
    return new Response("upgrade failed", { status: 400 });
  }
  return new Response("The agent pane refused this connection.\n", { status: 502 });
}

/** Joins the two ends. A phone too slow for the pane's stream is closed, never given a gap: the
 * pane reconnects and reads what it missed. */
function joinPane(ws) {
  const { upstream, early } = ws.data;
  const down = (data) => {
    if (ws.send(data, true) === 0) ws.close(1013, "too slow");
  };
  for (const data of early.splice(0)) down(data);
  upstream.onmessage = ({ data }) => down(data);
  // 1005, 1006 and 1015 are never sent on the wire.
  upstream.onclose = ({ code }) => ws.close([1005, 1006, 1015].includes(code) || !code ? 1011 : code, "pane closed");
  if (upstream.readyState !== WebSocket.OPEN) ws.close(1011, "pane closed");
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
let mac = null;
let state = null;
let newChatHost = null;
let refreshTimer = null;
let refreshing = false;
let again = false;

/** One watcher for every page; it runs only while a page is open. */
async function watch() {
  if (shared) return;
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
    if (t === "look") return void learnTitles(message.key);
    if (t === "open") return this.#openTerminal(message);
    if (t === "chat") return this.#openChat(message);
    if (t === "pane") {
      const link = await paneLink();
      return void this.push({ t: "pane", token: link?.token ?? null });
    }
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
    this.control.close();
  }
}

const HEADERS = {
  "Content-Security-Policy":
    "default-src 'none'; script-src 'self' 'wasm-unsafe-eval'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; font-src 'self'; connect-src 'self'; frame-src 'self'; manifest-src 'self'; frame-ancestors 'none'; base-uri 'none'",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
};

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

const server = Bun.serve({
  hostname: "127.0.0.1",
  port: Number(opts.port),
  async fetch(request, self) {
    const upgrade = request.headers.get("upgrade")?.toLowerCase() === "websocket";
    const login = request.headers.get("tailscale-user-login");
    if (!admits({ login, origin: request.headers.get("origin"), upgrade }, access))
      return new Response("This cmux belongs to another Tailscale account.\n", { status: 403 });
    const url = new URL(request.url);
    const { pathname } = url;
    if (upgrade && pathname === "/app/ws") return paneSocket(request, self);
    if (upgrade && pathname === "/session") {
      const device = /iPhone/.test(request.headers.get("user-agent") ?? "") ? "iphone" : "browser";
      return self.upgrade(request, { data: { device } }) ? undefined : new Response("upgrade failed", { status: 400 });
    }
    if (request.method !== "GET") return new Response("not allowed", { status: 405 });
    if (pathname.startsWith("/app/")) return paneFile(request, url);
    return (await file(pathname).catch(() => null)) ?? new Response("not found", { status: 404 });
  },
  websocket: {
    perMessageDeflate: true,
    idleTimeout: 120,
    // The agent pane sends a prompt with its images in one frame (acpmux `WS_MAX_MESSAGE_BYTES`).
    maxPayloadLength: 64 << 20,
    backpressureLimit: 64 << 20,
    open(ws) {
      if (ws.data.upstream) return joinPane(ws);
      const viewer = new Viewer(ws, ws.data.device);
      ws.data.viewer = viewer;
      viewers.add(viewer);
      if (theme) viewer.push({ t: "theme", theme });
      if (shared?.info) viewer.push({ t: "link", up: true, machine: shared.info.machine_name });
      viewer.sync();
      void watch();
      cloud?.start();
      queueRefresh();
    },
    message(ws, raw) {
      if (ws.data.upstream) {
        if (ws.data.upstream.readyState === WebSocket.OPEN) ws.data.upstream.send(raw);
        return;
      }
      if (raw.length > 1 << 20) return ws.close(1009, "too big");
      try {
        void ws.data.viewer
          .receive(JSON.parse(raw))
          .catch((error) => console.error("mac-bridge: message", error.message));
      } catch {
        ws.close(1003, "bad message");
      }
    },
    close(ws) {
      if (ws.data.upstream) return ws.data.upstream.close();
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
