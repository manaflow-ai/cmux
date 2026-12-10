// A press holds a followed view still: while the reader presses on the rows (a click on text, the
// start of a selection, the scrollbar's thumb), and for as long as an input holds after its release,
// the view stays where it is and the reply streams on under it. Written to the end at each chunk, the
// text went away under the pointer before the reader could select it.
//
// The rule and its time are the shipped list's (VirtualTranscript.tsx `followDeferred`,
// conversation/userScroll.ts `isHeld` and `USER_SCROLL_INTENT_MS`): the hold lasts from the press
// until the reader's input has been quiet for that time, and an explicit move to the latest row (Jump
// to latest, a send, a wheel or a key down, the reader's scroll that reaches the end) follows through
// it until the reader's next input. The engine (listEngine.ts) asks here where a followed
// view goes, and stays the only writer of the offset.

import { userScrollIntent } from "../conversation/userScroll";

/// The inputs that start a press. The scroller's intent tells none for a press on a control (a click).
const PRESS_START = new Set(["pointerdown", "touchstart"]);

export class PressHold {
  /// A press was heard, and the reader's input has not been quiet since.
  private since = false;
  /// An explicit move to the latest row made since: true until the reader's next input.
  private asked: (() => boolean) | undefined;

  /// The reader's input, as the scroller's intent tells it (a move of the page's own has no event).
  heard(event: Event | undefined) {
    if (event && PRESS_START.has(event.type)) this.since = true;
  }

  /// An explicit move to the latest row: the view follows through a press's hold from here, until
  /// the reader's next input.
  follow(scroller: HTMLElement) {
    this.asked = userScrollIntent(scroller).request();
  }

  /// Whether a press holds a followed view of `scroller` still now. Reads only.
  holds(scroller: HTMLElement): boolean {
    if (!this.since || this.asked?.()) return false;
    const intent = userScrollIntent(scroller);
    return intent.isPressed() || intent.isHeld();
  }

  /// The reader's input went quiet. Returns whether a press was part of it: its hold is over, and a
  /// followed view goes to the end the reply reached meanwhile.
  quiet(): boolean {
    const since = this.since;
    this.since = false;
    return since;
  }
}
