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
  /** Old servers ignore unknown JSON fields and dispatch a prompt immediately. Use a distinct URL for
   * every pinned write, including retries and resumed turns. Never retry it through the legacy route. */
  private async threadPost<T>(suffix: string, body: object, mode?: ThreadInfo["inferenceMode"]): Promise<T> {
    if (mode === undefined) return this.call<T>("POST", `/v1/threads${suffix}`, body);
    try {
      return await this.call<T>("POST", `/v1/pinned/threads${suffix}`, body);
    } catch (e) {
      if (e instanceof CloudError && (e.noRoute || e.refusal?.code === "route.not_found"))
        throw new CloudError(409, "This Cloud server does not support the selected inference mode.", false, { code: "inference.unsupported" });
      throw e;
    }
  }
  createThread(req: CreateThreadRequest) {
    return this.threadPost<{ thread: ThreadInfo }>("", req, req.inferenceMode).then(({ thread }) => {
      if (req.inferenceMode !== undefined && thread?.inferenceMode !== req.inferenceMode)
        throw new CloudError(409, "Cloud did not confirm the selected inference mode.");
      return thread;
    });
  }
  events(id: string, since = 0) {
    return this.call<{ events: StoredEvent[] }>("GET", `/v1/threads/${id}/events?since=${since}`).then((r) => r.events);
  }
  /** Sends a prompt; while a turn runs it is queued, or goes into the turn with `steer`. */
  prompt(id: string, text: string, extra?: { content?: PromptPart[]; steer?: boolean; inferenceMode?: ThreadInfo["inferenceMode"] }) {
    return this.threadPost<{ promptId: string }>(`/${id}/prompt`, { text, ...extra }, extra?.inferenceMode);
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
  harnesses(machineId?: string, size?: MachineSize) {
    const query = machineId
      ? `?machineId=${encodeURIComponent(machineId)}`
      : size
        ? `?size=${encodeURIComponent(size)}`
        : "";
    return this.call<{ harnesses: HarnessInfo[] }>("GET", `/v1/harnesses${query}`).then((r) => r.harnesses);
  }
  /** Change a thread's model, effort, mode or another harness setting mid-thread. */
  configure(id: string, patch: { model?: string; inferenceMode?: ThreadInfo["inferenceMode"]; effort?: string; mode?: string; config?: Record<string, string> }) {
    return this.threadPost(`/${id}/config`, patch, patch.inferenceMode);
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
  live(onMessage: (m: FromControl) => void, onState?: (state: "open" | "closed") => void): LiveSocket {
    return new LiveSocket(this.o, onMessage, onState);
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

export class LiveSocket {
  private ws: WebSocket | null = null;
  private queue: string[] = [];
  private subs = new Map<string, number>(); // threadId -> last seq
  private closed = false;
  private extWaiters = new Map<string, (m: Ext) => void>();

  constructor(
    private readonly o: ClientOpts,
    private readonly onMessage: (m: FromControl) => void,
    /** Told each time the socket opens and each time it closes without `close()`: what rode on it alone (a terminal) is gone. */
    private readonly onState?: (state: "open" | "closed") => void,
  ) {
    this.open();
  }

  private open() {
    const u = liveUrl(this.o);
    const ws = new WebSocket(u);
    this.ws = ws;
    ws.onopen = () => {
      for (const [threadId, since] of this.subs) ws.send(JSON.stringify({ op: "sub", threadId, since } satisfies ToControl));
      for (const q of this.queue.splice(0)) ws.send(q);
      this.onState?.("open");
    };
    ws.onmessage = (e) => {
      const m = JSON.parse(String(e.data)) as FromControl;
      // Only advance seq for threads we are still subscribed to: an in-flight frame arriving after
      // `unsub` must not re-subscribe this thread on the next reconnect.
      if (m.op === "event" && this.subs.has(m.threadId)) this.subs.set(m.threadId, m.e.seq);
      if (m.op === "snapshot" && this.subs.has(m.threadId)) {
        this.subs.set(m.threadId, m.events.at(-1)?.seq ?? m.thread.lastSeq ?? this.subs.get(m.threadId) ?? 0);
      }
      if (m.op === "ext" && m.id && this.extWaiters.has(m.id)) {
        this.extWaiters.get(m.id)!(m);
        this.extWaiters.delete(m.id);
        return;
      }
      this.onMessage(m);
    };
    ws.onclose = () => {
      if (this.closed) return;
      this.onState?.("closed");
      setTimeout(() => this.open(), 300);
    };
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
    this.ws?.close();
  }
}
