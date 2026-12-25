// Review (Codex): right to left the strip's order runs leftward, for a drag and for the arrows.
import { expect, test } from "bun:test";
import { dropIndex, followOffset, moved, slides } from "../src/agent-session/acpmux/composer/stripReorder";

test("a drop lands before the first chip whose center it has not passed, left to right", () => {
  // Chips centered at 100, 200, 300 (the dragged one left out).
  expect(dropIndex(50, [100, 200, 300])).toBe(0);
  expect(dropIndex(150, [100, 200, 300])).toBe(1);
  expect(dropIndex(350, [100, 200, 300])).toBe(3);
});

test("right to left the same drop counts from the right", () => {
  // The strip's order is right to left: its first chip is centered at 300.
  expect(dropIndex(350, [300, 200, 100], true)).toBe(0);
  expect(dropIndex(250, [300, 200, 100], true)).toBe(1);
  expect(dropIndex(50, [300, 200, 100], true)).toBe(3);
});

test("moved puts an id at its new index", () => {
  expect(moved(["a", "b", "c"], "a", 2)).toEqual(["b", "c", "a"]);
  expect(moved(["a", "b", "c"], "c", 0)).toEqual(["c", "a", "b"]);
});

// Leo, 2026-10-26: "there's no click-and-drag animation or whatever. Like, it has to just look like a
// drag-and-drop". The dragged chip rides the pointer; the chips it passes slide.
test("the dragged chip stays under the pointer where it was grabbed, inside the strip", () => {
  // Grabbed 10px from its left edge; its slot starts at 100; the strip runs 0..400; 80px wide.
  expect(followOffset(150, 10, 100, 80, 0, 400)).toBe(40);
  expect(followOffset(5, 10, 100, 80, 0, 400)).toBe(-100);
  expect(followOffset(500, 10, 100, 80, 0, 400)).toBe(220);
});

test("a re-laid strip slides each chip that moved from its old slot, never the dragged one", () => {
  const before = new Map([
    ["a", 0],
    ["b", 90],
    ["c", 180],
  ]);
  const after = new Map([
    ["b", 0],
    ["a", 90],
    ["c", 180],
  ]);
  expect(slides(before, after, "a")).toEqual([{ id: "b", delta: 90 }]);
  expect(slides(before, after)).toEqual([
    { id: "b", delta: 90 },
    { id: "a", delta: -90 },
  ]);
});

test("useStripReorder coalesces pointermove layout reads per frame, caches direction, and flushes drop on pointerup", async () => {
  const { JSDOM } = await import("jsdom");
  const { act, createElement } = await import("react");
  const { createRoot } = await import("react-dom/client");
  const { useStripReorder } = await import("../src/agent-session/acpmux/composer/stripReorder");
  const { teardownDom } = await import("./support/domTeardown");

  const dom = new JSDOM("<!doctype html><div id=root></div>", { url: "http://localhost/" });
  const scope = globalThis as Record<string, unknown>;
  const keys = [
    "window",
    "document",
    "Element",
    "HTMLElement",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ] as const;
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);

  let nextFrame = 1;
  const frames = new Map<number, FrameRequestCallback>();
  const raf = (cb: FrameRequestCallback) => {
    const id = nextFrame++;
    frames.set(id, cb);
    return id;
  };
  const caf = (id: number) => {
    frames.delete(id);
  };
  const flushFrame = () => {
    const queued = [...frames.entries()];
    frames.clear();
    for (const [, cb] of queued) cb(16);
  };

  let stripDirectionReads = 0;
  let stripRectReads = 0;
  let chipRectReads = 0;
  const origGetComputedStyle = dom.window.getComputedStyle.bind(dom.window);

  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    getComputedStyle: (el: Element) => {
      if (el.getAttribute("data-strip") === "1") stripDirectionReads += 1;
      return origGetComputedStyle(el);
    },
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  dom.window.requestAnimationFrame = raf;
  dom.window.cancelAnimationFrame = caf;

  const reorders: Array<[string, number]> = [];
  const host = dom.window.document.getElementById("root")!;
  const root = createRoot(host);

  try {
    function Strip() {
      const ids = ["a", "b", "c"];
      const { ref } = useStripReorder(ids, (id, index) => reorders.push([id, index]));
      return createElement(
        "div",
        { ref, "data-strip": "1" },
        ids.map((id, index) =>
          createElement(
            "div",
            { key: id, "data-attachment-index": index },
            createElement("div", { className: "acpmux-attachment", "data-id": id }),
          ),
        ),
      );
    }

    await act(async () => root.render(createElement(Strip)));
    const strip = host.querySelector<HTMLElement>('[data-strip="1"]')!;
    const chips = [...host.querySelectorAll<HTMLElement>(".acpmux-attachment")];
    strip.getBoundingClientRect = () => {
      stripRectReads += 1;
      return { left: 0, right: 300, top: 0, bottom: 40, width: 300, height: 40, x: 0, y: 0 } as DOMRect;
    };
    chips.forEach((chip, index) => {
      chip.getBoundingClientRect = () => {
        chipRectReads += 1;
        const left = index * 100;
        return { left, right: left + 80, top: 0, bottom: 40, width: 80, height: 40, x: left, y: 0 } as DOMRect;
      };
    });

    const pointerEvent = (type: string, clientX: number, buttons = 1) =>
      Object.assign(
        new dom.window.MouseEvent(type, { bubbles: true, cancelable: true, button: 0, buttons, clientX, clientY: 20 }),
        {
          pointerId: 1,
        },
      );

    // Press chip "a" and fire 5 pointermove events in the same frame before rAF runs.
    chips[0]!.dispatchEvent(pointerEvent("pointerdown", 20));
    for (const x of [30, 50, 80, 120, 160]) {
      strip.dispatchEvent(pointerEvent("pointermove", x));
    }
    // Only initial drag start read direction/bounds/chip once; none of the 5 moves ran per-event full slot scans yet.
    expect(stripDirectionReads).toBe(1);
    expect(stripRectReads).toBe(1);
    expect(chipRectReads).toBe(1);
    expect(reorders).toEqual([]);

    // One animation frame runs exactly one FastDOM read pass over the 3 chips and reorders to index 1.
    flushFrame();
    expect(stripDirectionReads).toBe(1);
    expect(stripRectReads).toBe(2);
    expect(chipRectReads).toBe(4);
    expect(reorders).toEqual([["a", 1]]);

    // Fast flick to end and immediate pointerup before the next rAF flushes synchronously so drop order is preserved.
    strip.dispatchEvent(pointerEvent("pointermove", 280));
    expect(frames.size).toBe(1);
    strip.dispatchEvent(pointerEvent("pointerup", 280, 0));
    expect(frames.size).toBe(0);
    expect(reorders).toEqual([
      ["a", 1],
      ["a", 2],
    ]);
    expect(stripDirectionReads).toBe(1);

    await act(async () => root.unmount());
  } finally {
    await teardownDom(saved, { window: dom.window, scope });
  }
});
