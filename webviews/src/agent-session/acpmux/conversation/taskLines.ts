// The sub-sessions a finished turn started, kept in sight once its work folds (taskLine.experiment.ts):
// a `start_session` call of the cmux-subsessions tools (subsessionCalls.ts) that named the session it
// started. The line itself (TaskLine.tsx) reads each one\x27s title and state live from the session list.
import type { AcpmuxRow } from "../model";
import { subsessionCall } from "./subsessionCalls";
import type { StartedTask } from "./taskLineKind";

export { TASK_LINE, type StartedTask } from "./taskLineKind";

type Tool = Parameters<typeof subsessionCall>[0];

type KeptStart = Pick<
  Tool,
  "title" | "inputSummary" | "command" | "description" | "kind" | "provenance" | "status" | "output"
> & {
  task: StartedTask | undefined;
};

const startCache = new WeakMap<Tool, KeptStart>();

function startOf(tool: Tool | undefined): StartedTask | undefined {
  if (!tool) return undefined;
  const cached = startCache.get(tool);
  if (
    cached &&
    cached.title === tool.title &&
    cached.inputSummary === tool.inputSummary &&
    cached.command === tool.command &&
    cached.description === tool.description &&
    cached.kind === tool.kind &&
    cached.provenance === tool.provenance &&
    cached.status === tool.status &&
    cached.output === tool.output
  ) {
    return cached.task;
  }
  const call = subsessionCall(tool);
  let task: StartedTask | undefined;
  if (call?.tool === "start" && call.sessionId) {
    task = { sessionId: call.sessionId };
    if (call.name) task.name = call.name;
    if (call.harness) task.harness = call.harness;
  }
  startCache.set(tool, {
    title: tool.title,
    inputSummary: tool.inputSummary,
    command: tool.command,
    description: tool.description,
    kind: tool.kind,
    provenance: tool.provenance,
    status: tool.status,
    output: tool.output,
    task,
  });
  return task;
}

/// Whether an activity row holds a sub-session start that named its session.
export function startsTask(row: AcpmuxRow): boolean {
  if (row.kind !== "activity") return false;
  const items = row.items;
  if (!items || items.length === 0) return false;
  for (let i = 0; i < items.length; i += 1) {
    if (startOf(items[i]!.tool) !== undefined) return true;
  }
  return false;
}

/// The sub-sessions `rows` started, in order, each once.
export function startedTasks(rows: readonly AcpmuxRow[]): StartedTask[] {
  const tasks: StartedTask[] = [];
  let firstId: string | undefined;
  let seen: Set<string> | undefined;
  for (let i = 0; i < rows.length; i += 1) {
    const row = rows[i]!;
    if (row.kind !== "activity") continue;
    const items = row.items;
    if (!items || items.length === 0) continue;
    for (let j = 0; j < items.length; j += 1) {
      const start = startOf(items[j]!.tool);
      if (!start) continue;
      const sessionId = start.sessionId;
      if (seen) {
        if (seen.has(sessionId)) continue;
        seen.add(sessionId);
      } else if (firstId === undefined) {
        firstId = sessionId;
      } else {
        if (firstId === sessionId) continue;
        seen = new Set<string>();
        seen.add(firstId);
        seen.add(sessionId);
      }
      tasks.push(start);
    }
  }
  return tasks;
}
