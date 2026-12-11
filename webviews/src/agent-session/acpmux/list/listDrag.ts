// Which way a pressed drag takes the view, heard from the press and its moves before any scroll
// event comes: the browser sends the input first, and a reply's chunk that commits in between must
// not put a view the reader is taking up back at the end (the shipped list's rule,
// VirtualTranscript.tsx `reader`: "the browser can deliver input before its scroll event").
//
// A mouse dragged up takes the view up (the scrollbar's thumb). A finger drawn down the page does
// too: the page follows the finger. The other way takes the view down.

export type DragWay = "up" | "down";

export class DragTrack {
  private pointerY: number | undefined;
  private touchY: number | undefined;

  /// The way `event` takes the view, when it is a move of a press heard before. Each press and move
  /// is kept as the place the next move is read against.
  heard(event: Event): DragWay | undefined {
    if (event.type === "pointerdown") {
      this.pointerY = (event as PointerEvent).clientY;
      return undefined;
    }
    if (event.type === "pointermove") {
      const pointer = event as PointerEvent;
      const from = this.pointerY;
      this.pointerY = pointer.clientY;
      if (from === undefined || pointer.clientY === from) return undefined;
      const fingerDown = pointer.clientY > from;
      return (pointer.pointerType === "touch") === fingerDown ? "up" : "down";
    }
    if (event.type === "touchstart" || event.type === "touchmove") {
      const y = (event as TouchEvent).touches?.[0]?.clientY;
      const from = this.touchY;
      this.touchY = y;
      if (event.type === "touchstart" || y === undefined || from === undefined || y === from) return undefined;
      return y > from ? "up" : "down";
    }
    return undefined;
  }
}
