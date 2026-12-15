// l10n-allow-file: drawnHeightFromEntry, readDrawnHeights, and collapsingRow zero-forced-layout tests.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
};
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
Object.assign(scope, replacements);

const { collapsingRow, drawnHeightFromEntry, drawnHeightOf, readDrawnHeights } =
  await import("../src/agent-session/acpmux/transcript/drawnHeight");
const { OFFSCREEN_ROW_CLASS } = await import("../src/agent-session/acpmux/conversation/offscreenRows");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

function makeRowNode(rectHeight: number, hasRects = true) {
  const el = dom.window.document.createElement("article");
  let rectReads = 0;
  let clientRectReads = 0;
  let queryCalls = 0;
  el.getBoundingClientRect = () => {
    rectReads += 1;
    return {
      top: 0,
      bottom: rectHeight,
      left: 0,
      right: 760,
      width: 760,
      height: rectHeight,
      x: 0,
      y: 0,
      toJSON() {},
    } as DOMRect;
  };
  el.getClientRects = () => {
    clientRectReads += 1;
    return (hasRects ? [{ height: rectHeight }] : []) as unknown as DOMRectList;
  };
  const origQuery = el.querySelector.bind(el);
  el.querySelector = ((sel: string) => {
    queryCalls += 1;
    return origQuery(sel);
  }) as typeof el.querySelector;
  return {
    el,
    reads: () => ({ rectReads, clientRectReads, queryCalls }),
  };
}

describe("drawnHeight zero-forced-layout fast paths", () => {
  test("drawnHeightFromEntry uses ResizeObserverEntry.borderBoxSize with zero getBoundingClientRect/getClientRects reads", () => {
    const { el, reads } = makeRowNode(142.5);
    const height = drawnHeightFromEntry({
      target: el,
      borderBoxSize: [{ blockSize: 142.5, inlineSize: 760 }],
    });
    expect(height).toBe(142.5);
    expect(reads().rectReads).toBe(0);
    expect(reads().clientRectReads).toBe(0);

    // Laid-out 0px row (positive inlineSize, 0 blockSize) returns 0 with zero layout reads.
    const zero = makeRowNode(0, true);
    expect(
      drawnHeightFromEntry({
        target: zero.el,
        borderBoxSize: [{ blockSize: 0, inlineSize: 760 }],
      }),
    ).toBe(0);
    expect(zero.reads().rectReads).toBe(0);
    expect(zero.reads().clientRectReads).toBe(0);
  });

  test("drawnHeightFromEntry skips offscreen and shelved rows with zero layout reads", () => {
    const off = makeRowNode(120);
    off.el.classList.add(OFFSCREEN_ROW_CLASS);
    expect(
      drawnHeightFromEntry({
        target: off.el,
        borderBoxSize: [{ blockSize: 120, inlineSize: 760 }],
      }),
    ).toBeUndefined();
    expect(off.reads().rectReads).toBe(0);

    const shelved = makeRowNode(120);
    shelved.el.dataset.shelved = "1";
    expect(
      drawnHeightFromEntry({
        target: shelved.el,
        borderBoxSize: [{ blockSize: 120, inlineSize: 760 }],
      }),
    ).toBeUndefined();
    expect(shelved.reads().rectReads).toBe(0);
  });

  test("drawnHeightFromEntry falls back to drawnHeightOf when borderBoxSize is absent or 0x0 (display:none)", () => {
    const hidden = makeRowNode(0, false);
    expect(
      drawnHeightFromEntry({
        target: hidden.el,
        borderBoxSize: [{ blockSize: 0, inlineSize: 0 }],
      }),
    ).toBeUndefined();
    expect(hidden.reads().rectReads).toBe(1);
    expect(hidden.reads().clientRectReads).toBe(1);

    const synthetic = makeRowNode(88);
    expect(drawnHeightFromEntry({ target: synthetic.el })).toBe(88);
    expect(synthetic.reads().rectReads).toBe(1);
  });

  test("readDrawnHeights reuses premeasured entries and batches remaining reads once per unique node", () => {
    const a = makeRowNode(90);
    const b = makeRowNode(110);
    const pre = new Map<HTMLElement, number | undefined>([[a.el, 90]]);
    const out = readDrawnHeights([a.el, b.el, b.el], pre);
    expect(out.get(a.el)).toBe(90);
    expect(out.get(b.el)).toBe(110);
    expect(a.reads().rectReads).toBe(0);
    expect(b.reads().rectReads).toBe(1);
    expect(drawnHeightOf(a.el)).toBe(90);
    expect(a.reads().rectReads).toBe(1);
  });

  test("collapsingRow skips DOM subtree querySelector for non-sinceDivider rows", () => {
    const reply = makeRowNode(120);
    reply.el.innerHTML = "<div><p><span>Hello</span></p></div>";
    expect(collapsingRow(reply.el, "assistant")).toBe(false);
    expect(collapsingRow(reply.el, "user")).toBe(false);
    expect(collapsingRow(reply.el, "activity")).toBe(false);
    expect(reply.reads().queryCalls).toBe(0);

    const divider = makeRowNode(12);
    divider.el.innerHTML = '<div data-row-collapsing="1"></div>';
    expect(collapsingRow(divider.el, "sinceDivider")).toBe(true);
    expect(divider.reads().queryCalls).toBe(1);

    // 1-arg backwards compatibility still queries the DOM.
    expect(collapsingRow(divider.el)).toBe(true);
    expect(divider.reads().queryCalls).toBe(2);
  });
});
