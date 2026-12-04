// The settings behind the resume offer an agent CLI without hooks raises when it starts ("Turn on
// resume for Antigravity?"), read and written by the Agent integrations card. Kept apart from the
// card so the card file exports only components (Fast Refresh keeps its state on save).

/** Whether cmux asks at all: off is "Don't ask for any agent". */
export const ASK_ALL = "sessions.askAgentResume";
/** The agents never asked about again. */
export const NEVER_ASK = "sessions.agentResumeNeverAsk";
/** Agents whose cmux shims hook every session: never asked about. */
export const SHIMMED: ReadonlySet<string> = new Set(["claude", "codex"]);

/** The ids in a `sessions.agentResumeNeverAsk` value. */
export function neverList(value: unknown): string[] {
  return Array.isArray(value) ? value.filter((id): id is string => typeof id === "string") : [];
}

/** The never list with `id` asked about again (`ask`) or never. */
export function withAsk(never: readonly string[], id: string, ask: boolean): string[] {
  const rest = never.filter((entry) => entry !== id);
  return ask ? rest : [...rest, id];
}
