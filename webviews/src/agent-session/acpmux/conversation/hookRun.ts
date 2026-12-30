// A hook's run in the transcript (acpmux claude_stdio `hook_run`, hook_runs.rs): what Claude Code's
// verbose view (ctrl+o) shows of a hook. Leo, 2026-12-03: "why dont we have verbose mode for claude
// code/the transcript". acpmux decides which runs are worth a row (one that put text in the model's
// context, printed for the transcript, wrote to stderr, failed or decided) and bounds each text; the
// pane only reads the record and draws it, at the Verbose level only (chatDetail.ts `hooks`).
import type { AcpmuxRow } from "../model";

export const HOOK_RUN = "hookRun";

/// One of a run's texts, cut by acpmux at 4 KB; `fullBytes` is how long it was when cut.
export type HookText = { text: string; fullBytes?: number };

export type HookRun = {
  /// Claude Code's hook event (`PreToolUse`, `UserPromptSubmit`, `Stop`, ...).
  event: string;
  /// The matcher of a tool hook (`Bash` of `PreToolUse:Bash`).
  matcher?: string;
  exitCode?: number;
  failed?: boolean;
  /// The hook's verdict: `block`, `deny`, `ask`, `allow`, or `stop` (`continue: false`).
  decision?: string;
  /// What the run put in the model's context (a `<system-reminder>` to the model).
  context?: HookText;
  reason?: HookText;
  message?: HookText;
  /// Plain stdout that was not context: Claude Code shows it only in its transcript view.
  output?: HookText;
  stderr?: HookText;
};

/// The parts a run's body shows, in order, with their title key.
export const HOOK_TEXT_PARTS = [
  ["context", "hookRun.context"],
  ["reason", "hookRun.reason"],
  ["message", "hookRun.message"],
  ["output", "hookRun.output"],
  ["stderr", "hookRun.stderr"],
] as const;

const hookText = (value: unknown): HookText | undefined => {
  if (!value || typeof value !== "object") return undefined;
  const { text, fullBytes } = value as { text?: unknown; fullBytes?: unknown };
  if (typeof text !== "string" || text === "") return undefined;
  return typeof fullBytes === "number" && fullBytes > text.length ? { text, fullBytes } : { text };
};

const str = (value: unknown) => (typeof value === "string" && value !== "" ? value : undefined);

/// A `hook_run` update as a HookRun; undefined when it names no event.
export function hookRunOf(update: unknown): HookRun | undefined {
  if (!update || typeof update !== "object") return undefined;
  const u = update as Record<string, unknown>;
  const event = str(u.event);
  if (!event) return undefined;
  const run: HookRun = { event };
  const matcher = str(u.matcher);
  if (matcher) run.matcher = matcher;
  if (typeof u.exitCode === "number") run.exitCode = u.exitCode;
  if (u.failed === true) run.failed = true;
  const decision = str(u.decision);
  if (decision) run.decision = decision;
  for (const [key] of HOOK_TEXT_PARTS) {
    const text = hookText(u[key]);
    if (text) run[key] = text;
  }
  return run;
}

/// A run's one-line summary after its name: how it ended, what it decided, else what it added.
export type HookRunTone = "failed" | "decided" | "context" | "plain";
export function hookRunTone(run: HookRun): HookRunTone {
  if (run.failed) return "failed";
  if (run.decision && run.decision !== "allow") return "decided";
  return run.context ? "context" : "plain";
}

/// The first line of the run's most telling text, for its folded line.
export function hookRunPreview(run: HookRun): string | undefined {
  const raw = (run.reason ?? run.message ?? run.context ?? run.stderr ?? run.output)?.text;
  if (!raw) return undefined;
  let start = 0;
  while (start <= raw.length) {
    const nl = raw.indexOf("\n", start);
    const trimmed = (nl === -1 ? raw.slice(start) : raw.slice(start, nl)).trim();
    if (trimmed) return trimmed;
    if (nl === -1) break;
    start = nl + 1;
  }
  return undefined;
}

/// The rows a level draws: hook runs only at Verbose (chatDetail.ts `detailParts.hooks`). `rows`
/// itself when it holds none to drop, so the shaping after it sees the same array.
export function withHookRuns(rows: AcpmuxRow[], hooks: boolean): AcpmuxRow[] {
  if (hooks || !rows.some((row) => row.kind === HOOK_RUN)) return rows;
  return rows.filter((row) => row.kind !== HOOK_RUN);
}
