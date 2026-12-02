import type {
  AgentKind,
  ChatEvent,
  CreateThreadRequest,
  Effort,
  FromControl,
  MachineInfo,
  MachineSize,
  PermissionMode,
  Principal,
  StoredEvent,
  ThreadInfo,
  ToControl,
} from "@cloud-ts/protocol";
import { CloudClient, CloudError } from "./index.ts";

// The operations behind both the CLI (apps/cli) and the MCP tools (mcp.ts): one function per
// verb, plain JSON in and out (snake_case keys, like the current Cloud's answers), so a command
// and its tool never differ. Runtime-neutral: fetch + WebSocket only.

/** Process exit codes of the CLI, and the `exit` of every OpError. Stable: scripts rely on them. */
export const EXIT = {
  ok: 0,
  failed: 1, // refused by the server, or the turn failed
  usage: 2, // bad arguments, or the agent waits on a permission
  timeout: 3, // --timeout passed
  auth: 4, // not signed in, or the token was refused
  notFound: 5, // no such machine, chat or snapshot
  unavailable: 6, // this server does not have the route yet
  unreachable: 7, // the server did not answer
} as const;

/** A waiting op's answer: the JSON to print plus the exit code it maps to. */
export type OpResult = Record<string, unknown> & { exit: number };

export class OpError extends Error {
  constructor(
    readonly code: string,
    message: string,
    readonly exit: number = EXIT.failed,
    readonly details?: unknown,
  ) {
    super(message);
  }
}

export const SIZE_NAMES: Record<string, MachineSize> = {
  sm: "sm",
  small: "sm",
  md: "md",
  medium: "md",
  lg: "lg",
  large: "lg",
  xl: "xl",
  xlarge: "xl",
  "2xl": "2xl",
  "2xlarge": "2xl",
};
const AGENTS = ["claude", "codex", "echo"] as const;
const EFFORTS = ["low", "medium", "high", "xhigh", "max"] as const;
const MODES = ["default", "acceptEdits", "plan", "bypassPermissions"] as const;

export type TurnState = "starting" | "ready" | "running" | "permission_waiting" | "ended" | "failed";

export type OpsOpts = {
  /** The longest a waiting op may hold its caller, whatever it asks for (an HTTP MCP server caps it). */
  maxWaitMs?: number;
  /** "ws": the live socket (falls back to polling when it drops). "poll": HTTP only. */
  watch?: "ws" | "poll";
  /** Sends one live-socket message; default opens /v1/live with the client's token. */
  sendLive?: (m: ToControl) => Promise<void>;
};

export type MachineView = ReturnType<typeof machineView>;
export function machineView(m: MachineInfo) {
  return {
    machine_id: m.id,
    name: m.name,
    size: m.size,
    state: m.state,
    driver: m.driver,
    pooled: m.pooled,
    keep: m.keep ?? false,
    idle_pause_ms: m.idlePauseMs ?? null,
    ttl_at: m.ttlAt ?? null,
    environment_id: m.environmentId ?? null,
    created_at: m.createdAt,
    last_active_at: m.lastActiveAt,
  };
}

export function threadView(t: ThreadInfo) {
  return {
    thread_id: t.id,
    session_id: t.sessionId,
    machine_id: t.machineId,
    title: t.title,
    agent: t.agent,
    model: t.model,
    status: t.status,
    last_seq: t.lastSeq,
    created_at: t.createdAt,
  };
}

/** Merges runs of text/thinking deltas and a tool's updates, keeping each run's last seq. */
export function compactEvents(events: StoredEvent[]): StoredEvent[] {
  const out: StoredEvent[] = [];
  for (const e of events) {
    const last = out[out.length - 1];
    if (last && (e.ev.t === "text" || e.ev.t === "thinking") && last.ev.t === e.ev.t) {
      out[out.length - 1] = { seq: e.seq, ts: e.ts, ev: { t: e.ev.t, text: last.ev.text + e.ev.text } };
    } else if (last && e.ev.t === "tool" && last.ev.t === "tool" && last.ev.id === e.ev.id) {
      out[out.length - 1] = { seq: e.seq, ts: e.ts, ev: { ...last.ev, ...e.ev, title: e.ev.title || last.ev.title } };
    } else out.push(e);
  }
  return out;
}

/** The newest turn of a thread, built from its events in order. */
class Turn {
  reply = "";
  ended = false;
  stop: string | undefined;
  error: string | undefined;
  permission: Extract<ChatEvent, { t: "permission" }> | undefined;
  prompted = false;
  lastSeq: number;
  firstTextAt: number | undefined;
  constructor(since: number) {
    this.lastSeq = since;
  }

  feed(e: StoredEvent, onText?: (s: string) => void) {
    if (e.seq <= this.lastSeq) return;
    this.lastSeq = e.seq;
    const ev = e.ev;
    switch (ev.t) {
      case "user":
        this.reply = "";
        this.ended = false;
        this.stop = this.error = this.permission = undefined;
        this.prompted = true;
        return;
      case "text":
        this.firstTextAt ??= performance.now();
        this.reply += ev.text;
        this.permission = undefined;
        onText?.(ev.text);
        return;
      case "thinking":
      case "tool":
        this.permission = undefined;
        return;
      case "permission":
        this.permission = ev;
        return;
      case "turn_end":
        this.ended = true;
        this.stop = ev.stop;
        this.permission = undefined;
        return;
      case "error":
        this.error = ev.message;
        return;
      case "status":
        if (ev.status === "error") this.error ??= ev.detail ?? "the agent failed";
        return;
    }
  }

  state(t: ThreadInfo | undefined): TurnState {
    if (this.error || t?.status === "error") return "failed";
    if (this.ended) return "ended";
    if (this.permission) return "permission_waiting";
    if (this.prompted || t?.status === "working") return "running";
    if (t?.marks.session_ready !== undefined || t?.status === "ready" || t?.status === "idle") return "ready";
    return "starting";
  }

  view(t: ThreadInfo | undefined) {
    const state = this.state(t);
    return {
      state,
      ...(state === "ended" ? { reply: this.reply, stop: this.stop } : {}),
      ...(state === "running" && this.reply ? { partial_reply: this.reply } : {}),
      ...(state === "failed" ? { error: this.error ?? "the chat failed to start" } : {}),
      ...(this.permission && state === "permission_waiting"
        ? { permission: { request_id: this.permission.id, title: this.permission.title, options: this.permission.options } }
        : {}),
      last_seq: this.lastSeq,
    };
  }
}

const settled = (s: TurnState) => s === "ended" || s === "failed" || s === "permission_waiting" || s === "ready";
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));
const round = (n: number) => Math.round(n * 10) / 10;

export class Ops {
  constructor(
    readonly client: CloudClient,
    readonly o: OpsOpts = {},
  ) {}

  // ---------- plumbing ----------

  /** A core route: 404 means the record is missing. */
  private async core<T>(what: string, p: Promise<T>): Promise<T> {
    try {
      return await p;
    } catch (e) {
      throw toOpError(e, what, false);
    }
  }

  /** A route another area adds: 404/405 means this server does not have it yet. */
  private async area<T>(route: string, body?: unknown): Promise<T> {
    const [method, path] = route.split(" ") as [string, string];
    try {
      return await this.client.call<T>(method, path, body);
    } catch (e) {
      throw toOpError(e, `${method} ${path.replace(/\?.*$/, "")}`, true);
    }
  }

  private waitMs(timeoutS: number | undefined, dflt: number) {
    const ms = Math.max(0, (timeoutS ?? dflt) * 1000);
    return Math.min(ms, this.o.maxWaitMs ?? Number.POSITIVE_INFINITY);
  }

  /** Feeds a thread's events after `since` and its record's updates to `on` until `stop()`. */
  private watch(threadId: string, since: number, on: (m: { events?: StoredEvent[]; thread?: ThreadInfo; error?: string }) => void) {
    let stopped = false;
    let cursor = since;
    let ws: WebSocket | null = null;
    const deliver = (events: StoredEvent[] | undefined, thread?: ThreadInfo) => {
      if (stopped) return;
      for (const e of events ?? []) cursor = Math.max(cursor, e.seq);
      on({ events, thread });
    };
    const poll = async () => {
      let wait = 15;
      while (!stopped) {
        try {
          const [events, thread] = await Promise.all([this.client.events(threadId, cursor), this.client.thread(threadId)]);
          deliver(events, thread);
        } catch (e) {
          if (!stopped) on({ error: (e as Error).message });
          return;
        }
        await sleep(wait);
        wait = Math.min(wait * 1.5, 250);
      }
    };
    if (this.o.watch === "poll" || typeof WebSocket === "undefined") void poll();
    else {
      const u = new URL("/v1/live", this.client.o.baseUrl.replace(/^http/, "ws"));
      if (this.client.o.token) u.searchParams.set("token", this.client.o.token);
      ws = new WebSocket(u);
      let fellBack = false;
      const fallback = () => {
        if (fellBack || stopped) return;
        fellBack = true;
        void poll();
      };
      ws.onopen = () => ws!.send(JSON.stringify({ op: "sub", threadId, since } satisfies ToControl));
      ws.onmessage = (e) => {
        const m = JSON.parse(String(e.data)) as FromControl;
        if (m.op === "snapshot") deliver(m.events, m.thread);
        else if (m.op === "event" && m.threadId === threadId) deliver([m.e]);
        else if (m.op === "thread" && m.thread.id === threadId) deliver(undefined, m.thread);
        else if (m.op === "error" && !stopped) on({ error: m.message });
      };
      ws.onerror = fallback;
      ws.onclose = fallback;
    }
    return () => {
      stopped = true;
      ws?.close();
    };
  }

  /**
   * The newest turn's state. `since` undefined: read the whole log and take the turn after the
   * last user message. Waits up to `waitMs` for it to settle (ended, failed, a permission card,
   * or, with no prompt outstanding, the agent being ready).
   */
  private async turn(threadId: string, a: { since?: number; waitMs: number; onText?: (s: string) => void; thread?: ThreadInfo }) {
    let thread = a.thread;
    let turn: Turn;
    if (a.since === undefined) {
      const [events, t] = await this.core(
        `chat ${threadId}`,
        Promise.all([this.client.events(threadId, 0), this.client.thread(threadId)]),
      );
      thread = t;
      let from = 0;
      for (const e of events) if (e.ev.t === "user") from = e.seq - 1;
      turn = new Turn(from);
      for (const e of events) turn.feed(e, a.onText);
    } else turn = new Turn(a.since);
    let timedOut = false;
    if (a.waitMs > 0 && !(a.since === undefined && settled(turn.state(thread)))) {
      await new Promise<void>((resolve, reject) => {
        const timer = setTimeout(() => {
          timedOut = true;
          done();
        }, a.waitMs);
        const done = (err?: Error) => {
          clearTimeout(timer);
          stop();
          err ? reject(err) : resolve();
        };
        const stop = this.watch(threadId, turn.lastSeq, (m) => {
          if (m.error) return done(new OpError("chat.watch_failed", m.error));
          if (m.thread) thread = m.thread;
          for (const e of m.events ?? []) turn.feed(e, a.onText);
          if (settled(turn.state(thread))) done();
        });
      });
    }
    return { turn, thread, timedOut };
  }

  private async sendLive(m: ToControl) {
    if (this.o.sendLive) return this.o.sendLive(m);
    const u = new URL("/v1/live", this.client.o.baseUrl.replace(/^http/, "ws"));
    if (this.client.o.token) u.searchParams.set("token", this.client.o.token);
    await new Promise<void>((resolve, reject) => {
      const ws = new WebSocket(u);
      ws.onopen = () => {
        ws.send(JSON.stringify(m));
        ws.close(); // the close handshake goes out after the queued message
      };
      ws.onclose = () => resolve();
      ws.onerror = () => reject(new OpError("server.unreachable", `cannot reach ${this.client.o.baseUrl}`, EXIT.unreachable));
    });
  }

  // ---------- account ----------

  async whoami() {
    const r = await this.core("account", this.client.call<{ principal: Principal | null }>("GET", "/v1/me"));
    const p = r.principal;
    return { signed_in: !!p, user_id: p?.userId ?? null, team_id: p?.teamId ?? null, role: p?.role ?? null, kind: p?.kind ?? null, server: this.client.o.baseUrl };
  }

  /** Starts the CLI device-code sign-in (accounts workstream). */
  loginStart() {
    return this.area<{ deviceCode: string; userCode: string; verificationUrl: string; intervalMs?: number; expiresInMs?: number }>(
      "POST /v1/auth/device",
      { client: "cloud-ts-cli" },
    );
  }

  /** One poll of a device-code sign-in: the token once the person approved it, else null. */
  async loginPoll(deviceCode: string): Promise<{ token: string } | null> {
    const r = await this.area<{ token?: string; pending?: boolean }>("POST /v1/auth/device/token", { deviceCode });
    return r.token ? { token: r.token } : null;
  }

  /** Revokes the current token on the server (accounts workstream). */
  logoutRemote() {
    return this.area<unknown>("POST /v1/auth/logout");
  }

  // ---------- machines ----------

  async machines(all = false): Promise<MachineInfo[]> {
    const list = await this.core("machines", this.client.machines());
    return all ? list : list.filter((m) => !m.pooled);
  }

  /** A machine by id, name or unique id prefix; with no selector, the only one. */
  async machine(sel?: string): Promise<MachineInfo> {
    const all = await this.machines(true);
    const own = all.filter((m) => !m.pooled);
    if (!sel) {
      if (own.length === 1) return own[0]!;
      if (!own.length) throw new OpError("machine.none", "you have no machine; `cloud-ts machine new` makes one", EXIT.notFound);
      throw new OpError("machine.which", `name the machine: ${own.map((m) => m.name).join(", ")}`, EXIT.usage, {
        machines: own.map(machineView),
      });
    }
    const id = sel.replace(/^(machine|vm):/, "");
    const exact = all.find((m) => m.id === id);
    if (exact) return exact;
    const named = own.filter((m) => m.name === id);
    const hits = named.length ? named : all.filter((m) => m.id.startsWith(id) && id.length >= 4);
    if (hits.length === 1) return hits[0]!;
    if (!hits.length) throw new OpError("machine.not_found", `no machine ${sel}`, EXIT.notFound);
    throw new OpError("machine.ambiguous", `${hits.length} machines match ${sel}; use an id: ${hits.map((m) => m.id).join(", ")}`, EXIT.usage, {
      machines: hits.map(machineView),
    });
  }

  async machineList(a: { all?: boolean } = {}) {
    return { machines: (await this.machines(a.all)).map(machineView) };
  }

  async machineCreate(a: { size?: string; name?: string } = {}) {
    const m = await this.core("machine", this.client.createMachine(size(a.size) ?? "sm", a.name));
    return { ...machineView(m), new_machine: true };
  }

  async machineStatus(a: { machine?: string } = {}) {
    return machineView(await this.machine(a.machine));
  }

  private async act(sel: string | undefined, action: "pause" | "resume" | "delete") {
    const m = await this.machine(sel);
    await this.core(`machine ${m.id}`, this.client.machineAction(m.id, action));
    if (action === "delete") return { machine_id: m.id, name: m.name, deleted: true };
    const after = (await this.machines(true)).find((x) => x.id === m.id) ?? m;
    return machineView(after);
  }
  machinePause(a: { machine?: string } = {}) {
    return this.act(a.machine, "pause");
  }
  machineResume(a: { machine?: string } = {}) {
    return this.act(a.machine, "resume");
  }
  machineDelete(a: { machine?: string } = {}) {
    return this.act(a.machine, "delete");
  }

  async machineSnapshot(a: { machine?: string } = {}) {
    const m = await this.machine(a.machine);
    const r = (await this.core(`machine ${m.id}`, this.client.machineAction(m.id, "snapshot"))) as { snapshotId: string };
    return { machine_id: m.id, snapshot_id: r.snapshotId };
  }

  /**
   * Runs a command on the machine (resumed first when paused). Several words keep their argv;
   * one word is a shell line.
   */
  async machineExec(a: { machine?: string; command: string[]; cwd?: string }) {
    if (!a.command.length) throw new OpError("usage", "exec needs a command", EXIT.usage);
    const m = await this.machine(a.machine);
    if (m.state === "paused") await this.core(`machine ${m.id}`, this.client.machineAction(m.id, "resume"));
    const cmd = a.command.length === 1 ? ["/bin/sh", "-lc", a.command[0]!] : a.command;
    const r = await this.core(`machine ${m.id}`, this.client.exec(m.id, cmd, a.cwd));
    return { machine_id: m.id, exit_code: r.code, stdout: r.stdout, stderr: r.stderr };
  }

  // Routes of the machine lifecycle workstream.

  private async patch(sel: string | undefined, body: Record<string, unknown>) {
    const m = await this.machine(sel);
    const r = await this.area<{ machine?: MachineInfo }>(`PATCH /v1/machines/${m.id}`, body);
    return machineView(r.machine ?? { ...m, ...(body as Partial<MachineInfo>) });
  }

  async machineResize(a: { machine?: string; size?: string; disk_gib?: number }) {
    if (!a.size && !a.disk_gib) throw new OpError("usage", "resize needs --size or --disk", EXIT.usage);
    const m = await this.machine(a.machine);
    const r = await this.area<{ machine?: MachineInfo }>(`POST /v1/machines/${m.id}/resize`, { size: size(a.size), diskGiB: a.disk_gib });
    return machineView(r.machine ?? { ...m, size: size(a.size) ?? m.size });
  }

  machineRename(a: { machine?: string; name: string }) {
    return this.patch(a.machine, { name: a.name });
  }

  /** Keep a machine from automatic deletion (and idle pause); `off` lets retention apply again. */
  machineKeep(a: { machine?: string; off?: boolean }) {
    return this.patch(a.machine, a.off ? { keep: false } : { keep: true, ttlAt: null });
  }

  /** Let a machine sit idle this long before it pauses; 0 means never, null the server default. */
  machineKeepWarm(a: { machine?: string; idle_ms: number | null }) {
    return this.patch(a.machine, { idlePauseMs: a.idle_ms });
  }

  async machineFork(a: { machine?: string; name?: string }) {
    const m = await this.machine(a.machine);
    const r = await this.area<{ machine: MachineInfo }>(`POST /v1/machines/${m.id}/fork`, { name: a.name });
    return { ...machineView(r.machine), forked_from: m.id };
  }

  async snapshotList(a: { machine?: string } = {}) {
    const q = a.machine ? `?machine=${encodeURIComponent((await this.machine(a.machine)).id)}` : "";
    return this.area<{ snapshots: unknown[] }>(`GET /v1/snapshots${q}`);
  }

  async snapshotRestore(a: { snapshot: string; name?: string; size?: string }) {
    const r = await this.area<{ machine: MachineInfo }>(`POST /v1/snapshots/${encodeURIComponent(a.snapshot)}/restore`, {
      name: a.name,
      size: size(a.size),
    });
    return { ...machineView(r.machine), new_machine: true, restored_from: a.snapshot };
  }

  async snapshotDelete(a: { snapshot: string }) {
    await this.area(`DELETE /v1/snapshots/${encodeURIComponent(a.snapshot)}`);
    return { snapshot_id: a.snapshot, deleted: true };
  }

  /** What `ssh` needs to reach the machine (terminals/SSH workstream). */
  async machineSsh(a: { machine?: string }) {
    const m = await this.machine(a.machine);
    const r = await this.area<{ host: string; port?: number; user?: string; identityFile?: string; privateKey?: string; proxyCommand?: string }>(
      `POST /v1/machines/${m.id}/ssh`,
      {},
    );
    return { machine_id: m.id, host: r.host, port: r.port ?? 22, user: r.user ?? "cmux", identity_file: r.identityFile, private_key: r.privateKey, proxy_command: r.proxyCommand };
  }

  environmentList() {
    return this.area<{ environments: { id: string; name: string }[] }>("GET /v1/environments");
  }

  // ---------- chats ----------

  /** A chat by thread id, session id or unique id prefix. */
  async thread(sel: string): Promise<ThreadInfo> {
    if (sel.startsWith("th_")) {
      try {
        return await this.client.thread(sel);
      } catch (e) {
        if (!(e instanceof CloudError) || e.status !== 404) throw toOpError(e, `chat ${sel}`, false);
      }
    }
    const all = await this.core("chats", this.client.threads());
    const hits = all.filter((t) => t.id === sel || t.sessionId === sel || (sel.length >= 6 && (t.id.startsWith(sel) || t.sessionId.startsWith(sel))));
    if (hits.length === 1) return hits[0]!;
    if (!hits.length) throw new OpError("chat.not_found", `no chat ${sel}`, EXIT.notFound);
    throw new OpError("chat.ambiguous", `${hits.length} chats match ${sel}`, EXIT.usage);
  }

  async chatList(a: { limit?: number } = {}) {
    const all = await this.core("chats", this.client.threads());
    return { chats: all.slice(0, a.limit ?? 50).map(threadView) };
  }

  /**
   * Starts a chat and sends its first prompt in one request. With `wait` it answers the reply;
   * `stages` are ms: `request` (this client's round trip), the server's start marks, and `total`.
   */
  async chatStart(a: {
    prompt?: string;
    agent?: string;
    model?: string;
    effort?: string;
    mode?: string;
    cwd?: string;
    repo?: string;
    ref?: string;
    environment?: string;
    size?: string;
    machine?: string;
    machine_name?: string;
    title?: string;
    project?: string;
    use_pool?: boolean;
    wait?: boolean;
    timeout_s?: number;
    onText?: (s: string) => void;
    onCreated?: (t: ThreadInfo) => void;
  }): Promise<OpResult> {
    const t0 = performance.now();
    let agent = a.agent;
    let model = a.model;
    if (agent?.includes("/")) [agent, model] = [agent.split("/")[0], model ?? agent.split("/").slice(1).join("/")];
    const req: CreateThreadRequest = {
      prompt: a.prompt || undefined,
      agent: oneOf("agent", agent, AGENTS) as AgentKind | undefined,
      model,
      effort: oneOf("effort", a.effort, EFFORTS) as Effort | undefined,
      mode: oneOf("mode", a.mode, MODES) as PermissionMode | undefined,
      cwd: a.cwd,
      size: size(a.size),
      title: a.title,
      projectId: a.project,
      usePool: a.use_pool,
    };
    if (a.cwd && a.repo) throw new OpError("usage", "--cwd and --repo do not go together", EXIT.usage);
    if (a.machine && a.machine_name) throw new OpError("usage", "name the machine one way: --machine or --name", EXIT.usage);
    if (a.repo) {
      const m = /^(?:https:\/\/github\.com\/)?([\w.-]+)\/([\w.-]+?)(?:\.git)?(?:@(.+))?$/.exec(a.repo);
      if (!m) throw new OpError("usage", `--repo takes OWNER/NAME[@REF], not ${a.repo}`, EXIT.usage);
      req.repo = { owner: m[1]!, name: m[2]!, ref: a.ref ?? m[3] };
    }
    let newMachine = false;
    let machineName: string | undefined;
    if (a.machine) {
      const m = await this.machine(a.machine);
      req.machineId = m.id;
      machineName = m.name;
    } else if (a.machine_name) {
      const found = (await this.machines()).filter((m) => m.name === a.machine_name);
      if (found.length > 1) throw new OpError("machine.ambiguous", `${found.length} machines are named ${a.machine_name}`, EXIT.usage);
      const m = found[0] ?? (await this.core("machine", this.client.createMachine(req.size ?? "sm", a.machine_name)));
      newMachine = !found.length;
      req.machineId = m.id;
      machineName = m.name;
    }
    if (a.environment) {
      if ((a.machine || a.machine_name) && !newMachine) throw new OpError("usage", "--environment boots a new machine; not with an existing one", EXIT.usage);
      if (a.environment.startsWith("env_")) req.environmentId = a.environment;
      else {
        const envs = (await this.environmentList()).environments ?? [];
        const e = envs.find((x) => x.name === a.environment);
        if (!e) throw new OpError("environment.not_found", `no environment ${a.environment}`, EXIT.notFound);
        req.environmentId = e.id;
      }
    }
    const tReq = performance.now();
    let thread = await this.core("chat", this.client.createThread(req));
    const request = performance.now() - tReq;
    a.onCreated?.(thread);
    const out: Record<string, unknown> = {
      thread_id: thread.id,
      session_id: thread.sessionId,
      machine_id: thread.machineId,
      ...(machineName ? { machine_name: machineName } : {}),
      new_machine: newMachine,
      agent: thread.agent,
      model: thread.model,
      sent: !!req.prompt,
    };
    let exit: number = EXIT.ok;
    let firstTextSeen: number | undefined;
    if (a.wait) {
      const r = await this.turn(thread.id, { since: 0, waitMs: this.waitMs(a.timeout_s, 900), onText: a.onText, thread });
      // The turn_end mark lands with the event; read the record once more for the final marks.
      thread = await this.client.thread(thread.id).catch(() => r.thread ?? thread);
      Object.assign(out, r.turn.view(thread), { machine_id: thread.machineId, timed_out: r.timedOut });
      if (r.turn.firstTextAt !== undefined) firstTextSeen = r.turn.firstTextAt - t0;
      exit = exitOf(r.turn.state(thread), r.timedOut);
    }
    const { path, ...marks } = thread.marks;
    out.path = path ?? null;
    out.stages = {
      request: round(request),
      ...marks,
      ...(firstTextSeen !== undefined ? { first_text_seen: round(firstTextSeen) } : {}),
      total: round(performance.now() - t0),
    };
    return { ...out, exit };
  }

  /** Sends the next prompt. With `wait`, answers the reply. */
  async chatSend(a: { thread: string; text: string; wait?: boolean; timeout_s?: number; onText?: (s: string) => void }): Promise<OpResult> {
    if (!a.text) throw new OpError("usage", "send needs a prompt", EXIT.usage);
    let t = await this.thread(a.thread);
    // A prompt sent before the agent's session exists would be dropped: wait for it.
    const end = Date.now() + Math.min(60_000, this.o.maxWaitMs ?? 60_000);
    while (t.marks.session_ready === undefined && t.status !== "error" && Date.now() < end) {
      await sleep(20);
      t = await this.core(`chat ${t.id}`, this.client.thread(t.id));
    }
    if (t.status === "error") throw new OpError("chat.failed", "the chat failed to start; `chat read` shows why");
    if (t.marks.session_ready === undefined) throw new OpError("chat.not_ready", "the chat's agent is not ready yet; try again", EXIT.timeout);
    const after = t.lastSeq;
    await this.core(`chat ${t.id}`, this.client.prompt(t.id, a.text));
    const out: Record<string, unknown> = { thread_id: t.id, session_id: t.sessionId, machine_id: t.machineId, sent: true, after };
    let exit: number = EXIT.ok;
    if (a.wait) {
      const r = await this.turn(t.id, { since: after, waitMs: this.waitMs(a.timeout_s, 900), onText: a.onText, thread: t });
      Object.assign(out, r.turn.view(r.thread), { timed_out: r.timedOut });
      exit = exitOf(r.turn.state(r.thread), r.timedOut);
    }
    return { ...out, exit };
  }

  /** The newest turn: starting, ready, running, permission_waiting, ended (with reply) or failed. */
  async chatState(a: { thread: string; wait_s?: number; onText?: (s: string) => void }) {
    const t = await this.thread(a.thread);
    const r = await this.turn(t.id, { waitMs: this.waitMs(a.wait_s, 0), onText: a.onText });
    const thread = r.thread ?? t;
    const waited = (a.wait_s ?? 0) > 0;
    return {
      ...threadView(thread),
      ...r.turn.view(thread),
      marks: thread.marks,
      ...(waited ? { timed_out: r.timedOut } : {}),
      exit: waited ? exitOf(r.turn.state(thread), r.timedOut) : EXIT.ok,
    };
  }

  /** The transcript after `after` (a seq), deltas merged; `limit` keeps the newest N. */
  async chatRead(a: { thread: string; after?: number; limit?: number; raw?: boolean }) {
    const t = await this.thread(a.thread);
    const all = await this.core(`chat ${t.id}`, this.client.events(t.id, a.after ?? 0));
    let events = a.raw ? all : compactEvents(all);
    const total = events.length;
    if (a.limit !== undefined && a.limit >= 0) events = events.slice(Math.max(0, events.length - a.limit));
    return {
      thread_id: t.id,
      status: t.status,
      last_seq: all.at(-1)?.seq ?? a.after ?? 0,
      truncated: events.length < total,
      events: events.map((e) => ({ seq: e.seq, ts: e.ts, ...e.ev })),
    };
  }

  async chatInterrupt(a: { thread: string }) {
    const t = await this.thread(a.thread);
    await this.core(`chat ${t.id}`, this.client.cancel(t.id));
    return { thread_id: t.id, interrupted: true };
  }

  /** Answers a permission card (`request_id` and an option id from `chat state`). */
  async chatPermission(a: { thread: string; request_id: string; option_id: string }) {
    const t = await this.thread(a.thread);
    await this.sendLive({ op: "permission", threadId: t.id, requestId: a.request_id, optionId: a.option_id });
    return { thread_id: t.id, request_id: a.request_id, option_id: a.option_id, answered: true };
  }
}

function exitOf(s: TurnState, timedOut: boolean): number {
  if (s === "failed") return EXIT.failed;
  if (s === "permission_waiting") return EXIT.usage;
  return timedOut ? EXIT.timeout : EXIT.ok;
}

function size(s: string | undefined): MachineSize | undefined {
  if (s === undefined || s === "") return undefined;
  const v = SIZE_NAMES[s.toLowerCase()];
  if (!v) throw new OpError("usage", `size is sm, md, lg, xl or 2xl, not ${s}`, EXIT.usage);
  return v;
}

function oneOf(what: string, v: string | undefined, allowed: readonly string[]): string | undefined {
  if (v === undefined || v === "") return undefined;
  if (!allowed.includes(v)) throw new OpError("usage", `${what} is one of ${allowed.join(", ")}, not ${v}`, EXIT.usage);
  return v;
}

/** Any thrown value as an OpError with a stable code and exit. */
export function toOpError(e: unknown, what = "request", areaRoute = false): OpError {
  if (e instanceof OpError) return e;
  if (e instanceof CloudError) {
    if (e.status === 401 || e.status === 403)
      return new OpError("auth.required", `not signed in to this server (${e.message}); run \`cloud-ts login\``, EXIT.auth);
    if ((e.status === 404 || e.status === 405) && areaRoute)
      return new OpError("server.unavailable", `not available on this server: ${what} (${e.status})`, EXIT.unavailable, { route: what });
    if (e.status === 404) return new OpError("not_found", `${what}: not found`, EXIT.notFound);
    return new OpError("server.refused", e.message || `${what} failed (${e.status})`, EXIT.failed, { status: e.status });
  }
  const msg = (e as Error)?.message ?? String(e);
  if (e instanceof TypeError || /ECONNREFUSED|ConnectionRefused|Unable to connect|fetch failed|ENOTFOUND/i.test(`${(e as { code?: string })?.code ?? ""} ${msg}`))
    return new OpError("server.unreachable", `cannot reach the server: ${msg}`, EXIT.unreachable);
  return new OpError("failed", msg, EXIT.failed);
}
