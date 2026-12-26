import type { TypedFrom } from "@cloud-ts/protocol";

/** How many viewers one terminal remembers. The one that typed longest ago is forgotten first. */
const VIEWERS_MAX = 16;

/**
 * What the viewers of one terminal have typed into it, so that input which arrives twice is typed once. A viewer numbers
 * its input by its place in all it ever typed here (`TypedAt`), and one number is kept for each: how far it has been typed.
 * It lives and dies with the terminal, in the same memory: a paused machine wakes with both as they were.
 */
export class TypedOnce {
  /** By name, the one that typed longest ago first. */
  private upTo = new Map<string, number>();

  /**
   * A viewer that is about to type. Answers how far it has been typed, or null: it says this terminal knows it, and it
   * does not (a new shell, or it was forgotten). It must not type then: it could be the second time.
   */
  open(f: TypedFrom): number | null {
    for (const w of [f.instead, ...(f.also ?? [])]) if (w !== undefined && w !== f.w) this.upTo.delete(w);
    const has = this.upTo.get(f.w);
    if (has === undefined && f.known) return null;
    const at = has ?? f.from;
    this.set(f.w, at);
    return at;
  }

  /** Input of viewer `w` that begins at `at`. `type`: the part to type now, if any. `at`: how far it has been typed. */
  take(w: string, at: number, data: Uint8Array): { type?: Uint8Array; at: number | null } {
    const has = this.upTo.get(w);
    if (has === undefined) return { at: null };
    // Something before it is missing: its viewer sends it all again from `has`.
    if (at > has || at + data.length <= has) return { at: has };
    this.set(w, at + data.length);
    return { type: data.subarray(has - at), at: at + data.length };
  }

  private set(w: string, at: number) {
    this.upTo.delete(w);
    this.upTo.set(w, at);
    if (this.upTo.size > VIEWERS_MAX) this.upTo.delete(this.upTo.keys().next().value!);
  }
}
