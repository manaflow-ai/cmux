import * as Schema from "effect/Schema";

import { TrimmedNonEmptyString } from "./baseSchemas.ts";

/**
 * Per-thread options for the agent session a thread runs, set once by `thread.create`.
 * cmux clients (the Chief) use them; the engine applies them to Claude threads and ignores them
 * for other providers.
 */

/** Claude Code's cap on a goal condition (2.1.325). */
export const THREAD_STOP_CONDITION_MAX_LENGTH = 4000;
export const THREAD_SYSTEM_PROMPT_MAX_LENGTH = 400_000;
export const THREAD_SESSION_ENVIRONMENT_MAX_KEYS = 32;
export const THREAD_SESSION_ENVIRONMENT_VALUE_MAX_LENGTH = 4096;

/**
 * Environment names a client may set. Only cmux's own namespaces: `CMUX_*` (but not the engine's
 * `CMUX_ENGINE_*`) and `OPTCHAT_*`, so a client cannot change the provider's path, credentials,
 * model routing or runtime flags.
 */
export function isThreadSessionEnvironmentKey(key: string): boolean {
  if (!/^[A-Z][A-Z0-9_]{0,127}$/.test(key)) return false;
  if (key.startsWith("CMUX_ENGINE_")) return false;
  return key.startsWith("CMUX_") || key.startsWith("OPTCHAT_");
}

export const ThreadSessionEnvironment = Schema.Record(
  Schema.String,
  Schema.String.check(
    Schema.isMaxLength(THREAD_SESSION_ENVIRONMENT_VALUE_MAX_LENGTH),
    Schema.makeFilter((value) =>
      value.includes("\u0000") ? "An environment value cannot contain NUL." : true,
    ),
  ),
).check(
  // Checked on the whole record: a refined key schema would drop a refused name silently.
  Schema.makeFilter((env) => {
    const keys = Object.keys(env);
    if (keys.length > THREAD_SESSION_ENVIRONMENT_MAX_KEYS) {
      return `At most ${THREAD_SESSION_ENVIRONMENT_MAX_KEYS} environment variables.`;
    }
    const refused = keys.filter((key) => !isThreadSessionEnvironmentKey(key));
    return refused.length === 0
      ? true
      : `Environment names must match CMUX_* (not CMUX_ENGINE_*) or OPTCHAT_*: ${refused.join(", ")}.`;
  }),
);
export type ThreadSessionEnvironment = typeof ThreadSessionEnvironment.Type;

/** Claude Code settings sources: `~/.claude`, the project's `.claude/settings.json`, and `.claude/settings.local.json`. */
export const ThreadSessionSettingSource = Schema.Literals(["user", "project", "local"]);
export type ThreadSessionSettingSource = typeof ThreadSessionSettingSource.Type;

export const ThreadSessionSystemPrompt = Schema.Struct({
  /**
   * `append`: the text follows the provider's own system prompt and the engine's instructions.
   * `replace`: the text replaces the provider's own system prompt; the engine's instructions
   * still follow it, because its tools depend on them.
   */
  mode: Schema.Literals(["append", "replace"]),
  text: Schema.String.check(
    Schema.isMinLength(1),
    Schema.isMaxLength(THREAD_SYSTEM_PROMPT_MAX_LENGTH),
  ),
});
export type ThreadSessionSystemPrompt = typeof ThreadSessionSystemPrompt.Type;

const ThreadSessionOptionsFields = {
  systemPrompt: Schema.optional(ThreadSessionSystemPrompt),
  /** Claude Code settings sources to load. Absent: none (the SDK default). */
  settingSources: Schema.optional(Schema.Array(ThreadSessionSettingSource)),
  /**
   * When the agent may stop. Claude: a Stop hook of type `prompt` with this condition (what
   * `/goal <condition>` sets), given at every start, resume and respawn, with at most one block
   * in a row without a tool call.
   */
  stopCondition: Schema.optional(
    TrimmedNonEmptyString.check(Schema.isMaxLength(THREAD_STOP_CONDITION_MAX_LENGTH)),
  ),
};

/** `thread.create.sessionOptions`, as a client sends it. */
export const ThreadSessionOptionsInput = Schema.Struct({
  ...ThreadSessionOptionsFields,
  /**
   * Set in the agent's process environment. The values are kept in the server's secret store,
   * never in the thread record or the event stream; the thread keeps only the names.
   */
  environment: Schema.optional(ThreadSessionEnvironment),
});
export type ThreadSessionOptionsInput = typeof ThreadSessionOptionsInput.Type;

/** The options the thread record keeps: no environment values, only their names. */
export const ThreadSessionOptions = Schema.Struct({
  ...ThreadSessionOptionsFields,
  environmentKeys: Schema.optional(Schema.Array(Schema.String)),
});
export type ThreadSessionOptions = typeof ThreadSessionOptions.Type;

/** The server secret-store name that holds a thread's session environment. */
export function threadSessionEnvironmentSecretName(threadId: string): string {
  return `thread-session-env-${threadId}`;
}
