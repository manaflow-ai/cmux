// Session Info's Subagents as the App draws it (model.ts): what Session Info's `subagentsSection`,
// SubagentLimitStepper.tsx and SubagentsSection.tsx (with ChildSessionRows.tsx's started chats) show,
// as plain rows. The running limit's line first ("Started chats: 8 of 16 at once", − and +, the chats it started and not its subagents), then the running
// subagents and started chats (a nested subagent under its parent), past five a "Show more" row, then
// the ended ones' row ("94 done · 1 failed"), which opens into their lines. The lists, their order and
// their words come from the page's own helpers, so both panels say the same thing.
import type { PaneLanguage, Translate } from "../../i18n";
import { isRepeatedAgentKind } from "../../subagents/agentIdentityModel";
import { agentTone } from "../../subagents/agentTones";
import { nestAgents } from "../../subagents/agentsPillModel";
import { subagentTime } from "../../subagents/subagentGroupModel";
import { subagentProgress } from "../../subagents/subagentProgress";
import { namedAction } from "../../subagents/trayDetail";
import { retrying, type RetryQuiet } from "../../subagents/retryState";
import { canResume, subsessionResumeRow, type ResumeRun } from "../../subagents/resumeState";
import { subagentStateText, subagentStatus, type SubagentStatus } from "../../summary/subagentStatusListModel";
import { orderedSessions, sessionStatus, sessionStateText } from "../childSessionRowsModel";
import type { SubsessionLimits } from "../../model";
import type { StartedSession } from "../../started/startedSessions";
import type { Subagent } from "../../subagents/subagentFold";
import { clampRunning, MAX_RUNNING, slotCounts } from "../../subsessionLimits";
import { SUBAGENTS_SHOWN, subagentCounts } from "../subagentsSectionModel";
import type { NativeInfoActions, NativeInfoButton, NativeInfoRow, NativeInfoSection, NativeInfoTone } from "./model";
import { nativeInfoWave } from "./wave";

export type SubagentsSectionInput = {
  /// The section is unfolded (Session Info's `state.subagents`).
  open: boolean;
  /// The chat's subagents; a workflow Background tasks lists (`workflows`) is left out, as there.
  agents: readonly Subagent[];
  /// Parent harness supplies ordinary child agents that do not name their own.
  harness?: string;
  workflows?: readonly { id: string }[];
  /// The pane language used by the shared progress formatter.
  language?: PaneLanguage;
  waiting: ReadonlySet<string>;
  /// The chats its agent started.
  sessions: readonly StartedSession[];
  /// acpmux's running limit (summary `subsessionLimits`); without it no limit line.
  limits?: SubsessionLimits;
  /// Sets or drops the chat's own limit (Session Info's `setRunningLimit`, already bound to the chat);
  /// without it the limit only reads.
  onSet?: (maxRunning: number | null, from?: number) => Promise<unknown>;
  onOpen?: (id: string) => void;
  /// Resume on a stopped subagent's row (subagents/ResumeControl.tsx): a row button, disabled while
  /// acpmux has it, and a refusal's note after the title. The page keeps each run (`useResumeRuns`).
  resume?: {
    capabilities?: ReadonlySet<string>;
    run: (agent: Subagent) => void;
    shown: (agent: Subagent) => ResumeRun | undefined;
  };
  onOpenSession?: (sessionId: string) => void;
  /// The clock the elapsed times read (the page's `useNow`).
  now: number;
  /// Whether a row's retry has waited out the shared bound (the page's `useConnectionQuietKeys`,
  /// retryState.ts ``retryWords``): until then its line reads running.
  connectionQuiet: RetryQuiet;
  /// Every running line shows, not only the first five; `onShowAll` flips it.
  showAll?: boolean;
  onShowAll?: (showAll: boolean) => void;
  /// The ended lines show under their row; `onEndedOpen` flips it.
  endedOpen?: boolean;
  onEndedOpen?: (open: boolean) => void;
  /// Optional controller step keeps rapid native clicks on the latest optimistic value.
  onStep?: (by: number) => void;
  /// Optimistic limit state owned by the page while acpmux answers a limit change.
  limitState?: "pending" | "failed";
  pendingMax?: number;
};

const TONE: Record<SubagentStatus, NativeInfoTone> = {
  running: "running",
  waiting: "waiting",
  idle: "muted",
  done: "done",
  failed: "failed",
  stopped: "muted",
};

/// The ended list's order: a failed one first, then a stopped one, then the done ones.
const ENDED_RANK: Record<SubagentStatus, number> = { failed: 0, stopped: 1, done: 2, running: 3, waiting: 3, idle: 3 };

/// Session Info's Subagents, or undefined when the chat never had subagents or started chats and
/// nobody set its running limit (Session Info's condition).
export function subagentsSection(
  input: SubagentsSectionInput,
  actions: NativeInfoActions,
  t: Translate,
): NativeInfoSection | undefined {
  const { limits, sessions, waiting } = input;
  let workflowIds: Set<string> | undefined;
  if (input.workflows && input.workflows.length > 0) {
    workflowIds = new Set<string>();
    for (let i = 0; i < input.workflows.length; i += 1) workflowIds.add(input.workflows[i]!.id);
  }
  let agents: readonly Subagent[] = input.agents;
  if (workflowIds) {
    const filtered: Subagent[] = [];
    for (let i = 0; i < input.agents.length; i += 1) {
      const agent = input.agents[i]!;
      if (!workflowIds.has(agent.id)) filtered.push(agent);
    }
    agents = filtered;
  }
  const limitSet = limits?.maxRunningSource !== undefined && limits.maxRunningSource !== "default";
  if (agents.length + sessions.length === 0 && !limitSet) return undefined;
  const rows: NativeInfoRow[] = [];
  if (limits)
    rows.push(limitRow(limits, sessions, input.onSet, actions, t, input.limitState, input.pendingMax, input.onStep));
  type SubagentLine = {
    key: string;
    identity: string;
    agent?: Subagent;
    /// A stopped sub-session's row, for its Resume (resumeState.ts ``subsessionResumeRow``).
    resumeRow?: Subagent;
    name: string;
    detail?: string;
    status: SubagentStatus;
    state: string;
    time?: string;
    task?: string;
    progress?: string;
    kind?: string;
    harness?: string;
    working?: boolean;
    depth: number;
    at: number;
    open?: () => void;
  };
  const live = (status: SubagentStatus) => status === "running" || status === "waiting" || status === "idle";
  // An idle line keeps its place among the live ones but takes no part in the running shimmer.
  const working = (status: SubagentStatus) => status === "running" || status === "waiting";
  const now = input.now;
  const waitsFirst = (a: Subagent, b: Subagent) =>
    Number(subagentStatus(b, waiting) === "waiting") - Number(subagentStatus(a, waiting) === "waiting") ||
    a.startedAt - b.startedAt;
  const agentLine = (agent: Subagent, depth: number): SubagentLine => {
    const status = subagentStatus(agent, waiting, now);
    return {
      key: `agent:${agent.id}`,
      identity: agent.id,
      agent,
      name: agent.name,
      detail: working(status) ? namedAction(t, agent.action, agent.actionShell) : undefined,
      status,
      state: subagentStateText(t, agent, waiting, input.connectionQuiet, now),
      time: subagentTime(agent, input.now),
      progress: subagentProgress(t, input.language ?? "en", agent, { usage: false }).join(" · ") || undefined,
      task: agent.task && agent.task !== agent.name ? agent.task : undefined,
      kind: agent.kind && agent.kind !== agent.name && !isRepeatedAgentKind(agent.kind) ? agent.kind : undefined,
      harness: agent.harness ?? input.harness,
      working: Boolean(retrying(agent)),
      depth,
      at: agent.endedAt ?? agent.startedAt,
      open: input.onOpen && (() => input.onOpen!(agent.id)),
    };
  };
  const sessionLine = (child: StartedSession): SubagentLine => {
    const state = sessionStateText(t, child, input.connectionQuiet);
    return {
      key: `session:${child.sessionId}`,
      identity: child.sessionId,
      name: child.title,
      status: sessionStatus(child),
      state: state.text,
      harness: child.harness,
      working: state.working,
      time: undefined,
      depth: 0,
      at: child.createdAt ?? 0,
      open: input.onOpenSession && (() => input.onOpenSession!(child.sessionId)),
      resumeRow: subsessionResumeRow(child),
    };
  };
  const liveAgents: (typeof agents)[number][] = [];
  const ended: SubagentLine[] = [];
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    if (live(subagentStatus(agent, waiting, now))) liveAgents.push(agent);
    else ended.push(agentLine(agent, 0));
  }
  liveAgents.sort(waitsFirst);
  const nestedAgents = nestAgents(liveAgents);
  const children = orderedSessions(sessions);
  const waitingChildren: SubagentLine[] = [];
  const runningChildren: SubagentLine[] = [];
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    const status = sessionStatus(child);
    if (status === "waiting") waitingChildren.push(sessionLine(child));
    else if (status === "running") runningChildren.push(sessionLine(child));
    else ended.push(sessionLine(child));
  }
  const running: SubagentLine[] = [];
  for (let i = 0; i < waitingChildren.length; i += 1) running.push(waitingChildren[i]!);
  for (let i = 0; i < nestedAgents.length; i += 1) {
    const entry = nestedAgents[i]!;
    running.push(agentLine(entry.agent, entry.depth));
  }
  for (let i = 0; i < runningChildren.length; i += 1) running.push(runningChildren[i]!);
  ended.sort((a, b) => ENDED_RANK[a.status] - ENDED_RANK[b.status] || b.at - a.at);
  const endedCounts = (lines: readonly SubagentLine[]): string => {
    let done = 0;
    let failed = 0;
    let stopped = 0;
    for (let i = 0; i < lines.length; i += 1) {
      const status = lines[i]!.status;
      if (status === "done") done += 1;
      else if (status === "failed") failed += 1;
      else if (status === "stopped") stopped += 1;
    }
    const parts: string[] = [];
    if (done > 0) parts.push(t("summary.subagents.done", { n: done }));
    if (failed > 0) parts.push(t("summary.subagents.failed", { n: failed }));
    if (stopped > 0) parts.push(t("summary.subagents.stopped", { n: stopped }));
    return parts.join(" · ");
  };
  const resume = input.resume;
  const line = (item: SubagentLine, waveIndex?: number): NativeInfoRow => {
    const agent = item.agent ?? item.resumeRow;
    // A stopped one's Resume, as every surface of a stopped helper offers it (Leo, 2026-11-12: "A
    // Resume button in cmux on a stopped helper's row and tab").
    const resumable = resume && agent && canResume(agent, resume.capabilities) ? resume : undefined;
    const run = resumable && agent ? resumable.shown(agent) : undefined;
    return lineRow(item, waveIndex, resumable && agent ? resumeButton(agent, resumable, run) : undefined, run);
  };
  const resumeButton = (
    agent: Subagent,
    on: NonNullable<SubagentsSectionInput["resume"]>,
    run: ResumeRun | undefined,
  ): NativeInfoButton => {
    const button: NativeInfoButton = {
      label: t("subagents.resume"),
      symbol: "arrow.clockwise",
      action: actions.add(`subagents.resume:${agent.id}`, () => on.run(agent)),
    };
    if (run?.busy) button.disabled = true;
    return button;
  };
  const lineRow = (
    item: SubagentLine,
    waveIndex: number | undefined,
    button: NativeInfoButton | undefined,
    run: ResumeRun | undefined,
  ): NativeInfoRow => {
    const trailing = item.time && item.state ? `${item.time} · ${item.state}` : item.time || item.state || "";
    const help = item.kind && item.task ? `${item.kind}\n${item.task}` : item.kind || item.task;
    const row: NativeInfoRow = {
      id: item.key,
      symbol: item.agent ? "bubble.left" : "bubble.left.and.bubble.right",
      title: item.name,
      trailing,
      tone: TONE[item.status],
      identityTone: agentTone(item.identity),
    };
    // A refused Resume says why where the row's detail goes.
    if (run?.key) row.detail = t(run.key);
    else if (item.detail && item.detail !== item.name) row.detail = item.detail;
    if (item.progress) row.progress = item.progress;
    if (item.working) row.working = true;
    if (waveIndex !== undefined) row.wave = nativeInfoWave(waveIndex);
    if (item.depth > 0) row.indent = Math.min(item.depth, 3);
    if (item.open) row.action = actions.add(`subagents.open:${item.key}`, item.open);
    if (help) row.help = help;
    if (item.harness) row.harness = item.harness;
    if (button) row.buttons = [button];
    return row;
  };
  const showAll = input.showAll ?? false;
  const shownCount = showAll ? running.length : Math.min(running.length, SUBAGENTS_SHOWN);
  let waveIndex = 0;
  for (let i = 0; i < shownCount; i += 1) {
    const item = running[i]!;
    const index = working(item.status) ? waveIndex++ : undefined;
    rows.push(line(item, index));
  }
  if (running.length > SUBAGENTS_SHOWN) {
    const onShowAll = input.onShowAll;
    const moreRow: NativeInfoRow = {
      id: "more",
      symbol: showAll ? "chevron.up" : "chevron.down",
      title: showAll
        ? t("sessionInfo.subagents.less")
        : t("sessionInfo.subagents.more", { n: running.length - SUBAGENTS_SHOWN }),
      tone: "muted",
    };
    if (onShowAll) moreRow.action = actions.add("subagents.more", () => onShowAll(!showAll));
    rows.push(moreRow);
  }
  if (ended.length > 0) {
    const endedOpen = input.endedOpen ?? false;
    const onEndedOpen = input.onEndedOpen;
    const endedRow: NativeInfoRow = {
      id: "ended",
      symbol: endedOpen ? "chevron.down" : "chevron.right",
      title: endedCounts(ended),
    };
    if (onEndedOpen) endedRow.action = actions.add("subagents.ended", () => onEndedOpen(!endedOpen));
    rows.push(endedRow);
    if (endedOpen) {
      for (let i = 0; i < ended.length; i += 1) rows.push(line(ended[i]!));
    }
  }
  const meta = subagentCounts(t, agents, waiting, sessions, now);
  const section: NativeInfoSection = {
    id: "subagents",
    group: "running",
    title: t("summary.subagents"),
    open: input.open,
    foldable: true,
    rows,
  };
  if (meta) section.meta = meta;
  return section;
}

/// SubagentLimitStepper's line: "Started chats: 8 of 16 at once", "3 queued" while some wait, Reset when the
/// chat set its own, − and + one lower or higher (named `from` the limit they step).
function limitRow(
  limits: SubsessionLimits,
  sessions: readonly StartedSession[],
  onSet: SubagentsSectionInput["onSet"],
  actions: NativeInfoActions,
  t: Translate,
  state?: "pending" | "failed",
  pendingMax?: number,
  onStep?: (by: number) => void,
): NativeInfoRow {
  const max = pendingMax ?? limits.maxRunning;
  const { running, queued } = slotCounts(limits, sessions);
  const buttons: NativeInfoButton[] = [];
  if (onSet || onStep) {
    if (limits.maxRunningSource === "session" && onSet)
      buttons.push({
        label: t("sessionInfo.subagents.limit.resetLabel"),
        symbol: "arrow.uturn.backward",
        action: actions.add("subagents.limitReset", () => onSet(null)),
      });
    const lower = clampRunning(max - 1);
    const raise = clampRunning(max + 1);
    const lowerAction = onStep ? () => onStep(-1) : onSet ? () => onSet(lower, max) : undefined;
    const raiseAction = onStep ? () => onStep(1) : onSet ? () => onSet(raise, max) : undefined;
    if (lowerAction) {
      const btn: NativeInfoButton = {
        label: t("sessionInfo.subagents.limit.lower", { n: lower }),
        symbol: "minus",
        action: actions.add("subagents.limitLower", lowerAction),
      };
      if (max <= MAX_RUNNING.min) btn.disabled = true;
      buttons.push(btn);
    }
    if (raiseAction) {
      const btn: NativeInfoButton = {
        label: t("sessionInfo.subagents.limit.raise", { n: raise }),
        symbol: "plus",
        action: actions.add("subagents.limitRaise", raiseAction),
      };
      if (max >= MAX_RUNNING.max) btn.disabled = true;
      buttons.push(btn);
    }
  }
  const row: NativeInfoRow = {
    id: "limit",
    symbol: "gauge.with.dots.needle.33percent",
    title: t("sessionInfo.subagents.limit.startedChats", { running, max }),
    trailing: String(max),
  };
  if (state === "failed") row.detail = t("sessionInfo.subagents.limit.refused");
  else if (queued > 0) row.detail = t("sessionInfo.subagents.limit.queued", { n: queued });
  if (buttons.length > 0) row.buttons = buttons;
  return row;
}
