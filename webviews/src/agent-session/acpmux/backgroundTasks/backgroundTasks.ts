// The Background tasks panel's model (BackgroundTasksPanel.tsx): every piece of work the chat runs
// beside its turn, grouped by who runs it, the way Claude Desktop's Background tasks panel groups it
// (Leo, 2026-10-29: "i like these tasks i like the order that things split on the right i want that
// in cmux next").
//
// One group per agent: each of the chat's subagents (its own tool calls are its tasks, its nested
// subagents are tasks that open in turn), each chat the agent started (a child session, which has no
// tasks of its own here), and the chat's own background commands under the chat's name; a command
// a subagent started (the registry's `subagentSessionId`) is a task of that subagent's group. Inside a
// group the running tasks come first, oldest first, then the finished ones, the latest first, which
// the panel folds under "N finished". The group's counts line ("39 tasks, 3 failed") counts both.
//
// Subagents the rows no longer hold (a chat whose page is only its newest records, while its helpers
// started hours earlier) come from acpmux's own list of the chat's subagents (`listed`,
// listedSubagents.ts): each is a group of its own with no tasks, which drills into its transcript
// as any other does (its own records, read by id).
//
// All of it is derived from acpmux's snapshot: the rows and `subagentViews` (subagentFold.ts), the
// process registry's commands (session-info/processes.ts `backgroundCommands`) and the started chats
// (started/startedSessions.ts). Nothing here is kept by hand; the panel's own state is which groups
// the person cleared (`dismissed`) and which are open.
//
// Cost: a group's tasks are read from its subagent's view once per view array (`TaskCache`, keyed by
// the array, which subagentFold.ts replaces only when that subagent's rows change), so a snapshot that
// streams the chat's own reply re-reads no subagent's rows. The panel computes it only while it is
// open (App.tsx), so a closed panel adds no work per snapshot.
//
// A Claude workflow (a subagent of kind `workflow`) has no rows of its own in `subagentViews`: its
// agents' transcripts live in the run's folder and load through `_acpmux` (summary/
// useWorkflowTranscript.ts). Its agents that started are its tasks, each with the workflow pane id
// its transcript reads by (`workflow`), whether the workflow is a group of its own or nested under an
// agent; the workflow's own line opens no transcript, since it has none. Stop is the workflow's own,
// on its line, as in the workflow pane (summary/WorkflowSideTab.tsx): acpmux stops a run, not one
// agent of it, so a workflow's agents carry no stop button of their own.
import { intl } from "../../../ui/intl";
import type { AcpmuxActivity, AcpmuxRow } from "../model";
import { stopId, type BackgroundCommand } from "../session-info/processes";
import type { StartedSession } from "../started/startedSessions";
import { subagentsIn } from "../subagents/subagentRows";
import type { ListedSubagent } from "./listedSubagents";
import type { Subagent } from "../subagents/subagentFold";
import { workflowDetailRequest, workflowOf } from "../summary/foldWorkflows";
import type { WorkflowAgent } from "../summary/workflow";
import { workflowPaneId } from "../summary/workflowTranscript";

/// A task's or a group's state. `stopped` is a cancel, a disconnect or a call its agent left
/// unfinished when it ended; only `failed` counts as a failure.
export type BackgroundState = "running" | "done" | "failed" | "stopped";

/// What Stop on a running row stops: a subagent (`stopSubagent`) or a registry process
/// (`_acpmux/process/kill`). A row with neither has no stop button.
export type StopTarget = { kind: "agent"; id: string } | { kind: "process"; id: string };

export type BackgroundTask = {
  /// The tool call's id, a nested subagent's id or a command's id: stable across snapshots.
  id: string;
  kind: "tool" | "agent" | "command";
  title: string;
  state: BackgroundState;
  /// Epoch ms on the session's clock; none when the harness never said.
  startedAt?: number;
  endedAt?: number;
  /// The subagent whose transcript holds the task (the group's own, or for a nested subagent
  /// itself): clicking the task opens that transcript in the panel, scrolled to `rowId`.
  agentId?: string;
  /// Harness child conversation id for on-demand `_acpmux/subagent_transcript` readback (Antigravity).
  transcriptAgentId?: string;
  /// Folded subagent snapshot, whose live progress refreshes a pulled transcript while open.
  subagent?: Subagent;
  rowId?: string;
  /// A command's tool call, which its terminal opens by (processTerminal.ts).
  toolCallId?: string;
  /// A command's full text as typed, which its card shows (BackgroundTaskCard.tsx), and the
  /// registry's process id, which its output is read by.
  command?: string;
  processId?: string;
  stop?: StopTarget;
  /// The task this one nests under: a command a workflow's agent started, under that agent's task.
  parent?: string;
  /// A workflow's agent: the pane id its transcript loads by (summary/workflowTranscript.ts) and the
  /// agent, whose progress refreshes that transcript while it is open.
  workflow?: { pane: string; agent: WorkflowAgent };
};

export type BackgroundGroup = {
  /// `agent:<subagent id>`, `chat:<session id>` or `commands`.
  id: string;
  kind: "agent" | "chat" | "commands";
  name: string;
  state: BackgroundState;
  startedAt?: number;
  endedAt?: number;
  /// Running first (oldest first), then the finished ones (the latest first).
  running: BackgroundTask[];
  finished: BackgroundTask[];
  /// Tasks in all, and how many of them failed: the counts line.
  total: number;
  failed: number;
  /// The subagent the group is (drills into its transcript), or the started chat (opens it).
  agentId?: string;
  /// Harness child conversation id for on-demand `_acpmux/subagent_transcript` readback (Antigravity).
  transcriptAgentId?: string;
  /// Folded subagent snapshot, whose live progress refreshes a pulled transcript while open.
  subagent?: Subagent;
  sessionId?: string;
  stop?: StopTarget;
};

export type BackgroundInput = {
  rows: readonly AcpmuxRow[];
  views?: Record<string, AcpmuxRow[]>;
  commands: readonly BackgroundCommand[];
  sessions: readonly StartedSession[];
  /// The chat's name, which heads the group of its own background commands.
  chatName: string;
  /// The chat's session id, which a workflow agent's transcript is read under.
  sessionId?: string;
  /// Groups the person cleared (Clear finished): ended groups whose id is here are left out. A
  /// group that runs again (a restarted subagent keeps its id) shows again.
  dismissed?: ReadonlySet<string>;
  /// Every subagent acpmux lists for the chat (`_acpmux/subagents`): those the rows lack join as
  /// groups of their own; the rows' own say wins for the rest.
  listed?: readonly ListedSubagent[];
};

/// A subagent's tasks by the view array they were read from (see the header's Cost).
export type TaskCache = WeakMap<readonly AcpmuxRow[], { running: boolean; tasks: BackgroundTask[] }>;

const toolState = (status: string | undefined, agentRunning: boolean): BackgroundState => {
  if (status === "failed") return "failed";
  if (status === "cancelled") return "stopped";
  if (status === "pending" || status === "in_progress") return agentRunning ? "running" : "stopped";
  return "done";
};

export const agentState = (agent: Pick<Subagent, "state">): BackgroundState =>
  agent.state === "running"
    ? "running"
    : agent.state === "failed"
      ? "failed"
      : agent.state === "completed"
        ? "done"
        : "stopped";

/// A subagent's state, where a paused workflow (subagentFold.ts `paused`: its agents stopped until a
/// resume) reads stopped even while its own state still says running.
const nodeState = (agent: Subagent): BackgroundState =>
  agent.kind === "workflow" && agent.paused ? "stopped" : agentState(agent);

const commandState = (command: BackgroundCommand): BackgroundState =>
  command.state === "running"
    ? "running"
    : command.state === "failed"
      ? "failed"
      : command.state === "lost" || command.state === "stopped"
        ? "stopped"
        : "done";

const sessionState = (session: StartedSession): BackgroundState =>
  session.state === "running" || session.state === "waiting"
    ? "running"
    : session.state === "failed"
      ? "failed"
      : "done";

/// A tool call's name in the list: what the harness says it does (Claude's `description`), else its
/// title.
const toolTitle = (item: AcpmuxActivity): string =>
  item.tool?.description?.trim() || item.tool?.title?.trim() || item.text.trim();

/// The tool calls in subagent `agent`'s own rows, in order, as tasks. Read once per view array.
function toolTasks(agent: Subagent, view: readonly AcpmuxRow[] | undefined, cache: TaskCache): BackgroundTask[] {
  if (!view || view.length === 0) return [];
  const running = agent.state === "running";
  const kept = cache.get(view);
  // A kept list is right while the agent's running state is the one it was read under: a call
  // left in flight reads `stopped` once the agent ended.
  if (kept?.running === running) return kept.tasks;
  const tasks: BackgroundTask[] = [];
  for (const row of view) {
    for (const item of row.items ?? []) {
      const call = item.tool;
      if (item.kind !== "tool" || !call) continue;
      tasks.push({
        id: call.id,
        kind: "tool",
        title: toolTitle(item),
        state: toolState(call.status, running),
        startedAt: call.startedAt ?? item.startedAt ?? row.at,
        endedAt: call.endedAt ?? item.endedAt,
        agentId: agent.id,
        rowId: row.id,
      });
    }
  }
  cache.set(view, { running, tasks });
  return tasks;
}

/// A workflow agent's state in the panel. Paused (Claude Code paused the run: its agents stopped until
/// a resume by run id) reads stopped, as the workflow pane shows it: no spinner, no clock, clearable.
const workflowState = (state: WorkflowAgent["state"]): BackgroundState | undefined =>
  state === "running"
    ? "running"
    : state === "paused"
      ? "stopped"
      : state === "completed"
        ? "done"
        : state === "failed"
          ? "failed"
          : state === "cancelled"
            ? "stopped"
            : undefined;

/// Workflow node `node`'s agents that started, as tasks that open their transcript in the panel.
function workflowTasks(node: Subagent, sessionId: string | undefined): BackgroundTask[] {
  const workflow = workflowOf(node, sessionId ?? "");
  const tasks: BackgroundTask[] = [];
  for (const agent of workflow.agents) {
    const state = workflowState(agent.state);
    // Queued agents show once they start: until then there is nothing of theirs to open.
    if (!state) continue;
    // The workflow ended (a cancel, the harness exiting) without word on each agent: one still marked
    // running stopped with it, as a tool call left in flight does.
    const ended = state === "running" && nodeState(node) !== "running";
    const request = workflowDetailRequest(workflow, agent);
    tasks.push({
      id: agent.id,
      kind: "agent",
      title: agent.name,
      state: ended ? "stopped" : state,
      startedAt: agent.startedAt,
      endedAt: ended
        ? node.endedAt
        : state !== "running" && agent.startedAt !== undefined && agent.elapsedMs !== undefined
          ? agent.startedAt + agent.elapsedMs
          : undefined,
      ...(request && { workflow: { pane: workflowPaneId(request), agent } }),
    });
  }
  return tasks;
}

const compareStart = (
  collator: Intl.Collator,
  a: { startedAt?: number; id: string },
  b: { startedAt?: number; id: string },
) => (a.startedAt ?? 0) - (b.startedAt ?? 0) || collator.compare(a.id, b.id);
const compareLatestEnd = (
  collator: Intl.Collator,
  a: { endedAt?: number; startedAt?: number; id: string },
  b: { endedAt?: number; startedAt?: number; id: string },
) => (b.endedAt ?? b.startedAt ?? 0) - (a.endedAt ?? a.startedAt ?? 0) || collator.compare(a.id, b.id);

/// Splits tasks into running (oldest first) and finished (the latest first) and counts them.
function split(tasks: readonly BackgroundTask[], collator: Intl.Collator = intl.Collator()) {
  const running: BackgroundTask[] = [];
  const finished: BackgroundTask[] = [];
  let failed = 0;
  for (let i = 0; i < tasks.length; i += 1) {
    const task = tasks[i]!;
    if (task.state === "running") {
      running.push(task);
    } else {
      finished.push(task);
      if (task.state === "failed") failed += 1;
    }
  }
  if (running.length > 1) running.sort((a, b) => compareStart(collator, a, b));
  if (finished.length > 1) finished.sort((a, b) => compareLatestEnd(collator, a, b));
  return { running, finished, total: tasks.length, failed };
}

/// A group is live while it or any of its tasks runs: an agent that ended with a nested agent
/// still running stays with the running groups and is never cleared.
export const isLive = (group: BackgroundGroup): boolean => group.state === "running" || group.running.length > 0;

/// The panel's groups: the running ones first, oldest first, so a group never jumps while it runs;
/// then the ended ones, the latest first. Cleared groups that ended are left out.
export function backgroundGroups(input: BackgroundInput, cache: TaskCache = new WeakMap()): BackgroundGroup[] {
  const { rows, views, commands, sessions, chatName, sessionId, dismissed, listed } = input;
  const idCollator = intl.Collator();
  const agents = subagentsIn(rows, views);
  const children = new Map<string, Subagent[]>();
  for (const agent of agents.values()) {
    if (agent.parent === null || !agents.has(agent.parent)) continue;
    const list = children.get(agent.parent) ?? [];
    list.push(agent);
    children.set(agent.parent, list);
  }
  // A command an agent of a workflow started is a task of the workflow's group, under that agent, not
  // the chat's own (Leo, 2026-11-05, on shells a workflow's agents ran listed as the chat's). Other
  // subagents' commands stay the chat's, as Session Info lists them.
  const rootOf = (id: string): string | undefined => {
    let at = agents.get(id);
    if (!at || at.parent === null || !agents.has(at.parent)) return at?.id;
    const firstId = at.id;
    at = agents.get(at.parent);
    if (!at || at.parent === null || !agents.has(at.parent) || at.id === firstId) return at?.id;
    const seen = new Set<string>([firstId]);
    while (at && at.parent !== null && agents.has(at.parent) && !seen.has(at.id)) {
      seen.add(at.id);
      at = agents.get(at.parent);
    }
    return at?.id;
  };
  const commandTask = (command: BackgroundCommand): BackgroundTask => ({
    id: command.id,
    kind: "command",
    title: command.description?.trim() || command.command,
    state: commandState(command),
    startedAt: command.startedAt,
    endedAt: command.endedAt,
    toolCallId: command.toolCallId,
    command: command.command,
    ...(command.processId !== undefined && { processId: command.processId }),
    ...(command.state === "running" &&
      stopId(command) !== undefined && { stop: { kind: "process", id: stopId(command)! } as StopTarget }),
  });
  const ownCommands: BackgroundCommand[] = [];
  const agentCommands = new Map<string, BackgroundTask[]>();
  // The workflow agent (Claude's agent id) that started a command, from the registry.
  const startedBy = new Map<string, string>();
  for (const command of commands) {
    const workflow = command.subagent !== undefined && agents.get(command.subagent)?.kind === "workflow";
    const root = workflow ? rootOf(command.subagent!) : undefined;
    if (root === undefined) {
      ownCommands.push(command);
      continue;
    }
    if (command.workflowAgent !== undefined) startedBy.set(command.id, command.workflowAgent);
    const cmdList = agentCommands.get(root);
    const task = commandTask(command);
    if (cmdList) cmdList.push(task);
    else agentCommands.set(root, [task]);
  }
  const groups: BackgroundGroup[] = [];
  for (const agent of agents.values()) {
    // A nested subagent is a task of the one that spawned it, unless that one is unknown.
    if (agent.parent !== null && agents.has(agent.parent)) continue;
    const isWorkflow = agent.kind === "workflow";
    const tasks = isWorkflow ? workflowTasks(agent, sessionId) : [...toolTasks(agent, views?.[agent.id], cache)];
    // Every descendant, not only the direct children, so an agent nested two deep (A spawns B,
    // B spawns C) still shows, opens and stops from A's group.
    const directChildren = children.get(agent.id);
    const descendants: Subagent[] = [];
    if (directChildren && directChildren.length > 0) {
      const queue = directChildren.slice();
      const seen = new Set<string>([agent.id]);
      for (let head = 0; head < queue.length; head += 1) {
        const next = queue[head]!;
        if (seen.has(next.id)) continue;
        seen.add(next.id);
        descendants.push(next);
        const nested = children.get(next.id);
        if (nested) for (let j = 0; j < nested.length; j += 1) queue.push(nested[j]!);
      }
      for (let i = 0; i < descendants.length; i += 1) {
        const child = descendants[i]!;
        const childState = nodeState(child);
        tasks.push({
          id: child.id,
          kind: "agent",
          title: child.task?.trim() || child.name,
          state: childState,
          startedAt: child.startedAt,
          endedAt: child.endedAt,
          // A nested workflow has no transcript of its own to open (its agents' are in its run).
          ...(child.kind !== "workflow" && {
            agentId: child.id,
            ...(child.agentId ? { transcriptAgentId: child.agentId, subagent: child } : {}),
          }),
          ...(childState === "running" && { stop: { kind: "agent", id: child.id } as StopTarget }),
        });
      }
      // A nested workflow's agents are tasks of the top agent too, each opening its own transcript.
      for (let i = 0; i < descendants.length; i += 1) {
        const child = descendants[i]!;
        if (child.kind === "workflow") tasks.push(...workflowTasks(child, sessionId));
      }
    }
    // The Bash call that started one of its commands is that command: one row, the process's, with
    // its state and Stop.
    // A workflow agent's command nests under that agent's task: its tasks by Claude's agent id, read
    // once for the group.
    const commandsHere = agentCommands.get(agent.id);
    if (commandsHere && commandsHere.length > 0) {
      let taskOfAgent: Map<string, string> | undefined;
      if (commandsHere.some((task) => startedBy.has(task.id))) {
        taskOfAgent = new Map<string, string>();
        const shown = new Set<string>();
        for (let i = 0; i < tasks.length; i += 1) {
          const each = tasks[i]!;
          if (each.kind === "agent") shown.add(each.id);
        }
        const collectWorkflow = (each: Subagent) => {
          if (each.kind !== "workflow") return;
          for (const run of workflowOf(each, sessionId ?? "").agents)
            if (run.agentId !== undefined && shown.has(run.id)) taskOfAgent!.set(run.agentId, run.id);
        };
        collectWorkflow(agent);
        for (let i = 0; i < descendants.length; i += 1) collectWorkflow(descendants[i]!);
      }
      const calls = new Set<string>();
      const started: BackgroundTask[] = new Array(commandsHere.length);
      for (let i = 0; i < commandsHere.length; i += 1) {
        const task = commandsHere[i]!;
        const parent = taskOfAgent?.get(startedBy.get(task.id) ?? "");
        started[i] = parent !== undefined ? { ...task, parent } : task;
        if (task.toolCallId) calls.add(task.toolCallId);
      }
      if (calls.size > 0) {
        let writeIdx = 0;
        for (let i = 0; i < tasks.length; i += 1) {
          const task = tasks[i]!;
          if (!(task.kind === "tool" && calls.has(task.id))) tasks[writeIdx++] = task;
        }
        tasks.length = writeIdx;
      }
      for (let i = 0; i < started.length; i += 1) tasks.push(started[i]!);
    }
    const state = nodeState(agent);
    groups.push({
      id: `agent:${agent.id}`,
      kind: "agent",
      name: agent.task?.trim() || agent.name,
      state,
      // An unknown start shows no time (subagent.ts `startUnknown`), never a "0s".
      startedAt: agent.startUnknown ? undefined : agent.startedAt,
      endedAt: agent.endedAt,
      ...(!isWorkflow && {
        agentId: agent.id,
        ...(agent.agentId ? { transcriptAgentId: agent.agentId, subagent: agent } : {}),
      }),
      ...(state === "running" && { stop: { kind: "agent", id: agent.id } as StopTarget }),
      ...split(tasks, idCollator),
    });
  }
  groups.push(...listedGroups(listed, agents, idCollator));
  for (const session of sessions) {
    const state = sessionState(session);
    groups.push({
      id: `chat:${session.sessionId}`,
      kind: "chat",
      name: session.title?.trim() || session.sessionId,
      state,
      startedAt: session.createdAt,
      sessionId: session.sessionId,
      running: [],
      finished: [],
      total: 0,
      failed: 0,
    });
  }
  const keptCommands = ownCommands.filter(
    (command) => command.state === "running" || !dismissed?.has(commandClearKey(command.id)),
  );
  if (keptCommands.length > 0) {
    const tasks: BackgroundTask[] = keptCommands.map(commandTask);
    const parts = split(tasks, idCollator);
    let minStart: number | undefined;
    let maxEnd: number | undefined;
    let hasStopped = false;
    for (let i = 0; i < tasks.length; i += 1) {
      const task = tasks[i]!;
      if (task.state === "stopped") hasStopped = true;
      if (task.startedAt !== undefined && (minStart === undefined || task.startedAt < minStart)) {
        minStart = task.startedAt;
      }
      if (task.endedAt !== undefined && (maxEnd === undefined || task.endedAt > maxEnd)) {
        maxEnd = task.endedAt;
      }
    }
    groups.push({
      id: "commands",
      kind: "commands",
      name: chatName,
      state: parts.running.length > 0 ? "running" : parts.failed > 0 ? "failed" : hasStopped ? "stopped" : "done",
      startedAt: minStart,
      endedAt: parts.running.length > 0 ? undefined : maxEnd,
      ...parts,
    });
  }
  const live: BackgroundGroup[] = [];
  const ended: BackgroundGroup[] = [];
  for (let i = 0; i < groups.length; i += 1) {
    const group = groups[i]!;
    if (isLive(group)) live.push(group);
    else if (!dismissed?.has(clearKey(group))) ended.push(group);
  }
  if (live.length > 1) live.sort((a, b) => compareStart(idCollator, a, b));
  if (ended.length > 1) ended.sort((a, b) => compareLatestEnd(idCollator, a, b));
  for (let i = 0; i < ended.length; i += 1) live.push(ended[i]!);
  return live;
}

/// Groups for the listed subagents the rows lack: one per top one (started by the chat, or by a
/// subagent nobody lists), its listed descendants its tasks. One under a subagent the rows hold is
/// that subagent's, whose own rows name it, and is left out here.
function listedGroups(
  listed: readonly ListedSubagent[] | undefined,
  agents: ReadonlyMap<string, Subagent>,
  idCollator: Intl.Collator,
): BackgroundGroup[] {
  if (!listed || listed.length === 0) return [];
  const missing = new Map<string, ListedSubagent>();
  for (const each of listed) if (!agents.has(each.id) && !missing.has(each.id)) missing.set(each.id, each);
  const rootOf = (each: ListedSubagent): ListedSubagent | undefined => {
    let at = each;
    if (at.parent === null) return at;
    if (agents.has(at.parent)) return undefined;
    const next = missing.get(at.parent);
    if (!next) return at;
    const firstId = at.id;
    at = next;
    if (at.parent === null || at.id === firstId) return at;
    const seen = new Set<string>([firstId]);
    while (at.parent !== null && !seen.has(at.id)) {
      seen.add(at.id);
      if (agents.has(at.parent)) return undefined;
      const up = missing.get(at.parent);
      if (!up) break;
      at = up;
    }
    return at;
  };
  const tasks = new Map<string, BackgroundTask[]>();
  const roots: ListedSubagent[] = [];
  for (const each of missing.values()) {
    const root = rootOf(each);
    if (!root) continue;
    if (root === each) {
      roots.push(each);
      continue;
    }
    const list = tasks.get(root.id) ?? [];
    list.push({
      id: each.id,
      kind: "agent",
      title: each.title ?? each.id,
      state: each.state,
      startedAt: each.startedAt,
      endedAt: each.endedAt,
      ...(each.kind !== "workflow" && { agentId: each.id }),
      ...(each.state === "running" && { stop: { kind: "agent", id: each.id } as StopTarget }),
    });
    tasks.set(root.id, list);
  }
  return roots.map((each) => ({
    id: `agent:${each.id}`,
    kind: "agent" as const,
    name: each.title ?? each.id,
    state: each.state,
    startedAt: each.startedAt,
    endedAt: each.endedAt,
    ...(each.kind !== "workflow" && { agentId: each.id }),
    ...(each.state === "running" && { stop: { kind: "agent", id: each.id } as StopTarget }),
    ...split(tasks.get(each.id) ?? [], idCollator),
  }));
}

/// What Clear finished records for a group: its id with what it ended as (its end, its task count).
/// Ids are stable (`agent:<id>`, `commands`), so a group that runs again and ends again, or gains a
/// task, reads as new and shows again instead of staying cleared for good.
export const clearKey = (group: BackgroundGroup): string =>
  `${group.id}@${group.endedAt ?? group.startedAt ?? ""}#${group.total}`;

/// What Clear finished clears (their `clearKey`s): every group with nothing left running (one whose
/// agent ended while a nested agent or command of it still runs stays).
export const finishedGroupIds = (groups: readonly BackgroundGroup[]): string[] =>
  groups.flatMap((group) =>
    !isLive(group)
      ? [clearKey(group)]
      : group.kind === "commands"
        ? group.finished.map((task) => commandClearKey(task.id))
        : [],
  );

/// What Clear finished records for one of the chat's own commands that ended while another still
/// runs: the panel lists those one by one under Finished, so each clears on its own.
export const commandClearKey = (id: string): string => `command:${id}`;

/// Whether anything runs: the panel's clock ticks only then (SubagentGroup.tsx `useNow`).
export const anyRunning = (groups: readonly BackgroundGroup[]): boolean => groups.some(isLive);
