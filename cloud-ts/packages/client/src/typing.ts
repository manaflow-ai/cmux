import { TYPED_MS, type TypedAt, type TypedFrom } from "@cloud-ts/protocol";

/** What is kept until it is confirmed. */
export const KEPT_MAX = 1 << 20;
/** On its way at once; the rest follows as the machine confirms. Less than the control plane keeps while a machine wakes. */
const WINDOW = 64 * 1024;
const PIECE = 16 * 1024;
/** As many names as one terminal remembers. */
const NAMES_MAX = 16;
const AGAIN_MS = 2_000;
const AGAIN_MAX_MS = 10_000;

export const TYPING_NOTES = {
  lost: "What you typed last may not have arrived. Check before you type it again.",
  full: "Too much was typed or pasted at once. What came last was not taken.",
  late: "The machine took more than a minute. What was typed meanwhile is not sent.",
};

/** Typed before there was a terminal to type it into. */
export type Early = { data: Uint8Array; typed: number };
/** What of it is still typed: all, or nothing once the first of it is too old (the end without its start could be another command). */
export const stillTyped = (early: Early[], now = Date.now()): Early[] => (early.length && now - early[0]!.typed > TYPED_MS ? [] : early);

type Kept = { at: number; data: Uint8Array; typed: number };

/**
 * What one viewer types into a terminal, kept until the machine has confirmed it and sent again until then, so that a
 * connection which dies under a keystroke neither loses it nor types it twice (`TypedAt`). Kept in memory only, and in
 * nothing this says: it may be a password.
 */
export class Typing {
  private w: string = crypto.randomUUID();
  /** The names before this one that the machine may still type for, newest first: it has not answered since. */
  private replaced: string[] = [];
  /** The machine has answered under this name. */
  private met = false;
  /** Asked for again because the machine had not heard of this name: its answer is on the way. */
  private asking = false;
  private kept: Kept[] = [];
  /** Places in all that was typed: confirmed, sent on this connection, ever sent, and the next one. */
  private confirmed = 0;
  private sent = 0;
  private everSent = 0;
  private end = 0;
  private lastWord = 0;
  private again = AGAIN_MS;
  private full = false;

  constructor(
    private readonly h: {
      /** Sends a piece. False: there is no connection, `opened` comes with the next one. */
      send(data: Uint8Array, typed: TypedAt): boolean;
      /** Opens the terminal again (with `from`): this viewer has a new name. */
      reopen(): void;
      note(text: string): void;
    },
    private readonly now: () => number = Date.now,
  ) {}

  get unconfirmed(): number {
    return this.end - this.confirmed;
  }

  /** Goes with every open of the terminal. */
  get from(): TypedFrom {
    const [instead, ...also] = this.replaced;
    return { w: this.w, from: this.confirmed, ...(this.met ? { known: true } : {}), ...(instead ? { instead } : {}), ...(also.length ? { also } : {}) };
  }

  /** `typed`: when it was, if it waited before this. */
  type(data: Uint8Array, typed = this.now()) {
    if (!data.length) return;
    // After something that was not taken nothing is, until the rest has arrived: a hole would be worse than the end.
    if (this.full || this.unconfirmed + data.length > KEPT_MAX) {
      if (!this.full) this.h.note(TYPING_NOTES.full);
      this.full = this.unconfirmed > 0;
      return;
    }
    if (!this.unconfirmed) this.lastWord = this.now();
    for (let i = 0; i < data.length; i += PIECE) {
      const piece = data.slice(i, i + PIECE);
      this.kept.push({ at: this.end, data: piece, typed });
      this.end += piece.length;
    }
    this.pump();
  }

  /** The terminal was opened (again), and the machine says how far it has typed for `from`: the rest goes now. */
  opened(at: number | null) {
    if (at === null && !this.met) return this.unheard();
    if (at === null || at < this.confirmed) return this.giveUp();
    this.heard(at);
    this.sent = this.confirmed;
    this.pump();
  }

  /** The machine's word on input of `w` (unset: of this viewer's channel). */
  typed(at: number | null, w = this.w) {
    if (w !== this.w) return;
    if (at === null && !this.met) return this.unheard();
    // It does not know this viewer, or knows less than it had confirmed: another shell, or the state of an earlier moment.
    if (at === null || at < this.confirmed) return this.giveUp();
    this.heard(at);
    this.pump();
  }

  /** The open that says this name was lost on its way, so nothing of it has been typed: it is said again, and all of it goes. */
  private unheard() {
    this.sent = this.confirmed;
    if (this.asking) return;
    this.asking = true;
    this.h.reopen();
  }

  private heard(at: number) {
    this.met = true;
    this.replaced = [];
    this.asking = false;
    if (at <= this.confirmed) return;
    this.confirmed = Math.min(at, this.end);
    this.sent = Math.max(this.sent, this.confirmed);
    while (this.kept.length && this.kept[0]!.at + this.kept[0]!.data.length <= this.confirmed) this.kept.shift();
    this.lastWord = this.now();
    this.again = AGAIN_MS;
    if (!this.unconfirmed) this.full = false;
  }

  /** Twice a second or so while something is unconfirmed. */
  tick() {
    const first = this.kept[0];
    if (!first) return;
    if (this.now() - first.typed > TYPED_MS) return this.giveUp();
    if (this.now() - this.lastWord < this.again) return;
    this.lastWord = this.now();
    this.again = Math.min(this.again * 2, AGAIN_MAX_MS);
    this.asking = false;
    this.sent = this.confirmed;
    this.pump();
  }

  private pump() {
    // A reconnect or a late ACK can release input before an overdue timer runs.
    if (this.kept.length && this.now() - this.kept[0]!.typed > TYPED_MS) return this.giveUp();
    for (const k of this.kept) {
      if (k.at + k.data.length <= this.sent) continue;
      if (k.at - this.confirmed >= WINDOW) return;
      if (!this.h.send(k.data, { w: this.w, at: k.at, age: Math.max(0, this.now() - k.typed), ...(k.at < this.everSent ? { again: true } : {}) })) return;
      this.sent = k.at + k.data.length;
      this.everSent = Math.max(this.everSent, this.sent);
    }
  }

  /**
   * What is unconfirmed is not sent any more, and what of it still arrives is not typed: a new name, which says which
   * one it replaces. Places go on from where they were, so a late piece never looks like a new one.
   */
  private giveUp() {
    this.restart();
    this.h.reopen();
  }

  /** Another terminal from here on: as `giveUp`, for one who opens it himself. */
  restart() {
    const lost = this.kept.length > 0;
    this.kept = [];
    this.replaced = [this.w, ...this.replaced].slice(0, NAMES_MAX);
    this.w = crypto.randomUUID();
    this.met = false;
    this.asking = false;
    this.full = false;
    this.confirmed = this.sent = this.everSent = this.end;
    this.again = AGAIN_MS;
    if (lost) this.h.note(TYPING_NOTES.lost);
  }
}
