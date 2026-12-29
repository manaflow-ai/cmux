// The page's live drafts: at most one running agent turn per conversation, as its
// `conversation-draft` items say (the same rules as CmuxHomeCore's HomeDraftBook, which the
// native Home uses). A turn ends with its `done` item, its posted reply (same author and key) or
// its author's typing off. A draft item of a turn that ended and arrives late is dropped, so a
// posted reply never gets its draft back. View state only: nothing here is stored.
import type { HomeDraftItem, HomeMessage } from "./types";

export interface HomeDraft {
  participant: string;
  turn: string;
  /** The reply so far: the talk segments in order, joined by a blank line. */
  text: string;
}

interface Turn {
  participant: string;
  turn: string;
  segments: Map<number, string>;
  lastSeq: number;
  /** A seq was missed: nothing new shows until the next `fresh` item. */
  gap: boolean;
  maxSegment: number;
  sorted: boolean;
  textDirty: boolean;
  cachedText: string;
}

const ENDED_LIMIT = 256;

export class DraftBook {
  private readonly live = new Map<string, Turn>();
  private readonly ended = new Set<string>();

  /** The visible draft of a conversation, if its turn has talk text. */
  draft(conversation: string): HomeDraft | undefined {
    const turn = this.live.get(conversation);
    if (!turn) return undefined;
    if (turn.textDirty) {
      const size = turn.segments.size;
      if (size === 0) {
        turn.cachedText = "";
      } else if (size === 1) {
        turn.cachedText = turn.segments.values().next().value ?? "";
      } else if (turn.sorted) {
        let out = "";
        let first = true;
        for (const chunk of turn.segments.values()) {
          if (first) {
            out = chunk;
            first = false;
          } else {
            out += `\n\n${chunk}`;
          }
        }
        turn.cachedText = out;
      } else {
        const keys: number[] = [];
        for (const key of turn.segments.keys()) keys.push(key);
        keys.sort((a, b) => a - b);
        let out = turn.segments.get(keys[0]!) ?? "";
        for (let i = 1; i < size; i += 1) {
          out += `\n\n${turn.segments.get(keys[i]!) ?? ""}`;
        }
        turn.cachedText = out;
      }
      turn.textDirty = false;
    }
    return turn.cachedText ? { participant: turn.participant, turn: turn.turn, text: turn.cachedText } : undefined;
  }

  apply(item: HomeDraftItem): void {
    if (this.ended.has(item.turn)) return;
    if (item.done) {
      const turn = this.live.get(item.conversation);
      if (turn && turn.turn === item.turn) {
        this.live.delete(item.conversation);
        this.remember(turn.turn);
      }
      return;
    }
    const current = this.live.get(item.conversation);
    let turn: Turn;
    if (current && current.turn === item.turn) {
      turn = current;
    } else {
      // A new turn replaces the live one: the old turn ended, so its late items stay dropped.
      if (current) this.remember(current.turn);
      turn = {
        participant: item.participant,
        turn: item.turn,
        segments: new Map(),
        lastSeq: 0,
        gap: false,
        maxSegment: -Infinity,
        sorted: true,
        textDirty: false,
        cachedText: "",
      };
      this.live.set(item.conversation, turn);
    }
    const follows = turn.lastSeq !== 0 && item.seq === turn.lastSeq + 1;
    if (item.seq > turn.lastSeq) turn.lastSeq = item.seq;
    if (item.talk) {
      if (item.fresh) {
        turn.gap = false;
        const seg = item.segment;
        if (!turn.segments.has(seg)) {
          if (seg >= turn.maxSegment) turn.maxSegment = seg;
          else turn.sorted = false;
        }
        turn.segments.set(seg, item.text);
        turn.textDirty = true;
      } else if (turn.gap || !follows) {
        turn.gap = true;
      } else {
        const seg = item.segment;
        const existing = turn.segments.get(seg);
        if (existing === undefined) {
          if (seg >= turn.maxSegment) turn.maxSegment = seg;
          else turn.sorted = false;
          turn.segments.set(seg, item.text);
        } else {
          turn.segments.set(seg, existing + item.text);
        }
        turn.textDirty = true;
      }
    }
  }

  /** A message was committed: its draft (same author and key) ends. */
  posted(message: HomeMessage): void {
    const id = message.clientMessageId;
    if (!id) return;
    this.remember(id);
    const turn = this.live.get(message.conversation);
    if (turn && turn.turn === id && turn.participant === message.author) {
      this.live.delete(message.conversation);
      this.remember(turn.turn);
    }
  }

  /** The participant stopped typing: its turn ended. */
  typingOff(conversation: string, participant: string): void {
    const turn = this.live.get(conversation);
    if (turn && turn.participant === participant) {
      this.live.delete(conversation);
      this.remember(turn.turn);
    }
  }

  /** A reconnect or an inbox refetch: running replies are re-sent by the owner if still live. */
  clear(): void {
    this.live.clear();
  }

  private remember(turn: string): void {
    if (this.ended.has(turn)) return;
    this.ended.add(turn);
    if (this.ended.size > ENDED_LIMIT) {
      const oldest = this.ended.values().next().value;
      if (oldest !== undefined) this.ended.delete(oldest);
    }
  }
}
