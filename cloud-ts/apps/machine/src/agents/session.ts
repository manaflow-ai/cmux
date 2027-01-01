import { mkdirSync, statSync } from "node:fs";
import type { ChatEvent, PromptPart, QueuedPrompt, SessionOptions, SessionResume, SlashCommand } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type { AcpHost, AcpProcess, Live } from "./acp.ts";
import { type Json, UpdateMapper, questionFields, slashCommands, toAcpPrompt, toolContent, toolLocations, turnUsage } from "./map.ts";
import { type AcpState, type Want, applyUpdate, applyWant, stateFrom, toOptions } from "./options.ts";
import type { AgentSession, ConfigPatch, Emit, PromptOpts } from "./types.ts";
import type { LoadWatch } from "../ext/move-load.ts";

type Item = { id: string; text: string; content?: PromptPart[] };
type Answer = { action: "accept" | "decline" | "cancel"; content?: Record<string, unknown> };

/** Replayed history (session/load) is dropped: the thread's log already has it. These still apply. */
const STATE_UPDATES = ["available_commands_update", "current_mode_update", "config_option_update"];

/**
 * One thread's session on an ACP harness: turns, the prompt queue and steering, pickers,
 * permission and question cards, and coming back after the adapter process died.
 */
export class AcpSession implements AgentSession {
  cwd = "";
  acpSessionId = "";
  private acp: AcpProcess | null = null;
  private state: AcpState = {};
  private mapper = new UpdateMapper();
  private commands: SlashCommand[] | undefined;
  private perms = new Map<string, (optionId: string | null) => void>();
  private questions = new Map<string, (a: Answer) => void>();
  private queue: Item[] = [];
  private busy = false;
  private cancelled = false; // cancel arrived during the current turn
  private readonly lifetime = new AbortController();
  /** A session/load is replaying history: dropped ("drop"), or shown past the turns the thread already has. */
  private replay: "drop" | { skip: number; turns: number; user: string | null } | null = null;
  private lastConfig = "";
  private reviving: Promise<void> | null = null;
  /** Setting changes run one at a time, and a turn waits for the ones before it. */
  private chain: Promise<unknown> = Promise.resolve();

  constructor(
    private readonly host: AcpHost,
    readonly sessionId: string,
    private readonly emit: Emit,
    private want: Want,
    private readonly env?: Record<string, string>,
  ) {}

  // ---------- wiring ----------

  /** Take over a created session (a warm one, or one just made). */
  adopt(live: Live) {
    this.acp = live.acp;
    this.acpSessionId = live.acpSessionId;
    this.cwd = live.cwd;
    this.state = live.state;
    this.commands = live.commands;
    this.wire(live.acp);
  }

  private wire(acp: AcpProcess) {
    acp.onNotify = (method, params) => this.onNotify(method, params);
    acp.onRequest = (method, params) => this.onRequest(method, params);
    acp.onExit = () => this.onExit(acp);
  }

  /** Applies the thread's wanted settings and announces the pickers and commands. Returns what failed. */
  async applyInitial(): Promise<string[]> {
    const errors = await applyWant(this.setter(), this.state, this.host.harness, this.want);
    if (errors.length) return errors;
    this.emitConfig(true);
    if (this.commands) this.emit({ t: "commands", commands: this.commands });
    return [];
  }

  private setter() {
    const acp = this.acp!;
    return { sessionId: this.acpSessionId, request: <T = Json>(method: string, params: Json) => acp.request<T>(method, params) };
  }

  /** The harness's own session id; it names the transcript (a moved chat is exported by it). */
  get agentSessionId(): string | undefined {
    return this.acpSessionId || undefined;
  }

  options(): SessionOptions {
    return toOptions(this.state, this.host.harness);
  }

  resumeInfo(): SessionResume | null {
    if (!this.acpSessionId) return null;
    const { model, effort, mode, config } = this.want;
    return { agent: this.host.kind, acpSessionId: this.acpSessionId, cwd: this.cwd, model, effort, mode, config };
  }

  private emitConfig(force = false) {
    const options = this.options();
    const s = JSON.stringify(options);
    if (!force && s === this.lastConfig) return;
    this.lastConfig = s;
    this.emit({ t: "config", options });
    this.host.note({ options });
  }

  // ---------- from the agent ----------

  private onNotify(method: string, params: Json) {
    if (method === "auth/status_update") {
      if (typeof params.state === "string") this.host.note({ auth: params.state });
      return;
    }
    if (method.startsWith("_auth/")) return; // the same, in an adapter's own shape (it names the account)
    if (typeof params.sessionId === "string" && params.sessionId !== this.acpSessionId) return;
    if (method !== "session/update") {
      // An adapter extension with no mapping (e.g. `_claude/rateLimit`): keep it whole.
      if (!this.replay) this.emit({ t: "raw", kind: method, data: params });
      return;
    }
    const u = (params.update ?? {}) as Json;
    const kind = String(u.sessionUpdate);
    if (this.replay && !STATE_UPDATES.includes(kind)) return this.replayed(u, kind);
    if (applyUpdate(this.state, u)) return this.emitConfig();
    if (kind === "available_commands_update") {
      // Adapters send the list again on every prompt (Claude's is ~90 skills): only a change is an event.
      const commands = slashCommands(u.availableCommands);
      if (JSON.stringify(commands) === JSON.stringify(this.commands)) return;
      this.commands = commands;
      this.host.note({ commands });
      if (this.replay) return;
    }
    for (const ev of this.mapper.map(u)) this.emit(ev);
  }

  /**
   * One update of a session/load replay. A moved chat's history is shown from the first user
   * turn the thread's log does not have (user turns included); otherwise all of it is dropped.
   */
  private replayed(u: Json, kind: string) {
    const r = this.replay;
    if (!r || r === "drop") return;
    if (kind === "user_message_chunk") {
      if (r.user === null) r.turns++;
      const c = u.content as Json | undefined;
      r.user = (r.user ?? "") + (c?.type === "text" ? String(c.text ?? "") : "");
      return;
    }
    this.flushReplayedUser();
    if (r.turns > r.skip) for (const ev of this.mapper.map(u)) this.emit(ev);
  }

  private flushReplayedUser() {
    const r = this.replay;
    if (!r || r === "drop" || r.user === null) return;
    if (r.turns > r.skip) this.emit({ t: "user", text: r.user });
    r.user = null;
  }

  private async onRequest(method: string, params: Json): Promise<unknown> {
    if (method === "session/request_permission") {
      const id = newId("perm");
      const tc = (params.toolCall ?? {}) as Json;
      const options = ((params.options ?? []) as Json[]).map((o) => ({ id: String(o.optionId), label: String(o.name ?? o.optionId), ...(typeof o.kind === "string" ? { kind: o.kind } : {}) }));
      const ev: Extract<ChatEvent, { t: "permission" }> = { t: "permission", id, title: String(tc.title ?? "Permission"), options };
      if (typeof tc.toolCallId === "string") ev.toolCallId = tc.toolCallId;
      const tool: NonNullable<typeof ev.tool> = {};
      if (typeof tc.kind === "string") tool.kind = tc.kind;
      const content = toolContent(tc.content);
      if (content?.length) tool.content = content;
      const locations = toolLocations(tc.locations);
      if (locations?.length) tool.locations = locations;
      if (tc.rawInput !== undefined && tc.rawInput !== null) tool.input = tc.rawInput;
      if (Object.keys(tool).length) ev.tool = tool;
      if (params._meta || tc._meta) ev.raw = { ...(params._meta ? { _meta: params._meta } : {}), ...(tc._meta ? { toolCall: { _meta: tc._meta } } : {}) };
      this.emit(ev);
      const optionId = await new Promise<string | null>((res) => this.perms.set(id, res));
      this.emit({ t: "resolved", id, kind: "permission", outcome: optionId ?? "cancelled" });
      return optionId === null ? { outcome: { outcome: "cancelled" } } : { outcome: { outcome: "selected", optionId } };
    }
    if (method === "elicitation/create") {
      // Ask-user: a form to fill in (claude-agent-acp renders AskUserQuestion this way), or a URL to open.
      const id = newId("ask");
      const ev: Extract<ChatEvent, { t: "question" }> = { t: "question", id, message: String(params.message ?? ""), fields: questionFields(params.requestedSchema) };
      if (typeof params.toolCallId === "string") ev.toolCallId = params.toolCallId;
      if (typeof params.url === "string") ev.url = params.url;
      ev.raw = params; // the schema itself (option previews, defaults) for a client that renders more
      this.emit(ev);
      const a = await new Promise<Answer>((res) => this.questions.set(id, res));
      this.emit({ t: "resolved", id, kind: "question", outcome: a.action, ...(a.content ? { content: a.content } : {}) });
      return a.action === "accept" ? { action: "accept", content: a.content ?? {} } : { action: a.action };
    }
    // A request we have no answer for: the adapter gets an error, and the chat keeps what it asked.
    this.emit({ t: "raw", kind: `request:${method}`, data: params });
    throw new Error(`unsupported client method ${method}`);
  }

  private settleCards() {
    for (const res of [...this.perms.values()]) res(null);
    this.perms.clear();
    for (const res of [...this.questions.values()]) res({ action: "cancel" });
    this.questions.clear();
  }

  private onExit(acp: AcpProcess) {
    if (this.acp !== acp) return;
    // The next prompt or setting change starts a new process and loads the session (ensure).
    this.acp = null;
    this.settleCards();
  }

  // ---------- coming back ----------

  private requireProject(cwd: string, opening?: AcpProcess) {
    if (!this.host.harness.requireSavedSession || statSync(cwd, { throwIfNoEntry: false })?.isDirectory()) return;
    if (opening) {
      this.onExit(opening);
      opening.abort();
    }
    throw new Error("Restore the original chat folder, then try again.");
  }

  private ensure(reason: string): Promise<void> {
    if (this.lifetime.signal.aborted) return Promise.reject(new Error("session closed"));
    if (this.reviving) return this.reviving; // wired for load updates, still waiting for the saved session
    if (this.acp && !this.acp.exited) return Promise.resolve();
    this.reviving = this.revive(reason).finally(() => {
      this.reviving = null;
    });
    return this.reviving;
  }

  /**
   * Starts a process (or takes `o.acp`) and brings the harness session back: session/resume
   * when the adapter has it (no replay), else session/load (its replay is dropped; the thread's
   * log has it), else a new session unless the harness requires the saved one. The
   * thread's settings are applied again: a new process starts from the harness's defaults.
   *
   * With `o.replay` the session comes from elsewhere (a moved chat): it must load (no fallback
   * to a new session; the error is thrown), by session/load so the harness replays its history,
   * and the replay past the first `skipUserTurns` user turns is emitted as chat events.
   */
  async revive(reason: string, o: { acp?: AcpProcess; acpSessionId?: string; cwd?: string; replay?: { skipUserTurns: number; watch?: LoadWatch } } = {}): Promise<void> {
    const cwd = o.cwd ?? this.cwd;
    const wanted = o.acpSessionId ?? this.acpSessionId;
    if (!o.replay && this.host.harness.requireSavedSession) {
      // An empty replacement at the same path is not the original project.
      this.requireProject(cwd);
    } else mkdirSync(cwd, { recursive: true });
    const watch = o.replay?.watch;
    const acp = o.acp ?? (await this.host.spawnInitialized(cwd, this.env, watch, this.lifetime.signal));
    // A move can release this session after initialize answered but before we own the process.
    if (this.lifetime.signal.aborted) {
      acp.abort();
      throw new Error("session closed");
    }
    watch?.step("program_answered", acp);
    const mcpServers = this.host.mcpServers(cwd) as unknown as Json[];
    this.acp = acp;
    this.cwd = cwd;
    this.acpSessionId = wanted;
    this.mapper.reset();
    this.wire(acp);
    const caps = acp.caps;
    let how: "resume" | "load" | "new" = "new";
    let result: Json | undefined;
    if (o.replay) {
      if (!wanted || !caps.load) throw new Error(`the ${this.host.kind} harness cannot load a session`);
      this.replay = { skip: o.replay.skipUserTurns, turns: 0, user: null };
      try {
        watch?.step("load_requested");
        result = await acp.request<Json>("session/load", { sessionId: wanted, cwd, mcpServers });
        watch?.step("session_loaded");
        this.flushReplayedUser();
        how = "load";
      } finally {
        this.replay = null;
      }
    } else if (wanted && caps.resume) {
      this.requireProject(cwd, acp);
      try {
        result = await acp.request<Json>("session/resume", { sessionId: wanted, cwd, mcpServers });
        how = "resume";
      } catch {
        // fall through to load
      }
    }
    this.lifetime.signal.throwIfAborted();
    if (how === "new" && wanted && caps.load) {
      this.requireProject(cwd, acp);
      this.replay = "drop";
      try {
        result = await acp.request<Json>("session/load", { sessionId: wanted, cwd, mcpServers });
        how = "load";
      } catch {
        // Apply the harness restart policy below.
      } finally {
        this.replay = null;
      }
    }
    this.lifetime.signal.throwIfAborted();
    // Replacing the saved ID would strand the original chat even if its CLI store comes back.
    // ACP load normally omits the ID. Reject a reply that explicitly names a different one.
    const loaded = result && typeof result === "object" && !Array.isArray(result) && (result.sessionId === undefined || result.sessionId === wanted);
    if (!o.replay && this.host.harness.requireSavedSession && (how === "new" || !loaded)) {
      this.onExit(acp);
      acp.abort();
      throw new Error(`${this.host.harness.name} couldn't reopen this chat. Check the account and saved session in the original folder, then try again or start a new chat.`);
    }
    if (how === "new") {
      this.acpSessionId = ""; // updates of the session being created are not ours yet
      result = await acp.request<Json>("session/new", { cwd, mcpServers });
      this.acpSessionId = String(result.sessionId);
    }
    const st = stateFrom(result);
    // A load/resume answer may leave settings out; keep what we knew then.
    this.state = { ...this.state, ...st };
    // A moved chat arriving is the thread's start (or its return), not a restart to report.
    if (!o.replay) this.emit({ t: "resumed", how, reason });
    for (const message of await applyWant(this.setter(), this.state, this.host.harness, this.want)) this.emit({ t: "error", message });
    this.emitConfig(true);
  }

  // ---------- turns, queue, steering ----------

  async prompt(text: string, opts: PromptOpts = {}): Promise<void> {
    const item: Item = { id: opts.promptId ?? newId("p"), text, content: opts.content };
    if (!this.busy) return this.drain(item);
    if (opts.steer) return this.steer(item);
    this.queue.push(item);
    this.emitQueue();
  }

  private emitQueue() {
    const items: QueuedPrompt[] = this.queue.map((q) => ({ id: q.id, text: q.text }));
    this.emit({ t: "queue", items });
  }

  private async drain(first: Item) {
    this.busy = true;
    this.emit({ t: "status", status: "working" });
    let item: Item | undefined = first;
    while (item && !this.lifetime.signal.aborted) {
      await this.turn(item);
      item = this.queue.shift();
      if (item) this.emitQueue();
    }
    this.busy = false;
    this.emit({ t: "status", status: "idle" });
  }

  private blocks(item: Item): Json[] {
    this.requireProject(this.cwd);
    const { blocks, dropped } = toAcpPrompt(item.text, item.content, this.acp?.caps ?? {});
    if (dropped.length) this.emit({ t: "error", message: `${this.host.harness.name} does not take ${dropped.join(" or ")}; the prompt was sent without.` });
    return blocks;
  }

  private async turn(item: Item) {
    this.cancelled = false;
    try {
      await this.chain;
      await this.ensure("the agent process exited");
      const acp = this.acp!;
      this.emit({ t: "turn_start", id: item.id });
      // Cancelled before the prompt left (the agent would not know which turn to stop).
      if (this.cancelled) return this.emit({ t: "turn_end", id: item.id, stop: "cancelled" });
      const r = await acp.request<Json>("session/prompt", { sessionId: this.acpSessionId, prompt: this.blocks(item) });
      const usage = turnUsage(r);
      if (usage) this.emit(r._meta ? { t: "usage", usage, raw: { _meta: r._meta } } : { t: "usage", usage });
      this.emit({ t: "turn_end", id: item.id, stop: String(r.stopReason ?? "end_turn") });
    } catch (e) {
      this.emit({ t: "error", message: (e as Error).message });
      this.emit({ t: "turn_end", id: item.id, stop: "error" });
    }
  }

  /**
   * A prompt for the turn that is running. Adapters with the steering extension
   * (`_session/steering`: claude-agent-acp, codex-acp) take it into the turn. Others get the
   * turn cancelled and the prompt run next, ahead of the queue.
   */
  private async steer(item: Item) {
    const acp = this.acp;
    if (!this.reviving && acp && !acp.exited && acp.caps.steer) {
      try {
        const r = await acp.request<Json>("_session/steering", {
          sessionId: this.acpSessionId,
          prompt: this.blocks(item),
          _meta: { steering: { idleBehavior: "promptRequired" } },
        });
        if (r?.outcome !== "promptRequired" && r?.outcome !== "failed") return;
      } catch {
        // fall back to interrupting
      }
    }
    if (!this.busy) return this.drain(item);
    this.queue.unshift(item);
    this.emitQueue();
    this.cancelled = true;
    this.acp?.notify("session/cancel", { sessionId: this.acpSessionId });
    this.settleCards();
  }

  unqueue(promptId: string) {
    const n = this.queue.length;
    this.queue = this.queue.filter((q) => q.id !== promptId);
    if (this.queue.length !== n) this.emitQueue();
  }

  /** Stops the running turn and drops what was queued behind it. */
  cancel() {
    if (this.queue.length) {
      this.queue = [];
      this.emitQueue();
    }
    this.cancelled = true;
    this.acp?.notify("session/cancel", { sessionId: this.acpSessionId });
    this.settleCards(); // ACP: pending permission requests are answered "cancelled"
  }

  answerPermission(requestId: string, optionId: string) {
    this.perms.get(requestId)?.(optionId === "__cancel__" ? null : optionId);
    this.perms.delete(requestId);
  }

  answerQuestion(requestId: string, action: Answer["action"], content?: Record<string, unknown>) {
    this.questions.get(requestId)?.({ action, content });
    this.questions.delete(requestId);
  }

  // ---------- pickers ----------

  /** Changes settings mid-thread, also while a turn runs. What can't be applied is reported and left as it was. */
  configure(patch: ConfigPatch): Promise<void> {
    const run = this.chain.then(async () => {
      await this.ensure("the agent process exited");
      const before = this.want;
      this.want = { ...before, ...definedOnly(patch), config: { ...before.config, ...patch.config } };
      const errors = await applyWant(this.setter(), this.state, this.host.harness, patch);
      if (errors.length) this.want = before;
      for (const message of errors) this.emit({ t: "error", message });
      this.emitConfig(true);
    });
    this.chain = run.catch((e) => this.emit({ t: "error", message: (e as Error).message }));
    return this.chain as Promise<void>;
  }

  close(opening = false) {
    this.lifetime.abort();
    this.settleCards();
    const acp = this.acp;
    this.acp = null;
    if (opening || this.host.harness.requireSavedSession) acp?.abort();
    else acp?.kill();
  }
}

function definedOnly(p: ConfigPatch): Want {
  const out: Want = {};
  if (p.model !== undefined) out.model = p.model;
  if (p.effort !== undefined) out.effort = p.effort;
  if (p.mode !== undefined) out.mode = p.mode;
  return out;
}
