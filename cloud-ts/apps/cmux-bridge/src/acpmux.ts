import { connect } from "node:net";
import { homedir } from "node:os";
import { join } from "node:path";
import type { AgentKind } from "@cloud-ts/protocol";
import { HARNESS_ID } from "./config.ts";

// The chats of cmux's agent daemon on this computer, as a move needs them: which harness
// session a chat is, stopping its harness before the chat leaves, resuming it when the chat
// comes home, and opening the chat that shows it in Cloud. The bridge is a child of that daemon,
// so its socket is in the environment (ACPMUX_SOCKET); a script names it or the daemon's home.

/** A chat that runs on this computer. */
export type LocalChat = {
  /** The daemon's id for the chat. */
  sessionId: string;
  harness: string;
  /** The Cloud v2 harness that runs the same session on a machine. */
  agent: AgentKind;
  /** The harness's own session id: it names the transcript, and is what resumes. */
  agentSessionId: string;
  cwd: string;
  title?: string;
  /** The model the chat runs, when cmux knows it: the Cloud session runs the same one. */
  model?: string;
  /** A turn runs, or a prompt waits. */
  working: boolean;
};

export interface LocalChats {
  get(sessionId: string): Promise<LocalChat>;
  /** Stops the chat's harness and keeps the chat. `interrupt`: end a running turn first. */
  stop(sessionId: string, o?: { interrupt?: boolean }): Promise<void>;
  /** Starts the chat's harness again; it loads its own session, with what Cloud added. */
  resume(sessionId: string): Promise<void>;
  /** Opens a chat on the Cloud v2 harness in `cwd`; answers the daemon's id for it. */
  open(cwd: string): Promise<string>;
  /** The harness's own id of a chat: for a Cloud v2 chat, the id the bridge gave it. */
  native?(sessionId: string): Promise<string | undefined>;
  close(): void;
}

/** Harness families a Cloud v2 machine runs under another name. */
const FAMILY_AGENT: Record<string, AgentKind> = { claude: "claude", codex: "codex", gemini: "gemini", opencode: "opencode", pi: "pi", cursor: "cursor" };

/** The longest Unix socket path every host binds (cmux-unix-socket `PORTABLE_MAX_PATH_BYTES`): macOS's `sun_path` less its NUL. */
const MAX_SOCKET_PATH_BYTES = 103;

/** FNV-1a 64 over the UTF-8 bytes, as 16 hex digits (cmux-agent-pane-policy `fnv1a64`). */
function fnv1a64Hex(text: string): string {
  let hash = 0xcbf29ce484222325n;
  for (const byte of new TextEncoder().encode(text)) hash = ((hash ^ BigInt(byte)) * 0x100000001b3n) & 0xffffffffffffffffn;
  return hash.toString(16).padStart(16, "0");
}

const shortAlias = (key: string, uid: number) => `/tmp/acpmux-${uid}/${fnv1a64Hex(key)}.sock`;
const utf8Bytes = (text: string) => new TextEncoder().encode(text).length;

/**
 * The daemon socket, as acpmux binds it and every other client resolves it (cmux-agent-pane-policy
 * `environment::socket_path`, tests/cases/environment.json): `ACPMUX_SOCKET` when set, except an
 * absolute path past the Unix socket limit, which maps to the short alias acpmux binds; else
 * `<home>/acpmux.sock`, or the alias of the home when that is 96 bytes or longer. A long home (a CI
 * step's HOME) once left the bridge dialing a path no socket can have: `connect EINVAL`.
 */
export function socketPath(env: Record<string, string | undefined> = process.env, uid: number = process.getuid?.() ?? 0): string {
  const configured = env.ACPMUX_SOCKET;
  if (configured) return configured.startsWith("/") && utf8Bytes(configured) > MAX_SOCKET_PATH_BYTES ? shortAlias(configured, uid) : configured;
  const home = env.ACPMUX_HOME || join(homedir(), ".acpmux");
  const preferred = join(home, "acpmux.sock");
  return utf8Bytes(preferred) < 96 ? preferred : shortAlias(home, uid);
}

type Summary = {
  sessionId: string;
  harness?: string;
  family?: string;
  agentSessionId?: string | null;
  cwd?: string;
  name?: string;
  nameGiven?: boolean;
  model?: string | null;
  queued?: number;
  lane?: { state?: string; title?: string };
};

/** One connection to the daemon's socket, speaking its JSON-RPC as a script does. */
export class AcpmuxSocket implements LocalChats {
  private next = 1;
  private buf = "";
  private readonly waits = new Map<number, { res: (v: unknown) => void; rej: (e: Error) => void }>();
  private sock: ReturnType<typeof connect> | null = null;
  private ready: Promise<void> | null = null;

  constructor(
    private readonly path: string = socketPath(),
    /** The Cloud v2 agent for a harness the table above does not name (tests, a person's own profile). */
    private readonly agentOf: (harness: string, family: string | undefined) => AgentKind | undefined = () => undefined,
  ) {}

  private dial(): Promise<void> {
    if (this.ready) return this.ready;
    this.ready = new Promise<void>((res, rej) => {
      const sock = connect(this.path);
      this.sock = sock;
      const fail = (e: Error) => {
        for (const w of this.waits.values()) w.rej(e);
        this.waits.clear();
        this.ready = null;
        this.sock = null;
        rej(e);
      };
      sock.on("error", (e) => fail(new Error(`cmux's agent daemon is not reachable at ${this.path}: ${e.message}`)));
      sock.on("close", () => fail(new Error("cmux's agent daemon closed the connection")));
      sock.on("data", (d) => {
        this.buf += d.toString();
        for (let i = this.buf.indexOf("\n"); i >= 0; i = this.buf.indexOf("\n")) {
          const line = this.buf.slice(0, i);
          this.buf = this.buf.slice(i + 1);
          if (!line.trim()) continue;
          const m = JSON.parse(line) as { id?: number; method?: string; result?: unknown; error?: { message: string } };
          if (m.id === undefined || m.method !== undefined) continue;
          const w = this.waits.get(m.id);
          this.waits.delete(m.id);
          if (m.error) w?.rej(new Error(m.error.message));
          else w?.res(m.result);
        }
      });
      sock.on("connect", () => {
        this.send("initialize", { protocolVersion: 1, clientInfo: { name: "cmux-cloud-v2", version: "1" }, clientCapabilities: {}, _meta: { acpmux: {} } }).then(() => res(), rej);
      });
    });
    return this.ready;
  }

  private send<T>(method: string, params: unknown): Promise<T> {
    return new Promise<T>((res, rej) => {
      const id = this.next++;
      this.waits.set(id, { res: res as (v: unknown) => void, rej });
      this.sock!.write(`${JSON.stringify({ jsonrpc: "2.0", id, method, params })}\n`);
    });
  }

  async request<T = unknown>(method: string, params: unknown): Promise<T> {
    await this.dial();
    return this.send<T>(method, params);
  }

  async get(sessionId: string): Promise<LocalChat> {
    const { sessions } = await this.request<{ sessions: Summary[] }>("_acpmux/sessions", {});
    const s = sessions.find((x) => x.sessionId === sessionId);
    if (!s) throw new Error(`no chat ${sessionId} on this computer`);
    const harness = s.harness ?? "";
    if (harness === HARNESS_ID) throw new Error("this chat is already a Cloud chat");
    const agent = this.agentOf(harness, s.family) ?? FAMILY_AGENT[s.family ?? ""] ?? FAMILY_AGENT[harness];
    if (!agent) throw new Error(`Cloud v2 does not run ${harness || "this chat's agent"}`);
    if (!s.agentSessionId) throw new Error("send a first message, then move this chat");
    if (!s.cwd) throw new Error("this chat has no folder");
    return {
      sessionId,
      harness,
      agent,
      agentSessionId: s.agentSessionId,
      cwd: s.cwd,
      title: s.nameGiven ? s.name : s.lane?.title,
      ...(s.model ? { model: s.model } : {}),
      working: (s.lane?.state !== undefined && s.lane.state !== "idle") || (s.queued ?? 0) > 0,
    };
  }

  async stop(sessionId: string, o: { interrupt?: boolean } = {}) {
    let last: Error | undefined;
    // The daemon pauses only an idle chat: a turn that just ended, or one cancelled here, needs a moment.
    for (let i = 0; i < 40; i++) {
      try {
        await this.request("_acpmux/pause", { sessionId });
        return;
      } catch (e) {
        last = e as Error;

        if (i === 0 && o.interrupt) {
          await this.dial();
          this.sock!.write(`${JSON.stringify({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId } })}\n`);
        }
        await new Promise((r) => setTimeout(r, 250));
      }
    }
    throw new Error(`the chat could not be stopped here: ${last?.message ?? "no answer"}`);
  }

  async native(sessionId: string): Promise<string | undefined> {
    const { sessions } = await this.request<{ sessions: Summary[] }>("_acpmux/sessions", {});
    return sessions.find((x) => x.sessionId === sessionId)?.agentSessionId ?? undefined;
  }

  async resume(sessionId: string) {
    await this.request("_acpmux/wake", { sessionId });
  }

  async open(cwd: string) {
    const r = await this.request<{ sessionId: string }>("session/new", { cwd, mcpServers: [], _meta: { acpmux: { harness: HARNESS_ID } } });
    return r.sessionId;
  }

  close() {
    this.sock?.removeAllListeners("close");
    this.sock?.destroy();
    this.sock = null;
    this.ready = null;
  }
}
