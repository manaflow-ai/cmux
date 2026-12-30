// Session Info's Background tasks as the App draws it (model.ts): what Session Info's `tasks`,
// WorkflowTasks.tsx, ServersSection.tsx and TasksSection.tsx show, as plain rows. The chat's running
// workflows first (each with its phases and, in an open phase, its agents), then the dev servers, then
// the running commands and the wakeups and cron jobs still ahead, then "N finished", which opens into
// the ended workflows (one row each), the ended commands and the scheduled items whose time has passed
// (session-info/scheduled.ts), latest first. The lists, their order and their words come from the page's
// own helpers, so both panels say the same thing.
import { useMemo, useState } from "react";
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
  const agentSide = input.agentSide ?? [];
  if (servers.length + commands.length + scheduled.length + workflows.length + agentSide.length === 0) return undefined;
  const stop = (id: string, name: string, run: (id: string) => Promise<unknown>, key: string): NativeInfoButton => {
    const operationKey = key.startsWith("tasks.stopWorkflow:") ? `workflow:${id}` : `process:${id}`;
    const state = input.operations?.[operationKey];
    return {
      label: t(state === "failed" ? "subagents.stopFailed" : "subagents.stop", { name }),
      symbol: "stop.fill",
      action: actions.add(key, () => run(id)),
      ...(state === "pending" ? { disabled: true } : {}),
    };
  };
  const flows = workflowRows(input, actions, t, stop);
  const rows: NativeInfoRow[] = [...flows.rows];
  const openUrl = nativeExternalUrl(input.onOpenUrl);

  // Servers, newest first: the command, the ports it names (each explicit port is its own button)
  // and how long it has run. The row itself stays plain, like ServersSection.tsx.
  for (const server of [...servers].sort((a, b) => b.startedAt - a.startedAt)) {
    const urls = server.ports.map((port) => serverUrl(server, port));
    const buttons: NativeInfoButton[] = [];
    if (urls.length > 0)
      for (const url of urls)
        buttons.push({
          label: t("sessionInfo.servers.open", { url }),
          symbol: "link",
          action: actions.add(`tasks.openUrl:${server.id}:${url}`, () => openUrl(url)),
        });
    if (input.onStopProcess && server.stoppable !== false)
      buttons.push(stop(server.id, server.command, input.onStopProcess, `tasks.stop:${server.id}`));
    rows.push({
      id: `server:${server.id}`,
      symbol: "server.rack",
      title: server.command,
      detail: formatDuration(Math.max(0, now - server.startedAt)),
      ...(server.ports.length > 0 ? { trailing: server.ports.map((port) => `:${port}`).join(" ") } : {}),
      tone: "running",
      ...(buttons.length > 0 ? { buttons } : {}),
    });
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
    return command(item, [time, t(COMMAND_STATE[item.state])].filter(Boolean).join(" · "));
  };
  // The ended workflows, commands and scheduled items as one list, latest first.
  const finishedRows = [
    ...flows.finished,
    ...finished.map((item) => ({ at: item.endedAt ?? item.startedAt, row: () => finishedCommand(item) })),
    ...ended.map((entry) => ({ at: entry.status.endedAt, row: () => scheduledRow(entry) })),
  ].sort((a, b) => (b.at ?? -Infinity) - (a.at ?? -Infinity));
  if (finishedRows.length > 0) {
    const finishedOpen = input.finishedOpen ?? false;
    const onFinishedOpen = input.onFinishedOpen;
    rows.push({
      id: "finished",
      symbol: finishedOpen ? "chevron.down" : "chevron.right",
      title: t("rail.finished", { count: finishedRows.length }),
      tone: "muted",
      ...(onFinishedOpen ? { action: actions.add("tasks.finished", () => onFinishedOpen(!finishedOpen)) } : {}),
    });
    if (finishedOpen) for (const entry of finishedRows) rows.push(entry.row());
  }
  for (const row of agentSide)
    rows.push({
      id: `agentSide:${row.id}`,
      symbol: AGENT_SIDE_ICONS[row.kind].native,
      title: row.title,
      ...(row.detail !== undefined ? { detail: row.detail } : {}),
      ...(row.trailing !== undefined ? { trailing: row.trailing } : {}),
      ...(row.help !== undefined ? { help: row.help } : {}),
      tone: "muted",
    });

  const runningCount =
    running.length + servers.length + workflows.filter((workflow) => workflow.state === "running").length;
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
  const [choices, setChoices] = useState<NativeWorkflowPhaseChoices>({});
  const next = reconcileNativeWorkflowPhases(workflows, choices);
  if (next !== choices) setChoices(next);
  const phases = useMemo(() => {
    const out: Record<string, boolean> = {};
    for (const key in next) {
      if (Object.hasOwn(next, key)) out[key] = next[key]!.open;
    }
    return out;
  }, [next]);
  return {
    phases,
    onPhase: (key: string, open: boolean) =>
      setChoices((current) => {
        const choice = current[key];
        return choice && choice.open !== open ? { ...current, [key]: { ...choice, open } } : current;
      }),
  };
}

const workflowCounts = (t: Translate, agents: readonly WorkflowAgent[]) => {
  const counts = tally(agents);
  return orderedCountWords(
    { failed: counts.failed, running: counts.running, queued: counts.queued, done: counts.done },
    t,
  );
};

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

/// One line of a workflow's end: the first non-empty line of its error (or what it said).
const firstLine = (text: string | undefined) =>
  text
    ?.split("\n")
    .find((line) => line.trim())
    ?.trim();

/// The workflows' rows. A running one: its title, counts and time on one row, its description only
/// where it says more than the title, then every phase in source order (including pending ones) and an
/// open phase's agents. A finished one is one row in the section's "N finished" fold, with the
/// commands: its title, its time and how it ended, and a failure's error in one line (Leo,
/// 2026-12-17, of the stacked title/description/"Failed"/error lines: "UHH THIS IS NOT RENDERED WELL").
function workflowRows(
  input: TasksSectionInput,
  actions: NativeInfoActions,
  t: Translate,
  stop: (id: string, name: string, run: (id: string) => Promise<unknown>, key: string) => NativeInfoButton,
): { rows: NativeInfoRow[]; finished: { at?: number; row: () => NativeInfoRow }[] } {
  const rows: NativeInfoRow[] = [];
  const isRunning = (workflow: WorkflowSummary) => workflow.state === "running";
  const elapsedOf = (item: WorkflowSummary) =>
    item.elapsedMs ?? (item.startedAt !== undefined ? Math.max(0, input.now - item.startedAt) : undefined);
  const finishedRow = (item: WorkflowSummary): NativeInfoRow => {
    const elapsed = elapsedOf(item);
    const counts = tally(item.agents);
    const failed = item.state === "failed" || item.state === "cancelled";
    const said = failed ? firstLine(item.error ?? item.lastMessage) : undefined;
    const size = counts.total > 0 ? t("subagents.pill", { n: counts.total }) : undefined;
    return {
      id: `workflow:${item.id}`,
      symbol: "point.3.connected.trianglepath.dotted",
      title: item.title,
      ...(said ? { subtitle: said } : size ? { subtitle: size } : {}),
      trailing: [elapsed !== undefined ? spanDuration(t, elapsed) : undefined, workflowStateWord(t, item.state)]
        .filter(Boolean)
        .join(" · "),
      help: [item.title, item.description, item.error ?? item.lastMessage].filter(Boolean).join("\n"),
      tone: WORKFLOW_TONE[item.state],
    };
  };
  const workflow = (item: WorkflowSummary) => {
    const elapsed = elapsedOf(item);
    const tokens =
      item.tokens !== undefined ? [t("subagents.tokens", { n: item.tokens, tokens: compactTokens(item.tokens) })] : [];
    // The workflow's model and effort, named once here: an agent row names its own only where it differs.
    const sharedRun = sharedModel(item.agents);
    const model = sharedRun.model
      ? [[modelName(sharedRun.model), sharedRun.effort].filter((value): value is string => Boolean(value)).join(" · ")]
      : [];
    const meta = [...workflowCounts(t, item.agents), ...tokens, ...model];
    const onStop = input.onStopWorkflow;
    const description = item.description && item.description !== item.title ? item.description : undefined;
    rows.push({
      id: `workflow:${item.id}`,
      symbol: "point.3.connected.trianglepath.dotted",
      title: item.title,
      ...(meta.length > 0 ? { subtitle: meta.join(" · ") } : description ? { subtitle: description } : {}),
      ...(elapsed !== undefined ? { trailing: formatDuration(elapsed) } : {}),
      help: [item.title, description].filter(Boolean).join("\n"),
      tone: WORKFLOW_TONE[item.state],
      ...(onStop ? { buttons: [stop(item.id, item.title, onStop, `tasks.stopWorkflow:${item.id}`)] } : {}),
    });
    for (const phase of item.phases) {
      const agents = phaseAgents(item, phase);
      const counts = tally(agents);
      const key = `${item.id}/${phase.id}`;
      const open = input.phases?.[key] ?? counts.running > 0;
      const onPhase = input.onPhase;
      const label = workflowCounts(t, agents).join(" · ");
      rows.push({
        id: `phase:${key}`,
        ...(agents.length > 0 ? { symbol: open ? "chevron.down" : "chevron.right" } : {}),
        title: phase.name || t("workflow.unassigned"),
        ...(label ? { trailing: label } : {}),
        marks: agents.map((agent) => phaseMark(agent.state)),
        indent: 1,
        ...(agents.length > 0 && onPhase
          ? { action: actions.add(`tasks.phase:${key}`, () => onPhase(key, !open)) }
          : {}),
      });
      if (!open) continue;
      const shared = sharedModel(item.agents);
      for (const agent of agents) {
        // The web row's rule (summary/workflowView.ts `agentModelLabel`).
        const own = agentModelLabel(agent, shared);
        const model = own?.model
          ? t("workflow.model", {
              model: [modelName(own.model), own.effort].filter((value): value is string => Boolean(value)).join(" · "),
            })
          : own?.effort;
        // In words, never its last shell command or a JSON result (summary/workflowView.ts). This row
        // has no output to open, so one that finished well says its output's first line.
        const message = agentLine(agent) ?? (agent.state === "completed" ? outputLine(agent) : undefined);
        const elapsed =
          agent.elapsedMs ??
          (agent.state === "running" && agent.startedAt !== undefined
            ? Math.max(0, input.now - agent.startedAt)
            : undefined);
        const onOpen = input.onOpenWorkflowAgent;
        const openable = Boolean(onOpen && workflowDetailRequest(item, agent));
        const time =
          agent.state === "waiting" || agent.state === "pending" || elapsed === undefined
            ? undefined
            : formatDuration(elapsed);
        const state = workflowStateWord(t, agent.state);
        rows.push({
          id: `workflowAgent:${item.id}/${agent.id}`,
          symbol: workflowAgentSymbol(agent.state),
          title: agent.name,
          ...(model ? { detail: model } : {}),
          ...(message ? { subtitle: message } : {}),
          trailing: [state, time].filter(Boolean).join(" · "),
          help: [agent.name, model, message, state, time].filter(Boolean).join(", "),
          tone: WORKFLOW_TONE[agent.state],
          indent: 2,
          ...(openable
            ? {
                action: actions.add(`tasks.openWorkflowAgent:${item.id}/${agent.id}`, () => onOpen!(agent)),
              }
            : {}),
        });
      }
    }
  };
  input.workflows.filter(isRunning).forEach(workflow);
  const finished = input.workflows
    .filter((item) => !isRunning(item))
    .map((item) => ({
      at: item.startedAt !== undefined ? item.startedAt + (item.elapsedMs ?? 0) : undefined,
      row: () => finishedRow(item),
    }));
  return { rows, finished };
}
