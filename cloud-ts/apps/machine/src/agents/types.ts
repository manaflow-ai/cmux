import type { AgentKind, ChatEvent, Effort, HarnessInfo, PermissionMode, PromptPart, SessionOptions, SessionResume } from "@cloud-ts/protocol";

export type Emit = (ev: ChatEvent) => void;

export type PromptOpts = {
  content?: PromptPart[]; // images and files; the text is the prompt's first argument
  promptId?: string;
  steer?: boolean; // inject into the running turn instead of queueing behind it
};

export type ConfigPatch = { model?: string; effort?: Effort; mode?: PermissionMode; config?: Record<string, string> };

export interface AgentSession {
  readonly cwd: string;
  /** Runs a turn. While one runs, a prompt waits in the queue (or steers the turn with `steer`). */
  prompt(text: string, opts?: PromptOpts): Promise<void>;
  cancel(): void;
  answerPermission(requestId: string, optionId: string): void;
  close(): void;
  /** Change model, effort, mode or another setting mid-thread. Emits a `config` event. */
  configure?(patch: ConfigPatch): Promise<void>;
  /** Answer an ask-user question (`question` event). */
  answerQuestion?(requestId: string, action: "accept" | "decline" | "cancel", content?: Record<string, unknown>): void;
  /** Drop a queued prompt. */
  unqueue?(promptId: string): void;
  /** The pickers now. */
  options?(): SessionOptions;
  /** What loads this session again after the machine lost it. */
  resumeInfo?(): SessionResume | null;
}

export type StartOpts = {
  sessionId: string;
  model?: string;
  effort?: Effort;
  mode?: PermissionMode;
  cwd?: string;
  env?: Record<string, string>;
  config?: Record<string, string>;
  /** Load this harness session (ACP session/resume or session/load) instead of creating one. */
  resume?: SessionResume;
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
  /** What this machine knows about the harness: installed, its models, modes, commands. */
  info?(): HarnessInfo;
  /** Start one instance if nothing is known about the harness's options yet. */
  probe?(): void;
}
