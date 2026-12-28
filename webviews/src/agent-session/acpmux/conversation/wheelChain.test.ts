import { expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { wheelScrollsDown, wheelScrollsUp } from "./wheelChain";

test("wheelScrollsDown checks computed overflowY before touching scrollHeight/clientHeight", () => {
  const dom = new JSDOM(
    `<!doctype html><div id="scroller"><div id="plain-outer"><div id="plain-inner"><span id="leaf">hi</span></div></div></div>`,
  );
  try {
    const doc = dom.window.document;
    const scroller = doc.getElementById("scroller")!;
    const plainOuter = doc.getElementById("plain-outer")!;
    const plainInner = doc.getElementById("plain-inner")!;
    const leaf = doc.getElementById("leaf")!;

    let layoutReads = 0;
    for (const el of [plainOuter, plainInner, leaf]) {
      Object.defineProperty(el, "scrollHeight", {
        configurable: true,
        get() {
          layoutReads += 1;
          return 400;
        },
      });
      Object.defineProperty(el, "clientHeight", {
        configurable: true,
        get() {
          layoutReads += 1;
          return 100;
        },
      });
    }

    const result = wheelScrollsDown(
      { deltaY: 24, composedPath: () => [leaf, plainInner, plainOuter, scroller, doc.body, doc] },
      scroller,
    );
    expect(result).toBe(true);
    expect(layoutReads).toBe(0);
  } finally {
    dom.window.close();
  }
});

test("wheelScrollsDown respects scrollable ancestors, bottom passthrough, and overscroll-behavior-y", () => {
  const dom = new JSDOM(
    `<!doctype html><div id="scroller"><div id="box" style="overflow-y: auto"><span id="leaf">hi</span></div></div>`,
  );
  try {
    const doc = dom.window.document;
    const scroller = doc.getElementById("scroller")!;
    const box = doc.getElementById("box")!;
    const leaf = doc.getElementById("leaf")!;

    let scrollTop = 0;
    Object.defineProperties(box, {
      scrollHeight: { configurable: true, get: () => 400 },
      clientHeight: { configurable: true, get: () => 100 },
      scrollTop: { configurable: true, get: () => scrollTop },
    });

    const wheel = (deltaY: number) => ({
      deltaY,
      composedPath: () => [leaf, box, scroller, doc.body, doc],
    });

    // Upward wheel never counts as scrolling down.
    expect(wheelScrollsDown(wheel(-12), scroller)).toBe(false);
    // Scrollable inner box with room below keeps the downward wheel.
    expect(wheelScrollsDown(wheel(12), scroller)).toBe(false);
    // At bottom with default overscroll passes through to transcript scroller.
    scrollTop = 300;
    expect(wheelScrollsDown(wheel(12), scroller)).toBe(true);
    // At bottom with overscroll-behavior-y: contain keeps the wheel.
    box.style.overscrollBehaviorY = "contain";
    expect(wheelScrollsDown(wheel(12), scroller)).toBe(false);
  } finally {
    dom.window.close();
  }
});

test("wheelScrollsUp checks computed overflowY before touching scrollHeight/clientHeight", () => {
  const dom = new JSDOM(
    `<!doctype html><div id="scroller"><div id="plain-outer"><span id="leaf">hi</span></div></div>`,
  );
  try {
    const doc = dom.window.document;
    const scroller = doc.getElementById("scroller")!;
    const plainOuter = doc.getElementById("plain-outer")!;
    const leaf = doc.getElementById("leaf")!;

    let layoutReads = 0;
    for (const el of [plainOuter, leaf]) {
      Object.defineProperty(el, "scrollHeight", {
        configurable: true,
        get() {
          layoutReads += 1;
          return 400;
        },
      });
      Object.defineProperty(el, "scrollTop", {
        configurable: true,
        get() {
          layoutReads += 1;
          return 50;
        },
      });
    }

    expect(
      wheelScrollsUp({ deltaY: -24, composedPath: () => [leaf, plainOuter, scroller, doc.body, doc] }, scroller),
    ).toBe(true);
    expect(layoutReads).toBe(0);
  } finally {
    dom.window.close();
  }
});

test("wheelScrollsUp respects scrollable ancestors, top passthrough, and overscroll-behavior-y", () => {
  const dom = new JSDOM(
    `<!doctype html><div id="scroller"><div id="box" style="overflow-y: auto"><span id="leaf">hi</span></div></div>`,
  );
  try {
    const doc = dom.window.document;
    const scroller = doc.getElementById("scroller")!;
    const box = doc.getElementById("box")!;
    const leaf = doc.getElementById("leaf")!;

    let scrollTop = 120;
    Object.defineProperties(box, {
      scrollHeight: { configurable: true, get: () => 400 },
      clientHeight: { configurable: true, get: () => 100 },
      scrollTop: { configurable: true, get: () => scrollTop },
    });

    const wheel = (deltaY: number) => ({
      deltaY,
      composedPath: () => [leaf, box, scroller, doc.body, doc],
    });

    // Downward wheel never counts as scrolling up.
    expect(wheelScrollsUp(wheel(12), scroller)).toBe(false);
    // Scrollable inner box with room above keeps the upward wheel.
    expect(wheelScrollsUp(wheel(-12), scroller)).toBe(false);
    // At top with default overscroll passes through to transcript scroller.
    scrollTop = 0;
    expect(wheelScrollsUp(wheel(-12), scroller)).toBe(true);
    // At top with overscroll-behavior-y: contain keeps the wheel.
    box.style.overscrollBehaviorY = "contain";
    expect(wheelScrollsUp(wheel(-12), scroller)).toBe(false);
  } finally {
    dom.window.close();
  }
});

test("wheelScrollsUp and wheelScrollsDown respect overscroll-behavior-y containment on short non-overflowing scroll containers", () => {
  const dom = new JSDOM(
    `<!doctype html><div id="scroller"><div id="preview" style="overflow-y: auto; overscroll-behavior-y: contain"><span id="leaf">short file</span></div></div>`,
  );
  try {
    const doc = dom.window.document;
    const scroller = doc.getElementById("scroller")!;
    const preview = doc.getElementById("preview")!;
    const leaf = doc.getElementById("leaf")!;

    let layoutReads = 0;
    Object.defineProperties(preview, {
      scrollHeight: {
        configurable: true,
        get() {
          layoutReads += 1;
          return 80;
        },
      },
      clientHeight: {
        configurable: true,
        get() {
          layoutReads += 1;
          return 120;
        },
      },
      scrollTop: { configurable: true, get: () => 0 },
    });

    const wheel = (deltaY: number) => ({
      deltaY,
      composedPath: () => [leaf, preview, scroller, doc.body, doc],
    });

    expect(wheelScrollsUp(wheel(-24), scroller)).toBe(false);
    expect(wheelScrollsDown(wheel(24), scroller)).toBe(false);
    expect(layoutReads).toBe(0);

    // Without containment, a non-overflowing box passes through to the transcript scroller.
    preview.style.overscrollBehaviorY = "auto";
    expect(wheelScrollsUp(wheel(-24), scroller)).toBe(true);
    expect(wheelScrollsDown(wheel(24), scroller)).toBe(true);
  } finally {
    dom.window.close();
  }
});
