// Leo 2026-11-30: "me scrolling through teh scroll rail and hovering shouldnt be lagging so hard",
// "we should be able to get a smooth 120hz even when the app is under heavy load".
//
// threadMinimap/listOrigin.ts in jsdom with the list's box stubbed: the rail is sticky at the top of
// the transcript scroller, which scrolls every frame while a reply streams. That scroll keeps the
// cached origin (no layout read on the next hover move) and measures it again after the frame, so a
// box not yet stuck is right one frame later. Any other scroll around the list, its own scroll, and a
// transcript scroll with no hover read since the last measure still drop it, so the next read measures.
import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { dropListOrigin, listOrigin } from "../src/agent-session/acpmux/threadMinimap/listOrigin";

function page() {
  const dom = new JSDOM(
    `<!doctype html><html><body>
      <div id="page" style="overflow-y: auto">
        <div id="transcript" style="overflow-y: auto">
          <div class="acpmux-minimap" style="position: sticky; top: 0">
            <ol id="list" style="overflow-y: auto"><li>tick</li></ol>
          </div>
          <div id="row">row</div>
        </div>
      </div>
    </body></html>`,
  );
  const window = dom.window;
  const document = window.document;
  const list = document.getElementById("list") as unknown as HTMLElement;
  let top = 40;
  let reads = 0;
  list.getBoundingClientRect = () => {
    reads++;
    return { top, left: 0, right: 10, bottom: top + 100, width: 10, height: 100, x: 0, y: top, toJSON: () => ({}) };
  };
  const frames: FrameRequestCallback[] = [];
  const posted: Array<() => void> = [];
  class QueuedMessageChannel {
    port1 = {
      onmessage: null as ((event: MessageEvent) => void) | null,
      close: () => {},
    };
    port2 = {
      postMessage: () => {
        posted.push(() => this.port1.onmessage?.({} as MessageEvent));
      },
      close: () => {},
    };
  }
  (window as unknown as { requestAnimationFrame: (run: FrameRequestCallback) => number }).requestAnimationFrame = (
    run,
  ) => frames.push(run);
  (window as unknown as { MessageChannel: typeof MessageChannel }).MessageChannel =
    QueuedMessageChannel as unknown as typeof MessageChannel;
  const scroll = (id: string) =>
    document.getElementById(id)!.dispatchEvent(new window.Event("scroll", { bubbles: false }));
  const frame = () => {
    for (const run of frames.splice(0)) run(0);
    for (const run of posted.splice(0)) run();
  };
  return {
    list,
    scroll,
    frame,
    reads: () => reads,
    move: (to: number) => (top = to),
  };
}

describe("rail list origin under a scrolling transcript", () => {
  test("the transcript's scroll keeps the origin and measures it after the frame", async () => {
    const at = page();
    expect(listOrigin(at.list)).toBe(40);
    expect(at.reads()).toBe(1);
    // A streamed chunk scrolls the transcript; the hover move after it reads no layout.
    at.scroll("transcript");
    expect(listOrigin(at.list)).toBe(40);
    expect(at.reads()).toBe(1);
    // Not yet stuck, the box moved: after the frame renders the origin is measured again.
    at.move(30);
    await at.frame();
    expect(at.reads()).toBe(2);
    expect(listOrigin(at.list)).toBe(30);
    expect(at.reads()).toBe(2);
    // Many scrolls in one frame post one measure.
    at.scroll("transcript");
    at.scroll("transcript");
    at.scroll("transcript");
    await at.frame();
    expect(at.reads()).toBe(3);
  });

  test("with no hover read since the last measure, the transcript's scroll drops the origin", async () => {
    const at = page();
    listOrigin(at.list);
    at.scroll("transcript");
    await at.frame();
    expect(at.reads()).toBe(2);
    // No read since: the scroll measures nothing, and the next read measures once.
    at.scroll("transcript");
    await at.frame();
    expect(at.reads()).toBe(2);
    at.move(25);
    expect(listOrigin(at.list)).toBe(25);
    expect(at.reads()).toBe(3);
  });

  test("the list's own scroll, a scroll around the transcript, and a new placement drop it", () => {
    const at = page();
    listOrigin(at.list);
    for (const [cause, run] of [
      ["the list's own scroll", () => at.scroll("list")],
      ["the page around the transcript", () => at.scroll("page")],
      ["a new placement", () => dropListOrigin(at.list)],
    ] as const) {
      const before = at.reads();
      run();
      listOrigin(at.list);
      expect({ cause, reads: at.reads() - before }).toEqual({ cause, reads: 1 });
    }
  });
});
