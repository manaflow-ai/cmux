// Chat types beyond the core event union in index.ts: pickers (what a harness offers and what
// a session is set to), prompt parts, tool content, plans, questions, usage. Re-exported from
// index.ts, so import them from "@cloud-ts/protocol".

/** One choice in a picker. */
export type Choice = { id: string; name: string; description?: string };

/**
 * One harness setting with its choices, as the harness reports it (an ACP config option).
 * `category` is "model", "thought_level" (effort), "mode", "speed" or a harness's own.
 */
export type ConfigOption = { id: string; name: string; description?: string; category?: string; current: string; choices: Choice[] };

// A model change must travel in the dedicated field so the controller can confirm it
// with the machine. An adapter can call that picker something other than "model".
export const MODEL_FIELD_REQUIRED = "Use the model field to change models.";
export function isModelSetting(id: string, options?: ConfigOption[]): boolean {
  return id === "model" || !!options?.some((c) => c.id === id && c.category === "model");
}

/** Older sessions applied generic settings last. Migrate that choice once, unless the
 * controller has pinned the model. Never use this to accept a new settings patch. */
export function migrateLegacyModel(
  saved: { model?: string | null; config?: Record<string, string> | null },
  options: ConfigOption[] | undefined,
  pinned: boolean,
) {
  if (!saved.config) return;
  let model = saved.model ?? undefined;
  let config: Record<string, string> | undefined;
  for (const [id, value] of Object.entries(saved.config)) {
    if (!isModelSetting(id, options)) continue;
    config ??= { ...saved.config };
    if (!pinned) model = value;
    delete config[id];
  }
  if (config) return { model, config };
}

/**
 * The picker state of a session, or a harness's defaults before a thread starts: the current
 * model, effort and mode with the lists to choose from, plus every setting the harness
 * reports (`config`, which includes the three above when the harness has them as settings).
 * A missing list means the harness has no such picker.
 */
export type SessionOptions = {
  model?: string | null;
  models?: Choice[];
  effort?: string | null;
  efforts?: Choice[];
  mode?: string | null; // the harness's own mode id
  modes?: Choice[];
  /** The canonical permission mode in effect (default, acceptEdits, plan, bypassPermissions), when the current one maps to one. */
  permissionMode?: string | null;
  /** Canonical permission mode -> this harness's mode id, for the ones it has. */
  modeAliases?: Record<string, string>;
  config?: ConfigOption[];
};

export type SlashCommand = { name: string; description?: string; hint?: string };

/** What a machine knows about one harness. `options` is filled once a session was created. */
export type HarnessInfo = {
  id: string; // an AgentKind
  name: string;
  available: boolean; // its adapter command is on this machine
  command?: string;
  version?: string; // the adapter's, from ACP initialize
  options?: SessionOptions; // defaults and choices, from the latest session/new
  commands?: SlashCommand[];
  caps?: { images?: boolean; audio?: boolean; embeddedContext?: boolean; load?: boolean; resume?: boolean; steer?: boolean };
  auth?: string; // e.g. "authenticated", when the adapter reports it
  error?: string; // the last start failure
};

/** A part of a prompt. `data` is base64. */
export type PromptPart =
  | { type: "text"; text: string }
  | { type: "image"; mimeType: string; data: string; uri?: string }
  | { type: "file"; name: string; mimeType?: string; text?: string; data?: string; uri?: string };

/** What a tool call shows, in order. */
export type ToolContent =
  | { type: "text"; text: string }
  | { type: "image"; mimeType: string; data: string }
  | { type: "diff"; path: string; oldText: string | null; newText: string }
  | { type: "terminal"; terminalId: string } // its output arrives as `tool_output` events
  | { type: "other"; raw: unknown };

export type ToolStatus = "pending" | "running" | "done" | "failed";
export type ToolLocation = { path: string; line?: number };
export type PlanEntry = { content: string; status: string; priority?: string }; // status: pending, in_progress, completed

/** One field of an ask-user question (an ACP form elicitation). */
export type QuestionField = {
  key: string;
  title?: string;
  description?: string;
  kind: "select" | "multiselect" | "text" | "boolean" | "number";
  options?: { value: string; label: string; description?: string }[];
  required?: boolean;
};

export type Usage = {
  used?: number; // context tokens in use
  size?: number; // context window
  cost?: { amount: number; currency: string };
  model?: string;
  /** Token counts of the turn that just ended. */
  turn?: { input?: number; output?: number; cachedRead?: number; cachedWrite?: number; reasoning?: number; total?: number };
};

export type QueuedPrompt = { id: string; text: string };

/** What a machine needs to load a harness session it no longer holds. */
export type SessionResume = {
  agent: string; // an AgentKind
  acpSessionId: string;
  cwd?: string;
  model?: string;
  /** The controller's model overrides an older machine index. The billing and privacy mode stays on the controller. */
  modelPinned?: true;
  effort?: string;
  mode?: string;
  config?: Record<string, string>;
  /**
   * What the control plane gives the session's environment again (a model route's address and token, an
   * environment's variables): a machine that lost the session lost these with it. Never written to the
   * machine's disk.
   */
  env?: Record<string, string>;
};

/** The composer's canonical permission modes; a harness maps them to its own ids. */
export const CANONICAL_MODES = ["default", "acceptEdits", "plan", "bypassPermissions"] as const;
