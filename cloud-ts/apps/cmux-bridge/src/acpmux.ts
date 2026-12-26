import { connect } from "node:net";
import { homedir } from "node:os";
import { join, resolve, dirname, isAbsolute } from "node:path";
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
  /** When its last turn here ended (ms), when the daemon says so. */
  lastTurnAt?: number;
};

/** Where the daemon is told a chat went: the thread it runs in, or, for a move under way, the list that will say so
 * and the mover's own name for this `move`. */
export type CloudMark = { chatId: string; threadId: string } | { list: string; move?: string };

export interface LocalChats {
  get(sessionId: string): Promise<LocalChat>;
  /** Stops the chat's harness and keeps the chat. `interrupt`: end a running turn first. `cloud`: where it goes, so
   * nothing wakes it here meanwhile. */
  stop(sessionId: string, o?: { interrupt?: boolean; cloud?: CloudMark }): Promise<void>;
  /** Says the stopped chat runs in this thread: nothing wakes it here until `resume`. False: the daemon is too old to know. */
  inCloud?(sessionId: string, at: { chatId: string; threadId: string }): Promise<boolean>;
  /** What the daemon holds of a chat this computer's list does not name; undefined when it is not in Cloud. */
  whereInCloud?(sessionId: string): Promise<{ chatId?: string; threadId?: string } | undefined>;
  /** Starts the chat's harness again; it loads its own session, with what Cloud added. `force`: also while another
   * process says it moves the chat. `move`: only if the chat is held for that move, or not at all. `once`: a daemon that
   * is away is not waited for (`DaemonAway`). */
  resume(sessionId: string, o?: { force?: boolean; move?: string; once?: boolean }): Promise<void>;
  /** Opens a chat on the Cloud v2 harness in `cwd`; answers the daemon's id for it. */
  open(cwd: string): Promise<string>;
  /** The harness's own id of a chat: for a Cloud v2 chat, the id the bridge gave it. */
  native?(sessionId: string): Promise<string | undefined>;
  /** The folder the chat's harness was given for its files (CLAUDE_CONFIG_DIR, CODEX_HOME), when the daemon knows it. */
  agentHome?(sessionId: string): Promise<string | undefined>;
  close(): void;
}

/** Harness families a Cloud v2 machine runs under another name. */
const FAMILY_AGENT: Record<string, AgentKind> = { claude: "claude", codex: "codex", gemini: "gemini", opencode: "opencode", pi: "pi", cursor: "cursor" };

/** The longest Unix socket path every OS binds and connects (macOS sun_path is 104 bytes with its NUL):
 * cmux-unix-socket `PORTABLE_MAX_PATH_BYTES`. */
export const PORTABLE_MAX_PATH_BYTES = 103;

/** acpmux's socket for this env, by the rule acpmux binds it (cmux-agent-pane-policy
 * `environment::socket_path`): `ACPMUX_SOCKET`, else `<ACPMUX_HOME or ~/.acpmux>/acpmux.sock`. A path
 * the OS cannot bind (an absolute `ACPMUX_SOCKET` past 103 bytes, a home whose socket is 96 or more)
 * is acpmux's short alias `/tmp/acpmux-<uid>/<fnv1a64>.sock`, or connect fails EINVAL. */
export function socketPath(env: Record<string, string | undefined> = process.env, uid: number = process.getuid?.() ?? 0): string {
  const configured = env.ACPMUX_SOCKET;
  // As `environment::socket_path` reads it: only an absolute path past the limit is aliased; any other is used as given.
  if (configured) {
    if (process.platform === "win32" || !configured.startsWith("/") || Buffer.byteLength(configured) <= PORTABLE_MAX_PATH_BYTES) return configured;
    return shortAlias(configured, uid);
  }
  const home = resolve(env.ACPMUX_HOME || join(homedir(), ".acpmux"));
  const preferred = join(home, "acpmux.sock");
  if (process.platform === "win32" || Buffer.byteLength(preferred) < 96) return preferred;
  return shortAlias(home, uid);
}

/** A named socket (`ACPMUX_SOCKET`, `--socket`) as acpmux binds it: absolute, its short alias when too long. */
export function socketFor(configured: string, uid: number = process.getuid?.() ?? 0): string {
  const path = resolve(configured);
  if (process.platform === "win32" || Buffer.byteLength(path) <= PORTABLE_MAX_PATH_BYTES) return path;
  return shortAlias(path, uid);
}

function shortAlias(key: string, uid: number): string {
  return `/tmp/acpmux-${uid}/${fnv1a64(key).toString(16).padStart(16, "0")}.sock`;
}

/** cmux-agent-pane-policy `environment::fnv1a64` over the UTF-8 bytes. */
export function fnv1a64(text: string): bigint {
  let hash = 0xcbf29ce484222325n;
  for (const byte of Buffer.from(text, "utf8")) {
    hash ^= BigInt(byte);
    hash = (hash * 0x100000001b3n) & 0xffffffffffffffffn;
  }
  return hash;
}

export type Summary = {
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
  lastTurn?: { endedAt?: number } | null;
};

/** The daemon feature that keeps a chat in Cloud from waking here (acpmux `hub/in_cloud.rs`). */
const IN_CLOUD_FEATURE = "sessionInCloud";
/** How long a chat's way home waits for a daemon that restarts. */
const RESUME_WAIT_MS = 30_000;

/**
 * Whether a chat has a turn running or a prompt waiting: its lane is `working` or `input` (acpmux hub/views.rs
 * `lane`: working, input, failed, lost or idle), or a prompt is queued. A lane that is `failed` or `lost` has no
 * turn running: its last turn ended. Reading every state but `idle` as running refused every move of a chat whose
 * last turn failed ("busy: a turn is running in this chat") for good; the move-to-Cloud probe failed that way on
 * every run from 2026-12-09.
 */
export function laneWorking(s: Pick<Summary, "lane" | "queued">): boolean {
  const state = s.lane?.state;
  return state === "working" || state === "input" || (s.queued ?? 0) > 0;
}

/** Every row of `_acpmux/sessions`: a list too large for one acpmux message comes in pages, each with the
 * `nextCursor` of the rest, read from that cursor (optchat-chief acpmux.rs `whole_list`, acpmux
 * `Client::whole_list`). Only the first page was read, so a chat past it was "no chat ... on this
 * computer" to a move. A cursor that comes again is
 * refused, never read in a loop. */
export async function wholeSessionList(ask: (params: Record<string, unknown>) => Promise<{ sessions?: Summary[]; nextCursor?: unknown }>): Promise<Summary[]> {
  let reply = await ask({});
  const all = [...(reply.sessions ?? [])];
  const read = new Set<string>();
  while (typeof reply.nextCursor === "string") {
    const cursor = reply.nextCursor;
    if (read.has(cursor)) throw new Error(`the session list answered cursor ${JSON.stringify(cursor)} again; it would never end`);
    read.add(cursor);
    reply = await ask({ cursor });
    all.push(...(reply.sessions ?? []));
  }
  return all;
}

/** The daemon did not answer: it is not there, or it went before it did. What was asked may have happened. */
export class DaemonAway extends Error {}

/** One connection to the daemon's socket, speaking its JSON-RPC as a script does. */
export class AcpmuxSocket implements LocalChats {
  private next = 1;
  private buf = "";
  private readonly waits = new Map<number, { res: (v: unknown) => void; rej: (e: Error) => void }>();
  private sock: ReturnType<typeof connect> | null = null;
  private ready: Promise<void> | null = null;
  private features: string[] = [];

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
        // An error is followed by a close, which may come once the next connection is there.
        if (this.sock !== sock) return;
        this.buf = "";
        for (const w of this.waits.values()) w.rej(e);
        this.waits.clear();
        this.ready = null;
        this.sock = null;
        rej(e);
      };
      sock.on("error", (e) => fail(new DaemonAway(`cmux's agent daemon is not reachable at ${this.path}: ${e.message}`)));
      sock.on("close", () => fail(new DaemonAway("cmux's agent daemon closed the connection")));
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
        this.send<{ _meta?: { acpmux?: { features?: string[] } } }>("initialize", { protocolVersion: 1, clientInfo: { name: "cmux-cloud-v2", version: "1" }, clientCapabilities: {}, _meta: { acpmux: {} } }).then((r) => {
          this.features = r?._meta?.acpmux?.features ?? [];
          res();
        }, rej);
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

  private sessions(): Promise<Summary[]> {
    return wholeSessionList((params) => this.request("_acpmux/sessions", params));
  }

  async get(sessionId: string): Promise<LocalChat> {
    const sessions = await this.sessions();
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
      working: laneWorking(s),
      ...(s.lastTurn?.endedAt ? { lastTurnAt: s.lastTurn.endedAt } : {}),
    };
  }

  async stop(sessionId: string, o: { interrupt?: boolean; cloud?: CloudMark } = {}) {
    let last: Error | undefined;
    // The daemon pauses only an idle chat: a turn that just ended, or one cancelled here, needs a moment.
    for (let i = 0; i < 40; i++) {
      try {
        await this.request("_acpmux/pause", { sessionId, ...(o.cloud ? { inCloud: o.cloud } : {}) });
        return;
      } catch (e) {
        last = e as Error;
        // It is in Cloud already, or another process is taking it there: waiting changes nothing.
        if (last.message.startsWith("chat.in_cloud")) throw last;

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
    const sessions = await this.sessions();
    return sessions.find((x) => x.sessionId === sessionId)?.agentSessionId ?? undefined;
  }

  /** From the daemon's own record of the chat's last start. None from a daemon that has no such record. */
  async agentHome(sessionId: string): Promise<string | undefined> {
    const r = await this.request<{ files?: { kind: string; path: string }[] }>("_acpmux/session_files", { sessionId }).catch(() => undefined);
    const inIt = r?.files?.find((f) => f.kind === "claude_settings" || f.kind === "codex_config")?.path;
    return inIt && isAbsolute(inIt) ? dirname(inIt) : undefined;
  }

  async inCloud(sessionId: string, at: { chatId: string; threadId: string }) {
    await this.dial();
    // An older daemon would only stop the chat, and it wakes there as before.
    if (!this.features.includes(IN_CLOUD_FEATURE)) return false;
    const r = await this.request<{ inCloud?: unknown }>("_acpmux/pause", { sessionId, inCloud: at });
    return Boolean(r.inCloud);
  }

  async whereInCloud(sessionId: string) {
    await this.dial();
    if (!this.features.includes(IN_CLOUD_FEATURE)) return undefined;
    const r = await this.request<{ inCloud?: { chatId?: string; threadId?: string } | null }>("_acpmux/wake", { sessionId, fromCloud: "ask" });
    return r.inCloud ?? undefined;
  }

  async resume(sessionId: string, o: { force?: boolean; move?: string; once?: boolean } = {}) {
    // A daemon that restarts just now still holds the chat for Cloud: this has to reach it.
    for (const until = Date.now() + RESUME_WAIT_MS; ; await new Promise((r) => setTimeout(r, 500))) {
      try {
        await this.dial();
      } catch (e) {
        if (!o.once && Date.now() < until) continue;
        throw e;
      }
      await this.request("_acpmux/wake", { sessionId, fromCloud: o.move ? { move: o.move } : true, ...(o.force ? { force: true } : {}) });
      return;
    }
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
