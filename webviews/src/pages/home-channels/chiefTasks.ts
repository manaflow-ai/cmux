// The Chief's background tasks in the composer hat (Leo, 2026-11-10: "keeping track of background
// tasks, like how Claude Code does it and how I've wanted to do it in the composer hat. Things
// eventually just expire."). A Task is a helper the Chief started with no workspace
// (optchat-chief action_lifetime.rs): its `spawn` step answers `- a12: hidden: …`. Its row runs until a `[a12] …` note (its report, or the stopped note)
// ends it with a one-line result, then expires from the hat `HAT_TTL_MS` later; the chat keeps it.
// Read from the runs the page already holds (`RunBook`), newest `MAX_RUNS` of the conversation, so
// the cost does not grow with the chat.
import type { RunEntry } from "./runs";
import type { HomeRunStep } from "./types";

/** How long a finished task stays in the hat (action_lifetime.rs `HAT_TTL`). */
export const HAT_TTL_MS = 10 * 60_000;
/** A Task is short by its routing (a long one gets a workspace): one with no end after this shows
 * as stalled, once, and is never prodded. */
export const TASK_STALL_MS = 30 * 60_000;
/** A task with no end after this leaves the hat: a stop the page never heard of (a cancel from
 * the agent's own chat) ended it. */
export const TASK_GONE_MS = 3 * 3600_000;
const CONTROL_TOOLS = new Set(["control", "optchat.control", "mcp__optchat__control"]);
const ENDING_ACTIONS = new Set(["cancel", "stop"]);
/** The newest runs of a conversation read for tasks. */
export const MAX_RUNS = 40;
/** Characters of a result line. */
const RESULT_CHARS = 120;
const SPAWN_TOOLS = new Set(["spawn", "optchat.spawn", "mcp__optchat__spawn"]);
const EMPTY_TASKS: readonly ChiefTask[] = [];

export type ChiefTaskState = "running" | "stalled" | "done" | "stopped";

export interface ChiefTask {
  /** Unique in the conversation: its Chief and its id (each Chief counts `a1` on its own). */
  key: string;
  id: string;
  title: string;
  state: ChiefTaskState;
  startedAt: number;
  endedAt?: number;
  /** Its report's first line, or why it stopped. */
  result?: string;
}

const TITLE_PREFIX_RE = /^title:\s*/i;
const META_PREFIX_RE = /^(?:group|sidebar|expect):/i;
const SPAWN_LINE_RE = /^- (a\d+):/;
const CANCEL_REFUSED_RE = /^(?:error|refused|outcome: refused)/i;
const TASK_NOTE_RE = /^\[(a\d+)\] ([\s\S]*)$/;
const PAREN_TRIM_RE = /^\(|\)$/g;

/** A task's title from its `Title:` line, else its first line. */
function taskTitle(task: unknown, id: string): string {
  if (typeof task !== "string") return id;
  let firstContent: string | undefined;
  let nonEmpty = 0;
  let start = 0;
  const len = task.length;
  while (start <= len) {
    const nl = task.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    const line = task.slice(start, end).trim();
    if (line) {
      if (nonEmpty < 3 && TITLE_PREFIX_RE.test(line)) {
        return line.replace(TITLE_PREFIX_RE, "") || id;
      }
      if (firstContent === undefined && !META_PREFIX_RE.test(line)) {
        firstContent = line;
        if (nonEmpty >= 2) return firstContent;
      }
      nonEmpty += 1;
      if (nonEmpty >= 3 && firstContent !== undefined) return firstContent;
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  return firstContent ?? id;
}

function clip(text: string): string {
  let start = 0;
  const len = text.length;
  while (start <= len) {
    const nl = text.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    const line = text.slice(start, end).trim();
    if (line) return line.length > RESULT_CHARS ? `${line.slice(0, RESULT_CHARS - 1).trimEnd()}…` : line;
    if (nl < 0) break;
    start = nl + 1;
  }
  return "";
}

/** The background tasks a spawn step started: `- aN: hidden: …` lines, with the task's
 * title when the input's tasks line up with the answer's ids. */
function spawned(step: HomeRunStep): readonly ChiefTask[] {
  const tool = step.tool;
  if (step.kind !== "tool" || !tool || !SPAWN_TOOLS.has(tool.name) || !tool.output) return EMPTY_TASKS;
  const output = tool.output;
  if (!output.includes("- a")) return EMPTY_TASKS;
  const tasks = (tool.input as { tasks?: unknown } | undefined)?.tasks;
  const parsed: { id: string; hidden: boolean }[] = [];
  let start = 0;
  const len = output.length;
  while (start <= len) {
    const nl = output.indexOf("\n", start);
    const end = nl < 0 ? len : nl;
    if (
      end - start >= 5 &&
      output.charCodeAt(start) === 45 &&
      output.charCodeAt(start + 1) === 32 &&
      output.charCodeAt(start + 2) === 97
    ) {
      const line = output.slice(start, end);
      const match = SPAWN_LINE_RE.exec(line);
      if (match) {
        parsed.push({ id: match[1]!, hidden: output.startsWith(" hidden:", start + match[0].length) });
      }
    }
    if (nl < 0) break;
    start = nl + 1;
  }
  if (!parsed.length) return EMPTY_TASKS;
  const aligned = Array.isArray(tasks) && tasks.length === parsed.length ? tasks : undefined;
  const out: ChiefTask[] = [];
  const startedAt = tool.startedAt ?? step.at;
  for (let i = 0; i < parsed.length; i += 1) {
    const entry = parsed[i]!;
    if (!entry.hidden) continue;
    out.push({
      key: entry.id,
      id: entry.id,
      title: taskTitle(aligned?.[i], entry.id),
      state: "running",
      startedAt,
    });
  }
  return out;
}

/** The task a `control cancel` step of the Chief stopped. */
function cancelled(step: HomeRunStep): string | undefined {
  const tool = step.tool;
  if (step.kind !== "tool" || !tool || !CONTROL_TOOLS.has(tool.name)) return undefined;
  // Only a call that went through: a refused or failed cancel leaves the task running.
  if (step.status === "failed" || CANCEL_REFUSED_RE.test(tool.output ?? "")) return undefined;
  const input = tool.input as { action?: unknown; id?: unknown } | undefined;
  return typeof input?.action === "string" && ENDING_ACTIONS.has(input.action) && typeof input.id === "string"
    ? input.id
    : undefined;
}

/** What a note says of a task: `[aN] text` ends it; `[aN] is stuck: …` marks it stalled once. */
function noted(step: HomeRunStep): { id: string; text: string } | undefined {
  if (step.kind !== "note") return undefined;
  const match = TASK_NOTE_RE.exec(step.text ?? "");
  return match ? { id: match[1]!, text: match[2]! } : undefined;
}

/** The hat's tasks at `now` from a conversation's run entries: running first (oldest first), then
 * finished ones not yet expired (latest first). */
export function chiefTasks(entries: readonly RunEntry[], now: number): ChiefTask[] {
  if (entries.length === 0) return [];
  let sorted = true;
  for (let i = 1; i < entries.length; i++) {
    if (entries[i - 1]!.run.startedAt > entries[i]!.run.startedAt) {
      sorted = false;
      break;
    }
  }
  const runs = sorted
    ? entries.length > MAX_RUNS
      ? entries.slice(-MAX_RUNS)
      : entries
    : [...entries].sort((a, b) => a.run.startedAt - b.run.startedAt).slice(-MAX_RUNS);
  // Subagent ids are each Chief's own: a task is keyed by its Chief (the run's author) too.
  const tasks = new Map<string, ChiefTask>();
  for (let r = 0; r < runs.length; r += 1) {
    const { run, steps } = runs[r]!;
    if (steps.length === 0) continue;
    const prefix = `${run.author}\0`;
    for (let s = 0; s < steps.length; s += 1) {
      const step = steps[s]!;
      const created = spawned(step);
      for (let c = 0; c < created.length; c += 1) {
        const task = created[c]!;
        const k = prefix + task.id;
        task.key = k;
        tasks.set(k, task);
      }
      const stop = cancelled(step);
      const stopping = stop ? tasks.get(prefix + stop) : undefined;
      if (stopping && (stopping.state === "running" || stopping.state === "stalled")) {
        stopping.state = "stopped";
        stopping.endedAt = step.at;
      }
      const note = noted(step);
      const task = note && tasks.get(prefix + note.id);
      if (!note || !task || task.state === "done" || task.state === "stopped") continue;
      if (note.text.startsWith("is stuck")) {
        task.state = "stalled";
        continue;
      }
      const stopped = note.text.startsWith("(stopped");
      task.state = stopped ? "stopped" : "done";
      task.endedAt = step.at;
      task.result = clip(stopped ? note.text.replace(PAREN_TRIM_RE, "") : note.text);
    }
  }
  const live: ChiefTask[] = [];
  const ended: ChiefTask[] = [];
  for (const t of tasks.values()) {
    if (t.endedAt === undefined && now - t.startedAt >= TASK_GONE_MS) continue;
    if (t.state === "running" && now - t.startedAt >= TASK_STALL_MS) t.state = "stalled";
    if (t.state === "running" || t.state === "stalled") live.push(t);
    if (t.endedAt !== undefined && now - t.endedAt < HAT_TTL_MS) ended.push(t);
  }
  if (live.length > 1) live.sort((a, b) => a.startedAt - b.startedAt);
  if (ended.length > 1) ended.sort((a, b) => b.endedAt! - a.endedAt!);
  if (!ended.length) return live;
  if (!live.length) return ended;
  for (let i = 0; i < ended.length; i += 1) live.push(ended[i]!);
  return live;
}

/** When the hat next changes by itself: the earliest finished task's expiry; undefined when none. */
export function nextExpiry(tasks: readonly ChiefTask[]): number | undefined {
  if (!tasks.length) return undefined;
  let min = Infinity;
  for (let i = 0; i < tasks.length; i += 1) {
    const t = tasks[i]!;
    const at =
      t.endedAt !== undefined
        ? t.endedAt + HAT_TTL_MS
        : t.state === "running"
          ? t.startedAt + TASK_STALL_MS
          : t.startedAt + TASK_GONE_MS;
    if (at < min) min = at;
  }
  return min;
}
