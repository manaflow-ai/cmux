import type { Subagent } from "../subagents/subagentFold";
import type { WorkflowAgent as FoldAgent } from "../subagents/workflowAgents";
import type { WorkflowAgent, WorkflowPhase, WorkflowSummary } from "./workflow";

export type WorkflowDetailRequest = { sessionId: string; runId: string; agentId: string };
export type WorkflowLaunch = { scriptPath: string; args?: unknown; resumeFromRunId?: string };
// Provider-wide events are separate from a pane's displayed workflows. No signal is inferred
// from partial workflow history; a future daemon producer must supply this explicit scope.
export type WorkflowCapacitySignal = {
  daemonId: string;
  errors: readonly { daemonId: string; agentId: string; at: number; reason: string }[];
};

const STATES = new Set(["pending", "running", "waiting", "completed", "failed", "paused", "cancelled"]);
const MODEL_NAME_RE = /^(?:claude-)?([a-z]+)(?:-(\d+)(?:-(\d+))?)?(?:-\d{8})?$/i;
const CAPACITY_REASON_RE = /(?:\b503\b|\b429\b|exhausted)/i;
/// Claude's workflow agent states as the pane's: queued waits; blocked (a dependency failed) failed;
/// skipped ended without running, as a cancelled agent did.
const ALIASES: Record<string, WorkflowAgent["state"]> = { queued: "waiting", blocked: "failed", skipped: "cancelled" };
const stateOf = (state?: string): WorkflowAgent["state"] =>
  STATES.has(state ?? "") ? (state as WorkflowAgent["state"]) : (ALIASES[state ?? ""] ?? "unknown");

// Node identity owns UI state. The same runId on two nodes is a resume relationship, never a
// React key: each node can contain an agent at index 0 with a different live lifetime.
function needsJsonEscape(value: string): boolean {
  for (let i = 0; i < value.length; i += 1) {
    const c = value.charCodeAt(i);
    if (c < 0x20 || c === 0x22 || c === 0x5c || (c >= 0xd800 && c <= 0xdfff)) return true;
  }
  return false;
}
export const workflowAgentKey = (nodeId: string, index: number): string =>
  typeof nodeId === "string" && !needsJsonEscape(nodeId) && Number.isFinite(index)
    ? `["${nodeId}",${index}]`
    : JSON.stringify([nodeId, index]);

export function workflowDetailRequest(
  workflow: WorkflowSummary,
  agent: WorkflowAgent,
): WorkflowDetailRequest | undefined {
  return workflow.sessionId && workflow.runId && agent.agentId
    ? { sessionId: workflow.sessionId, runId: workflow.runId, agentId: agent.agentId }
    : undefined;
}

function agentOf(node: Subagent, agent: FoldAgent): WorkflowAgent {
  return {
    id: workflowAgentKey(node.id, agent.index),
    index: agent.index,
    name: agent.label ?? agent.agentId ?? String(agent.index),
    state: node.paused && agent.state === "running" ? "paused" : stateOf(agent.state),
    agentId: agent.agentId,
    doing: agent.action,
    lastMessage: agent.lastMessage ?? agent.result,
    prompt: agent.prompt,
    result: agent.result,
    error: agent.error,
    tokens: agent.tokens,
    lastProgressAt: agent.lastProgressAt,
    progressVersion: node.progressVersion,
    retryReason: agent.retryReason,
    cached: agent.cached,
    model: agent.model,
    effort: agent.effort,
    elapsedMs: agent.elapsedMs,
    startedAt: agent.startedAt,
  };
}

/// How many of `agents` run, wait, ended well and failed. A paused agent counts as running (its
/// row says paused); one whose state is not known counts only in `total`.
export type Tally = { running: number; queued: number; done: number; failed: number; total: number };
export function tally(agents: readonly WorkflowAgent[]): Tally {
  const out = { running: 0, queued: 0, done: 0, failed: 0, total: agents.length };
  for (const agent of agents) {
    if (agent.state === "completed") out.done += 1;
    else if (agent.state === "failed" || agent.state === "cancelled") out.failed += 1;
    else if (agent.state === "running" || agent.state === "paused") out.running += 1;
    else if (agent.state === "waiting" || agent.state === "pending") out.queued += 1;
  }
  return out;
}

/// A phase's state from its agents: running while one runs, completed when all ended well, failed
/// when one failed and none runs or waits, pending before any started.
export function phaseState(agents: readonly WorkflowAgent[]): WorkflowPhase["state"] {
  const { running, queued, done, failed, total } = tally(agents);
  if (running > 0) return "running";
  if (total > 0 && done === total) return "completed";
  if (failed > 0 && queued === 0) return "failed";
  if (done + failed > 0) return "running";
  return "pending";
}

/// The agents of `phase`, in the workflow's order.
export function phaseAgents(workflow: WorkflowSummary, phase: WorkflowPhase): WorkflowAgent[] {
  const ids = new Set(phase.agentIds);
  return workflow.agents.filter((agent) => ids.has(agent.id));
}

/// A model id as people say it: `claude-opus-5-5` -> "Opus 5.5", `sonnet` -> "Sonnet"; else as is.
export function modelName(model: string): string {
  const match = MODEL_NAME_RE.exec(model.trim());
  if (!match) return model;
  const [, family, major, minor] = match;
  const name = family!.charAt(0).toUpperCase() + family!.slice(1);
  return major ? `${name} ${major}${minor ? `.${minor}` : ""}` : name;
}

/// One workflow node's summary, uncached (a transcript card; the panel's list uses the adapter).
export const workflowOf = (node: Subagent, sessionId: string): WorkflowSummary => summarize(node, sessionId);

function summarize(node: Subagent, sessionId: string): WorkflowSummary {
  const agents: WorkflowAgent[] = [];
  const byPhase = new Map<number, WorkflowAgent[]>();
  let sampledCount = 0;
  let sampledTokens = 0;
  if (node.workflowAgents instanceof Map) {
    for (const raw of node.workflowAgents.values()) {
      const built = agentOf(node, raw);
      agents.push(built);
      if (raw.phaseIndex !== undefined) {
        let group = byPhase.get(raw.phaseIndex);
        if (!group) {
          group = [];
          byPhase.set(raw.phaseIndex, group);
        }
        group.push(built);
      }
      if (raw.state === "completed" && !raw.cached && raw.tokens !== undefined) {
        sampledCount += 1;
        sampledTokens += raw.tokens;
      }
    }
  }
  const assigned = new Set<string>();
  const rawPhases = node.phases;
  const phases: WorkflowPhase[] = [];
  if (rawPhases) {
    for (let p = 0; p < rawPhases.length; p += 1) {
      const phase = rawPhases[p]!;
      const members = byPhase.get(phase.index) ?? [];
      const agentIds: string[] = [];
      for (let m = 0; m < members.length; m += 1) {
        const id = members[m]!.id;
        assigned.add(id);
        agentIds.push(id);
      }
      phases.push({
        id: String(phase.index),
        name: phase.title,
        state: phaseState(members),
        agentIds,
      });
    }
  }
  // Unassigned agents remain visible; an absent phase is not evidence of a completed phase.
  if (assigned.size < agents.length) {
    const unassigned: WorkflowAgent[] = [];
    const unassignedIds: string[] = [];
    for (let i = 0; i < agents.length; i += 1) {
      const agent = agents[i]!;
      if (!assigned.has(agent.id)) {
        unassigned.push(agent);
        unassignedIds.push(agent.id);
      }
    }
    if (unassigned.length)
      phases.push({
        id: "unassigned",
        name: "",
        state: phaseState(unassigned),
        agentIds: unassignedIds,
      });
  }
  const counts = node.agents;
  const live = node.tokens;
  const projected =
    live !== undefined && counts && sampledCount > 0
      ? Math.max(live, Math.round(live + (sampledTokens / sampledCount) * Math.max(0, counts.started - counts.done)))
      : undefined;
  return {
    id: node.id,
    sessionId,
    runId: node.runId,
    title: node.name,
    description: node.task,
    state: node.paused ? "paused" : stateOf(node.state),
    action: node.action,
    lastMessage: node.lastMessage ?? node.result,
    error: node.error,
    phases,
    agents,
    counts,
    startedAt: node.startedAt,
    elapsedMs: node.endedAt === undefined ? undefined : Math.max(0, node.endedAt - node.startedAt),
    tokens: live,
    projectedTokens: projected,
  };
}

type WorkflowCacheEntry = {
  sessionId: string;
  name: Subagent["name"];
  state: Subagent["state"];
  paused: Subagent["paused"];
  runId: Subagent["runId"];
  phases: Subagent["phases"];
  workflowAgents: Subagent["workflowAgents"];
  done: number | undefined;
  started: number | undefined;
  failed: number | undefined;
  queued: number | undefined;
  task: Subagent["task"];
  tokens: Subagent["tokens"];
  action: Subagent["action"];
  lastMessage: Subagent["lastMessage"];
  result: Subagent["result"];
  error: Subagent["error"];
  startedAt: Subagent["startedAt"];
  endedAt: Subagent["endedAt"];
  progressVersion: Subagent["progressVersion"];
  summary: WorkflowSummary;
};

function matchesWorkflowEntry(entry: WorkflowCacheEntry, node: Subagent, sessionId: string): boolean {
  return (
    entry.sessionId === sessionId &&
    entry.name === node.name &&
    entry.state === node.state &&
    entry.paused === node.paused &&
    entry.runId === node.runId &&
    entry.phases === node.phases &&
    entry.workflowAgents === node.workflowAgents &&
    entry.done === node.agents?.done &&
    entry.started === node.agents?.started &&
    entry.failed === node.agents?.failed &&
    entry.queued === node.agents?.queued &&
    entry.task === node.task &&
    entry.tokens === node.tokens &&
    entry.action === node.action &&
    entry.lastMessage === node.lastMessage &&
    entry.result === node.result &&
    entry.error === node.error &&
    entry.startedAt === node.startedAt &&
    entry.endedAt === node.endedAt &&
    entry.progressVersion === node.progressVersion
  );
}

function makeWorkflowEntry(node: Subagent, sessionId: string): WorkflowCacheEntry {
  return {
    sessionId,
    name: node.name,
    state: node.state,
    paused: node.paused,
    runId: node.runId,
    phases: node.phases,
    workflowAgents: node.workflowAgents,
    done: node.agents?.done,
    started: node.agents?.started,
    failed: node.agents?.failed,
    queued: node.agents?.queued,
    task: node.task,
    tokens: node.tokens,
    action: node.action,
    lastMessage: node.lastMessage,
    result: node.result,
    error: node.error,
    startedAt: node.startedAt,
    endedAt: node.endedAt,
    progressVersion: node.progressVersion,
    summary: summarize(node, sessionId),
  };
}

// The fold clones nodes on unrelated text updates. Cache by their fields and immutable map/
// phase references so a streamed token does not rebuild each workflow's phase/agent arrays.
export function createWorkflowAdapter() {
  const cache = new Map<string, WorkflowCacheEntry>();
  let previous: WorkflowSummary[] = [];
  return (nodes: readonly Subagent[], sessionId: string): WorkflowSummary[] => {
    let firstWorkflow = -1;
    for (let i = 0; i < nodes.length; i += 1) {
      if (nodes[i]!.kind === "workflow") {
        firstWorkflow = i;
        break;
      }
    }
    if (firstWorkflow < 0) {
      if (cache.size > 0) cache.clear();
      if (previous.length === 0) return previous;
      previous = [];
      return previous;
    }
    const workflows: WorkflowSummary[] = [];
    const runs = new Map<string, string>();
    const seen = new Set<string>();
    for (let i = firstWorkflow; i < nodes.length; i += 1) {
      const node = nodes[i]!;
      if (node.kind !== "workflow") continue;
      seen.add(node.id);
      let entry = cache.get(node.id);
      if (!entry || !matchesWorkflowEntry(entry, node, sessionId)) {
        entry = makeWorkflowEntry(node, sessionId);
      }
      const resumedFrom = node.runId ? runs.get(node.runId) : undefined;
      if (entry.summary.resumedFrom !== resumedFrom) entry = { ...entry, summary: { ...entry.summary, resumedFrom } };
      cache.set(node.id, entry);
      workflows.push(entry.summary);
      if (node.runId) runs.set(node.runId, node.id);
    }
    if (cache.size > seen.size) {
      for (const id of cache.keys()) if (!seen.has(id)) cache.delete(id);
    }
    if (previous.length === workflows.length) {
      let same = true;
      for (let i = 0; i < workflows.length; i += 1) {
        if (previous[i] !== workflows[i]) {
          same = false;
          break;
        }
      }
      if (same) return previous;
    }
    previous = workflows;
    return previous;
  };
}

export function workflowSignals(workflows: readonly WorkflowSummary[], now: number, daemon?: WorkflowCapacitySignal) {
  const idle = new Set<string>();
  let capacity = false;
  if (daemon && daemon.errors.length >= 2) {
    const erroring = new Set<string>();
    for (let i = 0; i < daemon.errors.length; i += 1) {
      const error = daemon.errors[i]!;
      if (
        error.daemonId === daemon.daemonId &&
        now >= error.at &&
        now - error.at <= 120_000 &&
        CAPACITY_REASON_RE.test(error.reason)
      ) {
        erroring.add(error.agentId);
        if (erroring.size >= 2) {
          capacity = true;
          break;
        }
      }
    }
  }
  for (let w = 0; w < workflows.length; w += 1) {
    const agents = workflows[w]!.agents;
    for (let a = 0; a < agents.length; a += 1) {
      const agent = agents[a]!;
      const age = agent.lastProgressAt === undefined ? undefined : now - agent.lastProgressAt;
      if (agent.state === "running" && age !== undefined && age >= 120_000) idle.add(agent.id);
    }
  }
  return { capacity, idle };
}

export function workflowDraft(launch: WorkflowLaunch | undefined, runId?: string): string | undefined {
  if (!launch?.scriptPath || (runId !== undefined && !runId)) return undefined;
  const payload: { scriptPath: string; resumeFromRunId?: string; args?: unknown } = {
    scriptPath: launch.scriptPath,
  };
  if (runId) payload.resumeFromRunId = runId;
  if (launch.args !== undefined) payload.args = launch.args;
  return `Workflow(${JSON.stringify(payload)})`;
}
