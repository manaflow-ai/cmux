import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { attachUserScrollIntent, userScrollIntent } from "./userScroll";

let detach: (() => void) | undefined;
let dom: JSDOM | undefined;
afterEach(() => {
  detach?.();
  dom?.window.close();
});

function scroller() {
  dom = new JSDOM('<div id="scroll"><span>Message</span><button>Copy</button></div>');
  const node = dom.window.document.getElementById("scroll")!;
  Object.defineProperties(node, {
    offsetWidth: { value: 100 },
    clientWidth: { value: 88 },
    clientLeft: { value: 0 },
  });
  node.getBoundingClientRect = () => ({ left: 0, width: 100 }) as DOMRect;
  detach = attachUserScrollIntent(node);
  return { node, intent: userScrollIntent(node) };
}

function pointer(target: EventTarget, type: string, x: number, buttons = 1, pointerType = "mouse") {
  const event = new dom!.window.MouseEvent(type, { bubbles: true, clientX: x, buttons });
  Object.defineProperty(event, "pointerType", { value: pointerType });
  target.dispatchEvent(event);
}

test("only the native scrollbar lane starts a thumb hold, distinct from the quiet input interval", () => {
  const { node, intent } = scroller();
  pointer(node, "pointerdown", 95);
  expect(intent.isScrollbarDragging()).toBe(true);
  pointer(dom!.window.document, "pointerup", 95, 0);
  expect(intent.isScrollbarDragging()).toBe(false);
  expect(intent.isHeld()).toBe(true);

  pointer(node.querySelector("span")!, "pointerdown", 40);
  expect(intent.isScrollbarDragging()).toBe(false);
  pointer(dom!.window.document, "pointerup", 40, 0);
  pointer(node, "pointerdown", 95, 1, "touch");
  expect(intent.isScrollbarDragging()).toBe(false);
});

for (const end of ["pointercancel", "lostpointercapture", "buttons=0", "blur"])
  test(`a scrollbar hold ends after ${end}`, () => {
    const { node, intent } = scroller();
    pointer(node, "pointerdown", 95);
    if (end === "blur") dom!.window.dispatchEvent(new dom!.window.Event("blur"));
    else pointer(dom!.window.document, end === "buttons=0" ? "pointermove" : end, 95, 0);
    expect(intent.isScrollbarDragging()).toBe(false);
    expect(intent.isHeld()).toBe(true);
  });

test("scheduleQuiet avoids redundant clearTimeout/setTimeout during 120Hz wheel bursts", () => {
  const { node, intent } = scroller();
  const origSetTimeout = globalThis.setTimeout;
  const origClearTimeout = globalThis.clearTimeout;
  const origPerfNow = performance.now.bind(performance);
  let now = 5_000;
  let nextId = 0;
  let setCalls = 0;
  let clearCalls = 0;
  const scheduled = new Map<number, { fn: () => void; at: number }>();
  performance.now = () => now;
  globalThis.setTimeout = ((fn: () => void, ms = 0) => {
    setCalls += 1;
    const id = ++nextId;
    scheduled.set(id, { fn, at: now + ms });
    return id as unknown as ReturnType<typeof setTimeout>;
  }) as typeof setTimeout;
  globalThis.clearTimeout = ((id: unknown) => {
    clearCalls += 1;
    scheduled.delete(id as number);
  }) as typeof clearTimeout;
  const advance = (ms: number) => {
    now += ms;
    for (const [id, entry] of [...scheduled].sort((a, b) => a[1].at - b[1].at)) {
      if (entry.at <= now && scheduled.delete(id)) entry.fn();
    }
  };
  let quietFired = 0;
  const unsub = intent.subscribeQuiet(() => {
    quietFired += 1;
  });
  try {
    // 30 rapid wheel ticks (240ms total): arms 1 timer with 0 clears.
    for (let i = 0; i < 30; i += 1) {
      node.dispatchEvent(new dom!.window.Event("wheel", { bubbles: true }));
      now += 8;
    }
    expect(setCalls).toBe(1);
    expect(clearCalls).toBe(0);
    expect(quietFired).toBe(0);

    // First timer fires early at +1000ms from first tick -> reschedules once for the remaining 232ms.
    advance(5_000 + 1000 - now);
    expect(quietFired).toBe(0);
    expect(setCalls).toBe(2);
    expect(clearCalls).toBe(0);

    // Remainder elapses -> quiet listener fires.
    advance(240);
    expect(quietFired).toBe(1);
    expect(scheduled.size).toBe(0);
  } finally {
    unsub();
    performance.now = origPerfNow;
    globalThis.setTimeout = origSetTimeout;
    globalThis.clearTimeout = origClearTimeout;
  }
});
