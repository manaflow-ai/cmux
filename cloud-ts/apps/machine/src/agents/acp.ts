import { mkdirSync, rmdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import type { HarnessInfo, SessionOptions, SlashCommand } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import { type Json, slashCommands } from "./map.ts";
import { harnessProcess } from "../procs.ts";
import { type AcpState, applyUpdate, stateFrom, toOptions } from "./options.ts";
import { type AcpKind, HARNESSES, type Harness, harnessAvailable, harnessCommand, incompatibleHarness } from "./registry.ts";
import { AcpSession } from "./session.ts";
import type { AgentHost, AgentSession, Emit, McpServerEntry, StartOpts } from "./types.ts";
import type { LoadWatch } from "../ext/move-load.ts";

export { mapUpdate } from "./map.ts";

// A minimal ACP (JSON-RPC 2.0 over ndjson stdio) client. ACP is the harness boundary the
// current Cloud uses too (claude-agent-acp, codex-acp), so every harness it hosts works here.

type Pending = { resolve: (v: unknown) => void; reject: (e: Error) => void };

export class AcpError extends Error {
  constructor(
    message: string,
    readonly code?: number,
    readonly data?: unknown,
  ) {
    super(message);
  }
}

export type AcpCaps = NonNullable<HarnessInfo["caps"]>;

export class AcpProcess {
  private nextId = 1;
  private pending = new Map<number, Pending>();
  private buf = "";
  readonly proc: ReturnType<typeof Bun.spawn>;
  private readonly its = harnessProcess();
  onNotify: (method: string, params: Json) => void = () => {};
  onRequest: (method: string, params: Json) => Promise<unknown> = async () => ({});
  onExit: () => void = () => {};
  exited = false;
  /** The `initialize` result. */
  init: Json = {};
  /** When the process last printed anything, on either stream. */
  lastOutputAt: number | null = null;

  constructor(cmd: string[], env: Record<string, string | undefined>, cwd: string) {
    const childEnv = {
      ...env,
      NO_BROWSER: "true",
      NO_OPEN_BROWSER: "1",
      CODEROUTER_NO_BROWSER: "1",
      ...this.its.env,
    };
    this.proc = Bun.spawn(cmd, { stdin: "pipe", stdout: "pipe", stderr: "pipe", env: childEnv as Record<string, string>, cwd });
    this.its.started(this.proc.pid);
    void this.read();
    void this.drainStderr();
    void this.proc.exited.then(() => {
      this.exited = true;
      this.its.ended();
      this.rejectPending("agent process exited");
      this.onExit();
    });
  }

  get caps(): AcpCaps {
    const ac = (this.init.agentCapabilities ?? {}) as Json;
    const pc = (ac.promptCapabilities ?? {}) as Json;
    const sc = (ac.sessionCapabilities ?? {}) as Json;
    const steering = ((this.init._meta ?? {}) as Json).steering as Json | undefined;
    return {
      images: pc.image === true,
      audio: pc.audio === true,
      embeddedContext: pc.embeddedContext === true,
      load: ac.loadSession === true,
      resume: sc.resume != null,
      steer: steering?.supported === true,
    };
  }

  private async drainStderr() {
    const r = (this.proc.stderr as ReadableStream<Uint8Array>).getReader();
    const dec = new TextDecoder();
    for (;;) {
      const { value, done } = await r.read();
      if (done) return;
      this.lastOutputAt = Date.now();
      if (process.env.CLOUD_TS_DEBUG) process.stderr.write(`[acp] ${dec.decode(value)}`);
    }
  }

  private async read() {
    const r = (this.proc.stdout as ReadableStream<Uint8Array>).getReader();
    const dec = new TextDecoder();
    for (;;) {
      const { value, done } = await r.read();
      if (done) return;
      this.lastOutputAt = Date.now();
      this.buf += dec.decode(value, { stream: true });
      let nl: number;
      while ((nl = this.buf.indexOf("\n")) >= 0) {
        const line = this.buf.slice(0, nl).trim();
        this.buf = this.buf.slice(nl + 1);
        if (line) this.dispatch(line);
      }
    }
  }

  private dispatch(line: string) {
    let msg: Json;
    try {
      msg = JSON.parse(line);
    } catch {
      return;
    }
    if (typeof msg.method === "string") {
      if (msg.id !== undefined) {
        this.onRequest(msg.method, (msg.params ?? {}) as Json).then(
          (result) => this.write({ jsonrpc: "2.0", id: msg.id, result }),
          (e: Error) => this.write({ jsonrpc: "2.0", id: msg.id, error: { code: e instanceof AcpError && e.code ? e.code : -32603, message: e.message } }),
        );
      } else this.onNotify(msg.method, (msg.params ?? {}) as Json);
      return;
    }
    const p = this.pending.get(msg.id as number);
    if (!p) return;
    this.pending.delete(msg.id as number);
    if (msg.error) {
      const err = msg.error as Json;
      // Adapters put the readable reason in `data` ("Internal error" + data.message).
      const data = err.data as Json | string | undefined;
      const detail = typeof data === "string" ? data : typeof data?.message === "string" ? data.message : typeof data?.details === "string" ? data.details : undefined;
      p.reject(new AcpError(detail ?? String(err.message ?? "agent error"), err.code as number | undefined, err.data));
    } else p.resolve(msg.result);
  }

  private write(obj: Json) {
    if (this.exited) return;
    try {
      const sink = this.proc.stdin as import("bun").FileSink;
      sink.write(`${JSON.stringify(obj)}\n`);
      sink.flush();
    } catch {
      // The process is going away; its exit rejects what is pending.
    }
  }

  request<T = Json>(method: string, params: Json): Promise<T> {
    if (this.exited) return Promise.reject(new Error("agent process exited"));
    if (method === "session/prompt") this.its.asked();
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { resolve: resolve as (v: unknown) => void, reject });
      this.write({ jsonrpc: "2.0", id, method, params });
    });
  }

  notify(method: string, params: Json) {
    this.write({ jsonrpc: "2.0", method, params });
  }

  private rejectPending(message: string) {
    for (const p of this.pending.values()) p.reject(new Error(message));
    this.pending.clear();
  }

  /** Detach callbacks and settle pending calls immediately, even if the adapter ignores SIGTERM. */
  abort() {
    this.rejectPending("session closed");
    this.onNotify = () => {};
    this.onRequest = async () => ({});
    if (this.exited) return;
    this.proc.kill("SIGTERM");
    // Same grace as terminal close. Keep the child handle, never look up a replacement by session or PID.
    const timer = setTimeout(() => {
      if (!this.exited) this.proc.kill("SIGKILL");
    }, 3000);
    timer.unref?.();
    void this.proc.exited.then(() => clearTimeout(timer));
  }

  kill() {
    this.proc.kill();
  }
}

/** A created session on a live adapter process, with what it said about itself so far. */
export type Live = { acp: AcpProcess; acpSessionId: string; cwd: string; state: AcpState; commands?: SlashCommand[] };
type Warm = Live & { startedAt: number };
/** A warm process with no session yet (`AcpHost.spawnWarm`): it has no folder; `cwd` and `acpSessionId` are empty. */
const sessionless = (w: Live) => !w.acpSessionId;

/** What we tell every adapter we can do. */
const CLIENT_CAPABILITIES = {
  fs: { readTextFile: false, writeTextFile: false },
  terminal: false,
  // Ask-user questions arrive as form elicitations (`question` chat events).
  elicitation: { form: {} },
  // claude-agent-acp then streams a command's output (`tool_output` chat events).
  _meta: { terminal_output: true },
};

/**
 * Hosts one ACP harness kind. Keeps `target` instances fully warm: the adapter process
 * spawned, `initialize` answered, and `session/new` done in a fresh chat folder. A warm
 * session starts with the harness's default model and mode; `start` then applies what the
 * thread asked for before its first prompt, so a warm hit is correct for any choice. A start
 * that names its own cwd can't use the warm session (ACP fixes cwd at session/new) but still
 * skips the spawn and initialize: it creates its session on the warm process. So does a start
 * with its own env, where the adapter takes a session's env at session/new (`sessionEnvMeta`);
 * elsewhere env is fixed at spawn and such a start gets its own process.
 *
 * A start that arrives while the warm instance is still being made waits for it instead of
 * spawning a second adapter beside it: on a small machine two starting at once take longer than one
 * after the other, and the second would be thrown away.
 */
export class AcpHost implements AgentHost {
  private warm: Warm[] = [];
  /** Set by the first start here: this machine has a chat, so a later warm instance makes no chat folder of its own. */
  private used = false;
  private filling = 0;
  private target = 0;
  /** The warm instances being made now: each settles when its instance is in `warm` (or failed). */
  private making: Promise<void>[] = [];
  private refillTimer: ReturnType<typeof setTimeout> | null = null;
  readonly harness: Harness;
  private known: { options?: SessionOptions; commands?: SlashCommand[]; version?: string; caps?: AcpCaps; auth?: string; error?: string } = {};
  /** Called when the warm count or what is known about the harness changes, so the control plane learns of it. */
  onWarmChange: () => void = () => {};
  constructor(
    readonly kind: AcpKind,
    readonly chatsDir: string,
    private readonly env: Record<string, string | undefined> = process.env,
    /** MCP servers every session of this host is configured with (machine extensions add them). */
    readonly mcpServers: (cwd: string) => McpServerEntry[] = () => [],
  ) {
    this.harness = HARNESSES[kind];
  }

  get ready() {
    return this.warm.length;
  }

  info(): HarnessInfo {
    const cmd = harnessCommand(this.harness, this.env);
    const out: HarnessInfo = { id: this.kind, name: this.harness.name, available: harnessAvailable(this.harness, this.env), command: cmd.join(" ") };
    const k = this.known;
    if (k.version) out.version = k.version;
    if (k.options) out.options = k.options;
    if (k.commands) out.commands = k.commands;
    if (k.caps) out.caps = k.caps;
    if (k.auth) out.auth = k.auth;
    if (k.error) out.error = k.error;
    return out;
  }

  /** Remember what a session said about the harness (its pickers, its commands). */
  note(n: { options?: SessionOptions; commands?: SlashCommand[]; auth?: string }) {
    let changed = false;
    for (const k of ["options", "commands", "auth"] as const) {
      if (n[k] === undefined || JSON.stringify(n[k]) === JSON.stringify(this.known[k])) continue;
      (this.known as Json)[k] = n[k];
      changed = true;
    }
    if (changed) this.onWarmChange();
  }

  fill(target: number) {
    this.target = target;
    while (this.warm.length + this.filling < this.target) this.addWarm();
  }

  /** Starts one instance when nothing is known yet, so the pickers can be shown before a thread exists. */
  probe() {
    if (this.known.options || this.warm.length + this.filling > 0) return;
    this.addWarm();
  }

  private addWarm() {
    this.filling++;
    const made: Promise<void> = this.spawnWarm()
      .then((w) => {
        this.warm.push(w);
        delete this.known.error;
      })
      .catch((e) => {
        this.known.error = (e as Error).message;
        process.stderr.write(`[machine] warm ${this.kind} failed: ${(e as Error).message}\n`);
      })
      .finally(() => {
        this.filling--;
        this.making = this.making.filter((p) => p !== made);
        this.onWarmChange();
      });
    this.making.push(made);
  }

  /**
   * Refill after a start took the warm instance: at once, or after CLOUD_TS_WARM_REFILL_MS where a machine sets it
   * (a small machine, where a second adapter starting beside the first prompt's own work slows that prompt).
   */
  private refill() {
    const after = Number(this.env.CLOUD_TS_WARM_REFILL_MS ?? 0) || 0;
    if (after <= 0) return this.fill(this.target);
    if (this.refillTimer) return;
    this.refillTimer = setTimeout(() => {
      this.refillTimer = null;
      this.fill(this.target);
    }, after);
    (this.refillTimer as { unref?: () => void }).unref?.();
  }

  async spawnInitialized(cwd: string, env?: Record<string, string>, watch?: LoadWatch, signal?: AbortSignal): Promise<AcpProcess> {
    signal?.throwIfAborted();
    const acp = new AcpProcess(harnessCommand(this.harness, this.env, env), { ...this.env, ...env }, cwd);
    acp.onNotify = (method, params) => this.preNotify(method, params);
    const stop = () => acp.abort();
    signal?.addEventListener("abort", stop);
    try {
      watch?.step("program_started", acp);
      signal?.throwIfAborted();
      acp.init = await acp.request("initialize", {
        protocolVersion: 1,
        clientInfo: { name: "cmux-cloud", title: "cmux Cloud", version: "0.1.0" },
        clientCapabilities: CLIENT_CAPABILITIES,
      });
    } catch (e) {
      if (!signal?.aborted) acp.kill();
      throw e;
    } finally {
      signal?.removeEventListener("abort", stop);
    }
    signal?.throwIfAborted();
    const info = acp.init.agentInfo as Json | undefined;
    if (typeof info?.version === "string") this.known.version = info.version;
    this.known.caps = acp.caps;
    return acp;
  }

  private preNotify(method: string, params: Json) {
    if (method === "auth/status_update" && typeof params.state === "string") this.note({ auth: params.state });
  }

  /** `session/new` on a process, collecting what the adapter says before a thread owns the session. */
  async newSession(acp: AcpProcess, cwd: string, env?: Record<string, string>): Promise<Live> {
    const live: Live = { acp, acpSessionId: "", cwd, state: {} };
    const early: Json[] = [];
    acp.onNotify = (method, params) => {
      if (method !== "session/update") return this.preNotify(method, params);
      const u = (params.update ?? {}) as Json;
      if (!live.acpSessionId) return void early.push(u);
      if (params.sessionId !== live.acpSessionId) return;
      if (u.sessionUpdate === "available_commands_update") {
        live.commands = slashCommands(u.availableCommands);
        this.note({ commands: live.commands });
      } else if (applyUpdate(live.state, u)) this.note({ options: toOptions(live.state, this.harness) });
    };
    const meta = env && this.harness.sessionEnvMeta?.(env);
    const r = await acp.request<Json>("session/new", { cwd, mcpServers: this.mcpServers(cwd), ...(meta ? { _meta: meta } : {}) });
    live.acpSessionId = String(r.sessionId);
    live.state = stateFrom(r);
    for (const u of early.splice(0)) acp.onNotify("session/update", { sessionId: live.acpSessionId, update: u });
    this.note({ options: toOptions(live.state, this.harness) });
    return live;
  }

  /** Best effort: free a session nobody will use (a warm one replaced by a session elsewhere). */
  discard(acp: AcpProcess, acpSessionId: string, cwd?: string) {
    if (!acpSessionId) return;
    const sc = ((acp.init.agentCapabilities ?? {}) as Json).sessionCapabilities as Json | undefined;
    if (sc?.close != null) acp.request("session/close", { sessionId: acpSessionId }).catch(() => {});
    // The warm session's own folder (`~/chats/chat_...`) was never a chat's. Left behind, a machine that holds one
    // chat lists a second chat folder beside it. Only an empty one goes: rmdir refuses anything else.
    this.dropFolder(cwd);
  }

  /** Removes a warm session's own folder under `~/chats`, when it is empty. */
  private dropFolder(cwd?: string) {
    if (!cwd || dirname(resolve(cwd)) !== resolve(this.chatsDir)) return;
    try {
      rmdirSync(cwd);
    } catch {}
  }

  /**
   * One warm instance. Before this machine has a chat it is a whole session in a fresh chat folder, which a chat
   * that names no folder takes as it is. Its process runs in `~/chats` itself, so the folder can go when the chat
   * that came names its own (`discard`). Once a chat started here (`used`) a warm instance is the process alone:
   * a machine holds one chat (and its forks, in that chat's folder), so a second `~/chats/chat_...` folder would
   * be a chat folder no chat has. The start that takes it makes its session there (`start`).
   */
  private async spawnWarm(): Promise<Warm> {
    const t = performance.now();
    mkdirSync(this.chatsDir, { recursive: true });
    const acp = await this.spawnInitialized(this.chatsDir);
    if (this.used) return { acp, acpSessionId: "", cwd: "", state: {} as AcpState, startedAt: performance.now() - t };
    const cwd = join(this.chatsDir, newId("chat"));
    mkdirSync(cwd, { recursive: true });
    try {
      // The same object, not a copy: the adapter keeps filling it in (its commands arrive later).
      return Object.assign(await this.newSession(acp, cwd), { startedAt: performance.now() - t });
    } catch (e) {
      acp.kill();
      throw e;
    }
  }

  /**
   * The entries of a start's env that its process does not already have. A machine passes its own machine env with
   * every start, and the agent was launched with that same env: such a start has nothing of its own, so it takes
   * the warm session as it is instead of making a new one (a whole `session/new`, the bulk of a resumed start).
   */
  private ownEnv(env: Record<string, string> | undefined): Record<string, string> | undefined {
    if (!env) return undefined;
    const own = Object.entries(env).filter(([k, v]) => this.env[k] !== v);
    return own.length ? Object.fromEntries(own) : undefined;
  }

  private takeWarm(): Warm | undefined {
    let w: Warm | undefined;
    while ((w = this.warm.shift()) && w.acp.exited) {}
    return w;
  }

  async start(opts: StartOpts, emit: Emit): Promise<{ session: AgentSession; warmHit: boolean }> {
    // Account pickers may group harnesses whose saved sessions are incompatible.
    if (opts.resume && incompatibleHarness(opts.resume.agent, this.kind)) {
      throw new Error("Reopen this chat with its original harness.");
    }
    // Env is fixed at spawn, so a start with its own env needs its own process: unless the adapter takes a new
    // session's env (`sessionEnvMeta`). A loaded or resumed session is not a new one, so it keeps its own process.
    const env = this.ownEnv(opts.env);
    const ownProcess = !!env && (!this.harness.sessionEnvMeta || !!opts.load || !!opts.resume);
    let w = ownProcess ? undefined : this.takeWarm();
    if (!w && !ownProcess && this.making.length) {
      // The warm instance is still being made (a machine's first moments): wait for it, do not start a second.
      await this.making[0];
      opts.signal?.throwIfAborted();
      w = this.takeWarm();
    }
    this.used = true;
    this.refill(); // in the background
    const want = { model: opts.model, effort: opts.effort, mode: opts.mode, config: opts.config };
    const session = new AcpSession(this, opts.sessionId, emit, want, opts.env);
    // Between initialize and adoption, the session cannot yet reach the child waiting on session/new.
    let creating: AcpProcess | undefined;
    const abandon = () => {
      creating?.abort();
      session.close(true);
    };
    opts.signal?.addEventListener("abort", abandon);
    try {
      opts.signal?.throwIfAborted();
      if (opts.load || opts.resume) {
        // An existing harness session, loaded on the warm process when there is one: a chat moved
        // here (`load`: its replay past what the thread has is shown, and it must load), or one this
        // machine lost in a restart (`resume`). Both are AcpSession.revive, which also applies the
        // thread's model, effort and mode: a loaded session starts from the harness's defaults.
        if (w) this.discard(w.acp, w.acpSessionId, w.cwd);
        const cwd = (opts.load ? undefined : opts.resume?.cwd) ?? opts.cwd ?? join(this.chatsDir, opts.sessionId);
        if (opts.load) {
          await session.revive("the chat moved here", { acp: w?.acp, acpSessionId: opts.load.agentSessionId, cwd, replay: { skipUserTurns: opts.load.skipUserTurns ?? 0, watch: opts.load.watch } });
          emit({ t: "status", status: "ready" });
        } else await session.revive("the machine restarted", { acp: w?.acp, acpSessionId: opts.resume!.acpSessionId, cwd });
        return { session, warmHit: !!w };
      }
      let live: Live;
      if (w && (sessionless(w) || env || (opts.cwd && resolve(opts.cwd) !== resolve(w.cwd)))) {
        // Its own folder or its own env, or a warm process with no session yet: a session of its own on it.
        const cwd = opts.cwd ?? (sessionless(w) ? join(this.chatsDir, opts.sessionId) : w.cwd);
        mkdirSync(cwd, { recursive: true });
        creating = w.acp;
        live = await this.newSession(w.acp, cwd, env);
        // The warm session's own folder goes only when the chat did not take it.
        this.discard(w.acp, w.acpSessionId, resolve(cwd) === resolve(w.cwd || cwd) ? undefined : w.cwd);
      } else if (w) live = w;
      else {
        const cwd = opts.cwd ?? join(this.chatsDir, opts.sessionId);
        mkdirSync(cwd, { recursive: true });
        try {
          const acp = await this.spawnInitialized(cwd, opts.env, undefined, opts.signal);
          try {
            creating = acp;
            live = await this.newSession(acp, cwd);
          } catch (e) {
            acp.kill();
            throw e;
          }
        } catch (e) {
          if (opts.signal?.aborted) throw e;
          this.known.error = (e as Error).message; // the harness itself does not start here
          this.onWarmChange();
          throw e;
        }
      }
      creating = undefined;
      session.adopt(live);
      // The thread's model, effort and mode are in place before its first prompt, or the start fails:
      // a turn never runs on a setting the thread did not ask for.
      const errors = await session.applyInitial();
      if (errors.length) throw new Error(errors.join("; "));
      delete this.known.error;
      return { session, warmHit: !!w };
    } catch (e) {
      session.close();
      w?.acp.kill();
      throw e;
    } finally {
      opts.signal?.removeEventListener("abort", abandon);
      opts.load?.watch?.end();
    }
  }

  shutdown() {
    if (this.refillTimer) clearTimeout(this.refillTimer);
    this.refillTimer = null;
    for (const w of this.warm) {
      w.acp.kill();
      this.dropFolder(w.cwd);
    }
    this.warm = [];
  }
}
