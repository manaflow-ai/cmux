export type WorkflowAgent = {
  id: string;
  name: string;
  state: "pending" | "running" | "waiting" | "completed" | "failed" | "paused" | "cancelled" | "unknown";
  index?: number;
  agentId?: string;
  lastProgressAt?: number;
  /// Monotonic folded event sequence, including progress events that only update usage.
  progressVersion?: number;
  retryReason?: string;
  cached?: boolean;
  doing?: string;
  lastMessage?: string;
  /// What the workflow asked it to do (Claude's `promptPreview`): the row's words while it has no
  /// message of its own yet (summary/workflowView.ts `agentLine`).
  prompt?: string;
  /// What it returned (Claude's `resultPreview`), which a finished row opens to show.
  result?: string;
  /// The provider's failure reason, when reported for this agent.
  error?: string;
  tokens?: number;
  transcriptRowId?: string;
  /// The model it runs on, as the harness names it (`claude-opus-5-5`, `opus`).
  model?: string;
  /// The reasoning effort, when the workflow event supplies it.
  effort?: string;
  /// How long it ran, once it ended; while it runs, from `startedAt`.
  elapsedMs?: number;
  startedAt?: number;
};

export type WorkflowPhase = {
  id: string;
  name: string;
  state: WorkflowAgent["state"];
  agentIds: string[];
};

export type WorkflowSummary = {
  id: string;
  title: string;
  /// What the workflow does, in a line (its launch's summary).
  description?: string;
  state: WorkflowAgent["state"];
  sessionId?: string;
  runId?: string;
  resumedFrom?: string;
  counts?: { done: number; started: number; failed?: number; queued?: number };
  projectedTokens?: number;
  action?: string;
  /// Final output preview when a workflow reports no individual sub-agents (e.g. Antigravity `run_workflow`).
  lastMessage?: string;
  /// Failure text when the workflow failed.
  error?: string;
  phase?: string;
  phases: WorkflowPhase[];
  agents: WorkflowAgent[];
  elapsedMs?: number;
  startedAt?: number;
  tokens?: number;
  large?: boolean;
  selectedAgentId?: string;
};

const STATES = {
  workflow: new Set<WorkflowSummary["state"]>(["pending", "running", "paused", "completed", "failed"]),
  phase: new Set<WorkflowPhase["state"]>(["pending", "running", "completed", "failed"]),
  agent: new Set<WorkflowAgent["state"]>(["pending", "running", "waiting", "completed", "failed"]),
};

const record = (value: unknown): Record<string, unknown> | undefined =>
  value && typeof value === "object" && !Array.isArray(value) ? (value as Record<string, unknown>) : undefined;

const text = (value: unknown): string | undefined => {
  if (typeof value !== "string") return undefined;
  const len = value.length;
  if (len === 0) return undefined;
  const first = value.charCodeAt(0);
  if (first > 32 && first < 127) return value;
  const last = value.charCodeAt(len - 1);
  if (last > 32 && last < 127) return value;
  return value.trim() ? value : undefined;
};
const count = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : undefined;
const has = (value: Record<string, unknown>, key: string): boolean => Object.hasOwn(value, key);

export function workflowFromWire(value: unknown): WorkflowSummary | undefined {
  const raw = record(value);
  if (!raw) return undefined;
  const id = text(raw.id);
  const title = text(raw.title);
  const state = text(raw.state);
  if (!id || !title || !state || !STATES.workflow.has(state as WorkflowSummary["state"])) return undefined;
  // A partial event must not make the UI claim it knows phases or agent totals.
  if (!Array.isArray(raw.phases) || !Array.isArray(raw.agents)) return undefined;
  const rawPhases = raw.phases;
  const rawAgents = raw.agents;
  if (rawPhases.length === 0 || rawAgents.length === 0) return undefined;
  const agents: WorkflowAgent[] = [];
  const agentIds = new Set<string>();
  for (let i = 0; i < rawAgents.length; i += 1) {
    const agent = record(rawAgents[i]);
    if (!agent) return undefined;
    const agentId = text(agent.id);
    const name = text(agent.name);
    const agentState = text(agent.state);
    if (!agentId || !name || !agentState || !STATES.agent.has(agentState as WorkflowAgent["state"])) return undefined;
    if (agentIds.has(agentId)) return undefined;
    const doingRaw = agent.doing;
    let doing: string | undefined;
    if (doingRaw !== undefined) {
      doing = text(doingRaw);
      if (doing === undefined) return undefined;
    } else if (has(agent, "doing")) {
      return undefined;
    }
    const effortRaw = agent.effort;
    let effort: string | undefined;
    if (effortRaw !== undefined) {
      effort = text(effortRaw);
      if (effort === undefined) return undefined;
    } else if (has(agent, "effort")) {
      return undefined;
    }
    const tokensRaw = agent.tokens;
    let tokens: number | undefined;
    if (tokensRaw !== undefined) {
      tokens = count(tokensRaw);
      if (tokens === undefined) return undefined;
    } else if (has(agent, "tokens")) {
      return undefined;
    }
    const rowIdRaw = agent.transcriptRowId;
    let transcriptRowId: string | undefined;
    if (rowIdRaw !== undefined) {
      transcriptRowId = text(rowIdRaw);
      if (transcriptRowId === undefined) return undefined;
    } else if (has(agent, "transcriptRowId")) {
      return undefined;
    }
    agentIds.add(agentId);
    const item: WorkflowAgent = { id: agentId, name, state: agentState as WorkflowAgent["state"] };
    if (doing !== undefined) item.doing = doing;
    if (effort !== undefined) item.effort = effort;
    if (tokens !== undefined) item.tokens = tokens;
    if (transcriptRowId !== undefined) item.transcriptRowId = transcriptRowId;
    agents.push(item);
  }
  const phases: WorkflowPhase[] = [];
  const phaseIds = new Set<string>();
  const phaseAgentIds = new Set<string>();
  const rawPhaseField = raw.phase;
  const phase = rawPhaseField !== undefined ? text(rawPhaseField) : undefined;
  if (rawPhaseField !== undefined ? !phase : has(raw, "phase")) return undefined;
  let activePhaseAgentIds: string[] | undefined;
  for (let i = 0; i < rawPhases.length; i += 1) {
    const entry = record(rawPhases[i]);
    if (!entry) return undefined;
    const phaseId = text(entry.id);
    const name = text(entry.name);
    const phaseState = text(entry.state);
    if (!phaseId || !name || !phaseState || !STATES.phase.has(phaseState as WorkflowPhase["state"])) return undefined;
    const rawAgentIds = entry.agentIds;
    if (phaseIds.has(phaseId) || !Array.isArray(rawAgentIds)) return undefined;
    const ids: string[] = [];
    for (let j = 0; j < rawAgentIds.length; j += 1) {
      const aid = text(rawAgentIds[j]);
      if (aid === undefined || !agentIds.has(aid) || phaseAgentIds.has(aid)) return undefined;
      phaseAgentIds.add(aid);
      ids.push(aid);
    }
    phaseIds.add(phaseId);
    if (phase === phaseId) activePhaseAgentIds = ids;
    phases.push({ id: phaseId, name, state: phaseState as WorkflowPhase["state"], agentIds: ids });
  }
  if (phaseAgentIds.size !== agentIds.size) return undefined;
  if (phase && activePhaseAgentIds === undefined) return undefined;
  const elapsedRaw = raw.elapsedMs;
  let elapsedMs: number | undefined;
  if (elapsedRaw !== undefined) {
    elapsedMs = count(elapsedRaw);
    if (elapsedMs === undefined) return undefined;
  } else if (has(raw, "elapsedMs")) {
    return undefined;
  }
  const rawTokens = raw.tokens;
  let tokens: number | undefined;
  if (rawTokens !== undefined) {
    tokens = count(rawTokens);
    if (tokens === undefined) return undefined;
  } else if (has(raw, "tokens")) {
    return undefined;
  }
  const rawLarge = raw.large;
  if (rawLarge !== undefined ? typeof rawLarge !== "boolean" : has(raw, "large")) return undefined;
  const rawSelected = raw.selectedAgentId;
  const selectedAgentId = rawSelected !== undefined ? text(rawSelected) : undefined;
  if (rawSelected !== undefined ? !selectedAgentId || !agentIds.has(selectedAgentId) : has(raw, "selectedAgentId"))
    return undefined;
  if (selectedAgentId && activePhaseAgentIds && !activePhaseAgentIds.includes(selectedAgentId)) return undefined;
  const out: WorkflowSummary = {
    id,
    title,
    state: state as WorkflowSummary["state"],
    phases,
    agents,
  };
  if (phase) out.phase = phase;
  if (elapsedMs !== undefined) out.elapsedMs = elapsedMs;
  if (tokens !== undefined) out.tokens = tokens;
  if (rawLarge === true) out.large = true;
  if (selectedAgentId) out.selectedAgentId = selectedAgentId;
  return out;
}
