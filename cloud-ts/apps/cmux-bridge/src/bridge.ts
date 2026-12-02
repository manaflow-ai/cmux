import { CloudClient, CloudError, type LiveSocket } from "@cloud-ts/client";
import type {
  AgentKind,
  ChatEvent,
  CreateThreadRequest,
  Effort,
  FromControl,
  MachineSize,
  PermissionMode,
  RepoRef,
  StoredEvent,
  ThreadInfo,
} from "@cloud-ts/protocol";
import { SIZES } from "@cloud-ts/protocol";
import { type Json, RpcError, type RpcPeer } from "./rpc.ts";
import { type SessionRecord, SessionStore } from "./state.ts";

// The cmux side of Cloud v2: an ACP agent whose sessions are Cloud v2 threads.
//
// cmux's agent daemon runs every chat as an ACP session of some harness process and the
// composer page renders that session. This process is such a harness. `session/new` makes a
// chat with no thread yet; the first `session/prompt` creates the thread with the prompt
// pipelined (one request, as the web client does); thread events come back on the live socket
// and leave as `session/update`; a permission event becomes `session/request_permission`.
// `session/load` replays the thread's log, so a reopened chat or a restarted bridge shows it.
// The machine, its pause and its resume are the control plane's: a follow-up to a thread on a
// paused machine is one `prompt` call, which resumes it.

export type BridgeOptions = {
  baseUrl: string;
  /**
   * What the bridge signs in with, sent as `Authorization: Bearer` and as `?token=` on the
   * socket: a Cloud v2 API token (cmux_pat_...), the cmux account's JWT when the control plane
   * trusts its identity provider, or a local control plane's own token.
   */
  token?: string;
  /** The team to act in, for a credential that is not bound to one (an account JWT). */
  team?: string;
  /** Harness a new chat runs on the machine unless the chat picks another. */
  agent: AgentKind;
  size: MachineSize;
  /** Where the chat-to-thread map is kept. */
  statePath: string;
  /** Model ids offered when the control plane serves no options route yet. */
  models?: string[];
  /** How long a cancelled turn may go without its `turn_end` before the bridge ends it. */
  cancelGraceMs?: number;
  log?: (line: string) => void;
};

/** `GET /v1/options` (see docs/composer-integration.md, "needs from v2"). */
export type CloudOptions = {
  agents?: {
    id: AgentKind;
    name?: string;
    models?: { id: string; name?: string; efforts?: Effort[]; defaultEffort?: Effort }[];
    defaultModel?: string;
    modes?: { id: PermissionMode; name?: string }[];
  }[];
  sizes?: MachineSize[];
};

const MODES: { id: PermissionMode; name: string; description: string }[] = [
  { id: "default", name: "Default", description: "Asks before edits and commands" },
  { id: "acceptEdits", name: "Accept Edits", description: "Edits files without asking" },
  { id: "plan", name: "Plan", description: "Plans without changing anything" },
  { id: "bypassPermissions", name: "Bypass Permissions", description: "Never asks" },
];
const EFFORTS: Effort[] = ["low", "medium", "high", "xhigh", "max"];
const AGENTS: AgentKind[] = ["claude", "codex", "echo"];
const STOPS = new Set(["end_turn", "max_tokens", "max_turn_requests", "refusal", "cancelled"]);

/** Config option ids the bridge offers beside ACP's own mode and model. */
export const OPTION = { size: "cloud_machine_size", effort: "effort" } as const;

type Turn = {
  resolve: (r: Json) => void;
  reject: (e: Error) => void;
  cancelled: boolean;
  failed?: string;
  timer?: ReturnType<typeof setTimeout>;
};

type Session = SessionRecord & {
  id: string;
  /** Last event seq sent on to cmux; anything at or below it is a repeat. */
  lastSeq: number;
  turn?: Turn;
  tools: Set<string>;
  /** A `session/load` waiting for its snapshot. */
  loading?: { resolve: () => void; reject: (e: Error) => void; replay: boolean };
  subscribed: boolean;
  thread?: ThreadInfo;
  /** While the thread starts: the stage its start is in. */
  stage?: string;
};

export class Bridge {
  private readonly client: CloudClient;
  private live: LiveSocket | null = null;
  private readonly store: SessionStore;
  private readonly sessions = new Map<string, Session>();
  private readonly byThread = new Map<string, Session>();
  private options: CloudOptions | null | undefined;

  constructor(
    private readonly peer: RpcPeer,
    private readonly o: BridgeOptions,
  ) {
    this.client = new CloudClient({ baseUrl: o.baseUrl, token: o.token, team: o.team });
    this.store = new SessionStore(o.statePath);
    peer.onRequest = (method, params) => this.onRequest(method, params);
    peer.onNotify = (method, params) => this.onNotify(method, params);
    peer.onClose = () => this.close();
  }

  close() {
    this.live?.close();
    this.live = null;
    for (const s of this.sessions.values()) if (s.turn?.timer) clearTimeout(s.turn.timer);
  }

  private log(line: string) {
    this.o.log?.(line);
  }

  // ---------- ACP: requests from cmux ----------

  private async onRequest(method: string, p: Json): Promise<unknown> {
    this.log(`<- ${method} ${JSON.stringify(p).slice(0, 4000)}`);
    switch (method) {
      case "initialize":
        return {
          protocolVersion: 1,
          agentCapabilities: {
            loadSession: true,
            promptCapabilities: { image: false, audio: false, embeddedContext: true },
            mcpCapabilities: { http: false, sse: false },
            sessionCapabilities: { resume: {} },
          },
          agentInfo: { name: "cmux-cloud-v2", title: "cmux Cloud v2", version: "0.1.0" },
          authMethods: [],
        };
      case "authenticate":
        return {};
      case "session/new":
        return this.newSession(p);
      case "session/load":
        return this.loadSession(p, true);
      case "session/resume":
      case "session/unstable_resume":
        return this.loadSession(p, false);
      case "session/prompt":
        return this.prompt(p);
      case "session/set_mode":
        return this.setOption(p, "mode", String(p.modeId ?? ""));
      case "session/set_model":
      case "session/unstable_set_model":
        return this.setOption(p, "model", String(p.modelId ?? ""));
      case "session/set_config_option":
        return this.setConfigOption(p);
      default:
        throw new RpcError(-32601, `method not found: ${method}`);
    }
  }

  private onNotify(method: string, p: Json) {
    this.log(`<- (notify) ${method} ${JSON.stringify(p).slice(0, 500)}`);
    if (method === "session/cancel") this.cancel(String(p.sessionId ?? ""));
  }

  private session(p: Json): Session {
    const s = this.sessions.get(String(p.sessionId ?? ""));
    if (!s) throw new RpcError(-32002, `no session ${String(p.sessionId)}`);
    return s;
  }

  private async cloudOptions(): Promise<CloudOptions | null> {
    if (this.options !== undefined) return this.options;
    try {
      this.options = await this.client.call<CloudOptions>("GET", "/v1/options");
    } catch {
      this.options = null; // the route is not there yet: the built-in lists below
    }
    return this.options;
  }

  private async newSession(p: Json) {
    const cwd = typeof p.cwd === "string" ? p.cwd : undefined;
    const id = `cv2_${crypto.randomUUID().replaceAll("-", "")}`;
    const rec: SessionRecord = {
      agent: this.o.agent,
      mode: "default",
      size: this.o.size,
      cwd,
      // The chat's folder on this computer names what the machine clones: the folder itself is
      // not copied (docs/composer-integration.md, "needs from v2").
      repo: repoOf(cwd) ?? gitRepoOf(cwd),
      createdAt: Date.now(),
    };
    this.store.put(id, rec);
    const s = this.adopt(id, rec);
    return { sessionId: id, ...(await this.sessionState(s)), _meta: this.meta(s) };
  }

  private adopt(id: string, rec: SessionRecord): Session {
    const s: Session = { ...rec, id, lastSeq: 0, tools: new Set(), subscribed: false };
    this.sessions.set(id, s);
    if (s.threadId) this.byThread.set(s.threadId, s);
    return s;
  }

  /** Modes, models and config options as cmux's pickers read them. */
  private async sessionState(s: Session) {
    const opts = await this.cloudOptions();
    const agent = opts?.agents?.find((a) => a.id === s.agent);
    type Model = NonNullable<NonNullable<CloudOptions["agents"]>[number]["models"]>[number];
    // One picker lists every agent's models, each id `<agent>/<model>`: picking a model picks
    // the agent the machine runs. Once the thread exists only its own agent's models stay.
    const started = Boolean(s.threadId);
    const listed = (opts?.agents ?? []).filter((a) => !started || a.id === s.agent);
    const models: Model[] = listed.length
      ? listed.flatMap((a) => (a.models ?? []).map((m) => ({ ...m, id: `${a.id}/${m.id}`, name: m.name ?? m.id })))
      : (this.o.models ?? []).map((id) => ({ id, name: id }));
    const modes = agent?.modes?.map((m) => ({ id: m.id, name: m.name ?? m.id })) ?? MODES;
    const picked = s.model ?? agent?.defaultModel;
    const model =
      picked === undefined
        ? models[0]?.id
        : (models.find((m) => m.id === `${s.agent}/${picked}` || m.id === picked)?.id ?? `${s.agent}/${picked}`);
    const efforts = models.find((m) => m.id === model)?.efforts ?? EFFORTS;
    const select = (id: string, name: string, category: string, value: string, values: { value: string; name: string }[]) => ({
      id,
      name,
      category,
      type: "select",
      currentValue: value,
      options: values,
    });
    return {
      modes: { currentModeId: s.mode, availableModes: modes },
      ...(models.length
        ? { models: { currentModelId: model, availableModels: models.map((m) => ({ modelId: m.id, name: m.name ?? m.id })) } }
        : {}),
      configOptions: [
        select(
          OPTION.effort,
          "Effort",
          "thought_level",
          s.effort ?? "medium",
          efforts.map((e) => ({ value: e, name: e })),
        ),
        // How big a machine is a pick of the start: fixed once the thread exists.
        ...(started
          ? []
          : [
              select(
                OPTION.size,
                "Machine size",
                "cloud",
                s.size,
                (opts?.sizes ?? (Object.keys(SIZES) as MachineSize[])).map((z) => ({ value: z, name: z })),
              ),
            ]),
      ],
    };
  }

  private meta(s: Session): Json {
    return {
      "cmux.cloud": {
        backend: "v2",
        threadId: s.threadId ?? null,
        machineId: s.thread?.machineId ?? null,
        marks: s.thread?.marks ?? null,
        stage: s.stage ?? null,
      },
    };
  }

  private async setOption(p: Json, key: "mode" | "model" | "effort" | "size", value: string) {
    const s = this.session(p);
    if (!value) throw new RpcError(-32602, `no ${key} given`);
    if (key === "size" && s.threadId) throw new RpcError(-32602, "the chat's machine size is fixed once it has started");
    let sent = value;
    if (key === "mode") s.mode = value as PermissionMode;
    else if (key === "model") {
      // `<agent>/<model>` picks the agent too; `<agent>/default` is the agent's own default model.
      const [agent, model] = splitModel(value);
      if (agent && agent !== s.agent) {
        if (s.threadId) throw new RpcError(-32602, `this chat runs ${s.agent}; start a new chat for ${agent}`);
        s.agent = agent;
      }
      s.model = model;
      sent = model ?? "";
    } else if (key === "effort") s.effort = value as Effort;
    else s.size = value as MachineSize;
    this.persist(s);
    if (s.threadId && sent && key !== "size") {
      // A running thread's pick changes on the machine ("needs from v2"); until the route
      // exists the pick is kept here and the log says it did not reach the machine.
      try {
        await this.client.call("POST", `/v1/threads/${s.threadId}/options`, { [key]: sent });
      } catch (e) {
        if (!(e instanceof CloudError) || e.status !== 404) throw new RpcError(-32603, (e as Error).message);
        this.log(`thread options route missing: ${key} kept locally`);
      }
    }
    return { ...(await this.sessionState(s)), _meta: this.meta(s) };
  }

  private setConfigOption(p: Json) {
    const id = String(p.configId ?? p.optionId ?? "");
    const value = String(p.value ?? "");
    if (id === OPTION.effort) return this.setOption(p, "effort", value);
    if (id === OPTION.size) return this.setOption(p, "size", value);
    if (id === "mode") return this.setOption(p, "mode", value);
    if (id === "model") return this.setOption(p, "model", value);
    throw new RpcError(-32602, `unknown option ${id}`);
  }

  private persist(s: Session) {
    const { id, lastSeq: _l, turn: _t, tools: _o, loading: _g, subscribed: _s, thread: _h, ...rec } = s;
    this.store.put(id, rec);
  }

  // ---------- turns ----------

  private async prompt(p: Json): Promise<Json> {
    const s = this.session(p);
    if (s.turn) throw new RpcError(-32603, "a turn is already running in this chat");
    const text = promptText(p.prompt);
    const done = new Promise<Json>((resolve, reject) => {
      s.turn = { resolve, reject, cancelled: false };
    });
    const turn = s.turn!;
    try {
      if (!s.threadId) {
        const req: CreateThreadRequest = {
          prompt: text,
          agent: s.agent,
          model: s.model,
          effort: s.effort,
          mode: s.mode,
          size: s.size,
          ...(s.repo ? { repo: s.repo } : {}),
          // The chat's own id: another computer, or this one without its state file, finds the thread by it.
          clientRef: s.id,
        };
        const thread = await this.client.createThread(req);
        s.threadId = thread.id;
        s.thread = thread;
        s.agent = thread.agent;
        this.byThread.set(thread.id, s);
        this.persist(s);
        this.subscribe(s, 0);
        if (turn.cancelled) void this.client.cancel(thread.id).catch(() => {});
      } else {
        // Events of earlier turns are already shown: only what follows this prompt is new.
        if (!s.subscribed) this.subscribe(s, await this.lastSeq(s));
        await this.client.prompt(s.threadId, text);
      }
    } catch (e) {
      s.turn = undefined;
      throw new RpcError(-32603, cloudMessage(e, this.o.baseUrl));
    }
    return done.finally(() => {
      if (turn.timer) clearTimeout(turn.timer);
    });
  }

  private async lastSeq(s: Session): Promise<number> {
    if (s.lastSeq) return s.lastSeq;
    s.lastSeq = (await this.client.thread(s.threadId!)).lastSeq;
    return s.lastSeq;
  }

  private cancel(sessionId: string) {
    const s = this.sessions.get(sessionId);
    const turn = s?.turn;
    if (!s || !turn) return;
    turn.cancelled = true;
    if (s.threadId) void this.client.cancel(s.threadId).catch(() => {});
    // A machine that never answers the cancel must not keep the chat "working" for good.
    turn.timer = setTimeout(() => this.endTurn(s, "cancelled"), this.o.cancelGraceMs ?? 5000);
  }

  private endTurn(s: Session, stop: string) {
    const turn = s.turn;
    if (!turn) return;
    s.turn = undefined;
    if (turn.timer) clearTimeout(turn.timer);
    if (stop === "error" && !turn.cancelled) return turn.reject(new RpcError(-32603, turn.failed ?? "the Cloud agent failed"));
    const stopReason = turn.cancelled ? "cancelled" : STOPS.has(stop) ? stop : "end_turn";
    turn.resolve({ stopReason, _meta: this.meta(s) });
  }

  // ---------- history ----------

  private async loadSession(p: Json, replay: boolean) {
    const id = String(p.sessionId ?? "");
    let s = this.sessions.get(id);
    if (!s) {
      let rec = this.store.get(id);
      if (!rec?.threadId) {
        // Not in this computer's map (or made, but not written down): the control plane knows
        // the thread by the chat's id.
        const found = await this.client
          .call<{ threads: ThreadInfo[] }>("GET", `/v1/threads?clientRef=${encodeURIComponent(id)}`)
          .then((r) => r.threads[0])
          .catch(() => undefined);
        if (found) {
          rec = {
            ...(rec ?? { size: this.o.size, createdAt: found.createdAt }),
            threadId: found.id,
            agent: found.agent,
            model: found.model ?? undefined,
            effort: found.effort ?? undefined,
            mode: found.mode ?? rec?.mode ?? "default",
            repo: found.repo ?? undefined,
          };
          this.store.put(id, rec);
        }
      }
      if (!rec) throw new RpcError(-32002, `no session ${id}`);
      s = this.adopt(id, rec);
    }
    if (s.threadId) {
      try {
        s.thread = await this.client.thread(s.threadId);
      } catch (e) {
        throw new RpcError(-32603, cloudMessage(e, this.o.baseUrl));
      }
      if (replay || !s.subscribed) {
        const loaded = new Promise<void>((resolve, reject) => {
          s.loading = { resolve, reject, replay };
        });
        s.lastSeq = 0;
        s.tools.clear();
        this.subscribe(s, 0);
        await loaded;
      }
    }
    return { ...(await this.sessionState(s)), _meta: this.meta(s) };
  }

  // ---------- control plane -> cmux ----------

  private subscribe(s: Session, since: number) {
    if (!this.live) this.live = this.client.live((m) => this.onControl(m));
    s.subscribed = true;
    if (since > s.lastSeq) s.lastSeq = since;
    this.live.send({ op: "sub", threadId: s.threadId!, since });
  }

  private onControl(m: FromControl) {
    switch (m.op) {
      case "snapshot": {
        const s = this.byThread.get(m.threadId);
        if (!s) return;
        s.thread = m.thread;
        const loading = s.loading;
        s.loading = undefined;
        // A load replays the log as history; any other snapshot (the first subscribe of a new
        // thread, a reconnect) only carries events that may not have been sent on yet.
        for (const e of m.events) this.onEvent(s, e, loading ? (loading.replay ? "replay" : "skip") : "live");
        loading?.resolve();
        return;
      }
      case "event": {
        const s = this.byThread.get(m.threadId);
        if (s) this.onEvent(s, m.e, "live");
        return;
      }
      case "thread": {
        const s = this.byThread.get(m.thread.id);
        if (!s) return;
        s.thread = m.thread;
        if (m.thread.status === "error" && s.turn) this.endTurn(s, "error");
        return;
      }
      case "error": {
        this.log(`control: ${m.message}`);
        for (const s of this.sessions.values()) {
          if (!s.loading) continue;
          s.loading.reject(new RpcError(-32603, m.message));
          s.loading = undefined;
        }
        return;
      }
    }
  }

  private update(s: Session, update: Json) {
    this.peer.notify("session/update", { sessionId: s.id, update });
  }

  private onEvent(s: Session, e: StoredEvent, how: "live" | "replay" | "skip") {
    if (e.seq <= s.lastSeq) return;
    s.lastSeq = e.seq;
    const ev = e.ev as ChatEvent & { acp?: Json };
    if (how === "skip") {
      if (ev.t === "tool") s.tools.add(ev.id);
      return;
    }
    // The harness's own ACP update, when the machine passes it through, loses nothing.
    if (ev.acp && ev.t !== "permission" && typeof ev.acp.sessionUpdate === "string") return this.update(s, ev.acp);
    switch (ev.t) {
      case "user":
        // cmux drew the prompt it sent; only a replayed log needs it said again.
        if (how === "replay") this.update(s, { sessionUpdate: "user_message_chunk", content: { type: "text", text: ev.text } });
        return;
      case "text":
        return this.update(s, { sessionUpdate: "agent_message_chunk", content: { type: "text", text: ev.text } });
      case "thinking":
        return this.update(s, { sessionUpdate: "agent_thought_chunk", content: { type: "text", text: ev.text } });
      case "tool": {
        const status = ev.status === "done" ? "completed" : ev.status === "running" ? "in_progress" : ev.status;
        const content = ev.detail ? [{ type: "content", content: { type: "text", text: ev.detail } }] : undefined;
        const first = !s.tools.has(ev.id);
        s.tools.add(ev.id);
        return this.update(s, {
          sessionUpdate: first ? "tool_call" : "tool_call_update",
          toolCallId: ev.id,
          ...(first || ev.title ? { title: ev.title || "Tool" } : {}),
          ...(first ? { kind: "other" } : {}),
          status,
          ...(content ? { content } : {}),
        });
      }
      case "permission":
        if (how === "live") void this.askPermission(s, ev);
        return;
      case "error":
        if (s.turn) s.turn.failed = ev.message;
        return;
      case "turn_end":
        if (how === "live") this.endTurn(s, ev.stop);
        return;
      case "status":
        // The stage of a start (machine, clone, harness), for the start card.
        if (ev.status === "starting" && ev.detail) s.stage = ev.detail;
        else if (ev.status !== "starting") s.stage = undefined;
        return;
    }
  }

  private async askPermission(s: Session, ev: Extract<ChatEvent, { t: "permission" }> & { acp?: Json }) {
    const threadId = s.threadId!;
    const options = ev.options.map((o) => ({ optionId: o.id, name: o.label, kind: optionKind(o.id, o.label) }));
    let optionId = "";
    try {
      const r = await this.peer.request<{ outcome?: { outcome?: string; optionId?: string } }>("session/request_permission", {
        sessionId: s.id,
        toolCall: (ev.acp?.toolCall as Json | undefined) ?? { toolCallId: ev.id, title: ev.title, kind: "other", status: "pending" },
        options: (ev.acp?.options as Json[] | undefined) ?? options,
      });
      if (r.outcome?.outcome === "selected" && r.outcome.optionId) optionId = r.outcome.optionId;
    } catch (e) {
      this.log(`permission ask failed: ${(e as Error).message}`);
    }
    // Not answered (the turn was cancelled, or cmux went away): the machine's wait ends too.
    this.live?.send({ op: "permission", threadId, requestId: ev.id, optionId: optionId || "__cancel__" });
  }
}

// ---------- helpers ----------

/** `<agent>/<model>` as its agent and model; a bare id is a model of the chat's agent. */
export function splitModel(id: string): [AgentKind | undefined, string | undefined] {
  const slash = id.indexOf("/");
  const head = slash < 0 ? "" : id.slice(0, slash);
  if (!(AGENTS as string[]).includes(head)) return [undefined, id];
  const model = id.slice(slash + 1);
  return [head as AgentKind, model && model !== "default" ? model : undefined];
}

/** cmux names a GitHub repository to clone as the folder `github:owner/name[@ref]`. */
export function repoOf(cwd: string | undefined): RepoRef | undefined {
  const m = /^github:([\w.-]+)\/([\w.-]+?)(?:@(.+))?$/.exec(cwd ?? "");
  return m ? { owner: m[1]!, name: m[2]!, ...(m[3] ? { ref: m[3] } : {}) } : undefined;
}

/** The GitHub repository a folder on this computer is a checkout of, at its pushed branch. */
export function gitRepoOf(cwd: string | undefined): RepoRef | undefined {
  if (!cwd?.startsWith("/")) return undefined;
  const git = (...args: string[]) => {
    try {
      const r = Bun.spawnSync(["git", "-C", cwd, ...args], { stdout: "pipe", stderr: "ignore" });
      return r.exitCode === 0 ? r.stdout.toString().trim() : "";
    } catch {
      return "";
    }
  };
  const m = /github\.com[:/]([\w.-]+)\/([\w.-]+?)(?:\.git)?\/?$/.exec(git("config", "--get", "remote.origin.url"));
  if (!m) return undefined;
  // Only a branch the remote has can be cloned there.
  const upstream = git("rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}");
  const ref = upstream.startsWith("origin/") ? upstream.slice("origin/".length) : undefined;
  return { owner: m[1]!, name: m[2]!, ...(ref ? { ref } : {}) };
}

/** A prompt's content blocks as the one text the thread takes. */
export function promptText(blocks: unknown): string {
  if (typeof blocks === "string") return blocks;
  const out: string[] = [];
  for (const b of (Array.isArray(blocks) ? blocks : []) as Json[]) {
    // cmux adds context blocks about this computer and its own tool servers to every prompt.
    // Neither is true on the Cloud machine, so they stay here.
    if (((b._meta as Json | undefined)?.acpmux as Json | undefined)?.context === true) continue;
    if (b.type === "text") out.push(String(b.text ?? ""));
    else if (b.type === "resource_link") out.push(`@${String(b.uri ?? b.name ?? "")}`);
    else if (b.type === "resource") {
      const r = (b.resource ?? {}) as Json;
      if (typeof r.text === "string") out.push(`\n<file path="${String(r.uri ?? "")}">\n${r.text}\n</file>\n`);
      else out.push(`@${String(r.uri ?? "")}`);
    }
  }
  return out.join("");
}

function optionKind(id: string, label: string): string {
  const k = `${id} ${label}`.toLowerCase();
  const always = /always|session|don.t ask/.test(k);
  if (/reject|deny|no\b|cancel|decline/.test(k)) return always ? "reject_always" : "reject_once";
  return always ? "allow_always" : "allow_once";
}

function cloudMessage(e: unknown, baseUrl: string): string {
  if (e instanceof CloudError) return e.status === 401 ? "Cloud v2 refused the sign-in (check the token)" : e.message;
  const m = e instanceof Error ? e.message : String(e);
  return /connect|ECONNREFUSED|fetch/i.test(m) ? `Cloud v2 is not reachable at ${baseUrl}` : m;
}
