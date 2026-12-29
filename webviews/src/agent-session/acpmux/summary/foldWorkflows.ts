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
/// Claude's workflow agent states as the pane's: queued waits; blocked (a dependency failed) failed;
/// skipped ended without running, as a cancelled agent did.
const ALIASES: Record<string, WorkflowAgent["state"]> = { queued: "waiting", blocked: "failed", skipped: "cancelled" };
const stateOf = (state?: string): WorkflowAgent["state"] =>
  STATES.has(state ?? "") ? (state as WorkflowAgent["state"]) : (ALIASES[state ?? ""] ?? "unknown");

const MODEL_NAME_RE = /^(?:claude-)?([a-z]+)(?:-(\d+)(?:-(\d+))?)?(?:-\d{8})?$/i;
const CAPACITY_ERROR_RE = /(?:\b503\b|\b429\b|exhausted)/i;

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
  for (let i = 0; i < agents.length; i += 1) {
    const state = agents[i]!.state;
    if (state === "completed") out.done += 1;
    else if (state === "failed" || state === "cancelled") out.failed += 1;
    else if (state === "running" || state === "paused") out.running += 1;
    else if (state === "waiting" || state === "pending") out.queued += 1;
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

type AgentOrderIndex = {
  byId: Map<string, { agent: WorkflowAgent; order: number }>;
  hasDuplicates: boolean;
};

const workflowAgentIndexes = new WeakMap<readonly WorkflowAgent[], AgentOrderIndex>();

function agentIndexOf(agents: readonly WorkflowAgent[]): AgentOrderIndex {
  let index = workflowAgentIndexes.get(agents);
  if (!index) {
    const byId = new Map<string, { agent: WorkflowAgent; order: number }>();
    let hasDuplicates = false;
    for (let i = 0; i < agents.length; i += 1) {
      const agent = agents[i]!;
      if (byId.has(agent.id)) hasDuplicates = true;
      else byId.set(agent.id, { agent, order: i });
    }
    index = { byId, hasDuplicates };
    workflowAgentIndexes.set(agents, index);
  }
  return index;
}

/// The agents of `phase`, in the workflow's order.
export function phaseAgents(workflow: WorkflowSummary, phase: WorkflowPhase): WorkflowAgent[] {
  const phaseIds = phase.agentIds;
  const idCount = phaseIds.length;
  if (idCount === 0 || workflow.agents.length === 0) return [];
  const index = agentIndexOf(workflow.agents);
  if (index.hasDuplicates) {
    const ids = new Set(phaseIds);
    return workflow.agents.filter((agent) => ids.has(agent.id));
  }
  const byId = index.byId;
  const out: WorkflowAgent[] = [];
  let lastOrder = -1;
  for (let i = 0; i < idCount; i += 1) {
    const hit = byId.get(phaseIds[i]!);
    if (!hit) continue;
    if (hit.order > lastOrder) {
      out.push(hit.agent);
      lastOrder = hit.order;
    } else {
      // Out-of-order or duplicate phase.agentIds: deduplicate and restore workflow.agents order.
      const seen = new Set<number>();
      const matched: { agent: WorkflowAgent; order: number }[] = [];
      for (let j = 0; j < idCount; j += 1) {
        const entry = byId.get(phaseIds[j]!);
        if (entry && !seen.has(entry.order)) {
          seen.add(entry.order);
          matched.push(entry);
        }
      }
      matched.sort((a, b) => a.order - b.order);
      const ordered = new Array<WorkflowAgent>(matched.length);
      for (let j = 0; j < matched.length; j += 1) ordered[j] = matched[j]!.agent;
      return ordered;
    }
  }
  return out;
}

/// A model id as people say it: `claude-opus-5-5` -> "Opus 5.5", `sonnet` -> "Sonnet"; else as is.
export function modelName(model: string): string {
  const match = MODEL_NAME_RE.exec(model.trim());
  if (!match) return model;
  const [, family, major, minor] = match;
  const name = family!.charAt(0).toUpperCase() + family!.slice(1);
  return major ? `${name} ${major}${minor ? `.${minor}` : ""}` : name;
}

/// The node's workflow agents, in order. A node restored from the page's cached snapshot carries the
/// map as `{}` (JSON has no Map): none.
const foldAgents = (node: Subagent): FoldAgent[] =>
  node.workflowAgents instanceof Map ? [...node.workflowAgents.values()] : [];

/// One workflow node's summary, uncached (a transcript card; the panel's list uses the adapter).
export const workflowOf = (node: Subagent, sessionId: string): WorkflowSummary => summarize(node, sessionId);

function summarize(node: Subagent, sessionId: string): WorkflowSummary {
  const rawAgents = foldAgents(node);
  const agents: WorkflowAgent[] = new Array(rawAgents.length);
  const byPhase = new Map<number, WorkflowAgent[]>();
  let sampledCount = 0;
  let sampledTokens = 0;
  for (let i = 0; i < rawAgents.length; i += 1) {
    const raw = rawAgents[i]!;
    const built = agentOf(node, raw);
    agents[i] = built;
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
  const assigned = new Set<string>();
  const phases: WorkflowPhase[] = (node.phases ?? []).map((phase) => {
    const members = byPhase.get(phase.index) ?? [];
    const agentIds = new Array<string>(members.length);
    for (let i = 0; i < members.length; i += 1) {
      const id = members[i]!.id;
      assigned.add(id);
      agentIds[i] = id;
    }
    return {
      id: String(phase.index),
      name: phase.title,
      state: phaseState(members),
      agentIds,
    };
  });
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

type AdapterCacheEntry = {
  sessionId: string;
  name: Subagent["name"];
  state: Subagent["state"];
  paused: Subagent["paused"];
  runId: Subagent["runId"];
  phases: Subagent["phases"];
  workflowAgents: Subagent["workflowAgents"];
  agentsDone: number | undefined;
  agentsStarted: number | undefined;
  agentsFailed: number | undefined;
  agentsQueued: number | undefined;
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
  stamp: number;
};

function matchesAdapterEntry(entry: AdapterCacheEntry, node: Subagent, sessionId: string): boolean {
  const agents = node.agents;
  return (
    entry.sessionId === sessionId &&
    entry.name === node.name &&
    entry.state === node.state &&
    entry.paused === node.paused &&
    entry.runId === node.runId &&
    entry.phases === node.phases &&
    entry.workflowAgents === node.workflowAgents &&
    entry.agentsDone === agents?.done &&
    entry.agentsStarted === agents?.started &&
    entry.agentsFailed === agents?.failed &&
    entry.agentsQueued === agents?.queued &&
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

// The fold clones nodes on unrelated text updates. Cache by their fields and immutable map/
// phase references so a streamed token does not rebuild each workflow's phase/agent arrays.
export function createWorkflowAdapter() {
  const cache = new Map<string, AdapterCacheEntry>();
  let previous: WorkflowSummary[] = [];
  let stamp = 0;
  return (nodes: readonly Subagent[], sessionId: string): WorkflowSummary[] => {
    stamp += 1;
    const workflows: WorkflowSummary[] = [];
    let runs: Map<string, string> | undefined;
    let uniqueSeen = 0;
    for (let i = 0; i < nodes.length; i += 1) {
      const node = nodes[i]!;
      if (node.kind !== "workflow") continue;
      let entry = cache.get(node.id);
      if (entry === undefined || entry.stamp !== stamp) uniqueSeen += 1;
      if (!entry || !matchesAdapterEntry(entry, node, sessionId)) {
        const agents = node.agents;
        entry = {
          sessionId,
          name: node.name,
          state: node.state,
          paused: node.paused,
          runId: node.runId,
          phases: node.phases,
          workflowAgents: node.workflowAgents,
          agentsDone: agents?.done,
          agentsStarted: agents?.started,
          agentsFailed: agents?.failed,
          agentsQueued: agents?.queued,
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
          stamp,
        };
        cache.set(node.id, entry);
      } else {
        entry.stamp = stamp;
      }
      const resumedFrom = node.runId ? runs?.get(node.runId) : undefined;
      if (entry.summary.resumedFrom !== resumedFrom) {
        entry.summary = { ...entry.summary, resumedFrom };
      }
      workflows.push(entry.summary);
      if (node.runId) {
        runs ??= new Map<string, string>();
        runs.set(node.runId, node.id);
      }
    }
    if (uniqueSeen < cache.size) {
      for (const [id, entry] of cache) {
        if (entry.stamp !== stamp) cache.delete(id);
      }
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
    return (previous = workflows);
  };
}

export function workflowSignals(workflows: readonly WorkflowSummary[], now: number, daemon?: WorkflowCapacitySignal) {
  const idle = new Set<string>();
  let capacity = false;
  if (daemon) {
    const errors = daemon.errors;
    const daemonId = daemon.daemonId;
    let firstErrorAgent: string | undefined;
    for (let i = 0; i < errors.length; i += 1) {
      const error = errors[i]!;
      if (
        error.daemonId === daemonId &&
        now >= error.at &&
        now - error.at <= 120_000 &&
        CAPACITY_ERROR_RE.test(error.reason)
      ) {
        if (firstErrorAgent === undefined) {
          firstErrorAgent = error.agentId;
        } else if (error.agentId !== firstErrorAgent) {
          capacity = true;
          break;
        }
      }
    }
  }
  for (let i = 0; i < workflows.length; i += 1) {
    const agents = workflows[i]!.agents;
    for (let j = 0; j < agents.length; j += 1) {
      const agent = agents[j]!;
      if (agent.state === "running" && agent.lastProgressAt !== undefined && now - agent.lastProgressAt >= 120_000) {
        idle.add(agent.id);
      }
    }
  }
  return { capacity, idle };
}

export function workflowDraft(launch: WorkflowLaunch | undefined, runId?: string): string | undefined {
  if (!launch?.scriptPath || (runId !== undefined && !runId)) return undefined;
  return `Workflow(${JSON.stringify({ scriptPath: launch.scriptPath, ...(runId ? { resumeFromRunId: runId } : {}), ...(launch.args !== undefined ? { args: launch.args } : {}) })})`;
}
