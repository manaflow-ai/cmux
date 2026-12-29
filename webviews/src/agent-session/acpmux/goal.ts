/** The harness's goal, projected from its reported state: Codex's persisted thread goal, or
 * (`kind: "loop"`) a Claude Code /loop that acpmux reads from its ScheduleWakeup and CronCreate
 * calls (cmux-tui acpmux `claude_stdio/loops.rs`). */
export type TaskGoal = {
  /** A Claude Code /loop; absent for a Codex goal. */
  kind?: "loop";
  objective: string;
  status:
    | "running"
    | "stalled"
    | "paused"
    | "done"
    | "active"
    | "blocked"
    | "usageLimited"
    | "budgetLimited"
    | "complete";
  provider?: "codex" | "claude" | "generic";
  startedAt?: number;
  updatedAt?: number;
  endedAt?: number;
  elapsedMs?: number;
  detail?: string;
  steps?: readonly { label: string; status?: string }[];
  tokenBudget?: number;
  tokensUsed?: number;
  /** A loop's: an autonomous /loop, which has no prompt of the person's. */
  autonomous?: true;
  /** A loop's: why Claude chose its delay (ScheduleWakeup's `reason`). */
  reason?: string;
  /** A loop's: when it next runs, epoch ms. */
  nextRunAt?: number;
  /** A cron loop's schedule, as Claude Code words it ("every 5 minutes"). */
  schedule?: string;
};

/** A Claude Code loop sentinel standing in for a prompt: `<<word>>`, nothing else. */
const SENTINEL = /^<<[\w.-]+>>$/;

const STATES = new Set([
  "running",
  "stalled",
  "paused",
  "done",
  "active",
  "blocked",
  "usageLimited",
  "budgetLimited",
  "complete",
]);

const PROVIDERS = new Set(["codex", "claude", "generic"]);

const STATUS: Record<string, TaskGoal["status"]> = {
  active: "running",
  running: "running",
  blocked: "stalled",
  stalled: "stalled",
  usageLimited: "stalled",
  budgetLimited: "stalled",
  complete: "done",
  done: "done",
  paused: "paused",
};

function isNonNegativeSafeInt(value: unknown): value is number {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0;
}

function readNonNegativeNumber(goal: Record<string, unknown>, key: string): number | undefined {
  const value = goal[key];
  return typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : undefined;
}

function readTimestamp(goal: Record<string, unknown>, key: string, alias?: string): number | undefined {
  const value = readNonNegativeNumber(goal, key) ?? (alias ? readNonNegativeNumber(goal, alias) : undefined);
  if (value === undefined) return undefined;
  return value < 1_000_000_000_000 ? value * 1000 : value;
}

function isNonEmptyText(value: unknown): value is string {
  return typeof value === "string" && value.trim() !== "";
}

export function taskGoal(value: unknown): TaskGoal | undefined {
  if (!value || typeof value !== "object") return undefined;
  const goal = value as Record<string, unknown>;
  const loop = goal.kind === "loop";
  // An autonomous /loop passes Claude Code's sentinel (`<<autonomous-loop-dynamic>>`, `<<loop.md>>`)
  // as its prompt, never the person's words; acpmux marks the ones it knows, and any other sentinel
  // reads the same way rather than as a prompt.
  const autonomous =
    loop && (goal.autonomous === true || (typeof goal.objective === "string" && SENTINEL.test(goal.objective.trim())));
  if (typeof goal.objective !== "string" || !STATES.has(String(goal.status))) return undefined;
  if (!goal.objective.trim() && !autonomous) return undefined;
  const startedAt = readTimestamp(goal, "startedAt", "createdAt");
  const updatedAt = readTimestamp(goal, "updatedAt");
  const endedAt = readTimestamp(goal, "endedAt");
  const rawElapsed = readNonNegativeNumber(goal, "elapsedMs");
  const rawSeconds = rawElapsed === undefined ? readNonNegativeNumber(goal, "timeUsedSeconds") : undefined;
  const elapsedMs = rawElapsed ?? (rawSeconds !== undefined ? rawSeconds * 1000 : undefined);
  let steps: { label: string; status?: string }[] | undefined;
  if (Array.isArray(goal.steps)) {
    const rawSteps = goal.steps;
    for (let i = 0; i < rawSteps.length; i += 1) {
      const step = rawSteps[i];
      if (typeof step === "string") {
        if (step.trim()) {
          if (!steps) steps = [];
          steps.push({ label: step });
        }
        continue;
      }
      if (!step || typeof step !== "object") continue;
      const entry = step as Record<string, unknown>;
      const label =
        typeof entry.label === "string" ? entry.label : typeof entry.content === "string" ? entry.content : undefined;
      if (!label || !label.trim()) continue;
      if (!steps) steps = [];
      if (typeof entry.status === "string") steps.push({ label, status: entry.status });
      else steps.push({ label });
    }
  }
  const result: TaskGoal = {
    objective: autonomous ? "" : goal.objective,
    // Claude loops retain their scheduling status (`active`) for the loop strip;
    // provider-owned goals use the shared running/stalled/done vocabulary.
    status: loop
      ? (goal.status as TaskGoal["status"])
      : (STATUS[String(goal.status)] ?? (goal.status as TaskGoal["status"])),
  };
  if (loop) result.kind = "loop";
  if (typeof goal.provider === "string" && PROVIDERS.has(goal.provider)) {
    result.provider = goal.provider as TaskGoal["provider"];
  }
  if (startedAt !== undefined) result.startedAt = startedAt;
  if (updatedAt !== undefined) result.updatedAt = updatedAt;
  if (endedAt !== undefined) result.endedAt = endedAt;
  if (elapsedMs !== undefined) result.elapsedMs = elapsedMs;
  if (isNonEmptyText(goal.detail)) result.detail = goal.detail;
  if (steps && steps.length > 0) result.steps = steps;
  if (isNonNegativeSafeInt(goal.tokenBudget)) result.tokenBudget = goal.tokenBudget;
  if (isNonNegativeSafeInt(goal.tokensUsed)) result.tokensUsed = goal.tokensUsed;
  if (autonomous) result.autonomous = true;
  if (loop && isNonEmptyText(goal.reason)) result.reason = goal.reason;
  if (loop && isNonNegativeSafeInt(goal.nextRunAt)) result.nextRunAt = goal.nextRunAt;
  if (loop && isNonEmptyText(goal.schedule)) result.schedule = goal.schedule;
  return result;
}
