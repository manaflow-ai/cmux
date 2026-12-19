// The anchored list's ask for older history: how near the first loaded row the view asks, and when an
// ask is made again. The engine (listEngine.ts) hands it the view after each pass; it reads no DOM.
//
// The rules are the shipped list's (VirtualTranscript.tsx `checkOlder`, `onWheel`):
//   once per page    an ask is good for the first row and the oldest record held; a page moves one
//   ahead of a flick the reach is the fixed viewports, or as far as the reader goes at their speed
//                    while a page is read (conversation/olderAhead.ts), whichever is more
//   again            shortly after a read that brought no page, on the next visit to the top, on a
//                    wheel up at the very top (which scrolls nothing), and when an owner to ask is back

import { OlderAhead } from "../conversation/olderAhead";

/// The view's distance from the first loaded row, in viewports, under which older history is asked
/// for: far enough ahead that the read lands before a reading scroll reaches the top.
export const OLDER_VIEWPORTS = 6;
/// How long after an ask for older history that brought no page it is asked again, in ms.
export const OLDER_RECHECK_MS = 500;

type AskClock = {
  now: () => number;
  frame: (run: () => void) => number;
  timer: (run: () => void, ms: number) => unknown;
  cancelTimer: (id: unknown) => void;
};

/// The view an ask is checked for.
export type OlderView = {
  /// The owner's ask. Undefined: older history cannot load, or nothing is there to ask (a chat not connected).
  ask: ((rising: boolean, fill: boolean) => PromiseLike<unknown> | void) | undefined;
  /// Optional silent prefetch into the client's read-ahead buffer once resting headroom is full
  /// (or to promote an in-flight rest read when upward scroll starts). Does not commit rows.
  warm?: () => void;
  /// How far the view's top lies under the first loaded row's top, in px.
  under: number;
  viewHeight: number;
  /// The loaded rows do not reach the view's top.
  fill: boolean;
  /// What an ask is good for (the first row and the oldest record held): a page that landed moved it.
  key: string;
};

export class OlderAsk {
  /// The key the last ask was made at, and whether its read is still out.
  private asked: string | undefined;
  private busy = false;
  private again: unknown;
  /// The ask's number: a read that settles for another ask (a chat before, an owner that went) tells nothing.
  private serial = 0;
  /// The chat's first frame has painted (`check`), or an ask waits for it.
  private painted = false;
  private waits = false;
  /// The chat's number: a wait for the paint of a chat before is not this one's.
  private chat = 0;
  private readonly ahead = new OlderAhead();
  /// The reader's travel, summed: their speed is read from their own steps, not from the offsets the
  /// engine writes as rows over the view are measured.
  private travel = 0;
  /// Stays true once an upward scroll starts paging older history so a page taking longer than
  /// `SCROLL_GAP_MS` (150 ms) never downgrades continuation asks to 256 KiB rest pages without
  /// `readOlderAhead`. Cleared on downward scroll, leaving the top headroom, or chat switch.
  private activeRising = false;
  /// Key for which `warm` was last nudged, avoiding redundant calls on unchanged headroom.
  private warmedKey: string | undefined;

  /// `recheck`: checks the view as it is now, with no move of the reader's.
  constructor(
    private readonly clock: AskClock,
    private readonly recheck: () => void,
  ) {}

  /// Another chat, or the list is gone: nothing asked or read for the last one applies.
  reset() {
    this.forget();
    this.chat += 1;
    this.painted = false;
    this.waits = false;
    this.travel = 0;
    this.ahead.reset();
  }

  /// The ask out is void: its read tells nothing when it settles, and the next check asks anew.
  private forget() {
    this.serial += 1;
    this.asked = undefined;
    this.busy = false;
    this.activeRising = false;
    this.warmedKey = undefined;
    this.clock.cancelTimer(this.again);
    this.again = undefined;
  }

  /// The reader moved the view by `delta` px.
  scrolled(delta: number) {
    if (delta > 0.5) this.activeRising = false;
    this.travel += delta;
    this.ahead.scrolled(this.travel, this.clock.now());
  }

  /// A wheel up of `pixels` px (0 when not in px), whether it moved the view or not. At the very top
  /// (`atTop`) it moves nothing and no scroll event follows: the page is asked for again, unless a read is out.
  wheeledUp(pixels: number, atTop: boolean) {
    this.ahead.wheeledUp(this.clock.now(), pixels);
    if (pixels > 0) this.activeRising = true;
    if (atTop && !this.busy) this.asked = undefined;
  }

  /// Asks for older history while `view` is near the first loaded row. `byReader`: the reader's own
  /// move started the check. `up`: that move went up.
  check(view: OlderView, byReader: boolean, up: boolean) {
    const ask = view.ask;
    // Nothing to ask: an ask made before is void, so the owner that comes back is asked at once.
    if (!ask) return this.forget();
    const now = this.clock.now();
    if (view.under >= this.ahead.ahead(OLDER_VIEWPORTS * view.viewHeight, view.viewHeight, now)) {
      if (!this.busy) {
        this.asked = undefined;
        if (this.warmedKey !== view.key) {
          this.warmedKey = view.key;
          view.warm?.();
        }
      }
      this.activeRising = false;
      // A chat drawn far from its first row has no ask of its open to hold back: a later one (a jump
      // to a window of the chat) asks at once.
      this.painted = true;
      return;
    }
    // A chat's open reads older history after its newest rows have painted: asked from the open's
    // commit, the page's commit can land before that frame. Rows that do not reach the view's top
    // ask at once, so no blank band waits a frame, and so does the reader's own move.
    if (byReader || view.fill) this.painted = true;
    if (!this.painted) return this.checkAfterPaint();
    const rising = up || this.ahead.rising(now) || this.activeRising;
    if (rising) this.activeRising = true;
    const key = view.key;
    if (this.busy) {
      if (rising) view.warm?.();
      return;
    }
    if (this.asked === key) return;
    this.asked = key;
    this.clock.cancelTimer(this.again);
    this.again = undefined;
    const serial = (this.serial += 1);
    const read = ask(rising, view.fill);
    if (!read || typeof read.then !== "function") return;
    this.busy = true;
    const settled = (landed: boolean) => {
      // Another chat or another ask since: its own read is out.
      if (this.serial !== serial) return;
      if (landed) this.ahead.read(this.clock.now() - now);
      this.busy = false;
      // A page landed (the next check sees another key): the next one is asked for if the view is
      // still near the top. At the very top no scroll comes. No page: asked again shortly.
      this.recheck();
      if (this.asked !== key || this.busy) return;
      this.again = this.clock.timer(() => {
        this.again = undefined;
        if (this.serial !== serial || this.asked !== key) return;
        this.asked = undefined;
        this.recheck();
      }, OLDER_RECHECK_MS);
    };
    read.then(
      () => settled(true),
      () => settled(false),
    );
  }

  /// The check a chat's open held back, once its first frame has painted.
  private checkAfterPaint() {
    if (this.waits) return;
    this.waits = true;
    const chat = this.chat;
    this.clock.frame(() => {
      this.clock.timer(() => {
        // Another chat since, or the list is gone: its own wait.
        if (this.chat !== chat) return;
        this.waits = false;
        this.painted = true;
        this.recheck();
      }, 0);
    });
  }
}
