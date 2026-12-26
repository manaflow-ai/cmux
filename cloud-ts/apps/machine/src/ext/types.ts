import type { AgentKind, Ext, FromMachine } from "@cloud-ts/protocol";
import type { AcpHost } from "../agents/acp.ts";
import type { AgentSession, McpServerEntry, StartOpts } from "../agents/types.ts";

/** What a machine extension can use. */
export type MachineApi = {
  machineId: string;
  home: string; // the machine user's home
  chatsDir: string; // ~/chats
  send(m: FromMachine): void;
  /** Only on a link that is open and answered now; else false, and the message is dropped, never kept for the next link. */
  sendNow(m: FromMachine): boolean;
  /** Binary frame to the control plane's feature `ns`; false (and dropped) while the link is down. */
  sendBin(ns: string, payload: Uint8Array): boolean;
  /** Answer an Ext request (`id` set) with `${type}.result`; pass `{ error }` to fail it. */
  reply(req: Ext, body: unknown): void;
  sessions: ReadonlyMap<string, AgentSession>;
  /** ACP hosts used by terminal readiness probes. */
  acpHosts: ReadonlyMap<Exclude<AgentKind, "echo">, AcpHost>;
  /** Stop a session's harness and forget it (e.g. after its chat moved off this machine). */
  endSession(sessionId: string): void;
};

/**
 * A machine-side area, one file per namespace under ext/, listed once in ext/index.ts. It
 * handles Ext messages for its `ns` (the control plane's matching Feature sends them).
 */
export interface MachineExt {
  readonly ns: string;
  init?(api: MachineApi): void | Promise<void>;
  handle(msg: Ext, api: MachineApi): void | Promise<void>;
  /** What `init` began that this session needs before it starts or is loaded again (a folder being mounted). */
  ready?(opts?: StartOpts): Promise<void>;
  /** Runs before a session.start reaches its harness; the returned fields override the start. */
  beforeSessionStart?(opts: StartOpts, api: MachineApi): Partial<StartOpts> | void | Promise<Partial<StartOpts> | void>;
  /** MCP servers to configure every ACP session with; `cwd` is the session's folder. */
  mcpServers?(cwd: string, api: MachineApi): McpServerEntry[];
  /** A binary frame for this namespace (see protocol/src/ext/bin.ts). */
  handleBin?(payload: Uint8Array, api: MachineApi): void;
  /** Called when the agent parks before a provider pause (abort outbound traffic so replies do not wake a paused VM). */
  park?(): void;
  /** Called when the agent redials after a pause or parked timeout. */
  unpark?(): void;
  shutdown?(): void | Promise<void>;
}
