import type { AgentKind, ChatEvent, Effort, PermissionMode } from "@cloud-ts/protocol";

export type Emit = (ev: ChatEvent) => void;

export interface AgentSession {
  readonly cwd: string;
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
};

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
