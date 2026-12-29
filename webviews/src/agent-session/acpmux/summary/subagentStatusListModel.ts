import { PrefixFlatCache } from "../conversation/prefixFlatMap";
import type { AcpmuxRow, AcpmuxSnapshot } from "../model";
import { type StringKey, type Translate } from "../i18n";
import { running, STATE_LABEL } from "../subagents/subagentGroupModel";
import { awaitsOwnWork, type Subagent } from "../subagents/subagentFold";
import { IDLE_AFTER_MS } from "../subagents/idle";
import { retrying, retryWords, subagentRetryKey, type RetryQuiet } from "../subagents/retryState";
import { type SubsessionState } from "../subagents/subsessions";

/// What a row says of its subagent: a subagent that asks the user for a permission or an answer
/// is waiting on them, not running; a cancelled (stopped by the person) or disconnected (lost by
/// acpmux) one is stopped: it ended without its result, but did not fail.
/// An idle one runs but has done nothing for a while with no call open (``IDLE_AFTER_MS``): it
/// stopped and waits on background work of its own. Only a caller that passes the clock asks.
export type SubagentStatus = "running" | "waiting" | "idle" | "done" | "failed" | "stopped";

export const STATUS_LABEL: Record<SubagentStatus, StringKey> = {
  running: "subagents.state.running",
  waiting: "subagents.state.waiting",
  idle: "subagents.state.idle",
  done: "subagents.state.completed",
  failed: "subagents.state.failed",
  stopped: "subagents.state.cancelled",
};

export function subagentStatus(agent: Subagent, waiting: ReadonlySet<string>, now?: number): SubagentStatus {
  // Its end was interim: it waits on background work of its own, its report still to come.
  if (awaitsOwnWork(agent)) return waiting.has(agent.id) ? "waiting" : "idle";
  if (running(agent)) {
    if (waiting.has(agent.id)) return "waiting";
    return now !== undefined && isIdle(agent, now) ? "idle" : "running";
  }
  // acpmux waits to retry it (subagents/retryState.ts): it is about to run again.
  if (retrying(agent)) return "running";
  if (agent.state === "completed") return "done";
  return agent.state === "cancelled" || agent.state === "disconnected" ? "stopped" : "failed";
}

/// The label of a subagent's status: a stopped one says how it stopped (Cancelled, Disconnected),
/// as its transcript row does.
/// A running subagent quiet past ``IDLE_AFTER_MS`` with no call open, and not retrying.
export function isIdle(agent: Subagent, now: number): boolean {
  return agent.quietSince !== undefined && !retrying(agent) && now - agent.quietSince >= IDLE_AFTER_MS;
}

export function subagentStatusLabel(agent: Subagent, waiting: ReadonlySet<string>, now?: number): StringKey {
  const status = subagentStatus(agent, waiting, now);
  // One whose end was interim says what it waits on; one only quiet past the window stays Idle.
  if (status === "idle" && awaitsOwnWork(agent)) return "subagents.state.ownWork";
  if (status !== "stopped") return STATUS_LABEL[status];
  return agent.state === "disconnected" ? STATE_LABEL.disconnected : STATE_LABEL.cancelled;
}

/// What a subagent's line says of its state: acpmux's retry once it has waited the shared bound
/// ("Retrying (2/4) after a capacity error", ``retryWords``), else its status's word.
/// `connectionQuiet`: the drawing component's `useConnectionQuietKeys`.
export function subagentStateText(
  t: Translate,
  agent: Subagent,
  waiting: ReadonlySet<string>,
  connectionQuiet: RetryQuiet,
  now?: number,
): string {
  return (
    retryWords(t, retrying(agent), subagentRetryKey(agent), connectionQuiet) ??
    t(subagentStatusLabel(agent, waiting, now))
  );
}

/// The tool calls the chat's open asks are about: the pending permission (`snapshot.permission`),
/// the pending items of permission groups, and permission rows still pending.
export function pendingToolCalls(
  snapshot: Pick<AcpmuxSnapshot, "rows" | "permission" | "permissionGroups">,
): Set<string> {
  const calls = new Set<string>();
  const add = (value: unknown) => {
    if (typeof value === "string" && value) calls.add(value);
  };
  if (snapshot.permission?.pending) add(snapshot.permission.toolCallId);
  for (const group of snapshot.permissionGroups?.groups ?? [])
    for (const item of group.items)
      if (item.state === "pending") {
        const request = item.request as {
          toolCall?: { toolCallId?: unknown };
          subject?: { type?: unknown; toolCall?: { toolCallId?: unknown } };
        };
        add(
          request.toolCall?.toolCallId ??
            (request.subject?.type === "tool_call" ? request.subject.toolCall?.toolCallId : undefined),
        );
      }
  // Only the rows the snapshot changed are read again (prefixFlatMap.ts).
  for (const id of pendingAsks.read(snapshot.rows).items) add(id);
  return calls;
}
const NO_IDS: readonly string[] = [];
const pendingAsks = new PrefixFlatCache<AcpmuxRow, string>((row) =>
  row.kind === "permission" && row.permission?.pending && row.permission.toolCallId
    ? [row.permission.toolCallId]
    : NO_IDS,
);

/// The subagents that wait on the user: an open ask about one of their own tool calls (their
/// view's tool calls).
export function waitingSubagents(
  calls: ReadonlySet<string>,
  views: Record<string, AcpmuxRow[]> | undefined,
): Set<string> {
  const waiting = new Set<string>();
  if (calls.size === 0 || !views) return waiting;
  for (const id in views) {
    if (!Object.hasOwn(views, id)) continue;
    const own = views[id]!;
    let found = false;
    for (let i = 0; i < own.length && !found; i += 1) {
      const items = own[i]!.items;
      if (!items) continue;
      for (let j = 0; j < items.length; j += 1) {
        const tool = items[j]!.tool;
        if (tool && calls.has(tool.id)) {
          found = true;
          break;
        }
      }
    }
    if (found) waiting.add(id);
  }
  return waiting;
}

/// A sub-session's state as a subagent row's status, for the row's dot and the card's counts.
export const SUBSESSION_STATUS: Record<SubsessionState, SubagentStatus> = {
  working: "running",
  input: "waiting",
  failed: "failed",
  done: "done",
};
