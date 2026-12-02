import { existsSync, mkdirSync } from "node:fs";
import { join, resolve } from "node:path";
import type { AgentKind, ChatEvent } from "@cloud-ts/protocol";
import { newId } from "@cloud-ts/protocol";
import type { AgentHost, AgentSession, Emit, McpServerEntry, StartOpts } from "./types.ts";

// A minimal ACP (JSON-RPC 2.0 over ndjson stdio) client. ACP is the harness boundary the
// current Cloud uses too (claude-agent-acp, codex-acp), so every harness it hosts works here.

type Json = Record<string, unknown>;
type Pending = { resolve: (v: unknown) => void; reject: (e: Error) => void };

class AcpProcess {
  private nextId = 1;
  private pending = new Map<number, Pending>();
  private buf = "";
  readonly proc: ReturnType<typeof Bun.spawn>;
  onNotify: (method: string, params: Json) => void = () => {};
  onRequest: (method: string, params: Json) => Promise<unknown> = async () => ({});
  exited = false;

  constructor(cmd: string[], env: Record<string, string | undefined>, cwd: string) {
    this.proc = Bun.spawn(cmd, { stdin: "pipe", stdout: "pipe", stderr: "pipe", env: env as Record<string, string>, cwd });
    void this.read();
    void this.drainStderr();
    void this.proc.exited.then(() => {
      this.exited = true;
      for (const p of this.pending.values()) p.reject(new Error("agent process exited"));
      this.pending.clear();
    });
  }

  private async drainStderr() {
    const r = (this.proc.stderr as ReadableStream<Uint8Array>).getReader();
    const dec = new TextDecoder();
    for (;;) {
      const { value, done } = await r.read();
      if (done) return;
      if (process.env.CLOUD_TS_DEBUG) process.stderr.write(`[acp] ${dec.decode(value)}`);
    }
  }

  private async read() {
    const r = (this.proc.stdout as ReadableStream<Uint8Array>).getReader();
    const dec = new TextDecoder();
    for (;;) {
      const { value, done } = await r.read();
      if (done) return;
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
          (e: Error) => this.write({ jsonrpc: "2.0", id: msg.id, error: { code: -32603, message: e.message } }),
        );
      } else this.onNotify(msg.method, (msg.params ?? {}) as Json);
      return;
    }
    const p = this.pending.get(msg.id as number);
    if (!p) return;
    this.pending.delete(msg.id as number);
    if (msg.error) p.reject(new Error((msg.error as Json).message as string));
    else p.resolve(msg.result);
  }

  private write(obj: Json) {
    const sink = this.proc.stdin as import("bun").FileSink;
    sink.write(`${JSON.stringify(obj)}\n`);
    sink.flush();
  }

  request<T = Json>(method: string, params: Json): Promise<T> {
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { resolve: resolve as (v: unknown) => void, reject });
      this.write({ jsonrpc: "2.0", id, method, params });
    });
  }

  notify(method: string, params: Json) {
    this.write({ jsonrpc: "2.0", method, params });
  }

  kill() {
    this.proc.kill();
  }
}

type Warm = { acp: AcpProcess; acpSessionId: string; cwd: string; startedAt: number };

// The adapter from this checkout's node_modules when present (development), else from PATH (image).
function bin(name: string): string {
  const local = resolve(import.meta.dir, "../../../../node_modules/.bin", name);
  return existsSync(local) ? local : name;
}

const COMMANDS: Record<Exclude<AgentKind, "echo">, () => string[]> = {
  claude: () => (process.env.CLOUD_TS_CLAUDE_ACP ?? bin("claude-agent-acp")).split(" "),
  codex: () => (process.env.CLOUD_TS_CODEX_ACP ?? bin("codex-acp")).split(" "),
};

/**
 * Hosts one ACP harness kind. Keeps `target` instances fully warm: the adapter process
 * spawned, `initialize` answered, and `session/new` done in a fresh chat folder. A start
 * that names its own cwd can't use a warm session (ACP fixes cwd at session/new) but still
 * skips the spawn and initialize by taking an initialized process.
 */
export class AcpHost implements AgentHost {
  private warm: Warm[] = [];
  private filling = 0;
  private target = 0;
  /** Called when the warm count changes, so the control plane learns of a refill. */
  onWarmChange: () => void = () => {};
  constructor(
    readonly kind: Exclude<AgentKind, "echo">,
    private readonly chatsDir: string,
    private readonly env: Record<string, string | undefined> = process.env,
    /** MCP servers every session of this host is configured with (machine extensions add them). */
    private readonly mcpServers: (cwd: string) => McpServerEntry[] = () => [],
  ) {}

  get ready() {
    return this.warm.length;
  }

  fill(target: number) {
    this.target = target;
    while (this.warm.length + this.filling < this.target) {
      this.filling++;
      this.spawnWarm()
        .then((w) => {
          this.warm.push(w);
          this.onWarmChange();
        })
        .catch((e) => process.stderr.write(`[machine] warm ${this.kind} failed: ${(e as Error).message}\n`))
        .finally(() => this.filling--);
    }
  }

  private async spawnInitialized(cwd: string, caps?: { loadSession?: boolean }): Promise<AcpProcess> {
    const acp = new AcpProcess(COMMANDS[this.kind](), { ...this.env }, cwd);
    const r = await acp.request<{ agentCapabilities?: { loadSession?: boolean } }>("initialize", {
      protocolVersion: 1,
      clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
    });
    if (caps) caps.loadSession = !!r?.agentCapabilities?.loadSession;
    return acp;
  }

  private async spawnWarm(): Promise<Warm> {
    const cwd = join(this.chatsDir, newId("chat"));
    mkdirSync(cwd, { recursive: true });
    const t = performance.now();
    const acp = await this.spawnInitialized(cwd);
    const r = await acp.request<{ sessionId: string }>("session/new", { cwd, mcpServers: this.mcpServers(cwd) });
    return { acp, acpSessionId: r.sessionId, cwd, startedAt: performance.now() - t };
  }

  async start(opts: StartOpts, emit: Emit): Promise<{ session: AgentSession; warmHit: boolean }> {
    let w: Warm | undefined;
    let warmHit = false;
    // A warm session is usable when no cwd/model/env is asked for that differs from it.
    if (!opts.cwd && !opts.env && !opts.load) {
      while ((w = this.warm.shift()) && w.acp.exited) {}
      warmHit = !!w;
    }
    if (!w && opts.load) {
      // Resume a moved session: the harness reads its own transcript and replays the history.
      const cwd = opts.cwd ?? join(this.chatsDir, opts.sessionId);
      mkdirSync(cwd, { recursive: true });
      const caps: { loadSession?: boolean } = {};
      const acp = await this.spawnInitialized(cwd, caps);
      try {
        if (!caps.loadSession) throw new Error(`the ${this.kind} harness cannot load a session`);
        acp.onNotify = replayFilter(emit, opts.load.skipUserTurns ?? 0);
        await acp.request("session/load", { sessionId: opts.load.agentSessionId, cwd, mcpServers: this.mcpServers(cwd) });
      } catch (e) {
        acp.kill();
        throw e;
      }
      w = { acp, acpSessionId: opts.load.agentSessionId, cwd, startedAt: 0 };
      emit({ t: "status", status: "ready" });
    }
    if (!w) {
      const cwd = opts.cwd ?? join(this.chatsDir, opts.sessionId);
      mkdirSync(cwd, { recursive: true });
      const acp = await this.spawnInitialized(cwd);
      const r = await acp.request<{ sessionId: string }>("session/new", { cwd, mcpServers: this.mcpServers(cwd) });
      w = { acp, acpSessionId: r.sessionId, cwd, startedAt: 0 };
    }
    this.fill(this.target); // refill in the background
    const { acp, acpSessionId, cwd } = w;
    if (opts.model) {
      // Best effort: adapters that support it switch models without a restart.
      acp.request("session/set_model", { sessionId: acpSessionId, modelId: opts.model }).catch(() => {});
    }
    const permissionWaiters = new Map<string, (optionId: string) => void>();
    acp.onNotify = (method, params) => {
      if (method !== "session/update") return;
      const ev = mapUpdate(params.update as Json);
      if (ev) emit(ev);
    };
    acp.onRequest = async (method, params) => {
      if (method === "session/request_permission") {
        const requestId = newId("perm");
        const tc = (params.toolCall ?? {}) as Json;
        const options = ((params.options ?? []) as Json[]).map((o) => ({ id: String(o.optionId), label: String(o.name) }));
        emit({ t: "permission", id: requestId, title: String(tc.title ?? "Permission"), options });
        const optionId = await new Promise<string>((res) => permissionWaiters.set(requestId, res));
        return optionId === "__cancel__" ? { outcome: { outcome: "cancelled" } } : { outcome: { outcome: "selected", optionId } };
      }
      throw new Error(`unsupported client method ${method}`);
    };
    const session: AgentSession = {
      cwd,
      agentSessionId: acpSessionId,
      async prompt(text: string) {
        emit({ t: "status", status: "working" });
        try {
          const r = await acp.request<{ stopReason: string }>("session/prompt", {
            sessionId: acpSessionId,
            prompt: [{ type: "text", text }],
          });
          emit({ t: "turn_end", stop: r.stopReason });
        } catch (e) {
          emit({ t: "error", message: (e as Error).message });
          emit({ t: "turn_end", stop: "error" });
        }
        emit({ t: "status", status: "idle" });
      },
      cancel() {
        acp.notify("session/cancel", { sessionId: acpSessionId });
        for (const res of permissionWaiters.values()) res("__cancel__");
        permissionWaiters.clear();
      },
      answerPermission(requestId, optionId) {
        permissionWaiters.get(requestId)?.(optionId);
        permissionWaiters.delete(requestId);
      },
      close() {
        acp.kill();
      },
    };
    return { session, warmHit };
  }

  shutdown() {
    for (const w of this.warm) w.acp.kill();
    this.warm = [];
  }
}

/**
 * The notify handler for a session/load replay. It turns the replayed history into chat events
 * (user turns included) and drops the first `skipUserTurns` user turns with their answers.
 */
function replayFilter(emit: Emit, skipUserTurns: number): (method: string, params: Json) => void {
  let turns = 0;
  let user: string | null = null;
  return (method, params) => {
    if (method !== "session/update") return;
    const u = params.update as Json | undefined;
    if (u?.sessionUpdate === "user_message_chunk") {
      if (user === null) turns++;
      user = (user ?? "") + contentText(u.content);
      return;
    }
    if (user !== null && turns > skipUserTurns) emit({ t: "user", text: user });
    user = null;
    const ev = mapUpdate(u);
    if (ev && turns > skipUserTurns) emit(ev);
  };
}

function contentText(c: unknown): string {
  if (!c || typeof c !== "object") return "";
  const o = c as Json;
  if (o.type === "text") return String(o.text ?? "");
  return "";
}

export function mapUpdate(u: Json | undefined): ChatEvent | null {
  if (!u) return null;
  switch (u.sessionUpdate) {
    case "agent_message_chunk":
      return { t: "text", text: contentText(u.content) };
    case "agent_thought_chunk":
      return { t: "thinking", text: contentText(u.content) };
    case "tool_call":
    case "tool_call_update": {
      const s = String(u.status ?? "pending");
      const status = s === "completed" ? "done" : s === "failed" ? "failed" : s === "in_progress" ? "running" : "pending";
      return { t: "tool", id: String(u.toolCallId), title: String(u.title ?? ""), status };
    }
    default:
      return null;
  }
}
