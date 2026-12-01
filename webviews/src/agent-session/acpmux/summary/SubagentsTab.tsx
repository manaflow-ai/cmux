// The summary card's Subagents tab (cx-x62ev, after the ChatGPT desktop app's right pane): the
// chat's subagents, nested ones included, under "Active · N" (or "No active subagents") and
// "Done · N", newest first. Each is the transcript's own subagent row (SubagentListRow), so it has
// the same avatar and state as in the chat; a row shows that subagent (`onOpen`): in a pane of its
// own beside the chat, or in this pane when none opens. The chats the agent started (`sessions`,
// session-info/ChildSessionRows.tsx) follow the subagents in each list, a waiting or running one under
// Active and the rest under Done; a row opens that chat (`onOpenSession`).
import React, { memo } from "react";
import { useT } from "../i18n";
import { ChildSessionRows } from "../session-info/ChildSessionRows";
import { WindowedRows } from "../session-info/WindowedRows";
import { sessionStatus } from "../session-info/childSessionRowsModel";
import type { AcpmuxRow } from "../model";
import type { StartedSession } from "../started/startedSessions";
import { SubagentListRow } from "../subagents/SubagentGroup";
import { SubagentPaneContext } from "../subagents/subagentGroupModel";
import { TurnActionsContext } from "../conversation/turnActions";
import type { ResumeActions } from "../subagents/ResumeControl";
import type { Subagent } from "../subagents/subagentFold";
import { SUBAGENT_ROW } from "../subagents/subagentRows";
import { sameSubagentLook } from "../subagents/subagentLook";
import { subagentStatus } from "./subagentStatusListModel";

type RowPlace = "only" | "first" | "middle" | "last";

/// One subagent as SubagentListRow draws it, with its place in its list (`status`). It draws again
/// only when its place or a drawn field changes (subagentLook.ts: every snapshot is new objects), so
/// one agent's change draws that agent's row alone. No ref is read while rendering, so the React
/// Compiler compiles the list. A list item of its own, so the list draws only the rows near the view
/// (WindowedRows).
const SummarySubagentRow = memo(
  function SummarySubagentRow({ agent, status }: { agent: Subagent; status: RowPlace }) {
    const row: AcpmuxRow = {
      id: `summary-subagent:${agent.id}`,
      version: 1,
      at: agent.startedAt,
      kind: SUBAGENT_ROW,
      subagents: [agent],
      status,
    };
    return (
      <li>
        <SubagentListRow row={row} />
      </li>
    );
  },
  (was, now) => was.status === now.status && sameSubagentLook(was.agent, now.agent),
);

function rowPlace(index: number, count: number): RowPlace {
  return count === 1 ? "only" : index === 0 ? "first" : index === count - 1 ? "last" : "middle";
}

const NO_SESSIONS: readonly StartedSession[] = [];

function List({
  title,
  agents,
  sessions,
  onOpenSession,
}: {
  title: string;
  agents: readonly Subagent[];
  sessions: readonly StartedSession[];
  onOpenSession?: (sessionId: string) => void;
}) {
  return (
    <section className="acpmux-summary-section" aria-label={title}>
      <h3 className="acpmux-summary-title">{title}</h3>
      {agents.length > 0 && (
        <ul className="acpmux-summary-list acpmux-summary-subagent-rows">
          <WindowedRows
            items={agents}
            render={(agent, index) => (
              <SummarySubagentRow key={agent.id} agent={agent} status={rowPlace(index, agents.length)} />
            )}
          />
        </ul>
      )}
      {sessions.length > 0 && (
        <ul className="acpmux-summary-list">
          <ChildSessionRows sessions={sessions} onOpen={onOpenSession} />
        </ul>
      )}
    </section>
  );
}

const NO_RESUME: ResumeActions = {};

export function SubagentsTab({
  agents,
  waiting,
  onOpen,
  resume = NO_RESUME,
  sessions = NO_SESSIONS,
  onOpenSession,
}: {
  agents: readonly Subagent[];
  waiting: ReadonlySet<string>;
  onOpen: (id: string) => void;
  /// Resume on a stopped subagent's row (subagents/ResumeControl.tsx). The card is outside the
  /// transcript's TurnActionsContext: its rows (SubagentListRow) read it from this one, which holds
  /// Resume alone.
  resume?: ResumeActions;
  sessions?: readonly StartedSession[];
  onOpenSession?: (sessionId: string) => void;
}) {
  const t = useT();
  const newest = [...agents].sort((a, b) => b.startedAt - a.startedAt);
  const active = newest.filter((agent) => {
    const status = subagentStatus(agent, waiting);
    return status === "running" || status === "waiting";
  });
  const activeSet = new Set(active);
  const done = newest.filter((agent) => !activeSet.has(agent));
  const liveSessions = sessions.filter((child) => {
    const status = sessionStatus(child);
    return status === "running" || status === "waiting";
  });
  const liveSet = new Set(liveSessions);
  const endedSessions = sessions.filter((child) => !liveSet.has(child));
  const activeCount = active.length + liveSessions.length;
  const doneCount = done.length + endedSessions.length;
  return (
    <TurnActionsContext.Provider value={resume}>
      <SubagentPaneContext.Provider value={onOpen}>
        {activeCount > 0 ? (
          <List
            title={t("summary.subagents.active", { n: activeCount })}
            agents={active}
            sessions={liveSessions}
            onOpenSession={onOpenSession}
          />
        ) : (
          <section className="acpmux-summary-section" aria-label={t("summary.subagents.noneActive")}>
            <h3 className="acpmux-summary-title">{t("summary.subagents.noneActive")}</h3>
          </section>
        )}
        {doneCount > 0 && (
          <List
            title={t("summary.subagents.ended", { n: doneCount })}
            agents={done}
            sessions={endedSessions}
            onOpenSession={onOpenSession}
          />
        )}
      </SubagentPaneContext.Provider>
    </TurnActionsContext.Provider>
  );
}
