import type { AgentKind, ChatEvent, Effort, PermissionMode } from "@cloud-ts/protocol";

export type Emit = (ev: ChatEvent) => void;

export interface AgentSession {
  readonly cwd: string;
  /** The harness's own session id (ACP sessionId), when it has one; it names the transcript. */
  readonly agentSessionId?: string;
  prompt(text: string): Promise<void>;
  cancel(): void;
  answerPermission(requestId: string, optionId: string): void;
  close(): void;
}

export type StartOpts = {
  sessionId: string;
  model?: string;
  effort?: Effort;
  mode?: PermissionMode;
  cwd?: string;
  env?: Record<string, string>;
  /**
   * Resume an existing harness session (ACP session/load) in `cwd` instead of creating one.
   * The harness replays its history; the first `skipUserTurns` user turns of the replay are
   * dropped (the thread's log already has them) and the rest is emitted as chat events.
   */
  load?: { agentSessionId: string; skipUserTurns?: number };
};

/** A stdio MCP server entry, as ACP's session/new and session/load take it. */
export type McpServerEntry = { name: string; command: string; args: string[]; env: { name: string; value: string }[] };

/**
 * One harness kind on this machine. `start` takes a pre-warmed instance when one is ready
 * (process spawned, protocol initialized, session created in a fresh chat folder) and
 * refills the pool in the background, so a warm hit costs no process start at all.
 */
export interface AgentHost {
  readonly kind: AgentKind;
  readonly ready: number; // warm instances ready now
  fill(target: number): void;
  start(opts: StartOpts, emit: Emit): Promise<{ session: AgentSession; warmHit: boolean }>;
  shutdown(): void;
}
