// Session Info's Background tasks as the App draws it (model.ts): what Session Info's `tasks`,
// WorkflowTasks.tsx, ServersSection.tsx and TasksSection.tsx show, as plain rows. The chat's Claude
// workflows first (running, then finished; each with its phases and, in an open phase, its agents),
// then the dev servers, then the running commands and the wakeups and cron jobs still ahead, then
// "N finished", which opens into the ended commands and the scheduled items whose time has passed
// (session-info/scheduled.ts), latest first. The lists, their order and their words come from the page's
// own helpers, so both panels say the same thing.
import { useCallback, useMemo, useState } from "react";
import { formatDuration, spanDuration } from "../../conversation/turns";
import type { StringKey, Translate } from "../../i18n";
import type { BackgroundTaskTarget } from "../../backgroundTasks/openBackgroundTasks";
import { openCommand } from "../../processTerminal";
import { modelName, phaseAgents, phaseState, tally, workflowDetailRequest } from "../../summary/foldWorkflows";
import type { SummaryBackgroundTask, SummaryWakeup } from "../../summary/sessionSummary";
import type { WorkflowAgent, WorkflowSummary } from "../../summary/workflow";
import { agentLine, agentModelLabel, outputLine, sharedModel } from "../../summary/workflowView";
import {
  arrivalKey,
  sessionInfoLists,
  sendLabel,
  serverUrl,
  splitCommands,
  stopId,
  type BackgroundCommand,
  type SessionInfoProcess,
} from "../processes";
import { COMMAND_STATE } from "../tasksSectionModel";
import { scheduledTrailing, splitScheduled, type ScheduledEntry } from "../scheduled";
import { TASK_ICONS } from "../taskIcons";
import { orderedCountWords } from "../subagentsSectionModel";
import { compactTokens } from "../../conversation/compactionNoteModel";
import type { NativeInfoActions, NativeInfoButton, NativeInfoRow, NativeInfoSection, NativeInfoTone } from "./model";
import { nativeExternalUrl } from "./links";
import { AGENT_SIDE_ICONS, type AgentSideRow } from "../agentSide";

export type TasksSectionInput = {
  /// The section is unfolded (Session Info's `state.tasks`).
  open: boolean;
  /// The registry's processes, the transcript's background tasks and whether the registry listed the
  /// chat: split into servers and commands as Session Info does (`sessionInfoLists`).
  processes: readonly SessionInfoProcess[];
  transcriptTasks: readonly SummaryBackgroundTask[];
  /// What waits on the agent's side (agentSide.ts): plain rows at the section's foot, no action.
  agentSide?: readonly AgentSideRow[];
  listed: boolean;
  /// The wakeups and cron jobs the agent scheduled (sessionSummary `scheduled`).
  scheduled: readonly SummaryWakeup[];
  /// The chat's Claude workflows (Labs).
  workflows: readonly WorkflowSummary[];
  /// The chat runs on this Mac (processTerminal.ts `opensProcessTerminal`): a command's terminal opens.
  local: boolean;
  /// The tool calls the loaded transcript holds (Session Info's `calls`): a row whose call is among
  /// them can show it.
  calls?: ReadonlySet<string>;
  onShowCall?: (toolCallId: string) => boolean;
  /// Opens a command in the deduped Background tasks panel (Background Task Output view).
  onOpenBackgroundTask?: (target: BackgroundTaskTarget) => void;
  onStopProcess?: (id: string) => Promise<unknown>;
  onStopWorkflow?: (id: string) => Promise<unknown>;
  onOpenWorkflowAgent?: (agent: WorkflowAgent) => void;
  onOpenUrl?: (url: string) => void;
  /// The clock the elapsed times read (the page's `useNow`, and `useScheduledClock` for when a
  /// wakeup or cron job ends).
  now: number;
  /// The pane's language, for a cron schedule's words and a wakeup's time of day.
  language?: string;
  /// The finished commands show under "N finished"; `onFinishedOpen` flips it.
  finishedOpen?: boolean;
  onFinishedOpen?: (open: boolean) => void;
  /// The page-owned phase choices, by `<workflow id>/<phase id>` (useNativeWorkflowPhases).
  phases?: Readonly<Record<string, boolean>>;
  onPhase?: (key: string, open: boolean) => void;
  /// Optimistic status for stop operations; parent clears on process/workflow snapshots.
  operations?: Readonly<Record<string, "pending" | "failed">>;
};

const EMPTY_AGENT_SIDE: readonly AgentSideRow[] = [];
const EMPTY_PHASE_CHOICES: NativeWorkflowPhaseChoices = {};
const EMPTY_PHASE_MAP: Readonly<Record<string, boolean>> = {};

const COMMAND_TONE: Record<BackgroundCommand["state"], NativeInfoTone> = {
  running: "running",
  completed: "done",
  failed: "failed",
  stopped: "muted",
  lost: "muted",
};

const SCHEDULED_TONE: Record<ScheduledEntry["status"]["state"], NativeInfoTone> = {
  scheduled: "waiting",
  done: "done",
  expired: "muted",
  cancelled: "muted",
  failed: "failed",
};

const WORKFLOW_TONE: Record<WorkflowAgent["state"], NativeInfoTone> = {
  running: "running",
  paused: "waiting",
  waiting: "waiting",
  pending: "waiting",
  completed: "done",
  failed: "failed",
  cancelled: "muted",
  unknown: "muted",
};

/// Session Info's Background tasks, or undefined when the chat has no workflow, server, command or
/// scheduled task (Session Info's condition).
export function tasksSection(
  input: TasksSectionInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const { servers, tasks: commands } = sessionInfoLists(input.processes, input.transcriptTasks, input.listed);
  const { workflows, scheduled, now } = input;
  const agentSide = input.agentSide ?? EMPTY_AGENT_SIDE;
  if (servers.length + commands.length + scheduled.length + workflows.length + agentSide.length === 0) return undefined;
  const stop = (id: string, name: string, run: (id: string) => Promise<unknown>, key: string): NativeInfoButton => {
    const operationKey = key.startsWith("tasks.stopWorkflow:") ? `workflow:${id}` : `process:${id}`;
    const state = input.operations?.[operationKey];
    const button: NativeInfoButton = {
      label: t(state === "failed" ? "subagents.stopFailed" : "subagents.stop", { name }),
      symbol: "stop.fill",
      action: actions.add(key, () => run(id)),
    };
    if (state === "pending") button.disabled = true;
    return button;
  };
  const rows: NativeInfoRow[] = [];
  const runningWorkflowCount = workflows.length > 0 ? appendWorkflowRows(rows, input, actions, t, stop) : 0;
  const openUrl = nativeExternalUrl(input.onOpenUrl);

  // Servers, newest first: the command, the ports it names (each explicit port is its own button)
  // and how long it has run. The row itself stays plain, like ServersSection.tsx.
  const orderedServers = servers.length > 1 ? servers.slice().sort((a, b) => b.startedAt - a.startedAt) : servers;
  for (let sIdx = 0; sIdx < orderedServers.length; sIdx += 1) {
    const server = orderedServers[sIdx]!;
    const ports = server.ports;
    const buttons: NativeInfoButton[] = [];
    let trailing = "";
    for (let pIdx = 0; pIdx < ports.length; pIdx += 1) {
      const port = ports[pIdx]!;
      const url = serverUrl(server, port);
      buttons.push({
        label: t("sessionInfo.servers.open", { url }),
        symbol: "link",
        action: actions.add(`tasks.openUrl:${server.id}:${url}`, () => openUrl(url)),
      });
      trailing = pIdx === 0 ? `:${port}` : `${trailing} :${port}`;
    }
    if (input.onStopProcess && server.stoppable !== false) {
      buttons.push(stop(server.id, server.command, input.onStopProcess, `tasks.stop:${server.id}`));
    }
    const serverRow: NativeInfoRow = {
      id: `server:${server.id}`,
      symbol: "server.rack",
      title: server.command,
      detail: formatDuration(Math.max(0, now - server.startedAt)),
      tone: "running",
    };
    if (trailing) serverRow.trailing = trailing;
    if (buttons.length > 0) serverRow.buttons = buttons;
    rows.push(serverRow);
  }

  const { running, finished } = splitCommands(commands);
  const command = (item: BackgroundCommand, trailing: string | undefined): NativeInfoRow => {
    const key = arrivalKey(item);
    const why: StringKey | undefined = !item.toolCallId
      ? "sessionInfo.tasks.noTerminal.noCall"
      : input.local || (input.calls?.has(item.toolCallId) ?? false)
        ? undefined
        : "sessionInfo.tasks.noTerminal.remote";
    const onStop = input.onStopProcess;
    const stopping = stopId(item);
    return {
      id: `command:${key}`,
      symbol: TASK_ICONS.command.native,
      title: sendLabel(t, item) ?? item.command,
      ...(trailing ? { trailing } : {}),
      tone: COMMAND_TONE[item.state],
      ...(why === undefined
        ? {
            action: actions.add(`tasks.open:${key}`, () => {
              if (input.local && input.onOpenBackgroundTask && (item.toolCallId || item.processId || item.id)) {
                input.onOpenBackgroundTask({ toolCallId: item.toolCallId, processId: item.processId, id: item.id });
                return;
              }
              return openCommand(item.toolCallId, { local: input.local, showCall: input.onShowCall });
            }),
          }
        : {}),
      help: why ? t(why) : item.command,
      ...(item.state === "running" && stopping && onStop
        ? { buttons: [stop(stopping, item.command, onStop, `tasks.stop:${stopping}`)] }
        : {}),
    };
  };
  for (const item of running)
    rows.push(
      command(
        item,
        // A task only the transcript knows may not say when it started.
        item.startedAt !== undefined ? formatDuration(Math.max(0, now - item.startedAt)) : t(COMMAND_STATE.running),
      ),
    );
  const { active, finished: ended } = splitScheduled(scheduled, now);
  const showCall = input.onShowCall;
  const scheduledRow = (entry: ScheduledEntry): NativeInfoRow => {
    const trailing = scheduledTrailing(t, input.language ?? "en", entry);
    const ended = entry.status.state !== "scheduled";
    return {
      id: `scheduled:${entry.item.id}`,
      symbol: TASK_ICONS[entry.item.kind].native,
      title: entry.item.text,
      ...(trailing ? { trailing } : {}),
      ...(ended ? { tone: SCHEDULED_TONE[entry.status.state] } : {}),
      // The call that made it (sessionSummary `scheduled`, keyed by the call): while the loaded
      // transcript holds it, a click shows it, and with an action the App lights the row on hover as
      // it does a command's (Leo, 2026-11-06: the "Fallback heartbeat ... doesn't get highlighted in
      // the same way that the other ones do").
      ...(showCall && input.calls?.has(entry.item.id)
        ? { action: actions.add(`tasks.showCall:${entry.item.id}`, () => void showCall(entry.item.id)) }
        : {}),
      help: entry.item.cron && !ended ? `${entry.item.text} (${entry.item.cron})` : entry.item.text,
    };
  };
  for (const entry of active) rows.push(scheduledRow(entry));
  const finishedCommand = (item: BackgroundCommand): NativeInfoRow => {
    const time =
      item.endedAt !== undefined && item.startedAt !== undefined
        ? spanDuration(t, item.endedAt - item.startedAt)
        : undefined;
    const stateLabel = t(COMMAND_STATE[item.state]);
    return command(item, time ? (stateLabel ? `${time} · ${stateLabel}` : time) : stateLabel);
  };
  // The ended commands and scheduled items as one list, latest first.
  const finishedCount = finished.length + ended.length;
  if (finishedCount > 0) {
    const finishedOpen = input.finishedOpen ?? false;
    const onFinishedOpen = input.onFinishedOpen;
    const finishedHeader: NativeInfoRow = {
      id: "finished",
      symbol: finishedOpen ? "chevron.down" : "chevron.right",
      title: t("rail.finished", { count: finishedCount }),
      tone: "muted",
    };
    if (onFinishedOpen) {
      finishedHeader.action = actions.add("tasks.finished", () => onFinishedOpen(!finishedOpen));
    }
    rows.push(finishedHeader);
    if (finishedOpen) {
      const finishedEntries: { at: number; command?: BackgroundCommand; scheduled?: ScheduledEntry }[] = [];
      for (let i = 0; i < finished.length; i += 1) {
        const item = finished[i]!;
        finishedEntries.push({ at: item.endedAt ?? item.startedAt ?? -Infinity, command: item });
      }
      for (let i = 0; i < ended.length; i += 1) {
        const entry = ended[i]!;
        finishedEntries.push({ at: entry.status.endedAt ?? -Infinity, scheduled: entry });
      }
      if (finishedEntries.length > 1) finishedEntries.sort((a, b) => b.at - a.at);
      for (let i = 0; i < finishedEntries.length; i += 1) {
        const entry = finishedEntries[i]!;
        rows.push(entry.command ? finishedCommand(entry.command) : scheduledRow(entry.scheduled!));
      }
    }
  }
  for (let i = 0; i < agentSide.length; i += 1) {
    const row = agentSide[i]!;
    const out: NativeInfoRow = {
      id: `agentSide:${row.id}`,
      symbol: AGENT_SIDE_ICONS[row.kind].native,
      title: row.title,
      tone: "muted",
    };
    if (row.detail !== undefined) out.detail = row.detail;
    if (row.trailing !== undefined) out.trailing = row.trailing;
    if (row.help !== undefined) out.help = row.help;
    rows.push(out);
  }

  const runningCount = running.length + servers.length + runningWorkflowCount;
  return {
    id: "tasks",
    group: "running",
    title: t("summary.backgroundTasks"),
    // The number of what runs, no word (as the page's head).
    ...(runningCount > 0 ? { meta: String(runningCount), metaTone: "running" as const } : {}),
    open: input.open,
    foldable: true,
    rows,
  };
}

type PhaseChoice = { started: boolean; open: boolean };
export type NativeWorkflowPhaseChoices = Readonly<Record<string, PhaseChoice>>;

/// The same mounted-phase lifetime as WorkflowPhaseRow: pending rows start closed, and the first
/// agent starting opens a running phase. Later agent/count changes keep the person's fold choice.
export function reconcileNativeWorkflowPhases(
  workflows: readonly WorkflowSummary[],
  previous: NativeWorkflowPhaseChoices,
): NativeWorkflowPhaseChoices {
  if (workflows.length === 0) {
    for (const key in previous) {
      if (Object.hasOwn(previous, key)) return EMPTY_PHASE_CHOICES;
    }
    return previous;
  }
  const next: Record<string, PhaseChoice> = {};
  let changed = false;
  let nextCount = 0;
  for (const workflow of workflows) {
    for (const phase of workflow.phases) {
      const key = `${workflow.id}/${phase.id}`;
      const agents = phaseAgents(workflow, phase);
      const started = phaseState(agents) !== "pending";
      const was = Object.hasOwn(previous, key) ? previous[key] : undefined;
      const opens = workflow.state === "running" && tally(agents).running > 0;
      if (!Object.hasOwn(next, key)) nextCount += 1;
      next[key] = !was
        ? { started, open: opens }
        : was.started !== started
          ? { started, open: started ? opens : was.open }
          : was;
      if (next[key] !== was) changed = true;
    }
  }
  if (changed) return next;
  let prevCount = 0;
  for (const key in previous) {
    if (Object.hasOwn(previous, key)) prevCount += 1;
  }
  return nextCount !== prevCount ? next : previous;
}

/// Keep folds in the page; Swift only sends the phase's action id back. Pass no workflows when the
/// section body unmounts, matching the web section's phase children being removed.
export function useNativeWorkflowPhases(workflows: readonly WorkflowSummary[]) {
  const [choices, setChoices] = useState<NativeWorkflowPhaseChoices>(EMPTY_PHASE_CHOICES);
  const next = reconcileNativeWorkflowPhases(workflows, choices);
  if (next !== choices) setChoices(next);
  const phases = useMemo(() => {
    if (next === EMPTY_PHASE_CHOICES) return EMPTY_PHASE_MAP;
    let out: Record<string, boolean> | undefined;
    for (const key in next) {
      if (!Object.hasOwn(next, key)) continue;
      if (!out) out = {};
      out[key] = next[key]!.open;
    }
    return out ?? EMPTY_PHASE_MAP;
  }, [next]);
  const onPhase = useCallback((key: string, open: boolean) => {
    setChoices((current) => {
      const choice = Object.hasOwn(current, key) ? current[key] : undefined;
      return choice && choice.open !== open ? { ...current, [key]: { ...choice, open } } : current;
    });
  }, []);
  return useMemo(() => ({ phases, onPhase }), [phases, onPhase]);
}

const workflowStateWord = (t: Translate, state: WorkflowAgent["state"]): string => {
  if (state === "running") return t("subagents.state.running");
  if (state === "completed") return t("subagents.state.completed");
  if (state === "failed") return t("subagents.state.failed");
  if (state === "cancelled") return t("subagents.state.cancelled");
  if (state === "waiting" || state === "pending") return t("workflow.agentQueued");
  if (state === "paused") return t("goal.paused");
  return t("inspector.unknown");
};

const workflowAgentSymbol = (state: WorkflowAgent["state"]) =>
  state === "completed" ? "checkmark" : state === "failed" || state === "cancelled" ? "xmark" : "circle";

const phaseMark = (state: WorkflowAgent["state"]): NativeInfoTone =>
  state === "running" || state === "paused"
    ? "accent"
    : state === "completed"
      ? "done"
      : state === "failed" || state === "cancelled"
        ? "failed"
        : "muted";

/// WorkflowTasks' rows: running and finished groups, visible descriptions, every phase in source
/// order (including pending ones), and an open phase's agents. Empty phases have nothing to open.
function joinTruthy(sep: string, a?: string, b?: string, c?: string, d?: string, e?: string): string {
  let out = "";
  if (a) out = a;
  if (b) out = out ? `${out}${sep}${b}` : b;
  if (c) out = out ? `${out}${sep}${c}` : c;
  if (d) out = out ? `${out}${sep}${d}` : d;
  if (e) out = out ? `${out}${sep}${e}` : e;
  return out;
}

function appendWorkflowRows(
  rows: NativeInfoRow[],
  input: TasksSectionInput,
  actions: NativeInfoActions,
  t: Translate,
  stop: (id: string, name: string, run: (id: string) => Promise<unknown>, key: string) => NativeInfoButton,
): number {
  const running: WorkflowSummary[] = [];
  const finished: WorkflowSummary[] = [];
  for (let i = 0; i < input.workflows.length; i += 1) {
    const wf = input.workflows[i]!;
    if (wf.state === "running") running.push(wf);
    else finished.push(wf);
  }
  const both = running.length > 0 && finished.length > 0;
  const appendWorkflow = (item: WorkflowSummary) => {
    const live = item.state === "running";
    const elapsed =
      item.elapsedMs ?? (item.startedAt !== undefined ? Math.max(0, input.now - item.startedAt) : undefined);
    const counts = tally(item.agents);
    const tokenText =
      item.tokens !== undefined
        ? t("subagents.tokens", { n: item.tokens, tokens: compactTokens(item.tokens) })
        : undefined;
    const status =
      item.state === "completed" ? (both ? undefined : t("bgTask.state.completed")) : workflowStateWord(t, item.state);
    // The workflow's model and effort, named once here: an agent row names its own only where it differs.
    const sharedRun = sharedModel(item.agents);
    const modelText = sharedRun.model ? joinTruthy(" · ", modelName(sharedRun.model), sharedRun.effort) : undefined;
    let subtitle = "";
    if (live) {
      const words = orderedCountWords(
        { failed: counts.failed, running: counts.running, queued: counts.queued, done: counts.done },
        t,
      );
      for (let wIdx = 0; wIdx < words.length; wIdx += 1) {
        subtitle = wIdx === 0 ? words[wIdx]! : `${subtitle} · ${words[wIdx]!}`;
      }
      if (tokenText) subtitle = subtitle ? `${subtitle} · ${tokenText}` : tokenText;
      if (modelText) subtitle = subtitle ? `${subtitle} · ${modelText}` : modelText;
    } else {
      subtitle = joinTruthy(" · ", status, t("subagents.pill", { n: counts.total }), tokenText, modelText);
    }
    const onStop = input.onStopWorkflow;
    const wfRow: NativeInfoRow = {
      id: `workflow:${item.id}`,
      symbol: "point.3.connected.trianglepath.dotted",
      title: item.title,
      tone: WORKFLOW_TONE[item.state],
    };
    if (subtitle) wfRow.subtitle = subtitle;
    if (elapsed !== undefined) wfRow.trailing = formatDuration(elapsed);
    if (live && onStop) wfRow.buttons = [stop(item.id, item.title, onStop, `tasks.stopWorkflow:${item.id}`)];
    rows.push(wfRow);
    if (item.description) {
      rows.push({
        id: `workflowDescription:${item.id}`,
        title: item.description,
        help: item.description,
        tone: "muted",
        indent: 1,
      });
    }
    for (let pIdx = 0; pIdx < item.phases.length; pIdx += 1) {
      const phase = item.phases[pIdx]!;
      const agents = phaseAgents(item, phase);
      const phaseCounts = tally(agents);
      const key = `${item.id}/${phase.id}`;
      const open = input.phases?.[key] ?? (live && phaseCounts.running > 0);
      const onPhase = input.onPhase;
      const label = live
        ? orderedCountWords(
            {
              failed: phaseCounts.failed,
              running: phaseCounts.running,
              queued: phaseCounts.queued,
              done: phaseCounts.done,
            },
            t,
          ).join(" · ")
        : phaseCounts.total > 0
          ? `${phaseCounts.done}/${phaseCounts.total}`
          : "";
      const marks: NativeInfoTone[] = [];
      for (let aIdx = 0; aIdx < agents.length; aIdx += 1) marks.push(phaseMark(agents[aIdx]!.state));
      const phaseRow: NativeInfoRow = {
        id: `phase:${key}`,
        title: phase.name || t("workflow.unassigned"),
        marks,
        indent: 1,
      };
      if (agents.length > 0) phaseRow.symbol = open ? "chevron.down" : "chevron.right";
      if (label) phaseRow.trailing = label;
      if (agents.length > 0 && onPhase) {
        phaseRow.action = actions.add(`tasks.phase:${key}`, () => onPhase(key, !open));
      }
      rows.push(phaseRow);
      if (!open) continue;
      for (let aIdx = 0; aIdx < agents.length; aIdx += 1) {
        const agent = agents[aIdx]!;
        // The web row's rule (summary/workflowView.ts `agentModelLabel`).
        const own = agentModelLabel(agent, sharedRun);
        const model = own?.model
          ? t("workflow.model", { model: joinTruthy(" · ", modelName(own.model), own.effort) })
          : own?.effort;
        // In words, never its last shell command or a JSON result (summary/workflowView.ts). This row
        // has no output to open, so one that finished well says its output's first line.
        const message = agentLine(agent) ?? (agent.state === "completed" ? outputLine(agent) : undefined);
        const agentElapsed =
          agent.elapsedMs ??
          (agent.state === "running" && agent.startedAt !== undefined
            ? Math.max(0, input.now - agent.startedAt)
            : undefined);
        const onOpen = input.onOpenWorkflowAgent;
        const openable = Boolean(onOpen && workflowDetailRequest(item, agent));
        const time =
          agent.state === "waiting" || agent.state === "pending" || agentElapsed === undefined
            ? undefined
            : formatDuration(agentElapsed);
        const state = workflowStateWord(t, agent.state);
        const agentRow: NativeInfoRow = {
          id: `workflowAgent:${item.id}/${agent.id}`,
          symbol: workflowAgentSymbol(agent.state),
          title: agent.name,
          trailing: joinTruthy(" · ", state, time),
          help: joinTruthy(", ", agent.name, model, message, state, time),
          tone: WORKFLOW_TONE[agent.state],
          indent: 2,
        };
        if (model) agentRow.detail = model;
        if (message) agentRow.subtitle = message;
        if (openable) {
          agentRow.action = actions.add(`tasks.openWorkflowAgent:${item.id}/${agent.id}`, () => onOpen!(agent));
        }
        rows.push(agentRow);
      }
    }
  };
  // The running ones lead with no heading, as the page's WorkflowTasks.tsx: "running" needs no word.
  for (let i = 0; i < running.length; i += 1) appendWorkflow(running[i]!);
  if (both) {
    rows.push({
      id: "workflows.finished",
      title: t("rail.finished", { count: finished.length }),
      tone: "muted",
    });
  }
  for (let i = 0; i < finished.length; i += 1) appendWorkflow(finished[i]!);
  return running.length;
}
