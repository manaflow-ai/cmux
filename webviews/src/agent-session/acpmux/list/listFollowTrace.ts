// The anchored list's side of the follow trace (followTrace.ts): what `debug.agent_pane
// action=chat_state` shows of a chat ("does it follow, what stopped it, what armed it") and what the
// browser tests ask, the same on both lists. The engine keeps the state; the trace reads it when
// asked, so a pass tells it nothing. It hears only the turns of following, the reader's inputs and
// the engine's own writes of the offset.
import { editableTarget, wheelScrollsDown } from "../conversation/wheelChain";
import { followTrace, type FollowStop, type FollowView } from "../followTrace";
import type { DragWay } from "./listDrag";

/// The label of an input that scrolls `scroller` itself down ("wheel 40", "keydown End", "pointermove
/// mouse", "touchmove"), as the shipped list names it (VirtualTranscript `readerDownInput`). Undefined
/// for any other input: a sideways wheel, a wheel a scroller inside a row takes, a key in a text field.
export function downInputOf(
  event: Event,
  drag: DragWay | undefined,
  scroller?: HTMLElement | null,
): string | undefined {
  if (event.type === "wheel") {
    const wheel = event as WheelEvent;
    if (wheel.deltaY <= 0 || Math.abs(wheel.deltaY) < Math.abs(wheel.deltaX ?? 0)) return undefined;
    const own = !scroller || typeof wheel.composedPath !== "function" || wheelScrollsDown(wheel, scroller);
    return own ? `wheel ${Math.round(wheel.deltaY)}` : undefined;
  }
  if (event.type === "keydown") {
    const key = event as KeyboardEvent;
    return !key.shiftKey &&
      !editableTarget(key.target) &&
      (key.key === "ArrowDown" ||
        key.key === "PageDown" ||
        key.key === "End" ||
        key.key === " " ||
        key.key === "Spacebar")
      ? `keydown ${key.metaKey ? "Meta+" : ""}${key.key}`
      : undefined;
  }
  if (drag !== "down") return undefined;
  return event.type === "pointermove" ? `pointermove ${(event as PointerEvent).pointerType}` : "touchmove";
}

/// Whether `event` is the reader on the way up: it ends the down input a later arm would name.
function goesUp(event: Event, drag: DragWay | undefined): boolean {
  if (event.type === "wheel") return (event as WheelEvent).deltaY < 0;
  if (event.type === "keydown") {
    const k = (event as KeyboardEvent).key;
    return k === "ArrowUp" || k === "PageUp" || k === "Home";
  }
  return drag === "up";
}

export class ListFollowTrace {
  /// The reader's last input that scrolls down, until one that goes up, and when it came.
  private down: string | undefined;
  private downAt = Number.NEGATIVE_INFINITY;
  /// The reader's input turned following off before its scroll came (`leaving`): that scroll is the stop.
  private owed = false;

  /// `view`: the engine's scroller, content height and whether it follows, read when the trace is asked.
  constructor(private readonly view: () => FollowView) {}

  /// This list is the one the trace shows from now.
  watch() {
    followTrace.watch(this.view);
  }

  stop() {
    followTrace.unwatch(this.view);
    this.down = undefined;
    this.downAt = Number.NEGATIVE_INFINITY;
    this.owed = false;
  }

  /// The reader's input, at `now`. `drag`: the way a pressed move takes the view (listDrag.ts).
  /// `scroller`: the list's scroller, which a wheel down has to scroll itself to count.
  heard(event: Event, drag: DragWay | undefined, now = 0, scroller?: HTMLElement | null) {
    followTrace.input();
    if (goesUp(event, drag)) {
      this.down = undefined;
      this.downAt = Number.NEGATIVE_INFINITY;
      return;
    }
    const down = downInputOf(event, drag, scroller);
    if (down === undefined) return;
    this.down = down;
    this.downAt = now;
  }

  /// Whether the reader gave an input that scrolls down within `within` ms before `now`, with none
  /// that goes up since.
  wentDown(now: number, within: number): boolean {
    return this.down !== undefined && now - this.downAt <= within;
  }

  /// The engine wrote the offset `top`.
  wrote(top: number) {
    followTrace.set(top);
  }

  /// Following turned on by `path` ("reader-scroll", "reader-end", "jump", "send", "end-key", "open",
  /// "session", "fold-close", else "other"), with the view at `top`. The reader's own scroll names
  /// the input that moved it.
  armed(path: string, top: number) {
    const reader = path === "reader-scroll" || path === "reader-end";
    followTrace.armed(path, reader ? (this.down ?? null) : null, top);
    this.owed = false;
    this.watch();
  }

  /// The reader's input (a wheel up, a key up, a drag up) turned following off; its scroll is still to come.
  leaving() {
    this.owed = true;
  }

  /// The reader's scroll, read: a stop when it turned following off (`followed`, then not `follows`),
  /// or is the scroll of the input that did (`leaving`).
  scrolled(followed: boolean, follows: boolean, stop: Omit<FollowStop, "at" | "inputAgoMs" | "setsAgo">) {
    const left = followed || this.owed;
    this.owed = false;
    if (left && !follows) followTrace.stopped(stop);
  }
}
