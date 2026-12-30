// Session Info's Subagents, as Claude Code desktop's session panel lists them: what runs is named,
// one row each, and what ended is one fold. The harness's own subagents and the chats its agent
// started (ChildSessionRows.tsx; a Cloud VM's or another machine's included) share the list. Each
// running one is a lean line of its own (subagents/AgentLine.tsx `lean`): its own toned glyph, its
// name and how long it has run, Waiting ones first; no spinner and no tool name (Lucas, 2026-11-05,
// Session Info lab). Past five, "Show more" opens the rest. The ones that ended fold under one row,
// "94 done · 1 failed", failed first. Every line opens what it names: a subagent's pane or view
// (App.tsx `showSubagent`), a chat beside this one (`chat.offer.open`); its hover card names it and
// says its state and its task. The live counts sit in the section's head (the running ones as their mark
// and number, then "40 done",
// `subagentCountParts`).
import { useState } from "react";
import { useConnectionQuietKeys } from "../../../ui/lasting";
import { useScrollEdges } from "../../../ui/scrollEdges";
import { usePaneLanguage, useT, type Translate } from "../i18n";
import { Icon } from "../icons/Icon";

import type { StartedSession } from "../started/startedSessions";
import { AgentLine } from "../subagents/AgentLine";
import { SubagentCardBody } from "../subagents/SubagentPreview";
import { ResumeControl, type ResumeActions } from "../subagents/ResumeControl";
import { useSenderIconLook } from "../subagents/senderIconLook";
import { useAgentProgress } from "../subagents/agentProgressStore";
import { foreignHarness, isRepeatedAgentKind, SUBAGENT_FALLBACK } from "../subagents/agentIdentityModel";
import { subagentProgress } from "../subagents/subagentProgress";
import { namedAction } from "../subagents/trayDetail";
import { nestAgents } from "../subagents/agentsPillModel";
import { running, subagentTime, useNow } from "../subagents/subagentGroupModel";
import { agentTone } from "../subagents/agentTones";
import type { Subagent } from "../subagents/subagentFold";
import { subsessionResumeRow } from "../subagents/resumeState";
import { retrying } from "../subagents/retryState";
import { subagentStateText, subagentStatus, type SubagentStatus } from "../summary/subagentStatusListModel";
import { orderedSessions, sessionStatus, sessionStateText } from "./childSessionRowsModel";
import "./SubagentsSection.css";
import { heightAbove, useFoldMotion } from "./foldMotion";
import { SessionInfoFold } from "./SessionInfoSection";
import { SUBAGENTS_SHOWN, NO_SESSIONS, subagentCountParts } from "./subagentsSectionModel";
import { CountLine } from "../summary/LiveCount";
import { WindowedRows } from "./WindowedRows";

/// The section head's counts on the clock the lines read, so an idle one leaves "running" in both
/// at once; only this span re-renders on the tick.
function hasRunningAgent(agents: readonly Subagent[]): boolean {
  for (let i = 0; i < agents.length; i += 1) {
    if (running(agents[i]!)) return true;
  }
  return false;
}

export function SubagentCountsMeta({
  agents,
  waiting,
  sessions,
}: {
  agents: readonly Subagent[];
  waiting: ReadonlySet<string>;
  sessions: readonly StartedSession[];
}) {
  const t = useT();
  const now = useNow(hasRunningAgent(agents));
  const parts = subagentCountParts(t, agents, waiting, sessions, now);
  return parts.length > 0 ? (
    <span className="acpmux-session-info-section__value">
      <CountLine parts={parts} />
    </span>
  ) : null;
}

/// "94 done · 1 failed": the ended row's words, the done ones first as Leo asked for them (its
/// list below leads with the failed ones).
const NO_USAGE_OPTS = { usage: false } as const;

function formatEndedCounts(t: Translate, done: number, failed: number, stopped: number): string {
  let out = "";
  if (done > 0) out = t("summary.subagents.done", { n: done });
  if (failed > 0) {
    const label = t("summary.subagents.failed", { n: failed });
    out = out ? `${out} · ${label}` : label;
  }
  if (stopped > 0) {
    const label = t("summary.subagents.stopped", { n: stopped });
    out = out ? `${out} · ${label}` : label;
  }
  return out;
}

/// One line of the list: a subagent or a started chat, as AgentLine draws it.
type Line = {
  key: string;
  identity: string;
  agent?: Subagent;
  /// A stopped sub-session's row, for its Resume (resumeState.ts ``subsessionResumeRow``).
  resumeRow?: Subagent;
  name: string;
  detail?: string;
  /// The kind of agent it is, for the hover card.
  kind?: string;
  progress?: string;
  status: SubagentStatus;
  state: string;
  /// acpmux retries it: its line shows the turning ring (retryState.ts).
  working?: boolean;
  time?: string;
  /// Its whole task, for the hover card.
  task?: string;
  icon: string;
  /// The harness whose mark it draws (the agent's own, else the chat's for its own subagents).
  mark?: string;
  depth: number;
  /// When it ended (or, for a chat, was made): the ended list's order.
  at: number;
  open?: () => void;
};

const live = (status: SubagentStatus) => status === "running" || status === "waiting" || status === "idle";
/// An idle line keeps its place among the live ones but takes no part in the running shimmer.
const working = (status: SubagentStatus) => status === "running" || status === "waiting";
/// The ended list's order: a failed one first, then a stopped one, then the done ones.
const ENDED_RANK: Record<SubagentStatus, number> = { failed: 0, stopped: 1, done: 2, running: 3, waiting: 3, idle: 3 };

function compareEndedLines(a: Line, b: Line): number {
  return ENDED_RANK[a.status] - ENDED_RANK[b.status] || b.at - a.at;
}

function isEndedSorted(lines: readonly Line[]): boolean {
  for (let i = 1; i < lines.length; i += 1) {
    if (compareEndedLines(lines[i - 1]!, lines[i]!) > 0) return false;
  }
  return true;
}

export function SubagentsSection({
  agents,
  waiting,
  onOpen,
  sessions = NO_SESSIONS,
  onOpenSession,
  harness,
  resume,
}: {
  agents: readonly Subagent[];
  /// Resume on a stopped subagent's line (subagents/ResumeControl.tsx), as its end line offers it.
  resume?: ResumeActions;
  waiting: ReadonlySet<string>;
  /// Shows a subagent (App.tsx `showSubagent`); without it a subagent's line opens nothing.
  onOpen?: (id: string) => void;
  /// The chats the agent started, and how one opens.
  sessions?: readonly StartedSession[];
  onOpenSession?: (sessionId: string) => void;
  /// The chat's harness: its own subagents (Claude's Agent calls) draw its mark (Leo, 2026-10-29:
  /// "surely you can just at least say, you know, one of these is Codex, one of these is Claude").
  harness?: string;
}) {
  const t = useT();
  // A retry waits out the shared bound before its line says so (retryState.ts ``retryWords``).
  const connectionQuiet = useConnectionQuietKeys();
  const language = usePaneLanguage();
  const now = useNow(hasRunningAgent(agents));
  const [more, setMore] = useState(false);
  const [endedOpen, setEndedOpen] = useState(false);
  const endedEdges = useScrollEdges();
  // The badge look picks which subagents show their family mark (foreignHarness): read here, so a
  // change of the setting draws them again.
  const senderBadge = useSenderIconLook().badge;
  // Show more grows the running lines in place, and the ended row opens its list, each as one motion
  // with the sections under it and the panel's edge (foldMotion.ts).
  const moreFold = useFoldMotion<HTMLUListElement>(more, (list) => heightAbove(list, list.children[SUBAGENTS_SHOWN]));
  const endedFold = useFoldMotion<HTMLDivElement>(endedOpen, () => 0);
  const { ref: moreFoldRef } = moreFold;
  const { ref: endedFoldRef } = endedFold;
  const agentLine = (agent: Subagent, depth: number, status = subagentStatus(agent, waiting, now)): Line => ({
    key: `agent:${agent.id}`,
    identity: agent.id,
    agent,
    name: agent.name,
    progress: subagentProgress(t, language, agent, NO_USAGE_OPTS).join(" · "),
    // What it does now, while it runs; its kind (Explore, general-purpose) is no subtitle on the
    // line (Leo, 2026-10-31: "a lot of these subtitles are bad"): the hover card keeps it.
    detail: working(status) ? namedAction(t, agent.action, agent.actionShell) : undefined,
    kind: agent.kind && agent.kind !== agent.name && !isRepeatedAgentKind(agent.kind) ? agent.kind : undefined,
    status,
    state: subagentStateText(t, agent, waiting, connectionQuiet, now),
    working: Boolean(retrying(agent)),
    time: subagentTime(agent, now),
    task: agent.task,
    icon: SUBAGENT_FALLBACK,
    // Another family's mark; the chat's own subagents keep their toned sparkle (foreignHarness).
    mark: foreignHarness(agent.harness, harness, senderBadge),
    depth,
    at: agent.endedAt ?? agent.startedAt,
    open: onOpen && (() => onOpen(agent.id)),
  });
  const sessionLine = (child: StartedSession, status: SubagentStatus): Line => {
    const stateInfo = sessionStateText(t, child, connectionQuiet);
    return {
      key: `session:${child.sessionId}`,
      identity: child.sessionId,
      name: child.title,
      status,
      state: stateInfo.text,
      working: stateInfo.working,
      icon: "agent.chat",
      mark: child.harness,
      depth: 0,
      at: child.createdAt ?? 0,
      open: onOpenSession && (() => onOpenSession(child.sessionId)),
      resumeRow: subsessionResumeRow(child),
    };
  };
  // The chats waiting on the person lead, then the running subagents in the tray's order (oldest
  // first, a nested one under its parent; among siblings a waiting one first, so it never leaves its
  // parent), then the running chats.
  const needEndedLines = endedFold.drawn;
  const liveAgents: Subagent[] = [];
  let liveStatuses: Map<Subagent, SubagentStatus> | undefined;
  const endedLines: Line[] = [];
  let endedTotal = 0;
  let endedDone = 0;
  let endedFailed = 0;
  let endedStopped = 0;
  for (let i = 0; i < agents.length; i += 1) {
    const agent = agents[i]!;
    const status = subagentStatus(agent, waiting, now);
    if (live(status)) {
      liveAgents.push(agent);
      if (!liveStatuses) liveStatuses = new Map();
      liveStatuses.set(agent, status);
    } else {
      endedTotal += 1;
      if (status === "done") endedDone += 1;
      else if (status === "failed") endedFailed += 1;
      else if (status === "stopped") endedStopped += 1;
      if (needEndedLines) endedLines.push(agentLine(agent, 0, status));
    }
  }
  if (liveAgents.length > 1 && liveStatuses) {
    const statuses = liveStatuses;
    let liveSorted = true;
    for (let i = 1; i < liveAgents.length; i += 1) {
      const a = liveAgents[i - 1]!;
      const b = liveAgents[i]!;
      const cmp =
        Number(statuses.get(b) === "waiting") - Number(statuses.get(a) === "waiting") || a.startedAt - b.startedAt;
      if (cmp > 0) {
        liveSorted = false;
        break;
      }
    }
    if (!liveSorted) {
      liveAgents.sort(
        (a, b) =>
          Number(statuses.get(b) === "waiting") - Number(statuses.get(a) === "waiting") || a.startedAt - b.startedAt,
      );
    }
  }
  const nestedRunning = nestAgents(liveAgents);
  const children = orderedSessions(sessions);
  const runningLines: Line[] = [];
  const runningSessionLines: Line[] = [];
  for (let i = 0; i < children.length; i += 1) {
    const child = children[i]!;
    const status = sessionStatus(child);
    if (status === "waiting") runningLines.push(sessionLine(child, status));
    else if (status === "running") runningSessionLines.push(sessionLine(child, status));
    else if (!live(status)) {
      endedTotal += 1;
      if (status === "done") endedDone += 1;
      else if (status === "failed") endedFailed += 1;
      else if (status === "stopped") endedStopped += 1;
      if (needEndedLines) endedLines.push(sessionLine(child, status));
    }
  }
  for (let i = 0; i < nestedRunning.length; i += 1) {
    const entry = nestedRunning[i]!;
    runningLines.push(agentLine(entry.agent, entry.depth, liveStatuses?.get(entry.agent)));
  }
  for (let i = 0; i < runningSessionLines.length; i += 1) runningLines.push(runningSessionLines[i]!);
  if (endedLines.length > 1 && !isEndedSorted(endedLines)) endedLines.sort(compareEndedLines);
  const shown =
    moreFold.drawn || runningLines.length <= SUBAGENTS_SHOWN ? runningLines : runningLines.slice(0, SUBAGENTS_SHOWN);
  const line = (item: Line) => lineOf(item, item.agent ?? item.resumeRow);
  // `resumable`: the row a stopped one's Resume reads, a subagent's or a sub-session's.
  const lineOf = (item: Line, resumable: Subagent | undefined) => (
    <li key={item.key}>
      <AgentLine
        lean
        name={item.name}
        status={item.status}
        state={item.state}
        time={item.time}
        icon={item.icon}
        mark={item.mark}
        tone={agentTone(item.identity)}
        depth={item.depth}
        onOpen={item.open}
        card={<AgentCard item={item} />}
        after={resume && resumable && <ResumeControl agent={resumable} actions={resume} />}
      />
    </li>
  );
  return (
    <div className="acpmux-session-info-subagents">
      {runningLines.length > 0 && (
        <ul ref={moreFoldRef} className="acpmux-summary-list acpmux-session-info-subagents__running">
          <WindowedRows items={shown} render={line} />
        </ul>
      )}
      {runningLines.length > SUBAGENTS_SHOWN && (
        <SessionInfoFold
          className="acpmux-session-info-subagents__more"
          open={more}
          onToggle={() => moreFold.toggle(!more, setMore)}
        >
          {more
            ? t("sessionInfo.subagents.less")
            : t("sessionInfo.subagents.more", { n: runningLines.length - SUBAGENTS_SHOWN })}
        </SessionInfoFold>
      )}
      {endedTotal > 0 && (
        <>
          <SessionInfoFold
            className="acpmux-session-info-subagents__ended"
            open={endedOpen}
            onToggle={() => endedFold.toggle(!endedOpen, setEndedOpen)}
          >
            <Icon name="disclosure.collapsed" size={12} />
            {formatEndedCounts(t, endedDone, endedFailed, endedStopped)}
          </SessionInfoFold>
          {endedFold.drawn && (
            <div ref={endedFoldRef} className="acpmux-session-info-fold-box">
              <ul
                ref={endedEdges}
                className="acpmux-summary-list acpmux-session-info-scroll acpmux-session-info-subagents__list ui-scroll-edge-fade"
              >
                <WindowedRows items={endedLines} render={line} />
              </ul>
            </div>
          )}
        </>
      )}
    </div>
  );
}

function AgentCard({ item }: { item: Line }) {
  const progress = useAgentProgress(item.agent) ?? item.progress;
  // The one subagent card (subagents/SubagentPreview.tsx), which a subagent's name chip shows too.
  let state = item.state || "";
  if (item.time) state = state ? `${state} · ${item.time}` : item.time;
  if (item.kind) state = state ? `${state} · ${item.kind}` : item.kind;
  if (progress) state = state ? `${state} · ${progress}` : progress;
  if ((item.status === "running" || item.status === "waiting") && item.detail)
    state = state ? `${state} · ${item.detail}` : item.detail;
  return (
    <SubagentCardBody
      name={item.name}
      status={item.status}
      state={state}
      task={item.task && item.task !== item.name ? item.task : undefined}
    />
  );
}
