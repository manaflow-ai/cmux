// The anchored list's side of the follow trace (followTrace.ts): what `debug.agent_pane
// action=chat_state` shows of a chat ("does it follow, what stopped it, what armed it") and what the
// browser tests ask, the same on both lists. The engine keeps the state; the trace reads it when
// asked, so a pass tells it nothing. It hears only the turns of following, the reader's inputs and
// the engine's own writes of the offset.
import { followTrace, type FollowStop, type FollowView } from "../followTrace";
import type { DragWay } from "./listDrag";

/// The label of an input that scrolls down ("wheel 40", "keydown End", "pointermove mouse",
/// "touchmove"), as the shipped list names it. Undefined for any other input.
export function downInputOf(event: Event, drag: DragWay | undefined): string | undefined {
  if (event.type === "wheel") {
    const wheel = event as WheelEvent;
    return wheel.deltaY > 0 ? `wheel ${Math.round(wheel.deltaY)}` : undefined;
  }
  if (event.type === "keydown") {
    const key = event as KeyboardEvent;
    return !key.shiftKey && ["ArrowDown", "PageDown", "End", " ", "Spacebar"].includes(key.key)
      ? `keydown ${key.metaKey ? "Meta+" : ""}${key.key}`
      : undefined;
  }
  if (drag !== "down") return undefined;
  return event.type === "pointermove" ? `pointermove ${(event as PointerEvent).pointerType}` : "touchmove";
}

/// Whether `event` is the reader on the way up: it ends the down input a later arm would name.
function goesUp(event: Event, drag: DragWay | undefined): boolean {
  if (event.type === "wheel") return (event as WheelEvent).deltaY < 0;
  if (event.type === "keydown") return ["ArrowUp", "PageUp", "Home"].includes((event as KeyboardEvent).key);
  return drag === "up";
}

export class ListFollowTrace {
  /// The reader's last input that scrolls down, until one that goes up.
  private down: string | undefined;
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
    this.owed = false;
  }

  /// The reader's input. `drag`: the way a pressed move takes the view (listDrag.ts).
  heard(event: Event, drag: DragWay | undefined) {
    followTrace.input();
    if (goesUp(event, drag)) this.down = undefined;
    else this.down = downInputOf(event, drag) ?? this.down;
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
