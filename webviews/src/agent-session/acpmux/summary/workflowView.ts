// What a Claude workflow's card (WorkflowCard.tsx) and Session Info's Background tasks
// (session-info/WorkflowTasks.tsx) show of it, as pure functions of the folded workflow
// (foldWorkflows.ts), so both read it the same way and the tests read it without a render.
//
// Leo (2026-11-05), on our card and panel beside Claude's: "there are areas to improve on around
// here", and on the list drawn from it: "Definitely just build it." From that list:
// - Running and Finished are separate: an agent that ended leaves the running list (`splitAgents`).
// - A phase no agent has reached stays a plain row in its pending state, with no label saying it
//   comes next (as #27597 left it: Leo, 2026-10-29, on narration in this panel).
// - An agent row says what it does in words (`agentLine`), never its last shell command, and a
//   finished one opens to its output, rendered (`outputMarkdown`), never raw JSON.
// - The card names every phase that runs (`runningPhases`) and, while agents may still spawn,
//   counts what is done and running rather than a total that is not one yet (`cardCount`).
// - The model shows once for the workflow (`workflowModel`), and on an agent only where it
//   differs (`agentModel`).
// - A shell command one of its agents started is that agent's (`attributeCommands`), never the
//   chat's own.
import type { BackgroundCommand } from "../session-info/processes";
import { phaseAgents, phaseState, tally } from "./foldWorkflows";
import type { WorkflowAgent, WorkflowPhase, WorkflowSummary } from "./workflow";
import { shownOfCut } from "../conversation/markdownCut";
import { compareLocale } from "../../../ui/compareLocale";
import { intl } from "../../../ui/intl";

/// An agent that ended: done, failed or cancelled.
export const agentEnded = (agent: Pick<WorkflowAgent, "state">): boolean =>
  agent.state === "completed" || agent.state === "failed" || agent.state === "cancelled";

const endOf = (agent: WorkflowAgent): number =>
  agent.startedAt !== undefined ? agent.startedAt + (agent.elapsedMs ?? 0) : (agent.index ?? 0);

/// The agents still running or waiting to (in the workflow's order), and the ones that ended, the
/// latest end first, as Claude's Finished list reads.
export function splitAgents(agents: readonly WorkflowAgent[]): {
  running: WorkflowAgent[];
  finished: WorkflowAgent[];
} {
  const running: WorkflowAgent[] = [];
  const finished: WorkflowAgent[] = [];
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    if (agentEnded(agent)) finished.push(agent);
    else running.push(agent);
  }
  if (finished.length > 1) finished.sort((a, b) => endOf(b) - endOf(a) || compareLocale(a.id, b.id));
  return { running, finished };
}

/// Names joined as the pane's language lists them ("Latency plan, Swarm synthesis").
export function listNames(names: readonly string[], language?: string): string {
  try {
    return intl.ListFormat(language, { style: "short", type: "unit" }).format(names);
  } catch {
    return names.join(", ");
  }
}

/// The phases with an agent running now, in order: two can run at once.
export function runningPhases(workflow: WorkflowSummary): WorkflowPhase[] {
  const out: WorkflowPhase[] = [];
  const phases = workflow.phases;
  for (let i = 0; i < phases.length; i += 1) {
    const phase = phases[i]!;
    if (phase.agentIds.length > 0 && phaseState(phaseAgents(workflow, phase)) === "running") out.push(phase);
  }
  return out;
}

/// What a phase's row counts: its agents that ended well, of the ones it has.
export function phaseCount(workflow: WorkflowSummary, phase: WorkflowPhase): { done: number; total: number } {
  const counts = tally(phaseAgents(workflow, phase));
  return { done: counts.done, total: counts.total };
}

/// The card's count. A running workflow whose agents may still spawn (a phase not reached yet, or
/// agents queued) has no total yet: it counts what is done and what runs, with the total so far.
/// Otherwise done of total.
export function cardCount(
  workflow: WorkflowSummary,
): { kind: "progress"; done: number; running: number; total: number } | { kind: "total"; done: number; total: number } {
  const counts = tally(workflow.agents);
  const reported = (workflow.counts?.started ?? 0) + (workflow.counts?.queued ?? 0);
  const total = Math.max(counts.total, reported);
  const done = Math.min(total, Math.max(counts.done, workflow.counts?.done ?? 0));
  let open = false;
  if (workflow.state === "running") {
    if (counts.queued > 0 || counts.running > 0 || done < total) {
      open = true;
    } else {
      const phases = workflow.phases;
      for (let i = 0; i < phases.length; i += 1) {
        const phase = phases[i]!;
        if (phase.agentIds.length === 0 || phaseAgents(workflow, phase).length === 0) {
          open = true;
          break;
        }
      }
    }
  }
  return open ? { kind: "progress", done, running: counts.running, total } : { kind: "total", done, total };
}

/// The model most of the workflow's agents run on (the first named on a tie); none when no agent
/// names one.
function mostFrequent(counts: ReadonlyMap<string, number>): string | undefined {
  let best: string | undefined;
  let bestCount = -1;
  for (const [key, n] of counts)
    if (n > bestCount) {
      best = key;
      bestCount = n;
    }
  return best;
}

export function workflowModel(agents: readonly WorkflowAgent[]): string | undefined {
  let first: string | undefined;
  let firstCount = 0;
  let counts: Map<string, number> | undefined;
  for (let i = 0; i < agents.length; i += 1) {
    const model = agents[i]!.model;
    if (!model) continue;
    if (counts !== undefined) {
      counts.set(model, (counts.get(model) ?? 0) + 1);
    } else if (first === undefined) {
      first = model;
      firstCount = 1;
    } else if (model === first) {
      firstCount += 1;
    } else {
      counts = new Map<string, number>();
      counts.set(first, firstCount);
      counts.set(model, 1);
    }
  }
  return counts !== undefined ? mostFrequent(counts) : first;
}

/// The workflow's model and effort as its agents mostly run, which each agent row then leaves out.
export function sharedModel(agents: readonly WorkflowAgent[]): { model?: string; effort?: string } {
  let firstModel: string | undefined;
  let firstModelCount = 0;
  let models: Map<string, number> | undefined;
  let firstEffort: string | undefined;
  let firstEffortCount = 0;
  let efforts: Map<string, number> | undefined;
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    const model = agent.model;
    if (model) {
      if (models !== undefined) {
        models.set(model, (models.get(model) ?? 0) + 1);
      } else if (firstModel === undefined) {
        firstModel = model;
        firstModelCount = 1;
      } else if (model === firstModel) {
        firstModelCount += 1;
      } else {
        models = new Map<string, number>();
        models.set(firstModel, firstModelCount);
        models.set(model, 1);
      }
    }
    const effort = agent.effort;
    if (effort) {
      if (efforts !== undefined) {
        efforts.set(effort, (efforts.get(effort) ?? 0) + 1);
      } else if (firstEffort === undefined) {
        firstEffort = effort;
        firstEffortCount = 1;
      } else if (effort === firstEffort) {
        firstEffortCount += 1;
      } else {
        efforts = new Map<string, number>();
        efforts.set(firstEffort, firstEffortCount);
        efforts.set(effort, 1);
      }
    }
  }
  return {
    model: models !== undefined ? mostFrequent(models) : firstModel,
    effort: efforts !== undefined ? mostFrequent(efforts) : firstEffort,
  };
}

/// What an agent's row names besides its name: its model where it is not the workflow's (with its
/// effort), else its effort alone where only that differs. None where both are the workflow's.
export function agentModelLabel(
  agent: WorkflowAgent,
  shared: { model?: string; effort?: string },
): { model?: string; effort?: string } | undefined {
  const model = agentModel(agent, shared.model);
  if (model) return { model, ...(agent.effort ? { effort: agent.effort } : {}) };
  return agent.effort && agent.effort !== shared.effort ? { effort: agent.effort } : undefined;
}

/// An agent's model where it is not the workflow's; none where it is (the workflow names it once).
export function agentModel(agent: WorkflowAgent, model: string | undefined): string | undefined {
  return agent.model && agent.model !== model ? agent.model : undefined;
}

/// The words a shell line starts with that make it a command rather than a sentence.
const PROGRAMS = new Set(
  (
    "cd ls cat rg grep sed awk git gh bun bunx npm npx pnpm yarn node deno python python3 pip uv cargo " +
    "rustc go make cmake swift xcodebuild xcrun curl wget jq yq find head tail echo printf sleep timeout " +
    "env export source sh bash zsh ssh scp rsync docker kubectl tar unzip mkdir rm mv cp touch chmod " +
    "wc sort uniq xargs tee diff sudo open acpmux cmux cmux-ci glaeda-gh reach wt test true false"
  ).split(" "),
);

const SHELL_PUNCT_RE = /&&|\|\||\$\(|`|\s\|\s|\s2>&1/;
const SEMI_CMD_RE = /;\s*(\S+)/g;
const WS_SPLIT_RE = /\s+/;
const ENV_ASSIGN_RE = /^[A-Za-z_]\w*=/;
const PATH_LEAD_RE = /^(?:~|\.{0,2}\/)/;
const JSON_START_RE = /^\s*(?:\{\s*(?:"|\}|$)|\[\s*(?:[{"\]]|\[\s*[[{"\]\d-]|-?\d|true|false|null|$))/;
const MD_HEADING_RE = /^#+\s*/;
const MD_EMPHASIS_RE = /(?<![\w*])(\*\*|__|\*|_)(?=\S)(.+?)(?<=\S)\1(?![\w*])/g;
const BACKTICK_RE = /`/g;
const WS_RUN_RE = /\s+/g;
const TRAILING_BS_RE = /\\$/;
const ESC_NL_RE = /\\n/g;
const ESC_QUOTE_RE = /\\"/g;
const ESC_BS_RE = /\\\\/g;
const NEWLINE_RE = /\n/g;
const LIST_PREFIX_RE = /^- /;

function firstToken(line: string): string {
  for (let i = 0; i < line.length; i += 1) {
    const code = line.charCodeAt(i);
    if (code === 32 || (code >= 9 && code <= 13)) return line.slice(0, i);
    if (code >= 127) {
      const ws = line.search(WS_SPLIT_RE);
      return ws < 0 ? line : line.slice(0, ws);
    }
  }
  return line;
}

/// Whether `text` reads as a shell command (`cd ~/x && …`, `f=~/.claude/…`, `timeout 30 acpmux …`)
/// rather than words: a program or an assignment first, or shell punctuation.
export function looksLikeCommand(text: string): boolean {
  const line = text.trim();
  if (!line) return false;
  if (SHELL_PUNCT_RE.test(line)) return true;
  // `;` joins commands only when a program follows it; in a sentence it joins clauses.
  if (line.includes(";")) {
    SEMI_CMD_RE.lastIndex = 0;
    let match: RegExpExecArray | null;
    while ((match = SEMI_CMD_RE.exec(line)) !== null) if (PROGRAMS.has(match[1]!)) return true;
  }
  const first = firstToken(line);
  if (ENV_ASSIGN_RE.test(first)) return true;
  if (PATH_LEAD_RE.test(first)) return true;
  return PROGRAMS.has(first);
}

/// Whether `text` starts as a JSON object or array, not as Markdown that opens with a bracket (a
/// `[link](…)` or a `[x]` checklist).
const looksLikeJson = (text: string): boolean => JSON_START_RE.test(text);

/// The first line of `text`, Markdown marks and runs of space folded, for a one-line subtitle.
export const firstLine = (text: string | undefined): string | undefined => {
  if (!text) return undefined;
  let line: string | undefined;
  for (let start = 0, len = text.length; start <= len; ) {
    const nl = text.indexOf("\n", start);
    const part = text.slice(start, nl === -1 ? len : nl).trim();
    if (part) {
      line = part;
      break;
    }
    if (nl === -1) break;
    start = nl + 1;
  }
  if (!line) return undefined;
  // Emphasis only where it pairs (`**word**`, `_word_`), so `workflow_agent_id` and `2*3` keep theirs.
  return (
    line.replace(MD_HEADING_RE, "").replace(MD_EMPHASIS_RE, "$2").replace(BACKTICK_RE, "").replace(WS_RUN_RE, " ") ||
    undefined
  );
};

/// What a row says an agent does, in words. Failed: its reason. Running or waiting: its latest
/// message or step in words, else what it was asked to do; a shell command or JSON never. Ended
/// well: nothing, since its row opens to its output (`outputMarkdown`).
export function agentLine(agent: WorkflowAgent): string | undefined {
  if (agent.state === "failed") return agent.error ?? firstLine(agent.lastMessage);
  if (agentEnded(agent)) return undefined;
  const fromLast = firstLine(agent.lastMessage);
  if (fromLast && !looksLikeCommand(fromLast) && !looksLikeJson(fromLast)) return fromLast;
  const fromDoing = firstLine(agent.doing);
  if (fromDoing && !looksLikeCommand(fromDoing) && !looksLikeJson(fromDoing)) return fromDoing;
  return firstLine(agent.prompt);
}

/// The string fields a result names its prose by, in the order they are preferred.
const PROSE = ["summary", "result", "output", "answer", "report", "text", "message", "content"];
const PROSE_FIELD_PATTERNS: readonly RegExp[] = PROSE.map(
  (key) => new RegExp(`"${key}"\\s*:\\s*"((?:[^"\\\\]|\\\\.)*)("|\\\\?$)`),
);
const SCALAR_FIELD_RE = /"([^"\\]+)"\s*:\s*("(?:[^"\\]|\\.)*"|-?\d+(?:\.\d+)?(?![\d.])|true|false)/g;

/// A JSON string literal's body, read leniently: a preview cut mid-escape keeps what it has.
const unquote = (body: string): string => {
  try {
    return JSON.parse(`"${body.replace(TRAILING_BS_RE, "")}"`) as string;
  } catch {
    return body.replace(ESC_NL_RE, "\n").replace(ESC_QUOTE_RE, '"').replace(ESC_BS_RE, "\\");
  }
};

/// An agent's output as Markdown to render: its text as it is, or for a JSON result (Claude's
/// structured output, `{"summary":"I compared…"}`) its prose field, else each field as a line. A
/// preview cut short (Claude sends 240 characters) still reads: its prose field is taken up to the
/// cut. None when it has no output.
export function outputMarkdown(agent: WorkflowAgent): string | undefined {
  const raw = (agent.result ?? agent.lastMessage)?.trim();
  if (!raw) return undefined;
  // A preview Claude cut (no `result`) shows its whole blocks, never a cut span.
  if (!looksLikeJson(raw)) return !agent.result && raw.endsWith("…") ? shownOfCut(raw) : raw;
  let value: unknown;
  try {
    value = JSON.parse(raw);
  } catch {
    // A cut preview: the first prose field present, up to where the preview ends.
    for (let i = 0; i < PROSE_FIELD_PATTERNS.length; i += 1) {
      const match = PROSE_FIELD_PATTERNS[i]!.exec(raw);
      // Cut inside the field: its whole blocks, never a cut span (conversation/markdownCut.ts).
      if (match) return match[2] === '"' ? unquote(match[1]!) : shownOfCut(unquote(match[1]!));
    }
    // No prose field before the cut: the scalar fields it has, as lines.
    const fields: string[] = [];
    SCALAR_FIELD_RE.lastIndex = 0;
    let fieldMatch: RegExpExecArray | null;
    while ((fieldMatch = SCALAR_FIELD_RE.exec(raw)) !== null) {
      const key = fieldMatch[1]!;
      const field = fieldMatch[2]!;
      fields.push(`- **${key}**: ${field.charCodeAt(0) === 34 ? unquote(field.slice(1, -1)) : field}`);
    }
    if (fields.length > 0) return `${fields.join("\n")}\n- …`;
    return "```json\n" + raw + "\n```";
  }
  return proseOf(value) ?? "```json\n" + JSON.stringify(value, null, 2) + "\n```";
}

/// A parsed result in words: a string as it is, an object's prose field or its scalar fields as
/// lines, an array as a list of its items read the same way. None when nothing in it reads as words.
function proseOf(value: unknown): string | undefined {
  if (typeof value === "string") return value || undefined;
  if (typeof value === "number" || typeof value === "boolean") return String(value);
  if (Array.isArray(value)) {
    const items: string[] = [];
    for (const item of value) {
      const text = proseOf(item);
      if (text) items.push(`- ${text.replace(NEWLINE_RE, " ").replace(LIST_PREFIX_RE, "")}`);
    }
    return items.length > 0 ? items.join("\n") : undefined;
  }
  if (value && typeof value === "object") {
    const record = value as Record<string, unknown>;
    for (const key of PROSE) if (typeof record[key] === "string" && record[key]) return record[key] as string;
    const lines: string[] = [];
    for (const key in record) {
      const field = record[key];
      if (Object.prototype.hasOwnProperty.call(record, key) && field !== null && typeof field !== "object")
        lines.push(`- **${key}**: ${String(field)}`);
    }
    return lines.length > 0 ? lines.join("\n") : undefined;
  }
  return undefined;
}

/// The first line of an agent's output, for a one-line row; none when its output is only a code
/// block (JSON with nothing in words), which a line would show as a lone brace or fence marker.
export function outputLine(agent: WorkflowAgent): string | undefined {
  const markdown = outputMarkdown(agent);
  return markdown?.startsWith("```") ? undefined : firstLine(markdown);
}

/// The chat's background commands split by who started them: the ones a workflow's agent started
/// (the registry names the workflow as the subagent, and the agent by Claude's agent id,
/// `workflowAgent`) go under that agent, the ones only the workflow is known for under the
/// workflow, and the rest stay the chat's own.
export type WorkflowCommands = {
  /// By workflow agent id (`WorkflowAgent.id`).
  byAgent: ReadonlyMap<string, BackgroundCommand[]>;
  /// By workflow id: the workflow's commands no agent of it is known for.
  byWorkflow: ReadonlyMap<string, BackgroundCommand[]>;
};

export function attributeCommands(
  commands: readonly BackgroundCommand[],
  workflows: readonly WorkflowSummary[],
): { own: BackgroundCommand[]; workflows: WorkflowCommands } {
  const byAgent = new Map<string, BackgroundCommand[]>();
  const byWorkflow = new Map<string, BackgroundCommand[]>();
  const own: BackgroundCommand[] = [];
  if (commands.length === 0) return { own, workflows: { byAgent, byWorkflow } };
  if (workflows.length === 0) return { own: [...commands], workflows: { byAgent, byWorkflow } };

  const workflowById = new Map<string, { workflow: WorkflowSummary; agentsByAgentId: Map<string, WorkflowAgent> }>();
  const firstByAgentId = new Map<string, { workflow: WorkflowSummary; agent: WorkflowAgent }>();
  for (const workflow of workflows) {
    const agentsByAgentId = new Map<string, WorkflowAgent>();
    for (const agent of workflow.agents) {
      if (agent.agentId === undefined) continue;
      if (!agentsByAgentId.has(agent.agentId)) agentsByAgentId.set(agent.agentId, agent);
      if (!firstByAgentId.has(agent.agentId)) firstByAgentId.set(agent.agentId, { workflow, agent });
    }
    if (!workflowById.has(workflow.id)) workflowById.set(workflow.id, { workflow, agentsByAgentId });
  }

  const add = (map: Map<string, BackgroundCommand[]>, key: string, command: BackgroundCommand) => {
    const list = map.get(key);
    if (list) list.push(command);
    else map.set(key, [command]);
  };
  for (const command of commands) {
    let workflow: WorkflowSummary | undefined;
    let agent: WorkflowAgent | undefined;
    if (command.subagent !== undefined) {
      const entry = workflowById.get(command.subagent);
      if (entry) {
        workflow = entry.workflow;
        if (command.workflowAgent !== undefined) agent = entry.agentsByAgentId.get(command.workflowAgent);
      }
    } else if (command.workflowAgent !== undefined) {
      const entry = firstByAgentId.get(command.workflowAgent);
      if (entry) {
        workflow = entry.workflow;
        agent = entry.agent;
      }
    }
    if (!workflow) {
      own.push(command);
      continue;
    }
    if (agent) add(byAgent, agent.id, command);
    else add(byWorkflow, workflow.id, command);
  }
  return { own, workflows: { byAgent, byWorkflow } };
}

/// The card's latest line, in words, and the agent it is from: while it runs, what its most recently
/// active agent that says anything does (`agentLine`); once it ended, the first line of its last
/// agent's output.
export function cardLine(workflow: WorkflowSummary): { agent: string; line: string } | undefined {
  const agents = workflow.agents;
  let firstLive: WorkflowAgent | undefined;
  let live: WorkflowAgent[] | undefined;
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    if (agent.state === "running" || agent.state === "paused") {
      if (live !== undefined) {
        live.push(agent);
      } else if (firstLive === undefined) {
        firstLive = agent;
      } else {
        live = [firstLive, agent];
      }
    }
  }
  if (live !== undefined) {
    live.sort((a, b) => (b.lastProgressAt ?? b.startedAt ?? 0) - (a.lastProgressAt ?? a.startedAt ?? 0));
    for (let i = 0; i < live.length; i += 1) {
      const agent = live[i]!;
      const line = agentLine(agent);
      if (line) return { agent: agent.name, line };
    }
  } else if (firstLive !== undefined) {
    const line = agentLine(firstLive);
    if (line) return { agent: firstLive.name, line };
  }
  if (workflow.state === "running") return undefined;
  let last: WorkflowAgent | undefined;
  let lastEnd = -Infinity;
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    if (!agentEnded(agent)) continue;
    const end = endOf(agent);
    if (last === undefined || end > lastEnd || (end === lastEnd && compareLocale(agent.id, last.id) < 0)) {
      last = agent;
      lastEnd = end;
    }
  }
  const line = last && outputLine(last);
  return last && line ? { agent: last.name, line } : undefined;
}

/// Fallback one-line summary for a workflow that does not report individual sub-agents (e.g.
/// Antigravity `run_workflow`): its error when failed, its output preview when ended, or its
/// description while running when distinct from its title.
export function workflowNoteLine(workflow: WorkflowSummary): string | undefined {
  if (workflow.agents.length > 0) return undefined;
  if (workflow.state === "failed") {
    const err = firstLine(workflow.error) ?? firstLine(workflow.lastMessage);
    if (err) return err;
  }
  if (workflow.state !== "running") {
    const out = firstLine(workflow.lastMessage);
    if (out) return out;
  }
  const desc = firstLine(workflow.description);
  if (desc && desc !== workflow.title) return desc;
  return undefined;
}
