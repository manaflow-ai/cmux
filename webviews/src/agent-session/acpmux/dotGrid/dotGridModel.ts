// The agent dot grid's model: one dot per listed chat, its state from the same rule as the sidebar's
// row mark (sessionMark, from acpmux's `indicator`, which the daemon decides). No state of its own.
import { listed, sessionMark, sessionTitle, type AcpmuxSessionEntry, type SessionMark } from "../sessionList";
import type { StringKey } from "../i18n";

export type DotState = "running" | "approval" | "done" | "error" | "idle";

/** Legend order: what needs the person first, then what is going on. */
export const DOT_STATES: readonly DotState[] = ["approval", "error", "running", "done", "idle"];

export const DOT_LABELS = {
  running: "dotGrid.running",
  approval: "dotGrid.approval",
  done: "dotGrid.done",
  error: "dotGrid.error",
  idle: "dotGrid.idle",
} as const satisfies Record<DotState, StringKey>;

export type AgentDot = { sessionId: string; title: string; state: DotState };

function markToDotState(mark: SessionMark): DotState {
  switch (mark) {
    case "running":
      return "running";
    case "input":
      return "approval";
    case "error":
      return "error";
    case "unread":
      return "done";
    default:
      return "idle";
  }
}

/** A chat's dot: done stays marked until the person opens the chat, as the sidebar's mark does. */
export function dotState(session: AcpmuxSessionEntry): DotState {
  return markToDotState(sessionMark(session, false));
}

/** The listed chats as dots, in the order the list gives them, so a dot keeps its place when its
 *  state changes. A subagent chat folded under its listed parent gets no dot of its own, by the
 *  rule the sidebar and the Home lists share (withoutChildren): one that waits on the person still does. */
export function agentDots(sessions: readonly AcpmuxSessionEntry[], title = sessionTitle): AgentDot[] {
  const len = sessions.length;
  if (len === 0) return [];

  let hasSpawned = false;
  for (let i = 0; i < len; i += 1) {
    if (sessions[i]!.spawnedBy) {
      hasSpawned = true;
      break;
    }
  }

  let parents: Set<string> | undefined;
  if (hasSpawned) {
    parents = new Set<string>();
    for (let i = 0; i < len; i += 1) {
      const session = sessions[i]!;
      if (!session.spawnedBy && listed(session)) parents.add(session.sessionId);
    }
  }

  const dots: AgentDot[] = [];
  const seen = len > 1 ? new Set<string>() : undefined;
  for (let i = 0; i < len; i += 1) {
    const session = sessions[i]!;
    const id = session.sessionId;
    if (parents) {
      if (!session.spawnedBy) {
        if (!parents.has(id)) continue;
      } else if (!listed(session)) {
        continue;
      }
    } else if (!listed(session)) {
      continue;
    }
    const mark = sessionMark(session, false);
    if (parents && session.spawnedBy && parents.has(session.spawnedBy) && mark !== "input") {
      const needsPerson =
        session.indicator !== "lost" &&
        ((session.pendingPermissions ?? 0) > 0 || session.waitingOn !== undefined || session.status === "waiting");
      if (!needsPerson) continue;
    }
    if (seen) {
      if (seen.has(id)) continue;
      seen.add(id);
    }
    dots.push({ sessionId: id, title: title(session), state: markToDotState(mark) });
  }
  return dots;
}

/** How many dots are in each state, for the grid's accessible summary and the legend. */
export function dotCounts(dots: readonly AgentDot[]): Record<DotState, number> {
  const counts: Record<DotState, number> = { running: 0, approval: 0, done: 0, error: 0, idle: 0 };
  for (let i = 0; i < dots.length; i += 1) counts[dots[i]!.state] += 1;
  return counts;
}
