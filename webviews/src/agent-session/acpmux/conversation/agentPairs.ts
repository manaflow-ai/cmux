// acpmux's agent pair guard (cmux-tui/crates/acpmux/src/hub/agent_pairs.rs) pauses two agent
// chats that keep messaging each other without progress. Each chat's transcript gets mux records:
//   agent_pair_paused   {peer, peerName, reason, count, windowSecs, promptId, error, resume}:
//                       reason alternating, repeating, cap (more than `count` within
//                       `windowSecs`) or release_failed (a held message failed after a resume;
//                       with `error`, without `count`); in both chats
//   agent_pair_held     {from, fromName, to, promptId, text, ...}: a message to this chat held
//                       while paused (only the receiver's transcript); a resend logs it again
//   agent_pair_resumed  {peer, by: request|person, delivered}: in both chats
//   agent_pair_released {promptId, peer}: a held message delivered (the receiver's)
//   agent_pair_dropped  {promptId, peer, error}: one acpmux gave up on (both chats)
// A pause is one row (AgentPairNote.tsx). It keeps the messages still held, once each by prompt
// id, counts the released and dropped ones, and collapses once the pair resumes. A re-pause with
// the same peer is a row of its own that takes over what the row before it still held, so a
// reload, which replays the same records, draws the same rows. A held message is never a prompt
// row: it reaches the chat as a prompt only when acpmux delivers it.
import type { AcpmuxAgentPair, AcpmuxRow } from "../model";

export const AGENT_PAIR_ROW = "agentPair";

type PairRecord = { seq: number; at: number; kind: string; msg: Record<string, unknown> };
type Reason = AcpmuxAgentPair["reason"];

const str = (value: unknown): string | undefined => (typeof value === "string" && value ? value : undefined);
const num = (value: unknown): number | undefined =>
  typeof value === "number" && Number.isFinite(value) && value >= 0 ? value : undefined;

function parseReason(value: unknown): Reason {
  return value === "alternating" || value === "repeating" || value === "cap" || value === "release_failed"
    ? value
    : "alternating";
}

function hasHeldPrompt(held: readonly { promptId: string }[], promptId: string | undefined): boolean {
  for (let i = 0; i < held.length; i += 1) {
    if (held[i]!.promptId === promptId) return true;
  }
  return false;
}

/// The newest pause with `peer`, resumed or not.
function newest(rows: ReadonlyMap<string, AcpmuxRow>, peer: string): AcpmuxRow | undefined {
  let found: AcpmuxRow | undefined;
  for (const row of rows.values()) {
    if (row.kind === AGENT_PAIR_ROW && row.agentPair?.peer === peer) found = row;
  }
  return found;
}

/// The newest row with `peer` that still holds `promptId`.
/// Single-pass lookup for both the newest pause with `peer` and the newest row holding `promptId`.
function findPairRows(
  rows: ReadonlyMap<string, AcpmuxRow>,
  peer: string,
  promptId: string | undefined,
): { latest: AcpmuxRow | undefined; heldRow: AcpmuxRow | undefined } {
  let latest: AcpmuxRow | undefined;
  let heldRow: AcpmuxRow | undefined;
  for (const row of rows.values()) {
    if (row.kind !== AGENT_PAIR_ROW) continue;
    const pair = row.agentPair;
    if (!pair || pair.peer !== peer) continue;
    latest = row;
    if (pair.held.length > 0 && hasHeldPrompt(pair.held, promptId)) heldRow = row;
  }
  return { latest, heldRow };
}

function update(rows: Map<string, AcpmuxRow>, row: AcpmuxRow, pair: Partial<AcpmuxAgentPair>): void {
  rows.set(row.id, { ...row, version: row.version + 1, agentPair: { ...row.agentPair!, ...pair } });
}

/// The pause's own fields from its record.
function pauseOf(msg: Record<string, unknown>, peer: string) {
  const reason = parseReason(msg.reason);
  const windowSecs = num(msg.windowSecs);
  const error = str(msg.error);
  const out: {
    peer: string;
    peerName: string;
    reason: Reason;
    count: number;
    windowSecs?: number;
    error?: string;
  } = {
    peer,
    peerName: str(msg.peerName) ?? "",
    reason,
    count: num(msg.count) ?? 0,
  };
  if (windowSecs !== undefined) out.windowSecs = windowSecs;
  if (error) out.error = error;
  return out;
}

/// A released or dropped message: off the row that holds it, counted on it (or, when this chat
/// never held it, as the other chat's records say, on the newest row with that peer).
function settle(rows: Map<string, AcpmuxRow>, peer: string, promptId: string | undefined, how: "released" | "dropped") {
  const { latest, heldRow } = findPairRows(rows, peer, promptId);
  const row = heldRow ?? latest;
  if (!row) return;
  const pair = row.agentPair!;
  let held = pair.held;
  if (heldRow !== undefined) {
    const nextHeld: AcpmuxAgentPair["held"] = [];
    for (let i = 0; i < held.length; i += 1) {
      const item = held[i]!;
      if (item.promptId !== promptId) nextHeld.push(item);
    }
    held = nextHeld;
  }
  update(rows, row, {
    held,
    [how]: pair[how] + 1,
  });
}

/// Applies an agent pair record to `rows`; false for any other record (or a malformed one).
export function reduceAgentPair(rows: Map<string, AcpmuxRow>, event: PairRecord): boolean {
  switch (event.kind) {
    case "agent_pair_paused": {
      const msg = event.msg;
      if (!msg) return true;
      const peer = str(msg.peer);
      if (!peer) return true;
      const before = newest(rows, peer);
      // Paused again before it resumed: the same row, with the newer reason.
      if (before && !before.agentPair!.resumed) {
        const { error: _error, windowSecs: _window, ...kept } = before.agentPair!;
        rows.set(before.id, {
          ...before,
          version: before.version + 1,
          agentPair: { ...kept, ...pauseOf(msg, peer) },
        });
        return true;
      }
      const id = `agent-pair-${event.seq}`;
      // What the pause before still held moves to this one.
      const carried = before?.agentPair!.held ?? [];
      if (before && carried.length) update(rows, before, { held: [] });
      rows.set(id, {
        id,
        version: 1,
        at: event.at,
        seq: event.seq,
        kind: AGENT_PAIR_ROW,
        agentPair: { ...pauseOf(msg, peer), held: carried, released: 0, dropped: 0 },
      });
      return true;
    }
    case "agent_pair_held": {
      const msg = event.msg;
      if (!msg) return true;
      const from = str(msg.from);
      const promptId = str(msg.promptId);
      if (!from || !promptId) return true;
      const { latest: row, heldRow } = findPairRows(rows, from, promptId);
      // A resend logs the same message again.
      if (!row || heldRow) return true;
      update(rows, row, { held: [...row.agentPair!.held, { promptId, text: str(msg.text) ?? "" }] });
      return true;
    }
    case "agent_pair_resumed": {
      const msg = event.msg;
      if (!msg) return true;
      const peer = str(msg.peer);
      const row = peer ? newest(rows, peer) : undefined;
      if (row && !row.agentPair!.resumed) update(rows, row, { resumed: true });
      return true;
    }
    case "agent_pair_released":
    case "agent_pair_dropped": {
      const msg = event.msg;
      if (!msg) return true;
      const peer = str(msg.peer);
      if (peer) settle(rows, peer, str(msg.promptId), event.kind === "agent_pair_released" ? "released" : "dropped");
      return true;
    }
    default:
      return false;
  }
}
