// What the agent said last in each turn it ended, read from the acpmux log, and whether the chat
// draws it (Leo, 2026-11-12: "I can't see the GUI coordinator talking to me right now ... you should
// be able to detect that the messages aren't coming out from the coordinator"). The log is the
// truth; the drawn rows are the transcript's own reducer (direct.ts) and fold (turns.ts).
import type { EventRecord } from "../eventRecord";
import { replyRowKey } from "../replyRowKey";
import type { AcpmuxRow } from "../model";

/// A turn the agent ended with something to read: its final reply as the log has it.
export type TurnReply = {
  turnId: string;
  /// The turn's `turn_started` and `turn_end` records.
  startSeq: number;
  endSeq: number;
  /// The reply segment's first and last chunk.
  fromSeq: number;
  toSeq: number;
  /// The segment key the row is drawn under (`_meta.acpmux.segment`, else the message id).
  segment: string;
  text: string;
};

type SegmentState = { key: string; from: number; to: number; text: string };

const updateOf = (event: EventRecord): any => event.msg?.params?.update;

function hasNonWhitespace(text: string): boolean {
  for (let i = 0; i < text.length; i += 1) {
    const code = text.charCodeAt(i);
    if (code > 32 && code < 127) return true;
    if (code !== 32 && code !== 9 && code !== 10 && code !== 13) return text.trim().length > 0;
  }
  return false;
}

/// Each turn that ended normally (`end_turn`), with its last reply: the last text segment begun after its last tool call. A turn
/// whose text all came before more work has no final reply here (its notes fold by design).
export function turnReplies(events: readonly EventRecord[]): TurnReply[] {
  const out: TurnReply[] = [];
  let inTurn = false;
  let turnId = "";
  let startSeq = 0;
  let lastCall = -1;
  let firstSeg: SegmentState | undefined;
  let lastSeg: SegmentState | undefined;
  let lastStamped: string | undefined;
  let lastMsgId: string | undefined;
  let segments: Map<string, SegmentState> | undefined;
  let order: SegmentState[] | undefined;
  let hasMulti = false;
  for (let i = 0; i < events.length; i += 1) {
    const event = events[i]!;
    const dir = event.dir;
    if (dir === "mux") {
      const kind = event.kind;
      if (kind === "turn_started") {
        inTurn = true;
        turnId = String(event.msg?.turnId ?? event.seq);
        startSeq = event.seq;
        lastCall = -1;
        firstSeg = undefined;
        lastSeg = undefined;
        lastStamped = undefined;
        lastMsgId = undefined;
        if (hasMulti) {
          segments!.clear();
          order!.length = 0;
          hasMulti = false;
        }
        continue;
      }
      // A page the pane reads holds `turn_result` only (acpmux paging.rs leaves `turn_end` out).
      if (inTurn && (kind === "turn_end" || kind === "turn_result")) {
        if (event.msg?.stopReason === "end_turn" || (kind === "turn_result" && event.msg?.status === "completed")) {
          if (hasMulti) {
            for (let j = order!.length - 1; j >= 0; j -= 1) {
              const seg = order![j]!;
              if (seg.from > lastCall && hasNonWhitespace(seg.text)) {
                out.push({
                  turnId,
                  startSeq,
                  endSeq: event.seq,
                  fromSeq: seg.from,
                  toSeq: seg.to,
                  segment: seg.key,
                  text: seg.text,
                });
                break;
              }
            }
          } else if (firstSeg && firstSeg.from > lastCall && hasNonWhitespace(firstSeg.text)) {
            out.push({
              turnId,
              startSeq,
              endSeq: event.seq,
              fromSeq: firstSeg.from,
              toSeq: firstSeg.to,
              segment: firstSeg.key,
              text: firstSeg.text,
            });
          }
        }
        inTurn = false;
        firstSeg = undefined;
        lastSeg = undefined;
        lastStamped = undefined;
        lastMsgId = undefined;
        if (hasMulti) {
          segments!.clear();
          order!.length = 0;
          hasMulti = false;
        }
      }
      continue;
    }
    if (!inTurn || dir !== "in") continue;
    const kind = event.kind;
    if (kind === "agent_message_chunk") {
      const params = event.msg?.params;
      const acpmuxMeta = params?._meta?.acpmux;
      if (acpmuxMeta?.subagent) continue;
      const update = params?.update;
      const text = typeof update?.content?.text === "string" ? update.content.text : "";
      const rawStamped = acpmuxMeta?.segment;
      const stamped = typeof rawStamped === "string" && rawStamped.length > 0 ? rawStamped : undefined;
      const messageId = typeof update?.messageId === "string" ? update.messageId : undefined;
      if (
        lastSeg !== undefined &&
        (stamped !== undefined || messageId !== undefined) &&
        stamped === lastStamped &&
        messageId === lastMsgId
      ) {
        lastSeg.text += text;
        lastSeg.to = event.seq;
        continue;
      }
      const key = stamped !== undefined ? replyRowKey(stamped, messageId) : String(messageId ?? `seq-${event.seq}`);
      let active: SegmentState;
      if (hasMulti) {
        const seen = segments!.get(key);
        if (seen) {
          seen.text += text;
          seen.to = event.seq;
          active = seen;
        } else {
          active = { key, from: event.seq, to: event.seq, text };
          segments!.set(key, active);
          order!.push(active);
        }
      } else if (firstSeg === undefined) {
        active = { key, from: event.seq, to: event.seq, text };
        firstSeg = active;
      } else if (firstSeg.key === key) {
        firstSeg.text += text;
        firstSeg.to = event.seq;
        active = firstSeg;
      } else {
        active = { key, from: event.seq, to: event.seq, text };
        if (segments === undefined) {
          segments = new Map<string, SegmentState>();
          order = [];
        }
        segments.set(firstSeg.key, firstSeg);
        segments.set(key, active);
        order!.push(firstSeg, active);
        hasMulti = true;
      }
      lastSeg = active;
      lastStamped = stamped;
      lastMsgId = messageId;
      continue;
    }
    if (kind === "tool_call" || updateOf(event)?.sessionUpdate === "tool_call") {
      if (!event.msg?.params?._meta?.acpmux?.subagent) lastCall = event.seq;
    }
  }
  return out;
}

/// The replies among `replies` that `drawn` (the chat's rows as drawn, folds closed) does not show
/// as a row of their own: missing, empty, cut short, or held inside a closed fold.
export function undrawnReplies(replies: readonly TurnReply[], drawn: readonly AcpmuxRow[]): TurnReply[] {
  if (replies.length === 0) return [];
  const shown = new Map<string, string>();
  for (let i = 0; i < drawn.length; i += 1) {
    const row = drawn[i]!;
    if (row.kind === "assistant" && !row.foldedReply && typeof row.text === "string") {
      const prev = shown.get(row.id);
      shown.set(row.id, prev === undefined ? row.text : prev + row.text);
    }
  }
  if (shown.size === 0) return [...replies];
  let texts: Set<string> | undefined;
  const out: TurnReply[] = [];
  for (let i = 0; i < replies.length; i += 1) {
    const reply = replies[i]!;
    const own = shown.get(`assistant-${reply.segment}`);
    if (own !== undefined) {
      if (own !== reply.text && own.trim() !== reply.text.trim()) out.push(reply);
    } else {
      if (texts === undefined) {
        texts = new Set<string>();
        for (const text of shown.values()) texts.add(text.trim());
      }
      if (!texts.has(reply.text.trim())) out.push(reply);
    }
  }
  return out;
}
