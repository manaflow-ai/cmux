import { retryKey } from "./retryState";
import type { Subagent } from "./subagentFold";
import type { AcpmuxRow } from "../model";

export type AgentProgress = Pick<Subagent, "agents" | "tokens" | "toolUses">;
const EMPTY: AgentProgress = {};
const same = (a: AgentProgress, b: AgentProgress) =>
  a.tokens === b.tokens &&
  a.toolUses === b.toolUses &&
  a.agents?.done === b.agents?.done &&
  a.agents?.started === b.agents?.started &&
  a.agents?.failed === b.agents?.failed &&
  a.agents?.queued === b.agents?.queued;

/// How finely the snapshot follows a subagent's `quietSince` (well under IDLE_AFTER_MS).
const QUIET_STEP_MS = 30_000;

type AgentStructure = {
  id: string;
  name: Subagent["name"];
  parent: Subagent["parent"];
  kind: Subagent["kind"];
  state: Subagent["state"];
  action: Subagent["action"];
  actionShell: Subagent["actionShell"];
  actionKind: Subagent["actionKind"];
  endedAt: Subagent["endedAt"];
  agentId: Subagent["agentId"];
  harness: Subagent["harness"];
  task: Subagent["task"];
  startedAt: Subagent["startedAt"];
  background: Subagent["background"];
  command: Subagent["command"];
  lastMessage: Subagent["lastMessage"];
  retry: string;
  quietBucket: number | undefined;
};

export class AgentProgressStore {
  private values = new Map<string, AgentProgress>();
  structureVersion = 0;
  private structures = new Map<string, AgentStructure>();
  private listeners = new Map<string, Set<() => void>>();
  private listenerSnapshots = new Map<string, (() => void)[]>();
  private changedProgress = new Map<string, AgentProgress>();
  constructor(agents: readonly Subagent[] = []) {
    this.update(agents);
  }
  has(id: string): boolean {
    return this.structures.has(id);
  }
  get(id: string): AgentProgress {
    return this.values.get(id) ?? EMPTY;
  }
  private notifyId(id: string): void {
    const set = this.listeners.get(id);
    if (!set || set.size === 0) return;
    if (set.size === 1) {
      set.values().next().value!();
      return;
    }
    let snap = this.listenerSnapshots.get(id);
    if (!snap) {
      snap = [];
      for (const listener of set) snap.push(listener);
      this.listenerSnapshots.set(id, snap);
    }
    for (let i = 0; i < snap.length; i += 1) snap[i]!();
  }
  subscribe(id: string, notify: () => void): () => void {
    let listeners = this.listeners.get(id);
    if (!listeners) this.listeners.set(id, (listeners = new Set()));
    listeners.add(notify);
    this.listenerSnapshots.delete(id);
    return () => {
      if (listeners.delete(notify)) this.listenerSnapshots.delete(id);
      if (listeners.size === 0) this.listeners.delete(id);
    };
  }
  update(agents: readonly Subagent[]): void {
    for (let i = 0; i < agents.length; i += 1) this.updateAgent(agents[i]!);
  }
  updateProgress(id: string, progress: AgentProgress): void {
    const previous = this.get(id);
    if (same(previous, progress)) return;
    this.values.set(id, progress);
    this.notifyId(id);
  }
  updateAgent(agent: Subagent): void {
    const retry = retryKey(agent);
    // Idle (idle.ts) reads `quietSince`: a call opening or closing changes it at once, a line of
    // text only past the next 30 s step, so streaming text never re-renders the lists per token.
    const quietBucket = agent.quietSince === undefined ? undefined : Math.floor(agent.quietSince / QUIET_STEP_MS);
    const prev = this.structures.get(agent.id);
    if (
      !prev ||
      prev.id !== agent.id ||
      prev.name !== agent.name ||
      prev.parent !== agent.parent ||
      prev.kind !== agent.kind ||
      prev.state !== agent.state ||
      prev.action !== agent.action ||
      prev.actionShell !== agent.actionShell ||
      prev.actionKind !== agent.actionKind ||
      prev.endedAt !== agent.endedAt ||
      prev.agentId !== agent.agentId ||
      prev.harness !== agent.harness ||
      prev.task !== agent.task ||
      prev.startedAt !== agent.startedAt ||
      prev.background !== agent.background ||
      prev.command !== agent.command ||
      // The tray line says the agent's last words when its step is only a tool's name (trayDetail.ts).
      prev.lastMessage !== agent.lastMessage ||
      prev.retry !== retry ||
      !Object.is(prev.quietBucket, quietBucket)
    ) {
      this.structures.set(agent.id, {
        id: agent.id,
        name: agent.name,
        parent: agent.parent,
        kind: agent.kind,
        state: agent.state,
        action: agent.action,
        actionShell: agent.actionShell,
        actionKind: agent.actionKind,
        endedAt: agent.endedAt,
        agentId: agent.agentId,
        harness: agent.harness,
        task: agent.task,
        startedAt: agent.startedAt,
        background: agent.background,
        command: agent.command,
        lastMessage: agent.lastMessage,
        retry,
        quietBucket,
      });
      this.structureVersion += 1;
    }
    if (same(this.get(agent.id), agent)) return;
    const progress = {
      tokens: agent.tokens,
      toolUses: agent.toolUses,
      agents: agent.agents ? { ...agent.agents } : undefined,
    };
    this.values.set(agent.id, progress);
    this.changedProgress.set(agent.id, progress);
    this.notifyId(agent.id);
  }
  takeChangedProgress(): Record<string, AgentProgress> {
    const changed = Object.create(null) as Record<string, AgentProgress>;
    if (this.changedProgress.size === 0) return changed;
    for (const [id, progress] of this.changedProgress) changed[id] = progress;
    this.changedProgress.clear();
    return changed;
  }
  remove(id: string): void {
    this.changedProgress.delete(id);
    if (this.structures.delete(id)) this.structureVersion += 1;
    if (!this.values.delete(id)) return;
    this.notifyId(id);
  }
}

// In-process source metadata stays off the serialized snapshot/cache. Direct-client snapshots
// sharing a row array share the source; bridge/gallery snapshots use the compatibility path.
const sources = new WeakMap<readonly AcpmuxRow[], AgentProgressStore>();
export const markAgentProgressSource = (rows: readonly AcpmuxRow[], source: AgentProgressStore) =>
  sources.set(rows, source);
export const agentProgressSource = (rows: readonly AcpmuxRow[]) => sources.get(rows);
