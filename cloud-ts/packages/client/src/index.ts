import type {
  CreateThreadRequest,
  Ext,
  FromControl,
  MachineInfo,
  MachineSize,
  StoredEvent,
  ThreadInfo,
  ToControl,
  HarnessInfo,
  PromptPart,
} from "@cloud-ts/protocol";

// The client SDK shared by the web app, the CLI/MCP and the cmux integration. Runtime-neutral
// (fetch + WebSocket). Area-specific calls go through `call` / `ext` with their own types.

export type ClientOpts = {
  baseUrl: string;
  /** An API token (cmux_pat_...), an identity provider's JWT, or the control plane's own token. */
  token?: string;
  /** The team to act in (id or the provider's id), for a credential that is not bound to one. */
  team?: string;
  /** A tagged dev build's data space (`dev:<slug>`): sent as `x-cmux-build-space`, and `?space=` on a socket. */
  space?: string;
  fetch?: typeof fetch;
};

/**
 * The socket URL of `path` with who asks in its query, as a browser cannot set headers on an
 * upgrade: `?token=`, `?team=` and `?space=` (the hosted backend reads exactly these).
 */
export function liveUrl(o: Pick<ClientOpts, "baseUrl" | "token" | "team" | "space">, path = "/v1/live"): URL {
  // Appended, never resolved: the base may be an origin with a path before `/v1` (the hosted backend's mount).
  const u = new URL(`${o.baseUrl.replace(/\/+$/, "").replace(/^http/, "ws")}${path}`);
  if (o.token) u.searchParams.set("token", o.token);
  if (o.team) u.searchParams.set("team", o.team);
  if (o.space) u.searchParams.set("space", o.space);
  return u;
}

/**
 * Return synchronously from a live handler when a snapshot or event could not
 * be applied. Other return values (including void) accept the frame as usual.
 */
export const KEEP_CURSOR = Symbol("keep live subscription cursor");

export class CloudClient {
  constructor(readonly o: ClientOpts) {}

  private headers(): Record<string, string> {
    const h: Record<string, string> = { "content-type": "application/json" };
    if (this.o.token) h.authorization = `Bearer ${this.o.token}`;
    if (this.o.team) h["x-cmux-team"] = this.o.team;
    if (this.o.space) h["x-cmux-build-space"] = this.o.space;
    return h;
  }

  /** Any HTTP route: `call("POST", "/v1/machines/m_1/pause")`. `extra`: headers for this call only. Throws on a non-2xx answer. */
  async call<T = unknown>(method: string, path: string, body?: unknown, extra?: Record<string, string>): Promise<T> {
    const r = await (this.o.fetch ?? fetch)(`${this.o.baseUrl}${path}`, {
      method,
      headers: extra ? { ...this.headers(), ...extra } : this.headers(),
      body: body === undefined ? undefined : JSON.stringify(body),
    });
    const j = (await r.json().catch(() => null)) as (T & { error?: string; code?: unknown; details?: unknown }) | null;
    // The server answers a route it has with JSON, also when a record is missing; only a path it
    // does not know answers 404 with plain text.
    if (!r.ok) throw new CloudError(r.status, j?.error ?? r.statusText, (r.status === 404 || r.status === 405) && j === null, refusalOf(j));
    return (j ?? {}) as T;
  }

  /** A route whose request or answer body is bytes, not JSON (file contents). Throws on a non-2xx answer. */
  async raw(method: string, path: string, body?: Uint8Array | string): Promise<Response> {
    const h: Record<string, string> = {};
    if (this.o.token) h.authorization = `Bearer ${this.o.token}`;
    if (this.o.team) h["x-cmux-team"] = this.o.team;
    if (this.o.space) h["x-cmux-build-space"] = this.o.space;
    const r = await (this.o.fetch ?? fetch)(`${this.o.baseUrl}${path}`, { method, headers: h, body: body as BodyInit | undefined });
    if (r.ok) return r;
    const j = (await r.json().catch(() => null)) as { error?: string; code?: unknown; details?: unknown } | null;
    throw new CloudError(r.status, j?.error ?? r.statusText, (r.status === 404 || r.status === 405) && j === null, refusalOf(j));
  }

  machines() {
    return this.call<{ machines: MachineInfo[] }>("GET", "/v1/machines").then((r) => r.machines);
  }
  createMachine(size: MachineSize = "sm", name?: string) {
    return this.call<{ machine: MachineInfo }>("POST", "/v1/machines", { size, name }).then((r) => r.machine);
  }
  machineAction(id: string, action: "pause" | "resume" | "delete" | "snapshot", body?: unknown) {
    return this.call("POST", `/v1/machines/${id}/${action}`, body);
  }
  exec(id: string, cmd: string[], cwd?: string) {
    return this.call<{ code: number | null; stdout: string; stderr: string }>("POST", `/v1/machines/${id}/exec`, { cmd, cwd });
  }
  threads() {
    return this.call<{ threads: ThreadInfo[] }>("GET", "/v1/threads").then((r) => r.threads);
  }
  thread(id: string) {
    return this.call<{ thread: ThreadInfo }>("GET", `/v1/threads/${id}`).then((r) => r.thread);
  }
  createThread(req: CreateThreadRequest) {
    return this.call<{ thread: ThreadInfo }>("POST", "/v1/threads", req).then((r) => r.thread);
  }
  events(id: string, since = 0) {
    return this.call<{ events: StoredEvent[] }>("GET", `/v1/threads/${id}/events?since=${since}`).then((r) => r.events);
  }
  /** Sends a prompt; while a turn runs it is queued, or goes into the turn with `steer`. */
  prompt(id: string, text: string, extra?: { content?: PromptPart[]; steer?: boolean; submissionId?: string }) {
    // Reuse submissionId only for retries of one send. replayFrom is its existing user event.
    return this.call<{ promptId: string; replayFrom?: number }>("POST", `/v1/threads/${id}/prompt`, { text, ...extra });
  }
  cancel(id: string) {
    return this.call("POST", `/v1/threads/${id}/cancel`);
  }
  /** The person is writing this chat's next prompt: a sleeping machine is woken now. Answers at once. */
  wake(id: string) {
    return this.call<{ machineId?: string; asked: boolean }>("POST", `/v1/threads/${id}/wake`);
  }
  /** Removes a chat and its log for good (its machine stays). Refused while it starts or runs. */
  deleteThread(id: string) {
    return this.call("DELETE", `/v1/threads/${id}`);
  }
  /** Every harness with its pickers (models, efforts, modes) and slash commands, as machines report them. */
  harnesses(machineId?: string, size?: MachineSize, draftKind?: "workspace") {
    // A workspace draft still reads the whole catalog. A machineId would narrow it to one machine.
    const query = machineId
      ? `?machineId=${encodeURIComponent(machineId)}`
      : size
        ? `?size=${encodeURIComponent(size)}`
        : "";
    const marker = !machineId && draftKind === "workspace" ? `${query ? "&" : "?"}draftKind=workspace` : "";
    return this.call<{ harnesses: HarnessInfo[] }>("GET", `/v1/harnesses${query}${marker}`).then((r) => r.harnesses);
  }
  /** Change a thread's model, effort, mode or another harness setting mid-thread. */
  configure(id: string, patch: { model?: string; effort?: string; mode?: string; config?: Record<string, string> }) {
    return this.call("POST", `/v1/threads/${id}/config`, patch);
  }
  unqueue(id: string, promptId: string) {
    return this.call("POST", `/v1/threads/${id}/unqueue`, { promptId });
  }
  answerPermission(id: string, requestId: string, optionId: string) {
    return this.call("POST", `/v1/threads/${id}/permission`, { requestId, optionId });
  }
  answerQuestion(id: string, requestId: string, action: "accept" | "decline" | "cancel", content?: Record<string, unknown>) {
    return this.call("POST", `/v1/threads/${id}/answer`, { requestId, action, content });
  }

  /** One live socket; reconnects and re-subscribes with `since` so nothing is lost. */
  live(onMessage: (m: FromControl) => unknown, onState?: (state: "open" | "closed") => void, watch?: LineWatch): LiveSocket {
    return new LiveSocket(this.o, onMessage, onState, watch);
  }
}

export class CloudError extends Error {
  constructor(
    readonly status: number,
    message: string,
    /** True when the server has no such route at all (a feature it lacks), not a missing record. */
    readonly noRoute = false,
    /** The refusal's code and details when the server named one (a plan gate; protocol ext/plan.ts). */
    readonly refusal?: { code: string; details?: Record<string, unknown> },
  ) {
    super(message);
  }
}

/** The code and details of an error body that names a refusal, else nothing. */
function refusalOf(j: { code?: unknown; details?: unknown } | null): { code: string; details?: Record<string, unknown> } | undefined {
  if (!j || typeof j.code !== "string" || !j.code) return undefined;
  const d = j.details;
  return { code: j.code, ...(d && typeof d === "object" && !Array.isArray(d) ? { details: d as Record<string, unknown> } : {}) };
}

/** What was sent and got no answer for this long: the socket is taken for silent, and a second one is opened beside it. */
export const LINE_SILENT_MS = 2_000;
/**
 * A silent socket is not replaced before this long without an answer, even when the second one is open: lost packets
 * stall a living connection for seconds, and cutting it then loses what is under way. Keys wait here meanwhile, so the
 * wait costs no text.
 */
export const LINE_LOST_MS = 10_000;
/**
 * How often the socket is asked while nothing else is expected of it. Somebody who only reads along sends nothing, and
 * a dead connection then looks like a quiet program, for as long as they look at it.
 */
export const LINE_IDLE_MS = 30_000;
/** How long a second socket may take to open before another is tried; twice as long each time, up to eight times as long. */
const SPARE_OPEN_MS = 5_000;
/** The silent socket is let go this long after the second one took over: by then what moved over has its new place. */
const SILENT_LINGER_MS = 10_000;

/** Bun's socket: it sends the protocol's own pings, which a browser's socket cannot. */
type PingSocket = WebSocket & { ping?: () => void; terminate?: () => void };

/**
 * Watches the socket: at once when something is expected of it (`LiveSocket.expect`: a terminal's keys), and every
 * `LINE_IDLE_MS`. A connection that dies without a word (another Wi-Fi, a lid closed) takes what is sent on it and says
 * nothing for minutes, or for ever if nothing is sent.
 */
export type LineWatch = {
  /** True once the socket is silent, until it answers after all or another one took its place (told as closed, open). */
  onSilent(silent: boolean): void;
  /** For tests: sockets and time of their own. */
  socket?: (url: URL) => WebSocket;
  after?: (ms: number, fn: () => void) => () => void;
};

const realAfter = (ms: number, fn: () => void) => {
  const t = setTimeout(fn, ms);
  return () => clearTimeout(t);
};

export class LiveSocket {
  /** Set while an answer is awaited: ends the wait. */
  private awaited: (() => void) | undefined;
  /** The far end has answered a ping once, on this socket or an earlier one: only then does silence say anything. */
  private answers = false;
  private silent = false;
  /** The silent socket has had its time (`LINE_LOST_MS`): the second one may take over, or does once it opens. */
  private lost = false;
  private take: (() => void) | undefined;
  private stopGrace: (() => void) | undefined;
  private stopIdle: (() => void) | undefined;
  private spare: { ws: WebSocket; stop: () => void } | undefined;
  private readonly after: (ms: number, fn: () => void) => () => void;

  private ws: WebSocket | null = null;
  private queue: string[] = [];
  private subs = new Map<string, number>(); // threadId -> last seq
  private closed = false;
  private extWaiters = new Map<string, (m: Ext) => void>();

  constructor(
    private readonly o: ClientOpts,
    private readonly onMessage: (m: FromControl) => unknown,
    /** Told each time the socket opens and each time it closes without `close()`: what rode on it alone (a terminal) is gone. */
    private readonly onState?: (state: "open" | "closed") => void,
    private readonly watch?: LineWatch,
  ) {
    this.after = watch?.after ?? realAfter;
    this.open();
  }

  private dial(): WebSocket {
    const u = liveUrl(this.o);
    return this.watch?.socket?.(u) ?? new WebSocket(u);
  }

  private open(ws = this.dial()) {
    this.ws = ws;
    if (this.watch) (ws as unknown as EventTarget).addEventListener?.("pong", () => this.heard(ws, true));
    const repairing = new Set<string>();
    const opened = () => {
      if (ws !== this.ws || this.closed) return;
      for (const [threadId, since] of this.subs) ws.send(JSON.stringify({ op: "sub", threadId, since } satisfies ToControl));
      for (const q of this.queue.splice(0)) ws.send(q);
      this.onState?.("open");
      this.expect();
      this.askWhileIdle();
    };
    ws.onopen = opened;
    ws.onmessage = (e) => {
      if (ws !== this.ws || this.closed) return;
      this.heard(ws);
      const m = JSON.parse(String(e.data)) as FromControl;
      // Only advance seq for threads we are still subscribed to: an in-flight frame arriving after
      // `unsub` must not re-subscribe this thread on the next reconnect.
      // A rewind can repeat text: a snapshot compacts adjacent deltas under their final seq.
      if (m.op === "event" || m.op === "snapshot") {
        const since = this.subs.get(m.threadId);
        // Only snapshots are compacted. If the live tail jumps, let Control replay
        // the whole missing range before applying any more deltas for this thread.
        if (m.op === "snapshot" || since === undefined) repairing.delete(m.threadId);
        else if (repairing.has(m.threadId)) return;
        else if (m.e.seq > since + 1) {
          repairing.add(m.threadId);
          ws.send(JSON.stringify({ op: "sub", threadId: m.threadId, since } satisfies ToControl));
          return;
        }
        const seq = m.op === "event" ? m.e.seq : m.events.at(-1)?.seq;
        // Only resume past what the consumer applied. It can also unsubscribe
        // or change its cursor while handling the message.
        if (this.onMessage(m) === KEEP_CURSOR) return;
        if (since !== undefined && seq !== undefined && seq > since && this.subs.get(m.threadId) === since)
          this.subs.set(m.threadId, seq);
        return;
      }
      if (m.op === "ext" && m.id && this.extWaiters.has(m.id)) {
        this.extWaiters.get(m.id)!(m);
        this.extWaiters.delete(m.id);
        return;
      }
      this.onMessage(m);
    };
    ws.onclose = () => {
      if (ws !== this.ws || this.closed) return;
      this.ws = null;
      this.settle();
      this.stopIdle?.();
      this.onState?.("closed");
      this.after(300, () => {
        if (!this.closed) this.open();
      });
    };
    // The second socket of a silent one is open already.
    if (ws.readyState === WebSocket.OPEN) opened();
  }

  /**
   * An answer is expected now. The socket is asked with the protocol's own ping, which the far end's WebSocket layer
   * answers by itself: no code of the control plane runs for it, and no machine hears of it. One question at a time.
   */
  expect() {
    const ws = this.ws as PingSocket | null;
    if (!this.watch || this.awaited || this.silent || this.closed || typeof ws?.ping !== "function" || ws.readyState !== WebSocket.OPEN) return;
    ws.ping();
    this.awaited = this.after(LINE_SILENT_MS, () => {
      this.awaited = undefined;
      // Never answered one: something on the way does not pass pings on, and its silence means nothing.
      if (!this.answers || this.closed) return;
      this.silent = true;
      this.watch?.onSilent(true);
      this.stopGrace = this.after(LINE_LOST_MS - LINE_SILENT_MS, () => {
        this.lost = true;
        this.take?.();
      });
      this.openSpare(SPARE_OPEN_MS);
    });
  }

  private askWhileIdle() {
    this.stopIdle?.();
    if (!this.watch) return;
    this.stopIdle = this.after(LINE_IDLE_MS, () => {
      this.expect();
      this.askWhileIdle();
    });
  }

  private heard(ws: WebSocket, pong = false) {
    if (ws !== this.ws) return;
    if (pong) this.answers = true;
    const was = this.silent;
    this.settle();
    // Slow, not dead: it stays, and the second one goes. What is still under way on it arrives.
    if (was) this.watch?.onSilent(false);
  }

  /** Nothing is awaited any more, and no second socket. */
  private settle() {
    this.awaited?.();
    this.awaited = undefined;
    this.silent = this.lost = false;
    this.stopGrace?.();
    this.stopGrace = this.take = undefined;
    const spare = this.spare;
    this.spare = undefined;
    spare?.stop();
    if (spare) this.drop(spare.ws);
  }

  private drop(ws: WebSocket) {
    ws.onopen = ws.onmessage = ws.onclose = null;
    // Bun: ends it without waiting for the far end's goodbye, which a dead line never brings.
    const end = (ws as PingSocket).terminate;
    if (end) end.call(ws);
    else ws.close();
  }

  /**
   * A second socket beside the silent one, which stays until this one is open: opening takes several times as long as
   * an answer, so a socket that is only slow has answered by then and is kept. Cutting it at once would lose what is
   * under way on it, and would trade a short outage it survives for a new connection.
   */
  private openSpare(within: number) {
    const ws = this.dial();
    const again = () => {
      if (this.spare?.ws !== ws) return;
      this.spare.stop();
      this.drop(ws);
      this.spare = undefined;
      this.openSpare(Math.min(within * 2, SPARE_OPEN_MS * 8));
    };
    this.spare = { ws, stop: this.after(within, again) };
    ws.onclose = () => {
      if (this.spare?.ws !== ws) return;
      this.take = undefined;
      this.spare.stop();
      this.spare.stop = this.after(1_000, again);
    };
    const take = () => {
      if (this.spare?.ws !== ws || this.closed) return;
      this.spare = undefined;
      const old = this.ws;
      this.settle();
      if (old) {
        old.onopen = old.onmessage = old.onclose = null;
        // Not at once: the far end may still hear the old one end, and must know the terminal's new place before that.
        this.after(SILENT_LINGER_MS, () => this.drop(old));
      }
      this.onState?.("closed");
      this.open(ws);
    };
    ws.onopen = () => {
      if (this.spare?.ws !== ws) return;
      this.spare.stop();
      if (this.lost) take();
      else this.take = take;
    };
  }

  /** Whether a write can go onto this socket now, rather than queue for a new one. */
  get connected(): boolean {
    return !this.closed && this.ws?.readyState === WebSocket.OPEN;
  }

  send(m: ToControl) {
    if (m.op === "sub") this.subs.set(m.threadId, m.since ?? this.subs.get(m.threadId) ?? 0);
    if (m.op === "unsub") this.subs.delete(m.threadId);
    const s = JSON.stringify(m);
    if (this.ws?.readyState === WebSocket.OPEN) this.ws.send(s);
    // A sub made before the socket opened goes out from `subs` on open; queueing it too
    // would subscribe twice and deliver the snapshot twice. An unsub before open already removed
    // the thread from `subs`, so nothing needs to be queued.
    else if (m.op !== "sub" && m.op !== "unsub") this.queue.push(s);
  }

  /** Ext request over the socket, resolved by the reply with the same id. */
  ext<T = unknown>(ns: string, type: string, body?: unknown): Promise<T> {
    const id = `c${Math.random().toString(36).slice(2)}`;
    return new Promise<T>((res) => {
      this.extWaiters.set(id, (m) => res(m.body as T));
      this.send({ op: "ext", ns, type, id, body });
    });
  }

  close() {
    this.closed = true;
    this.settle();
    this.stopIdle?.();
    this.ws?.close();
  }
}
