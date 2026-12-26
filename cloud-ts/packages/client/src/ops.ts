import type {
  AgentKind,
  ChatEvent,
  CreateThreadRequest,
  Effort,
  FromControl,
  HarnessInfo,
  MachineInfo,
  MachineSize,
  PermissionMode,
  Principal,
  QueuedPrompt,
  SessionOptions,
  StoredEvent,
  ThreadInfo,
  ToControl,
} from "@cloud-ts/protocol";
import type { FsEntry, FsListed } from "@cloud-ts/protocol/ext/fs";
import type { ModelUsageResponse } from "@cloud-ts/protocol/ext/model-route";
import type { MoveChat } from "@cloud-ts/protocol/ext/move";
import type { SshAccess } from "@cloud-ts/protocol/ext/net";
import type { TermInfo } from "@cloud-ts/protocol/ext/term";
import type { ApiToken, DevicePollResponse, DeviceStartResponse, Me, Member, Invite, TeamWithRole } from "@cloud-ts/protocol/ext/auth";
import type { EnvironmentBuild, EnvironmentBuildResponse, EnvironmentInfo } from "@cloud-ts/protocol/ext/env";
import type { GithubConnectResponse, GithubReposResponse, GithubStatus, GithubThreadStatus } from "@cloud-ts/protocol/ext/github";
import type { LimitsResponse, MachineLifecycleResponse, SnapshotInfo, SparesResponse } from "@cloud-ts/protocol/ext/lifecycle";
import type { RepoCdResponse, RepoListResponse, RepoSpec } from "@cloud-ts/protocol/ext/repo";
import { type CloudClient, CloudError, liveUrl } from "./index.ts";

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

type SendArgs = { thread: string; text: string; steer?: boolean; wait?: boolean; timeout_s?: number; onText?: (s: string) => void };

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
export const AGENTS = ["claude", "codex", "echo", "gemini", "opencode", "pi", "cursor", "antigravity", "hermes", "openclaw", "muse"] as const;

export type TurnState = "starting" | "ready" | "running" | "permission_waiting" | "question_waiting" | "ended" | "failed";

export type OpsOpts = {
  /** The longest a waiting op may hold its caller, whatever it asks for (an HTTP MCP server caps it). */
  maxWaitMs?: number;
  /** "ws": the live socket (falls back to polling when it drops). "poll": HTTP only. */
  watch?: "ws" | "poll";
  /** Sends one live-socket message; default opens /v1/live with the client's token. */
  sendLive?: (m: ToControl) => Promise<void>;
  /** Aborted when the caller went away: a waiting op answers the state so far. */
  signal?: AbortSignal;
  /** Every event a waiting op reads of the chat it waits on, as it arrives (a caller that answers one, e.g. a login asked for). */
  onEvent?: (threadId: string, e: StoredEvent) => void;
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

export function snapshotView(s: SnapshotInfo) {
  return { snapshot_id: s.id, name: s.name, machine_id: s.machineId, size: s.size, created_at: s.createdAt, created_by: s.createdBy };
}

export function environmentView(e: EnvironmentInfo) {
  return {
    environment_id: e.id,
    name: e.name,
    status: e.status,
    stale_reason: e.staleReason,
    repo: e.repo.url,
    ref: e.repo.ref ?? null,
    setup: e.setup,
    env_keys: e.envKeys,
    has_git_token: e.hasGitToken,
    size: e.size,
    spares: e.spares,
    max_age_ms: e.maxAgeMs,
    fetch_on_start: e.fetchOnStart,
    snapshot: e.snapshot ? { built_at: e.snapshot.builtAt, head: e.snapshot.head, build_id: e.snapshot.buildId } : null,
    build: e.build ? buildView(e.build) : null,
    created_at: e.createdAt,
    updated_at: e.updatedAt,
  };
}

export function buildView(b: EnvironmentBuild) {
  return { build_id: b.id, status: b.status, reason: b.reason, error: b.error, head: b.head, started_at: b.startedAt, finished_at: b.finishedAt, log_bytes: b.logBytes };
}

const teamView = (t: TeamWithRole) => ({ team_id: t.id, name: t.name, personal: t.personal, role: t.role });
const tokenView = (t: ApiToken) => ({ token_id: t.id, name: t.name, team_id: t.teamId, hint: t.hint, created_at: t.createdAt, last_used_at: t.lastUsedAt, expires_at: t.expiresAt });

/**
 * A repository as people type it: OWNER/NAME[@REF] (or its github.com URL), or any clone URL
 * (https, ssh, git, file). `ref` picks a branch, tag or commit.
 */
export function repoSpec(s: string, ref?: string): RepoSpec {
  const short = /^(?:https:\/\/github\.com\/)?([\w.-]+)\/([\w.-]+?)(?:\.git)?(?:@(.+))?$/.exec(s);
  if (short) return { owner: short[1]!, name: short[2]!, ref: ref ?? short[3] };
  if (/^(?:[a-z][a-z0-9+.-]*:\/\/|[\w.-]+@[\w.-]+:)\S+$/i.test(s)) return { url: s, ref };
  throw new OpError("usage", `a repo is OWNER/NAME[@REF] or a clone URL, not ${s}`, EXIT.usage);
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

const optionsView = (o: SessionOptions | undefined) =>
  o
    ? {
        model: o.model ?? null,
        effort: o.effort ?? null,
        mode: o.mode ?? null,
        ...(o.permissionMode ? { permission_mode: o.permissionMode } : {}),
        ...(o.models ? { models: o.models.map((c) => c.id) } : {}),
        ...(o.efforts ? { efforts: o.efforts.map((c) => c.id) } : {}),
        ...(o.modes ? { modes: o.modes.map((c) => c.id) } : {}),
        ...(o.modeAliases ? { mode_aliases: o.modeAliases } : {}),
        ...(o.config?.length ? { config: o.config.map((c) => ({ id: c.id, name: c.name, category: c.category, current: c.current, choices: c.choices.map((x) => x.id) })) } : {}),
      }
    : undefined;

export function harnessView(h: HarnessInfo) {
  return {
    id: h.id,
    name: h.name,
    available: h.available,
    ...(h.version ? { version: h.version } : {}),
    ...(h.auth ? { auth: h.auth } : {}),
    ...(h.error ? { error: h.error } : {}),
    ...(h.caps ? { caps: h.caps } : {}),
    ...(h.options ? { options: optionsView(h.options) } : {}),
    ...(h.commands?.length ? { commands: h.commands.map((c) => c.name) } : {}),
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

/**
 * The newest turn of a thread, built from its events in order. A prompt sent while a turn runs
 * does not start a turn: it waits in the queue (`queue` events) or steers the running turn, so
 * a turn's end is the chat's end only when nothing is queued behind it.
 */
class Turn {
  reply = "";
  ended = false;
  stop: string | undefined;
  error: string | undefined;
  permission: Extract<ChatEvent, { t: "permission" }> | undefined;
  question: Extract<ChatEvent, { t: "question" }> | undefined;
  queue: QueuedPrompt[] = [];
  options: SessionOptions | undefined;
  /** How the chat's folder came to its machine (protocol ext/folder.ts `FolderArrived`), once it is there. */
  folder: { mode: string; transport?: string | null } | undefined;
  prompted = false;
  private over = false; // a turn ended and another follows from the queue
  private begun = false; // the agent took the prompt (`turn_start`), or it was steered into the running turn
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
        if (this.prompted && !this.ended) return; // queued behind the running turn, or steered into it
        this.reply = "";
        this.ended = false;
        this.stop = this.error = this.permission = this.question = undefined;
        this.prompted = true;
        this.begun = ev.steer === true;
        return;
      case "turn_start":
        this.begun = true;
        if (this.over) {
          this.over = false;
          this.reply = "";
          this.stop = undefined;
        }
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
      case "question":
        this.question = ev;
        return;
      case "resolved":
        if (this.permission?.id === ev.id) this.permission = undefined;
        if (this.question?.id === ev.id) this.question = undefined;
        return;
      case "queue":
        this.queue = ev.items;
        return;
      case "config":
        this.options = ev.options;
        return;
      case "turn_end":
        // The end of the turn before: an error is on the chat a moment before its turn ends, and the next prompt can
        // come in between. (A prompt stopped before the agent took it ends with no start.)
        if (this.prompted && !this.begun && !this.queue.length && ev.stop !== "cancelled") return;
        this.stop = ev.stop;
        this.permission = this.question = undefined;
        if (this.queue.length) this.over = true;
        else this.ended = true;
        return;
      case "error":
        this.error = ev.message;
        return;
      case "raw": {
        const d = ev.kind === "folder" && ev.data && typeof ev.data === "object" ? (ev.data as { mode?: unknown; transport?: unknown }) : undefined;
        if (typeof d?.mode === "string") this.folder = { mode: d.mode, ...(d.mode === "projected" ? { transport: typeof d.transport === "string" ? d.transport : null } : {}) };
        return;
      }
      case "status":
        if (ev.status === "error") this.error ??= ev.detail ?? "the agent failed";
        return;
    }
  }

  state(t: ThreadInfo | undefined): TurnState {
    if (this.error || t?.status === "error") return "failed";
    if (this.ended) return "ended";
    if (this.permission) return "permission_waiting";
    if (this.question) return "question_waiting";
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
      ...(this.question && state === "question_waiting"
        ? { question: { request_id: this.question.id, message: this.question.message, fields: this.question.fields, ...(this.question.url ? { url: this.question.url } : {}) } }
        : {}),
      ...(this.queue.length ? { queued: this.queue.map((q) => ({ prompt_id: q.id, text: q.text })) } : {}),
      ...(this.options ? { options: optionsView(this.options) } : {}),
      ...(this.folder ? { folder: this.folder } : {}),
      last_seq: this.lastSeq,
    };
  }
}

const settled = (s: TurnState) => s === "ended" || s === "failed" || s === "permission_waiting" || s === "question_waiting" || s === "ready";
const sleep = (ms: number) => new Promise<void>((r) => setTimeout(r, ms));
/** How long a resume waits for its machine to run (the server gives one wake 60 s), how often it reads, and asks again. */
const RESUME_WAIT_S = 90;
/** The same for a tool call: some agents (Codex) end a tool call after 60 s, and would see that instead of the answer. */
export const TOOL_RESUME_WAIT_S = 45;
const RESUME_READ_MS = 500;
const RESUME_ASK_MS = 5_000;
const round = (n: number) => Math.round(n * 10) / 10;

const fileView = (e: FsEntry) => ({ name: e.name, path: e.path, type: e.type, size: e.size, mtime: e.mtime, mode: e.mode, ...(e.target ? { target: e.target } : {}) });

export const moveView = (c: MoveChat) => ({
  chat_id: c.id,
  place: c.place,
  thread_id: c.threadId,
  agent: c.agent,
  agent_session_id: c.agentSessionId,
  title: c.title,
  local_cwd: c.localCwd,
  host_id: c.hostId,
  has_checkpoint: c.hasCheckpoint,
  policy: c.policy,
});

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

  /** A route a feature adds: a server without that feature answers server.unavailable. */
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
      let failingSince = 0;
      while (!stopped) {
        try {
          const [events, thread] = await Promise.all([this.client.events(threadId, cursor), this.client.thread(threadId)]);
          failingSince = 0;
          deliver(events, thread);
        } catch (e) {
          // A backend that is restarting (a deploy) answers nothing for a few seconds: the chat is still there.
          const status = (e as { status?: number }).status;
          const passing = status === undefined || status >= 500 || status === 429;
          failingSince ||= Date.now();
          if (stopped) return;
          if (!passing || Date.now() - failingSince > 30_000) return on({ error: (e as Error).message });
          wait = 500;
        }
        await sleep(wait);
        wait = Math.min(wait * 1.5, 250);
      }
    };
    if (this.o.watch === "poll" || typeof WebSocket === "undefined") void poll();
    else {
      const u = liveUrl(this.client.o);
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
   * The newest turn's state. `since` undefined: read the whole log and take its newest turn. Waits up to `waitMs` for it to settle (ended, failed, a permission card,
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
      turn = new Turn(0);
      for (const e of events) turn.feed(e);
      if (turn.reply) a.onText?.(turn.reply);
      // What the chat said just before this caller began to watch may still wait on an answer (a login asked for
      // while the agent's model call is held): the caller hears the last half minute of a turn that is not over.
      if (a.waitMs > 0 && this.o.onEvent && !settled(turn.state(thread))) {
        const from = Date.now() - 30_000;
        for (const e of events) if (e.ts >= from) this.o.onEvent(threadId, e);
      }
    } else turn = new Turn(a.since);
    let timedOut = false;
    if (a.waitMs > 0 && !(a.since === undefined && settled(turn.state(thread)))) {
      await new Promise<void>((resolve, reject) => {
        const giveUp = () => {
          timedOut = true;
          done();
        };
        const timer = setTimeout(giveUp, a.waitMs);
        const done = (err?: Error) => {
          clearTimeout(timer);
          this.o.signal?.removeEventListener("abort", giveUp);
          stop();
          err ? reject(err) : resolve();
        };
        this.o.signal?.addEventListener("abort", giveUp, { once: true });
        const stop = this.watch(threadId, turn.lastSeq, (m) => {
          if (m.error) return done(new OpError("chat.watch_failed", m.error));
          if (m.thread) thread = m.thread;
          for (const e of m.events ?? []) {
            if (e.seq > turn.lastSeq) this.o.onEvent?.(threadId, e);
            turn.feed(e, a.onText);
          }
          if (settled(turn.state(thread))) done();
        });
        if (this.o.signal?.aborted) giveUp();
      });
    }
    return { turn, thread, timedOut };
  }

  /**
   * After a card's answer went out: wait (briefly) until the thread's log shows the card is no
   * longer the one waiting. The answer travels to the machine and back, so a state read right
   * after the answer would otherwise still see the card and report the turn as waiting on it.
   */
  private async cardGone(threadId: string, requestId: string) {
    for (const end = Date.now() + 10_000; Date.now() < end; await new Promise((r) => setTimeout(r, 40))) {
      const turn = new Turn(0);
      for (const e of await this.client.events(threadId, 0).catch(() => [])) turn.feed(e);
      if (turn.permission?.id !== requestId && turn.question?.id !== requestId) return;
    }
  }

  private async sendLive(m: ToControl) {
    if (this.o.sendLive) return this.o.sendLive(m);
    const u = liveUrl(this.client.o);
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
    const out: Record<string, unknown> = {
      signed_in: !!p,
      user_id: p?.userId ?? null,
      team_id: p?.teamId ?? null,
      role: p?.role ?? null,
      kind: p?.kind ?? null,
      server: this.client.o.baseUrl,
    };
    // An account (not the built-in local or operator principal) has a profile and teams.
    const me = p && p.userId !== "local" ? await this.client.call<Me>("GET", "/v1/auth/me").catch(() => null) : null;
    if (me) Object.assign(out, { email: me.user.email, name: me.user.name, team_name: me.team.name, via: me.via, teams: me.teams.map(teamView) });
    return out as Record<string, unknown> & { signed_in: boolean; user_id: string | null; team_id: string | null; server: string };
  }

  /** Starts the CLI device-code sign-in: a code to show, a page to open, and the secret to poll with. */
  loginStart(a: { client_name?: string } = {}) {
    return this.area<DeviceStartResponse>("POST /v1/auth/device", { clientName: a.client_name ?? "cloud-ts-cli" });
  }

  /** One poll of a device-code sign-in: the token once the person approved it, else null. */
  async loginPoll(deviceCode: string): Promise<DevicePollResponse | null> {
    try {
      return await this.client.call<DevicePollResponse>("POST", "/v1/auth/device/token", { deviceCode });
    } catch (e) {
      if (e instanceof CloudError && e.status === 400) {
        if (e.message === "authorization_pending") return null;
        if (e.message === "access_denied") throw new OpError("login.denied", "the sign-in was denied", EXIT.auth);
        if (e.message === "expired_token") throw new OpError("login.expired", "the sign-in code expired; run `cloud-ts login` again", EXIT.timeout);
      }
      throw toOpError(e, "POST /v1/auth/device/token", true);
    }
  }

  /** Approves a device code as the signed-in person (needs a session, not an API token). */
  async loginApprove(a: { user_code: string; team?: string }) {
    await this.area("POST /v1/auth/device/approve", { userCode: a.user_code, teamId: a.team });
    return { user_code: a.user_code, approved: true };
  }

  /** Revokes the token this client uses, so a copy of it stops working. False when it is not an account's token. */
  async logoutRemote(): Promise<boolean> {
    const token = this.client.o.token;
    if (!token) return false;
    const { tokens } = await this.area<{ tokens: ApiToken[] }>("GET /v1/tokens");
    const mine = tokens.filter((t) => token.startsWith(t.hint.replace(/…$/, "")));
    if (mine.length !== 1) return false;
    await this.area(`DELETE /v1/tokens/${mine[0]!.id}`);
    return true;
  }

  async tokenList() {
    return { tokens: (await this.area<{ tokens: ApiToken[] }>("GET /v1/tokens")).tokens.map(tokenView) };
  }

  /** A new API token for the current team. The secret is in the answer once and never again. */
  async tokenCreate(a: { name?: string; expires_in_days?: number | null } = {}) {
    const r = await this.area<{ token: string; info: ApiToken }>("POST /v1/tokens", { name: a.name, expiresInDays: a.expires_in_days });
    return { ...tokenView(r.info), token: r.token };
  }

  async tokenRevoke(a: { token: string }) {
    const { tokens } = await this.area<{ tokens: ApiToken[] }>("GET /v1/tokens");
    const hits = tokens.filter((t) => t.id === a.token || t.name === a.token);
    if (hits.length > 1) throw new OpError("token.ambiguous", `${hits.length} tokens are named ${a.token}; use an id`, EXIT.usage);
    if (!hits.length) throw new OpError("token.not_found", `no token ${a.token}`, EXIT.notFound);
    await this.area(`DELETE /v1/tokens/${hits[0]!.id}`);
    return { token_id: hits[0]!.id, name: hits[0]!.name, revoked: true };
  }

  // ---------- teams ----------

  async teamList() {
    return { teams: (await this.area<{ teams: TeamWithRole[] }>("GET /v1/teams")).teams.map(teamView) };
  }

  /** A team by id or name; with no selector, the one this client acts in. */
  async team(sel?: string): Promise<{ team_id: string; name: string | null }> {
    if (!sel) {
      const who = await this.whoami();
      if (!who.team_id) throw new OpError("auth.required", "not signed in", EXIT.auth);
      return { team_id: who.team_id, name: (who.team_name as string | undefined) ?? null };
    }
    if (sel.startsWith("team_")) return { team_id: sel, name: null };
    const hits = (await this.teamList()).teams.filter((t) => t.name === sel);
    if (hits.length === 1) return hits[0]!;
    if (!hits.length) throw new OpError("team.not_found", `no team ${sel}`, EXIT.notFound);
    throw new OpError("team.ambiguous", `${hits.length} teams are named ${sel}; use an id`, EXIT.usage);
  }

  /** A new team the caller administers (needs a session, not an API token). */
  async teamCreate(a: { name: string }) {
    return { ...teamView((await this.area<{ team: TeamWithRole }>("POST /v1/teams", { name: a.name })).team), created: true };
  }

  async teamMembers(a: { team?: string } = {}) {
    const t = await this.team(a.team);
    const r = await this.area<{ members: Member[]; invites: Invite[] }>(`GET /v1/teams/${t.team_id}/members`);
    return {
      team_id: t.team_id,
      members: r.members.map((m) => ({ user_id: m.userId, email: m.email, name: m.name, role: m.role, joined_at: m.joinedAt })),
      invites: r.invites.map((i) => ({ email: i.email, role: i.role, invited_by: i.invitedBy, created_at: i.createdAt })),
    };
  }

  /** Adds a person by user id, or by email (an email the server cannot verify yet becomes an invite). */
  async teamAdd(a: { team?: string; user?: string; email?: string; role?: string }) {
    if (!a.user === !a.email) throw new OpError("usage", "name the person one way: a user id or an email", EXIT.usage);
    const t = await this.team(a.team);
    const role = oneOf("role", a.role, ["admin", "member"]);
    const r = await this.area<{ member?: Member; invite?: Invite }>(`POST /v1/teams/${t.team_id}/members`, { userId: a.user, email: a.email, role });
    return r.member
      ? { team_id: t.team_id, user_id: r.member.userId, email: r.member.email, role: r.member.role, added: true }
      : { team_id: t.team_id, email: r.invite?.email ?? a.email, role: r.invite?.role ?? role ?? "member", invited: true };
  }

  async teamRemove(a: { team?: string; user: string }) {
    const t = await this.team(a.team);
    await this.area(`DELETE /v1/teams/${t.team_id}/members/${encodeURIComponent(a.user)}`);
    return { team_id: t.team_id, user_id: a.user, removed: true };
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
    const m = await this.machine(a.machine);
    const l = await this.client.call<MachineLifecycleResponse>("GET", `/v1/machines/${m.id}/lifecycle`).catch(() => null);
    return { ...machineView(l?.machine ?? m), ...(l ? { keep_until: l.keepUntil } : {}) };
  }

  private async act(sel: string | undefined, action: "pause" | "delete") {
    const m = await this.machine(sel);
    await this.core(`machine ${m.id}`, this.client.machineAction(m.id, action));
    if (action === "delete") return { machine_id: m.id, name: m.name, deleted: true };
    const after = await this.client.call<{ machine: MachineInfo }>("GET", `/v1/machines/${m.id}`).then((r) => r.machine, () => m);
    return machineView(after);
  }
  machinePause(a: { machine?: string } = {}) {
    return this.act(a.machine, "pause");
  }
  /**
   * Resumes a machine and answers once it runs. The server takes a resume of a machine whose pause has not landed
   * as nothing to do, so one read after it could say `pausing` and count as done: read until it runs, ask again
   * while it still reads `pausing` or `paused`, and answer an error when it does not run in time.
   */
  async machineResume(a: { machine?: string; timeout_s?: number } = {}) {
    const waitMs = this.waitMs(a.timeout_s, RESUME_WAIT_S);
    const end = Date.now() + waitMs;
    let machine = await this.machine(a.machine);
    const id = machine.id;
    const what = `machine ${id}`;
    const pending = () =>
      new OpError(
        "machine.start_pending",
        `${what} isn't running after ${Math.round(waitMs / 1000)} s (last state: ${machine.state}). Run the same command again.`,
        EXIT.timeout,
        machineView(machine),
      );
    // The server can hold one request for a minute: the limit counts for that too.
    const inTime = async <T>(p: Promise<T>): Promise<T> => {
      let timer: ReturnType<typeof setTimeout> | undefined;
      const late = new Promise<never>((_, no) => (timer = setTimeout(() => no(pending()), Math.max(0, end - Date.now()))));
      return Promise.race([this.core(what, p), late]).finally(() => clearTimeout(timer));
    };
    for (let asked = Number.NEGATIVE_INFINITY, state = "paused"; ; await sleep(RESUME_READ_MS)) {
      if ((state === "paused" || state === "pausing") && Date.now() - asked >= RESUME_ASK_MS) {
        await inTime(this.client.machineAction(id, "resume"));
        asked = Date.now();
      }
      machine = (await inTime(this.client.call<{ machine: MachineInfo }>("GET", `/v1/machines/${id}`))).machine;
      state = machine.state;
      if (state === "ready" || state === "busy") return machineView(machine);
      if (state === "deleted" || state === "error")
        throw new OpError("machine.not_resumable", `${what} can't be resumed (state: ${state}).`, EXIT.failed, machineView(machine));
      if (Date.now() >= end || this.o.signal?.aborted) throw pending();
    }
  }
  machineDelete(a: { machine?: string } = {}) {
    return this.act(a.machine, "delete");
  }

  async machineSnapshot(a: { machine?: string; name?: string } = {}) {
    const m = await this.machine(a.machine);
    const r = (await this.core(`machine ${m.id}`, this.client.machineAction(m.id, "snapshot", a.name ? { name: a.name } : {}))) as {
      snapshotId: string;
      snapshot?: SnapshotInfo;
    };
    return { machine_id: m.id, snapshot_id: r.snapshotId, ...(r.snapshot ? { name: r.snapshot.name, size: r.snapshot.size, created_at: r.snapshot.createdAt } : {}) };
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

  // Machine lifecycle (server/control/src/features/machines-lifecycle.ts).

  private async patch(sel: string | undefined, body: Record<string, unknown>) {
    const m = await this.machine(sel);
    const r = await this.area<MachineLifecycleResponse>(`PATCH /v1/machines/${m.id}`, body);
    return { ...machineView(r.machine), keep_until: r.keepUntil };
  }

  async machineResize(a: { machine?: string; size?: string }) {
    const to = size(a.size);
    if (!to) throw new OpError("usage", "resize needs a size: sm, md, lg, xl or 2xl", EXIT.usage);
    const m = await this.machine(a.machine);
    const r = await this.area<{ machine: MachineInfo }>(`POST /v1/machines/${m.id}/resize`, { size: to });
    return { ...machineView(r.machine), resized_from: m.size };
  }

  machineRename(a: { machine?: string; name: string }) {
    return this.patch(a.machine, { name: a.name });
  }

  /**
   * Keep a machine: it is never idle-paused and nothing deletes it. `for_s` ends the keep after
   * that long; `off` lets idle pause apply again.
   */
  machineKeep(a: { machine?: string; off?: boolean; for_s?: number }) {
    if (a.off) return this.patch(a.machine, { keep: false });
    return this.patch(a.machine, { keep: true, ttlAt: null, ...(a.for_s ? { keepForMs: Math.round(a.for_s * 1000) } : { keepUntil: null }) });
  }

  /** Let a machine sit idle this long before it pauses; 0 means never, null the server default. */
  machineKeepWarm(a: { machine?: string; idle_ms: number | null }) {
    return this.patch(a.machine, { idlePauseMs: a.idle_ms });
  }

  /** Delete the machine by itself after this long; null clears it. */
  machineTtl(a: { machine?: string; ttl_s: number | null }) {
    return this.patch(a.machine, a.ttl_s === null ? { ttlAt: null } : { ttlMs: Math.round(a.ttl_s * 1000) });
  }

  async machineFork(a: { machine?: string; name?: string; size?: string }) {
    const m = await this.machine(a.machine);
    const r = await this.area<{ machine: MachineInfo }>(`POST /v1/machines/${m.id}/fork`, { name: a.name, size: size(a.size) });
    return { ...machineView(r.machine), new_machine: true, forked_from: m.id };
  }

  /**
   * Puts a snapshot's disk in a machine's place: the same name, size and settings on a new
   * machine_id. The original is deleted unless `keep_original`.
   */
  async machineRestore(a: { machine?: string; snapshot: string; keep_original?: boolean }) {
    const m = await this.machine(a.machine);
    const snap = await this.snapshot(a.snapshot);
    const r = await this.area<{ machine: MachineInfo; replaced: string | null }>(`POST /v1/machines/${m.id}/restore`, {
      snapshotId: snap.id,
      keepOriginal: !!a.keep_original,
    });
    return { ...machineView(r.machine), restored_from: snap.id, replaced: r.replaced };
  }

  /** A snapshot by id, or by name when one snapshot has it. */
  private async snapshot(sel: string): Promise<SnapshotInfo> {
    const { snapshots } = await this.area<{ snapshots: SnapshotInfo[] }>("GET /v1/snapshots");
    const hits = snapshots.filter((x) => x.id === sel);
    if (!hits.length) hits.push(...snapshots.filter((x) => x.name === sel));
    if (hits.length === 1) return hits[0]!;
    if (!hits.length) throw new OpError("snapshot.not_found", `no snapshot ${sel}`, EXIT.notFound);
    throw new OpError("snapshot.ambiguous", `${hits.length} snapshots are named ${sel}; use an id`, EXIT.usage);
  }

  async snapshotList(a: { machine?: string } = {}) {
    const path = a.machine ? `/v1/machines/${(await this.machine(a.machine)).id}/snapshots` : "/v1/snapshots";
    return { snapshots: (await this.area<{ snapshots: SnapshotInfo[] }>(`GET ${path}`)).snapshots.map(snapshotView) };
  }

  /** A new machine from a snapshot (`machineRestore` replaces an existing machine instead). */
  async snapshotRestore(a: { snapshot: string; name?: string; size?: string }) {
    const snap = await this.snapshot(a.snapshot);
    const r = await this.area<{ machine: MachineInfo }>(`POST /v1/snapshots/${encodeURIComponent(snap.id)}/machines`, { name: a.name, size: size(a.size) });
    return { ...machineView(r.machine), new_machine: true, restored_from: snap.id };
  }

  async snapshotDelete(a: { snapshot: string }) {
    const snap = await this.snapshot(a.snapshot);
    await this.area(`DELETE /v1/snapshots/${encodeURIComponent(snap.id)}`);
    return { snapshot_id: snap.id, deleted: true };
  }

  /** The team's machine caps and how much of them is used. */
  async limits() {
    return limitsView(await this.area<LimitsResponse>("GET /v1/limits"));
  }

  /** Sets a team's caps (the operator only). null puts a cap back to the server's default. */
  async limitsSet(a: { team: string; max_machines?: number | null; max_running?: number | null }) {
    const body = { ...(a.max_machines !== undefined ? { maxMachines: a.max_machines } : {}), ...(a.max_running !== undefined ? { maxRunning: a.max_running } : {}) };
    return limitsView(await this.area<LimitsResponse>(`PUT /v1/teams/${encodeURIComponent(a.team)}/limits`, body));
  }

  /** Machines waiting for a claim, per size: running pool spares and paused spares. */
  async spares() {
    const r = await this.area<SparesResponse>("GET /v1/spares");
    return {
      spares: Object.entries(r.spares).map(([sz, v]) => ({ size: sz, running: v!.running, warming: v!.warming, paused: v!.paused, want_paused: v!.wantPaused })),
    };
  }

  /**
   * A login to the machine's sshd that expires by itself. The machine has no inbound port:
   * ssh reaches it through a tunnel on the live socket (`cloud-ts machine ssh` sets that up).
   */
  async machineSsh(a: { machine?: string; ttl_s?: number; public_key?: string }) {
    const m = await this.machine(a.machine);
    const r = await this.area<SshAccess>(`POST /v1/machines/${m.id}/ssh`, { ttlSec: a.ttl_s, publicKey: a.public_key });
    return {
      machine_id: m.id,
      host: r.host,
      user: r.user,
      port: r.port,
      mode: r.mode,
      expires_at: r.expiresAt,
      public_key: r.publicKey,
      private_key: r.privateKey,
      known_hosts: r.knownHosts,
      via: "tunnel" as const,
    };
  }

  // ---------- files and terminals on a machine ----------

  private async filesRoute(machine: string | undefined, op: string, path?: string) {
    const m = await this.machine(machine);
    return { m, route: `/v1/machines/${m.id}/files/${op}${path === undefined ? "" : `?path=${encodeURIComponent(path)}`}` };
  }

  async fileList(a: { machine?: string; path?: string }) {
    const { m, route } = await this.filesRoute(a.machine, "list", a.path ?? "");
    const r = await this.area<FsListed>(`GET ${route}`);
    return { machine_id: m.id, path: r.path, entries: r.entries.map(fileView), truncated: r.truncated };
  }

  async fileStat(a: { machine?: string; path: string }) {
    const { m, route } = await this.filesRoute(a.machine, "stat", a.path);
    return { machine_id: m.id, ...fileView(await this.area<FsEntry>(`GET ${route}`)) };
  }

  /** A file's bytes (for a CLI that writes them out). */
  async fileBytes(a: { machine?: string; path: string }): Promise<Uint8Array> {
    const { route } = await this.filesRoute(a.machine, "content", a.path);
    try {
      return new Uint8Array(await (await this.client.raw("GET", route)).arrayBuffer());
    } catch (e) {
      throw toOpError(e, `GET ${route.replace(/\?.*$/, "")}`, true);
    }
  }

  /** A file's contents as text (or base64), at most `max_bytes` of it (default 256 KiB). */
  async fileRead(a: { machine?: string; path: string; encoding?: string; max_bytes?: number; offset?: number }) {
    const max = Math.max(1, Math.min(a.max_bytes ?? 256 * 1024, 8 * 1024 * 1024));
    const { m, route } = await this.filesRoute(a.machine, "content", a.path);
    let r: Response;
    try {
      r = await this.client.raw("GET", `${route}&offset=${a.offset ?? 0}&length=${max}`);
    } catch (e) {
      throw toOpError(e, `GET ${route.replace(/\?.*$/, "")}`, true);
    }
    const bytes = new Uint8Array(await r.arrayBuffer());
    const size = Number(r.headers.get("x-file-size") ?? bytes.length);
    const base64 = a.encoding === "base64";
    return {
      machine_id: m.id,
      path: a.path,
      size,
      encoding: base64 ? "base64" : "utf8",
      content: base64 ? Buffer.from(bytes).toString("base64") : new TextDecoder().decode(bytes),
      truncated: (a.offset ?? 0) + bytes.length < size,
    };
  }

  async fileWrite(a: { machine?: string; path: string; content: string | Uint8Array; encoding?: string; append?: boolean; mkdirs?: boolean }) {
    const { m, route } = await this.filesRoute(a.machine, "content", a.path);
    const body = typeof a.content === "string" && a.encoding === "base64" ? new Uint8Array(Buffer.from(a.content, "base64")) : a.content;
    try {
      const r = (await (await this.client.raw("PUT", `${route}${a.append ? "&append=1" : ""}${a.mkdirs === false ? "" : "&mkdirs=1"}`, body)).json()) as { path: string; size: number };
      return { machine_id: m.id, path: r.path, size: r.size };
    } catch (e) {
      throw toOpError(e, `PUT ${route.replace(/\?.*$/, "")}`, true);
    }
  }

  async fileMkdir(a: { machine?: string; path: string }) {
    const { m, route } = await this.filesRoute(a.machine, "mkdir");
    return { machine_id: m.id, ...fileView(await this.area<FsEntry>(`POST ${route}`, { path: a.path })) };
  }

  async fileDelete(a: { machine?: string; path: string; recursive?: boolean }) {
    const { m, route } = await this.filesRoute(a.machine, "delete");
    await this.area(`POST ${route}`, { path: a.path, recursive: !!a.recursive });
    return { machine_id: m.id, path: a.path, deleted: true };
  }

  async fileRename(a: { machine?: string; from: string; to: string; overwrite?: boolean }) {
    const { m, route } = await this.filesRoute(a.machine, "rename");
    await this.area(`POST ${route}`, { from: a.from, to: a.to, overwrite: !!a.overwrite });
    return { machine_id: m.id, from: a.from, to: a.to };
  }

  /** The terminals open on a machine (they outlive their viewers). */
  async terminalList(a: { machine?: string }) {
    const m = await this.machine(a.machine);
    const r = await this.area<{ terms: TermInfo[] }>(`GET /v1/machines/${m.id}/terminals`);
    return {
      machine_id: m.id,
      terminals: r.terms.map((t) => ({ terminal_id: t.termId, command: t.cmd.join(" "), cwd: t.cwd, cols: t.cols, rows: t.rows, viewers: t.viewers, exited: t.exited, exit_code: t.code, created_at: t.createdAt })),
    };
  }

  async terminalKill(a: { machine?: string; terminal: string }) {
    const m = await this.machine(a.machine);
    await this.area(`DELETE /v1/machines/${m.id}/terminals/${encodeURIComponent(a.terminal)}`);
    return { machine_id: m.id, terminal_id: a.terminal, killed: true };
  }

  // ---------- model usage, hosts, moved chats ----------

  /** What the machines' model calls used, through the control plane's model route. */
  async modelUsage(a: { thread?: string; machine?: string; group_by?: string; since_ms?: number; rows?: boolean }) {
    const q = new URLSearchParams();
    if (a.thread) q.set("threadId", (await this.thread(a.thread)).id);
    if (a.machine) q.set("machineId", (await this.machine(a.machine)).id);
    if (a.group_by) q.set("groupBy", a.group_by);
    if (a.since_ms !== undefined) q.set("since", String(a.since_ms));
    if (a.rows) q.set("rows", "1");
    const r = await this.area<ModelUsageResponse>(`GET /v1/model-route/usage${q.size ? `?${q}` : ""}`);
    const totals = (t: ModelUsageResponse["totals"]) => ({
      requests: t.requests,
      input_tokens: t.inputTokens,
      output_tokens: t.outputTokens,
      cache_read_tokens: t.cacheReadTokens,
      cache_write_tokens: t.cacheWriteTokens,
    });
    return {
      ...totals(r.totals),
      group_by: a.group_by ?? "thread",
      groups: r.groups.map((g) => ({ key: g.key, ...totals(g) })),
      ...(r.rows
        ? { rows: r.rows.map((x) => ({ ts: x.ts, thread_id: x.threadId, machine_id: x.machineId, family: x.family, api: x.api, model: x.model, credential: x.credential, status: x.status, outcome: x.outcome, input_tokens: x.inputTokens, output_tokens: x.outputTokens })) }
        : {}),
    };
  }

  /** Your computers that are connected and serve host calls, and what each allows. */
  async hostList() {
    const r = await this.area<{ hosts: { hostId: string; name?: string; operations: { name: string }[]; since: number }[] }>("GET /v1/host/hosts");
    return { hosts: r.hosts.map((h) => ({ host_id: h.hostId, name: h.name ?? null, operations: h.operations.map((o) => o.name), since: h.since })) };
  }

  async hostCalls(a: { thread?: string }) {
    const t = a.thread ? (await this.thread(a.thread)).id : undefined;
    const r = await this.area<{ calls: { id: string; threadId: string; machineId: string; hostId: string | null; operation: string; status: string; ms: number; ts: number }[] }>(
      `GET /v1/host/calls${t ? `?thread=${t}` : ""}`,
    );
    return { calls: r.calls.map((c) => ({ call_id: c.id, thread_id: c.threadId, machine_id: c.machineId, host_id: c.hostId, operation: c.operation, status: c.status, ms: c.ms, ts: c.ts })) };
  }

  /** Chats that moved between this computer and Cloud, and where each is now. */
  async moveList() {
    const r = await this.area<{ chats: MoveChat[] }>("GET /v1/move/chats");
    return { chats: r.chats.map(moveView) };
  }

  // ---------- environments ----------

  async environmentList() {
    return { environments: (await this.area<{ environments: EnvironmentInfo[] }>("GET /v1/environments")).environments.map(environmentView) };
  }

  /** An environment by id or name. */
  private async environment(sel: string): Promise<EnvironmentInfo> {
    const all = (await this.area<{ environments: EnvironmentInfo[] }>("GET /v1/environments")).environments;
    const hit = all.find((e) => e.id === sel) ?? all.find((e) => e.name === sel);
    if (!hit) throw new OpError("environment.not_found", `no environment ${sel}`, EXIT.notFound);
    return hit;
  }

  async environmentGet(a: { environment: string }) {
    return environmentView(await this.environment(a.environment));
  }

  /** Waits until the environment has a current snapshot (ready) or its build failed. */
  private async environmentSettle(id: string, timeoutS: number | undefined, buildId?: string): Promise<OpResult> {
    const end = Date.now() + this.waitMs(timeoutS, 1800);
    for (let wait = 50; ; wait = Math.min(wait * 1.5, 1000)) {
      const e = (await this.area<{ environment: EnvironmentInfo }>(`GET /v1/environments/${id}`)).environment;
      const b = e.build;
      const done = b && (!buildId || b.id === buildId) && (b.status === "ready" || b.status === "failed");
      if (done) return { ...environmentView(e), timed_out: false, exit: b.status === "failed" ? EXIT.failed : EXIT.ok };
      if (Date.now() >= end || this.o.signal?.aborted) return { ...environmentView(e), timed_out: true, exit: EXIT.timeout };
      await sleep(wait);
    }
  }

  /**
   * Defines an environment (a repo, a setup script and env vars) and builds its snapshot. With
   * `wait` it answers once the build is ready or failed.
   */
  async environmentCreate(a: {
    name: string;
    repo: string;
    ref?: string;
    setup?: string;
    env?: Record<string, string>;
    git_token?: string;
    size?: string;
    spares?: number;
    fetch_on_start?: boolean;
    build?: boolean;
    wait?: boolean;
    timeout_s?: number;
  }): Promise<OpResult> {
    const r = await this.area<{ environment: EnvironmentInfo }>("POST /v1/environments", {
      name: a.name,
      repo: repoSpec(a.repo, a.ref),
      setup: a.setup,
      env: a.env,
      gitToken: a.git_token,
      size: size(a.size),
      spares: a.spares,
      fetchOnStart: a.fetch_on_start,
      build: a.build,
    });
    const e = r.environment;
    if (a.wait && a.build !== false) return { ...(await this.environmentSettle(e.id, a.timeout_s)), created: true };
    return { ...environmentView(e), created: true, exit: EXIT.ok };
  }

  /** Changes an environment. A changed repo, setup, env or size rebuilds the snapshot. */
  async environmentUpdate(a: {
    environment: string;
    name?: string;
    repo?: string;
    ref?: string;
    setup?: string;
    env?: Record<string, string>;
    git_token?: string | null;
    size?: string;
    spares?: number;
    fetch_on_start?: boolean;
    wait?: boolean;
    timeout_s?: number;
  }): Promise<OpResult> {
    const cur = await this.environment(a.environment);
    const repo = a.repo ? repoSpec(a.repo, a.ref) : a.ref ? { url: cur.repo.url, ref: a.ref } : undefined;
    const r = await this.area<{ environment: EnvironmentInfo }>(`PATCH /v1/environments/${cur.id}`, {
      name: a.name,
      repo,
      setup: a.setup,
      env: a.env,
      gitToken: a.git_token,
      size: size(a.size),
      spares: a.spares,
      fetchOnStart: a.fetch_on_start,
    });
    const e = r.environment;
    const rebuilding = e.build && e.build.id !== cur.build?.id && e.build.status !== "ready" && e.build.status !== "failed";
    if (a.wait && rebuilding) return this.environmentSettle(e.id, a.timeout_s, e.build!.id);
    return { ...environmentView(e), exit: EXIT.ok };
  }

  /** Rebuilds an environment's snapshot (answers the running build when there is one). */
  async environmentBuild(a: { environment: string; wait?: boolean; timeout_s?: number }): Promise<OpResult> {
    const e = await this.environment(a.environment);
    const { build } = await this.area<{ build: EnvironmentBuild }>(`POST /v1/environments/${e.id}/build`);
    if (a.wait) return this.environmentSettle(e.id, a.timeout_s, build.id);
    return { environment_id: e.id, name: e.name, build: buildView(build), exit: EXIT.ok };
  }

  /** A build's status and log (the newest build when none is named); `since` tails a running one. */
  async environmentBuildLog(a: { environment: string; build?: string; since?: number }) {
    const e = await this.environment(a.environment);
    const buildId = a.build ?? e.build?.id;
    if (!buildId) throw new OpError("environment.no_build", `${e.name} was never built`, EXIT.notFound);
    const r = await this.area<EnvironmentBuildResponse>(`GET /v1/environments/${e.id}/builds/${buildId}?since=${a.since ?? 0}`);
    return { environment_id: e.id, build: buildView(r.build), log: r.log, log_offset: r.logOffset };
  }

  async environmentDelete(a: { environment: string }) {
    const e = await this.environment(a.environment);
    await this.area(`DELETE /v1/environments/${e.id}`);
    return { environment_id: e.id, name: e.name, deleted: true };
  }

  // ---------- repos ----------

  /** The checkouts on a machine and the folder each live chat runs in. */
  async repoList(a: { machine?: string } = {}) {
    const m = await this.machine(a.machine);
    if (m.state === "paused") await this.core(`machine ${m.id}`, this.client.machineAction(m.id, "resume"));
    const r = await this.area<RepoListResponse>(`GET /v1/machines/${m.id}/repos`);
    return { machine_id: m.id, repos: r.repos, sessions: r.sessions.map((x) => ({ session_id: x.sessionId, cwd: x.cwd })) };
  }

  /**
   * Moves a chat into a repository on its machine ("cd"): the checkout is made or reused, and the
   * chat's agent starts again in that folder with a fresh context.
   */
  async chatCd(a: { thread: string; repo: string; ref?: string; prompt?: string; update?: boolean; git_token?: string }) {
    const t = await this.thread(a.thread);
    const r = await this.area<RepoCdResponse>(`POST /v1/threads/${t.id}/repo`, {
      repo: repoSpec(a.repo, a.ref),
      prompt: a.prompt || undefined,
      update: a.update,
      gitToken: a.git_token,
    });
    const c = r.checkout;
    return { thread_id: t.id, machine_id: r.thread.machineId, cwd: c.cwd, dir: c.dir, head: c.head, branch: c.branch, reused: c.reused, sent: !!a.prompt, after: t.lastSeq, ...(c.warning ? { warning: c.warning } : {}) };
  }

  // ---------- GitHub ----------

  async githubStatus(a: { refresh?: boolean } = {}) {
    const r = await this.area<GithubStatus>(`GET /v1/github/status${a.refresh ? "?refresh=1" : ""}`);
    return {
      configured: r.configured,
      connected: r.connected,
      app_slug: r.appSlug,
      installations: r.installations.map((i) => ({
        installation_id: i.id,
        account: i.account,
        account_type: i.accountType,
        repository_selection: i.repositorySelection,
        suspended: i.suspended,
        connected_by: i.connectedBy,
        connected_at: i.connectedAt,
      })),
    };
  }

  /** The page to open in a browser to install the GitHub App for this team. */
  async githubConnect(a: { return_to?: string } = {}) {
    const r = await this.area<GithubConnectResponse>("POST /v1/github/connect", { returnTo: a.return_to });
    return { url: r.url, state: r.state };
  }

  /** Forgets an installation for this team (it does not uninstall the App on GitHub). */
  async githubDisconnect(a: { installation: number }) {
    await this.area(`DELETE /v1/github/installations/${a.installation}`);
    return { installation_id: a.installation, disconnected: true };
  }

  async githubRepos(a: { query?: string; installation?: number } = {}) {
    const q = new URLSearchParams();
    if (a.query) q.set("q", a.query);
    if (a.installation) q.set("installation_id", String(a.installation));
    const r = await this.area<GithubReposResponse>(`GET /v1/github/repos${q.size ? `?${q}` : ""}`);
    return {
      repos: r.repos.map((x) => ({ repo: x.fullName, private: x.private, default_branch: x.defaultBranch, can_push: x.canPush, installation_id: x.installationId })),
      truncated: r.truncated,
    };
  }

  private githubThreadView(threadId: string, r: GithubThreadStatus) {
    return { thread_id: threadId, github_login: r.githubLogin, github_user: r.githubUser, login_rejected: !!r.loginRejected, repo: r.repo, source: r.source, needs: r.needs };
  }

  /** Which GitHub credential serves a chat's repo, and what it needs when none does. */
  async githubThread(a: { thread: string }) {
    const t = await this.thread(a.thread);
    return this.githubThreadView(t.id, await this.area<GithubThreadStatus>(`GET /v1/github/threads/${t.id}`));
  }

  async githubThreadLogout(a: { thread: string }) {
    const t = await this.thread(a.thread);
    return this.githubThreadView(t.id, await this.area<GithubThreadStatus>(`DELETE /v1/github/threads/${t.id}/login`));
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
    git_token?: string;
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
    /** More fields of the start a caller prepared itself (a folder of this computer, a carried login, the caller's own id for the chat). */
    extra?: Record<string, unknown>;
  }): Promise<OpResult> {
    const t0 = performance.now();
    let agent = a.agent;
    let model = a.model;
    if (agent?.includes("/")) [agent, model] = [agent.split("/")[0], model ?? agent.split("/").slice(1).join("/")];
    const req: Omit<CreateThreadRequest, "repo"> & { repo?: RepoSpec; gitToken?: string } = {
      prompt: a.prompt || undefined,
      agent: oneOf("agent", agent, AGENTS) as AgentKind | undefined,
      model,
      // Any id the harness offers is accepted (`harness ls` names them), so these are not checked here.
      effort: (a.effort || undefined) as Effort | undefined,
      mode: (a.mode || undefined) as PermissionMode | undefined,
      cwd: a.cwd,
      size: size(a.size),
      title: a.title,
      projectId: a.project,
      usePool: a.use_pool,
    };
    if (a.cwd && a.repo) throw new OpError("usage", "--cwd and --repo do not go together", EXIT.usage);
    if (a.machine && a.machine_name) throw new OpError("usage", "name the machine one way: --machine or --name", EXIT.usage);
    if (a.repo) req.repo = repoSpec(a.repo, a.ref);
    else if (a.ref) {
      if (!a.environment) throw new OpError("usage", "--ref goes with --repo or --environment", EXIT.usage);
      req.repo = { ref: a.ref }; // another branch of the environment's repo
    }
    if (a.git_token) req.gitToken = a.git_token;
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
    // Resolved here so an unknown name fails this call, not the chat a moment later.
    if (a.environment) req.environmentId = (await this.environment(a.environment)).id;
    if (a.extra) Object.assign(req, a.extra);
    const tReq = performance.now();
    let thread = await this.core("chat", this.client.createThread(req as CreateThreadRequest));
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
    if (thread.cwd) out.cwd = thread.cwd;
    if (thread.repo) out.repo = thread.repo;
    out.stages = {
      request: round(request),
      ...marks,
      ...(firstTextSeen !== undefined ? { first_text_seen: round(firstTextSeen) } : {}),
      total: round(performance.now() - t0),
    };
    return { ...out, exit };
  }

  /**
   * Sends the next prompt. While a turn runs it waits in the chat's queue (`chat state` lists
   * it as `queued`); with `steer` it goes into the running turn instead. With `wait`, answers the reply.
   * A refusal's details say in `sent` whether Cloud has the prompt: false, true, or null when Cloud did not say.
   */
  async chatSend(a: SendArgs): Promise<OpResult> {
    const said: { sent: boolean | null } = { sent: false };
    try {
      return await this.sendPrompt(a, said);
    } catch (e) {
      const o = toOpError(e, "send");
      throw new OpError(o.code, o.message, o.exit, { ...(o.details as object | undefined), sent: said.sent });
    }
  }

  private async sendPrompt(a: SendArgs, said: { sent: boolean | null }): Promise<OpResult> {
    if (!a.text) throw new OpError("usage", "send needs a prompt", EXIT.usage);
    let t = await this.thread(a.thread);
    // A prompt sent before the agent's session exists would be dropped: wait for it.
    const end = Date.now() + Math.min(60_000, this.o.maxWaitMs ?? 60_000);
    while (t.marks.session_ready === undefined && t.status !== "error" && Date.now() < end) {
      await sleep(20);
      t = await this.core(`chat ${t.id}`, this.client.thread(t.id));
    }
    // A chat that never started says so here; one that ended later (its machine was deleted) is refused by Cloud, in Cloud's words.
    if (t.status === "error" && t.marks.session_ready === undefined) throw new OpError("chat.failed", "the chat failed to start; `chat read` shows why");
    if (t.marks.session_ready === undefined) throw new OpError("chat.not_ready", "the chat's agent is not ready yet; try again", EXIT.timeout);
    const after = t.lastSeq;
    said.sent = null;
    const sent = await this.client.prompt(t.id, a.text, a.steer ? { steer: true } : undefined).catch((e: unknown) => {
      // Cloud's own no. A timeout or a 5xx may be a proxy's, for a prompt that arrived.
      if (e instanceof CloudError && e.status < 500 && e.status !== 408) said.sent = false;
      throw toOpError(e, `chat ${t.id}`);
    });
    said.sent = true;
    const out: Record<string, unknown> = {
      thread_id: t.id,
      session_id: t.sessionId,
      machine_id: t.machineId,
      sent: true,
      ...(sent?.promptId ? { prompt_id: sent.promptId } : {}),
      ...(a.steer ? { steered: true } : {}),
      after,
    };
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

  /** Removes one chat, or every chat that ended in an error (`errored`): the record and its log; machines stay. */
  async chatDelete(a: { thread?: string; errored?: boolean }) {
    if (a.thread) {
      const t = await this.thread(a.thread);
      try {
        await this.client.deleteThread(t.id);
      } catch (e) {
        // The chat was just read, so a "no such route" here is the backend's: one older than this command, not a chat that is gone.
        if (e instanceof CloudError && e.noRoute) throw new OpError("server.unavailable", "this backend cannot remove chats yet (it is older than this command); the chat is still there", EXIT.unavailable, { route: "DELETE /v1/threads/:id" });
        throw toOpError(e, `chat ${t.id}`, false);
      }
      return { deleted: [t.id], failed: [] as string[] };
    }
    if (!a.errored) throw new OpError("usage", "name a chat, or pass errored to remove every chat that failed", EXIT.usage);
    const all = await this.core("chats", this.client.threads());
    const deleted: string[] = [];
    const failed: string[] = [];
    for (const t of all.filter((x) => x.status === "error")) {
      await this.client.deleteThread(t.id).then(
        () => deleted.push(t.id),
        () => failed.push(t.id),
      );
    }
    return { deleted, failed };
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
    await this.cardGone(t.id, a.request_id);
    return { thread_id: t.id, request_id: a.request_id, option_id: a.option_id, answered: true };
  }

  /** Answers an ask-user question (`request_id` and the fields are in `chat state`). */
  async chatAnswer(a: { thread: string; request_id: string; action?: string; content?: Record<string, unknown> }) {
    const action = (oneOf("action", a.action, ["accept", "decline", "cancel"]) ?? "accept") as "accept" | "decline" | "cancel";
    const t = await this.thread(a.thread);
    await this.core(`chat ${t.id}`, this.client.answerQuestion(t.id, a.request_id, action, a.content));
    await this.cardGone(t.id, a.request_id);
    return { thread_id: t.id, request_id: a.request_id, action, answered: true };
  }

  /** Changes a chat's model, effort, mode or another harness setting mid-thread. */
  async chatConfig(a: { thread: string; model?: string; effort?: string; mode?: string; config?: Record<string, string> }) {
    const patch = { model: a.model || undefined, effort: a.effort || undefined, mode: a.mode || undefined, config: a.config };
    if (!patch.model && !patch.effort && !patch.mode && !Object.keys(patch.config ?? {}).length)
      throw new OpError("usage", "name what to change: model, effort, mode or a setting", EXIT.usage);
    const t = await this.thread(a.thread);
    await this.core(`chat ${t.id}`, this.client.configure(t.id, patch));
    const now = await this.core(`chat ${t.id}`, this.client.thread(t.id));
    return { thread_id: now.id, agent: now.agent, model: now.model ?? null, effort: now.effort ?? null, mode: now.mode ?? null, ...(now.config ? { config: now.config } : {}) };
  }

  /** Drops a prompt that still waits behind the running turn (`prompt_id` from `chat send` or `chat state`). */
  async chatUnqueue(a: { thread: string; prompt_id: string }) {
    const t = await this.thread(a.thread);
    await this.core(`chat ${t.id}`, this.client.unqueue(t.id, a.prompt_id));
    return { thread_id: t.id, prompt_id: a.prompt_id, unqueued: true };
  }

  /** Every harness with what it offers (models, efforts, modes, slash commands), as machines report it. */
  async harnessList(a: { machine?: string; probe?: string } = {}) {
    const machineId = a.machine ? (await this.machine(a.machine)).id : undefined;
    const list = () => this.area<{ harnesses: HarnessInfo[] }>(`GET /v1/harnesses${machineId ? `?machineId=${machineId}` : ""}`).then((r) => r.harnesses);
    if (a.probe) {
      // Start it once on a machine so its pickers are known, then wait for them.
      const kind = oneOf("harness", a.probe, AGENTS)!;
      await this.area(`POST /v1/harnesses/${kind}/probe`, { machineId });
      const end = Date.now() + Math.min(30_000, this.o.maxWaitMs ?? 30_000);
      while (Date.now() < end) {
        const h = (await list()).find((x) => x.id === kind);
        if (h?.options || h?.error) break;
        await sleep(100);
      }
    }
    return { harnesses: (await list()).map(harnessView) };
  }
}

function limitsView(r: LimitsResponse) {
  return { team_id: r.teamId, max_machines: r.caps.maxMachines, max_running: r.caps.maxRunning, machines: r.usage.machines, running: r.usage.running };
}

function exitOf(s: TurnState, timedOut: boolean): number {
  if (s === "failed") return EXIT.failed;
  if (s === "permission_waiting" || s === "question_waiting") return EXIT.usage;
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
    // The server's own code for a refusal (a plan gate, a team the caller is not in), kept beside this layer's code:
    // a caller that speaks the server's vocabulary reads `backend_code`.
    const said = e.refusal ? { backend_code: e.refusal.code, backend_message: e.message, ...(e.refusal.details ? { backend_details: e.refusal.details } : {}) } : {};
    if (e.status === 401) return new OpError("auth.required", `not signed in to this server (${e.message}); run \`cloud-ts login\``, EXIT.auth, { status: 401, ...said });
    if (e.status === 403) return new OpError("auth.forbidden", `not allowed: ${e.message}`, EXIT.auth, { status: 403, ...said });
    if (e.refusal && e.status !== 404) return new OpError("server.refused", e.message || `${what} failed (${e.status})`, EXIT.failed, { status: e.status, ...said });
    if (e.noRoute && areaRoute) return new OpError("server.unavailable", `not available on this server: ${what} (${e.status})`, EXIT.unavailable, { route: what });
    if (e.status === 404) return new OpError("not_found", e.message && !/^not found$/i.test(e.message) ? e.message : `${what}: not found`, EXIT.notFound, e.refusal ? said : undefined);
    return new OpError("server.refused", e.message || `${what} failed (${e.status})`, EXIT.failed, { status: e.status });
  }
  const msg = (e as Error)?.message ?? String(e);
  if (e instanceof TypeError || /ECONNREFUSED|ConnectionRefused|Unable to connect|fetch failed|ENOTFOUND/i.test(`${(e as { code?: string })?.code ?? ""} ${msg}`))
    return new OpError("server.unreachable", `cannot reach the server: ${msg}`, EXIT.unreachable);
  return new OpError("failed", msg, EXIT.failed);
}
