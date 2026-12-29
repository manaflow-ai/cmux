// Preserve full message arguments before producing ordinary tool summaries.
import type { AcpmuxActivity } from "../../agent-session/acpmux/model";
import { agentMessage, type AgentMessage } from "../../agent-session/acpmux/conversation/agentMessages";
import type { HomeRunStep } from "./types";

const SUMMARY_KEYS = ["command", "file_path", "path", "pattern", "url", "query", "description"] as const;
const REPORT_NOTE_RE = /^\[([^\]\n]+)\] ([\s\S]*)$/;

function buildStepActivity(step: HomeRunStep): { item: AcpmuxActivity; sent: AgentMessage | undefined } {
  if (step.kind !== "tool" || !step.tool) return { item: { kind: "thought", text: step.text ?? "" }, sent: undefined };
  const tool = step.tool;
  const input = tool.input && typeof tool.input === "object" ? (tool.input as Record<string, unknown>) : undefined;
  const command = typeof input?.command === "string" ? input.command : undefined;
  const diffs: NonNullable<NonNullable<AcpmuxActivity["tool"]>["diffs"]> = [];
  const locations: NonNullable<NonNullable<AcpmuxActivity["tool"]>["locations"]> = [];
  const files = tool.files;
  for (let i = 0; i < files.length; i += 1) {
    const file = files[i]!;
    locations.push({ path: file.path, line: file.line });
    if (file.newText !== undefined) {
      diffs.push({ path: file.path, oldText: file.oldText, newText: file.newText, line: file.line });
    }
  }
  const toolObj: NonNullable<AcpmuxActivity["tool"]> = {
    id: step.id,
    title: tool.name,
    kind: tool.kind,
    status: step.status === "done" ? "completed" : step.status === "failed" ? "failed" : "in_progress",
    inputSummary: typeof tool.input === "string" ? tool.input : undefined,
    output: tool.output,
    command,
    exitCode: tool.exitCode,
    startedAt: tool.startedAt,
    endedAt: tool.endedAt,
    diffs,
    locations,
  };
  let sent: AgentMessage | undefined;
  // Classify with the canonical tool name and full arguments before making a display summary.
  // Serialize object inputs lazily so ordinary tools avoid JSON.stringify() work that gets discarded.
  if (input) {
    let serialized: string | undefined;
    const probe = Object.create(toolObj) as NonNullable<AcpmuxActivity["tool"]>;
    Object.defineProperty(probe, "inputSummary", {
      enumerable: true,
      get() {
        if (serialized === undefined) serialized = JSON.stringify(input);
        return serialized;
      },
    });
    sent = agentMessage(probe);
    if (sent) {
      toolObj.inputSummary = serialized ?? JSON.stringify(input);
    } else {
      toolObj.title = tool.title ?? tool.name;
      toolObj.inputSummary = summary(input);
    }
  } else {
    sent = agentMessage(toolObj);
    if (!sent) toolObj.title = tool.title ?? tool.name;
  }
  return {
    item: {
      kind: "tool",
      text: tool.title ?? tool.name,
      status: step.status,
      tool: toolObj,
    },
    sent,
  };
}

/** A tool or thought step as the agent pane's activity item (ToolRow, ThoughtRow). */
export function stepActivity(step: HomeRunStep): AcpmuxActivity {
  return buildStepActivity(step).item;
}

function summary(input: Record<string, unknown>): string {
  for (let i = 0; i < SUMMARY_KEYS.length; i += 1) {
    const value = input[SUMMARY_KEYS[i]!];
    if (typeof value === "string" && value) return value;
  }
  return JSON.stringify(input).slice(0, 200);
}

export type RunAgentMessage = { item: AcpmuxActivity; sent: AgentMessage } | { from: string; text: string };

/** One card's classifications. Retain only its current steps; unversioned Cloud steps use
 * object identity, since a replacement at revision zero can contain a new delivery result. */
export class RunMessageCache {
  private entries = new Map<
    string,
    { step: HomeRunStep; rev: number; message: RunAgentMessage | undefined; seenSeq: number }
  >();

  private runKey?: string;
  private classifySeq = 0;

  classify(
    steps: readonly HomeRunStep[],
    runKey?: string,
  ): {
    messages: { step: HomeRunStep; message: RunAgentMessage }[];
    work: HomeRunStep[];
  } {
    if (runKey !== this.runKey) {
      this.entries.clear();
      this.runKey = runKey;
    }
    if (steps.length === 0) {
      if (this.entries.size > 0) this.entries.clear();
      return { messages: [], work: [] };
    }
    const seq = (this.classifySeq += 1);
    const prev = this.entries;
    const messages: { step: HomeRunStep; message: RunAgentMessage }[] = [];
    const work: HomeRunStep[] = [];
    let uniqueReused = 0;
    let map: typeof this.entries | undefined = prev.size > 0 ? undefined : prev;
    for (let i = 0; i < steps.length; i += 1) {
      const step = steps[i]!;
      const held = prev.get(step.id);
      const cached = held !== undefined && held.rev === step.rev && (step.rev > 0 || held.step === step);
      const entry = cached ? held : { step, rev: step.rev, message: stepMessage(step), seenSeq: seq };
      if (map) {
        entry.seenSeq = seq;
        map.set(step.id, entry);
      } else if (cached) {
        if (entry.seenSeq !== seq) {
          entry.seenSeq = seq;
          uniqueReused += 1;
        }
      } else {
        // Materialize next map lazily only when a step actually misses cache or changes.
        map = new Map();
        for (let j = 0; j < i; j += 1) {
          const prior = steps[j]!;
          map.set(prior.id, prev.get(prior.id)!);
        }
        map.set(step.id, entry);
      }
      if (entry.message) messages.push({ step, message: entry.message });
      else if (step.kind === "tool") work.push(step);
    }
    if (map) {
      this.entries = map;
    } else if (uniqueReused !== prev.size) {
      // Steps shrank without cache misses: retain only current step ids.
      const trimmed: typeof this.entries = new Map();
      for (let i = 0; i < steps.length; i += 1) {
        const id = steps[i]!.id;
        trimmed.set(id, prev.get(id)!);
      }
      this.entries = trimmed;
    }
    return { messages, work };
  }
}

export function stepMessage(step: HomeRunStep): RunAgentMessage | undefined {
  if (step.kind === "tool") {
    const { item, sent } = buildStepActivity(step);
    return sent ? { item, sent } : undefined;
  }
  if (step.kind === "note" && step.id.startsWith("report:")) {
    const match = REPORT_NOTE_RE.exec(step.text ?? "");
    if (match) return { from: match[1]!, text: match[2]! };
  }
  return undefined;
}
