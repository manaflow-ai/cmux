// l10n-allow-file: test fixtures.
import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { Editor, defaultValueCtx, rootCtx } from "@milkdown/kit/core";
import { commonmark } from "@milkdown/kit/preset/commonmark";
import { gfm } from "@milkdown/kit/preset/gfm";
import { editorViewCtx } from "@milkdown/kit/core";
import { observeElementResize } from "../src/ui/sharedResizeObserver";
import { settleReact } from "./support/domTeardown";

type ROCallback = (entries: ResizeObserverEntry[], observer: ResizeObserver) => void;

const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "Element",
  "HTMLElement",
  "HTMLInputElement",
  "HTMLTableCellElement",
  "Text",
  "DocumentFragment",
  "Range",
  "DOMParser",
  "Event",
  "MouseEvent",
  "PointerEvent",
  "FocusEvent",
  "KeyboardEvent",
  "MutationObserver",
  "ResizeObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
] as const;

let dom: JSDOM | undefined;
let root: Root | undefined;
let roCallbacks: Array<{ cb: ROCallback; targets: Set<Element> }> = [];
let pendingRafs: Array<{ id: number; cb: FrameRequestCallback }> = [];
let nextRafId = 1;

function installDom(bodyHtml = "<main id=root></main>") {
  dom = new JSDOM(`<!doctype html><html><body>${bodyHtml}</body></html>`, {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  roCallbacks = [];
  pendingRafs = [];
  nextRafId = 1;

  class MockResizeObserver {
    private readonly rec: { cb: ROCallback; targets: Set<Element> };
    constructor(cb: ROCallback) {
      this.rec = { cb, targets: new Set<Element>() };
      roCallbacks.push(this.rec);
    }
    observe(target: Element) {
      this.rec.targets.add(target);
    }
    unobserve(target: Element) {
      this.rec.targets.delete(target);
    }
    disconnect() {
      this.rec.targets.clear();
      roCallbacks = roCallbacks.filter((r) => r !== this.rec);
    }
  }

  const win = dom.window;
  const mockRaf = (cb: FrameRequestCallback) => {
    const id = nextRafId++;
    pendingRafs.push({ id, cb });
    return id;
  };
  const mockCancelRaf = (id: number) => {
    pendingRafs = pendingRafs.filter((r) => r.id !== id);
  };

  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: MockResizeObserver });
  Object.defineProperty(win, "requestAnimationFrame", { configurable: true, writable: true, value: mockRaf });
  Object.defineProperty(win, "cancelAnimationFrame", { configurable: true, writable: true, value: mockCancelRaf });

  for (const key of KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    HTMLTableCellElement: win.HTMLTableCellElement,
    Text: win.Text,
    DocumentFragment: win.DocumentFragment,
    Range: win.Range,
    DOMParser: win.DOMParser,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.PointerEvent,
    FocusEvent: win.FocusEvent,
    KeyboardEvent: win.KeyboardEvent,
    MutationObserver: win.MutationObserver,
    ResizeObserver: MockResizeObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: mockRaf,
    cancelAnimationFrame: mockCancelRaf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  return {
    win,
    doc: win.document,
    mount: win.document.getElementById("root")!,
  };
}

function triggerResizeBatch(targets: Element[]) {
  const entries = targets.map(
    (target) =>
      ({
        target,
        contentRect: target.getBoundingClientRect(),
        borderBoxSize: [],
        contentBoxSize: [],
        devicePixelContentBoxSize: [],
      }) as unknown as ResizeObserverEntry,
  );
  for (const rec of roCallbacks.slice()) {
    const matched = entries.filter((entry) => rec.targets.has(entry.target));
    if (matched.length > 0) rec.cb(matched, {} as ResizeObserver);
  }
}

function setBoxMetrics(
  el: HTMLElement,
  {
    width,
    height,
    top = 0,
    left = 0,
    scrollWidth,
  }: { width: number; height: number; top?: number; left?: number; scrollWidth?: number },
) {
  Object.defineProperty(el, "clientWidth", { configurable: true, get: () => width });
  Object.defineProperty(el, "clientHeight", { configurable: true, get: () => height });
  if (scrollWidth !== undefined) {
    Object.defineProperty(el, "scrollWidth", { configurable: true, get: () => scrollWidth });
  }
  el.getBoundingClientRect = () =>
    ({
      x: left,
      y: top,
      left,
      top,
      right: left + width,
      bottom: top + height,
      width,
      height,
      toJSON: () => ({}),
    }) as DOMRect;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
  }
  root = undefined;
  await settleReact();
  for (const key of KEYS) {
    const value = saved.get(key);
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
  roCallbacks = [];
  pendingRafs = [];
});

describe("Wave 11 zero-shift & hidden-tab resilience", () => {
  test("ShellBlock useWrappedRows commits in Phase 2 via flushSync and ignores 0x0 hidden collapse", async () => {
    const { doc, mount } = installDom();
    const { ShellBlock } = await import("../src/agent-session/acpmux/conversation/ShellBlock");

    root = createRoot(mount);
    act(() => {
      root!.render(<ShellBlock command="echo hi" output="one long wrapped line" />);
    });

    const pre = mount.querySelector<HTMLPreElement>(".cv-shell__body")!;
    const output = mount.querySelector<HTMLSpanElement>(".cv-shell__output")!;
    expect(pre).not.toBeNull();
    expect(output).not.toBeNull();
    pre.style.lineHeight = "20px";
    setBoxMetrics(pre, { width: 400, height: 160 });
    setBoxMetrics(output, { width: 400, height: 260 });

    // Trigger resize with a Phase-1 probe after ShellBlock: DOM should NOT update in Phase 1,
    // and MUST be updated synchronously by the end of Phase 2 (without act/microtasks).
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let previewDuringPhase1: string | null = null;
    const stopProbe = observeElementResize(probe, () => {
      previewDuringPhase1 = pre.getAttribute("data-preview");
    });

    triggerResizeBatch([output, probe]);
    expect(previewDuringPhase1).toBeNull();
    expect(pre.getAttribute("data-preview")).toBe("cut");

    // Simulate hidden-tab 0x0 collapse: data-preview="cut" must be preserved!
    setBoxMetrics(pre, { width: 0, height: 0 });
    setBoxMetrics(output, { width: 0, height: 0 });
    triggerResizeBatch([pre, output]);
    expect(pre.getAttribute("data-preview")).toBe("cut");

    stopProbe();
  });

  test("ComposerQueue resize observers defer style writes to Phase 2 and ignore 0x0 hidden collapse", async () => {
    const { doc, mount } = installDom();
    const { ComposerQueue } = await import("../src/agent-session/acpmux/ComposerQueue");

    const t = ((key: string) => key) as unknown as Parameters<typeof ComposerQueue>[0]["t"];
    const queue = [
      { id: "q1", prompt: "First queued prompt", createdAt: 1 },
      { id: "q2", prompt: "Second queued prompt", createdAt: 2 },
    ];

    root = createRoot(mount);
    act(() => {
      root!.render(
        <ComposerQueue queue={queue} chat="chat-1" t={t} onRemove={async () => true} onChange={async () => true} />,
      );
    });

    const list = mount.querySelector<HTMLOListElement>("ol.acpmux-composer-queue")!;
    const rows = Array.from(list.querySelectorAll<HTMLElement>(":scope > .acpmux-queued"));
    expect(list).not.toBeNull();
    expect(rows.length).toBe(2);

    setBoxMetrics(list, { width: 420, height: 96, top: 0 });
    setBoxMetrics(rows[0]!, { width: 420, height: 48, top: 0 });
    setBoxMetrics(rows[1]!, { width: 420, height: 48, top: 48 });
    triggerResizeBatch([rows[0]!]);
    expect(list.style.maxHeight).toBe("96px");

    // Resize width + row height: Phase-1 probe must see old maxHeight ("96px"), Phase 2 writes "120px".
    setBoxMetrics(list, { width: 320, height: 120, top: 0 });
    setBoxMetrics(rows[0]!, { width: 320, height: 60, top: 0 });
    setBoxMetrics(rows[1]!, { width: 320, height: 60, top: 60 });

    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let maxHeightInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      maxHeightInPhase1 = list.style.maxHeight;
    });

    triggerResizeBatch([list, probe]);
    expect(maxHeightInPhase1).toBe("96px");
    expect(list.style.maxHeight).toBe("120px");

    // Simulate hidden-tab 0x0 collapse: fitted maxHeight ("120px") must be preserved!
    setBoxMetrics(list, { width: 0, height: 0, top: 0 });
    setBoxMetrics(rows[0]!, { width: 0, height: 0, top: 0 });
    setBoxMetrics(rows[1]!, { width: 0, height: 0, top: 0 });
    triggerResizeBatch([list, rows[0]!]);
    expect(list.style.maxHeight).toBe("120px");

    stopProbe();
  });

  test("SelectionReplyChip watches rows in useLayoutEffect, commits in Phase 2, and survives 0x0 hidden collapse", async () => {
    const { doc, mount } = installDom(
      `<div class="acpmux-scroll" id="scroller"><div class="acpmux-thread"><div data-row-id="answer"><div class="cv-md"><p id="prose">Retry only on 429 and 503.</p></div></div></div></div><main id="root"></main>`,
    );
    const { SelectionReplyChip } = await import("../src/agent-session/acpmux/conversation/SelectionReply");
    const { configureSelectionReply } = await import("../src/agent-session/acpmux/conversation/selectionReplyModel");
    configureSelectionReply("chip");

    const scroller = doc.getElementById("scroller") as HTMLElement;
    const row = doc.querySelector<HTMLElement>("[data-row-id=answer]")!;
    setBoxMetrics(scroller, { width: 600, height: 500, top: 0, left: 0 });
    setBoxMetrics(row, { width: 560, height: 60, top: 100, left: 20 });

    let rangeRect = { x: 40, y: 120, left: 40, top: 120, right: 200, bottom: 140, width: 160, height: 20 };
    const text = doc.getElementById("prose")!.firstChild!;
    const range = doc.createRange();
    range.setStart(text, 0);
    range.setEnd(text, text.textContent!.length);
    range.getClientRects = () => [rangeRect as DOMRect] as unknown as DOMRectList;
    range.getBoundingClientRect = () => rangeRect as DOMRect;
    const selection = doc.getSelection()!;
    selection.removeAllRanges();
    selection.addRange(range);

    root = createRoot(mount);
    act(() => {
      root!.render(<SelectionReplyChip doc={doc} />);
    });
    act(() => {
      doc.dispatchEvent(new doc.defaultView!.Event("pointerup", { bubbles: true }));
    });

    const chipBefore = doc.body.querySelector<HTMLButtonElement>("button.cv-selection-reply");
    expect(chipBefore).not.toBeNull();
    const topBefore = chipBefore!.style.top;

    // Move selected range down by 80px and resize the row: Phase-1 probe sees old chip top,
    // Phase 2 synchronously commits updated chip top.
    rangeRect = { x: 40, y: 200, left: 40, top: 200, right: 200, bottom: 220, width: 160, height: 20 };
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let topInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      topInPhase1 = doc.body.querySelector<HTMLButtonElement>("button.cv-selection-reply")?.style.top ?? "";
    });

    triggerResizeBatch([row, probe]);
    expect(topInPhase1).toBe(topBefore);
    const chipAfterMove = doc.body.querySelector<HTMLButtonElement>("button.cv-selection-reply");
    expect(chipAfterMove).not.toBeNull();
    expect(chipAfterMove!.style.top).not.toBe(topBefore);

    // Simulate hidden-tab 0x0 collapse: range rects become 0x0 and scroller collapses to 0x0;
    // chip must NOT be dismissed!
    setBoxMetrics(scroller, { width: 0, height: 0, top: 0, left: 0 });
    rangeRect = { x: 0, y: 0, left: 0, top: 0, right: 0, bottom: 0, width: 0, height: 0 };
    triggerResizeBatch([scroller, row]);
    expect(doc.body.querySelector<HTMLButtonElement>("button.cv-selection-reply")).not.toBeNull();

    stopProbe();
  });

  test("Markdown ResizableTableView defers attribute writes to Phase 2 and preserves fade attrs across 0x0 hidden collapse", async () => {
    const { doc, mount } = installDom();
    const { ResizableTableView } = await import("../src/pages/markdown/tables");
    const { MORE_LEFT_ATTRIBUTE, MORE_RIGHT_ATTRIBUTE, SIDEWAYS_ATTRIBUTE } = await import("../src/scrollers");

    const editor = await Editor.make()
      .config((ctx) => {
        ctx.set(rootCtx, mount);
        ctx.set(defaultValueCtx, "| A | B |\n| - | - |\n| 1 | 2 |\n");
      })
      .use(commonmark)
      .use(gfm)
      .create();

    const view = editor.ctx.get(editorViewCtx);
    let tableNode = view.state.doc.firstChild;
    while (tableNode && tableNode.type.name !== "table") tableNode = tableNode.firstChild;
    expect(tableNode).not.toBeNull();

    const tableView = new ResizableTableView(tableNode!, view, () => 0, undefined);
    doc.body.appendChild(tableView.dom);

    // Initial wide layout: scrolled slightly right, overflows both sides.
    setBoxMetrics(tableView.dom, { width: 300, height: 120, scrollWidth: 600 });
    tableView.dom.scrollLeft = 40;
    triggerResizeBatch([tableView.dom]);
    expect(tableView.dom.hasAttribute(SIDEWAYS_ATTRIBUTE)).toBe(true);
    expect(tableView.dom.hasAttribute(MORE_LEFT_ATTRIBUTE)).toBe(true);
    expect(tableView.dom.hasAttribute(MORE_RIGHT_ATTRIBUTE)).toBe(true);

    // Widen so table fits: Phase-1 probe must STILL see sideways=true; Phase 2 clears it.
    setBoxMetrics(tableView.dom, { width: 700, height: 120, scrollWidth: 600 });
    tableView.dom.scrollLeft = 0;
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let sidewaysInPhase1 = false;
    const stopProbe = observeElementResize(probe, () => {
      sidewaysInPhase1 = tableView.dom.hasAttribute(SIDEWAYS_ATTRIBUTE);
    });

    triggerResizeBatch([tableView.dom, probe]);
    expect(sidewaysInPhase1).toBe(true);
    expect(tableView.dom.hasAttribute(SIDEWAYS_ATTRIBUTE)).toBe(false);

    // Re-enter overflowing state, then collapse to hidden 0x0: fade attributes must be preserved!
    setBoxMetrics(tableView.dom, { width: 300, height: 120, scrollWidth: 600 });
    tableView.dom.scrollLeft = 40;
    triggerResizeBatch([tableView.dom]);
    expect(tableView.dom.hasAttribute(SIDEWAYS_ATTRIBUTE)).toBe(true);
    expect(tableView.dom.hasAttribute(MORE_RIGHT_ATTRIBUTE)).toBe(true);

    setBoxMetrics(tableView.dom, { width: 0, height: 0, scrollWidth: 0 });
    tableView.dom.scrollLeft = 0;
    triggerResizeBatch([tableView.dom]);
    expect(tableView.dom.hasAttribute(SIDEWAYS_ATTRIBUTE)).toBe(true);
    expect(tableView.dom.hasAttribute(MORE_RIGHT_ATTRIBUTE)).toBe(true);

    stopProbe();
    tableView.destroy();
    tableView.dom.remove();
    await editor.destroy();
  });

  test("Settings useLinkLanding defers scrollIntoView to Phase 2 and ignores hidden 0x0 collapse", async () => {
    const { doc, mount } = installDom();
    const { useLinkLanding } = await import("../src/pages/settings/components/linkLandingModel");

    function Harness() {
      useLinkLanding("[data-row-key=target]", false, false);
      return (
        <div className="content">
          <div id="settings-root" data-category-page="">
            <div className="section">
              <div className="row" data-row-key="target">
                Target Row
              </div>
            </div>
          </div>
        </div>
      );
    }

    root = createRoot(mount);
    act(() => {
      root!.render(<Harness />);
    });

    const settingsRoot = doc.getElementById("settings-root") as HTMLElement;
    const targetRow = doc.querySelector<HTMLElement>("[data-row-key=target]")!;
    setBoxMetrics(settingsRoot, { width: 800, height: 600 });

    let scrollCalls = 0;
    targetRow.scrollIntoView = () => {
      scrollCalls += 1;
    };

    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let callsInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      callsInPhase1 = scrollCalls;
    });

    // Visible resize: must NOT scrollIntoView in Phase 1, MUST scrollIntoView in Phase 2.
    triggerResizeBatch([settingsRoot, probe]);
    expect(callsInPhase1).toBe(0);
    expect(scrollCalls).toBe(1);

    // Hidden 0x0 collapse after seeing visible size: must NOT scrollIntoView.
    setBoxMetrics(settingsRoot, { width: 0, height: 0 });
    triggerResizeBatch([settingsRoot]);
    expect(scrollCalls).toBe(1);

    stopProbe();
  });

  test("SetupCardPage attaches ResizeObserver in useLayoutEffect, defers send to Phase 2, and ignores hidden 0-height collapse", async () => {
    const { doc, mount } = installDom();
    const { SetupCardPage } = await import("../src/pages/setup-card/SetupCardPage");
    const { SETUP_OPS } = await import("../src/pages/setup-card/ops");
    const { SetupCardStore } = await import("../src/pages/setup-card/store");

    const calls: Array<{ op: string; params: unknown }> = [];
    const client = {
      async call<R>(op: string, params: unknown) {
        calls.push({ op, params });
        if (op === SETUP_OPS.state) {
          return {
            agents: [{ id: "claude", name: "Claude Code", state: "missing" }],
            account: { signedIn: false },
            cli: "missing",
            classic: null,
          } as R;
        }
        return {} as R;
      },
      async subscribe() {
        return () => {};
      },
      handle: () => () => {},
    };
    const store = new SetupCardStore(client);
    await store.start();

    root = createRoot(mount);
    act(() => {
      root!.render(<SetupCardPage store={store} />);
    });

    const frame = mount.querySelector<HTMLElement>(".setup-card-frame")!;
    expect(frame).not.toBeNull();
    setBoxMetrics(frame, { width: 380, height: 240 });
    calls.length = 0;

    // Resize to 280: Phase-1 probe must see 0 sends; Phase 2 sends { height: 280 }.
    setBoxMetrics(frame, { width: 380, height: 280 });
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let sendsInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      sendsInPhase1 = calls.filter((c) => c.op === SETUP_OPS.size).length;
    });

    triggerResizeBatch([frame, probe]);
    expect(sendsInPhase1).toBe(0);
    expect(calls.filter((c) => c.op === SETUP_OPS.size)).toEqual([{ op: SETUP_OPS.size, params: { height: 280 } }]);

    // Hidden collapse to height 0: must NOT send { height: 0 }!
    setBoxMetrics(frame, { width: 0, height: 0 });
    triggerResizeBatch([frame]);
    expect(calls.filter((c) => c.op === SETUP_OPS.size)).toEqual([{ op: SETUP_OPS.size, params: { height: 280 } }]);

    stopProbe();
  });

  test("AddDeviceSheetPage reports height synchronously in useLayoutEffect, deduplicates, and defers resize RPC to Phase 2", async () => {
    const { doc, mount } = installDom();
    const { AddDeviceSheetPage } = await import("../src/pages/add-device/AddDeviceSheetPage");
    const { AddDeviceOps } = await import("../src/pages/add-device/types");

    const readyHeights: number[] = [];
    let failNextReady = false;
    const client = {
      async call<R>(op: string, params: unknown) {
        if (op === AddDeviceOps.ready) {
          readyHeights.push((params as { height: number }).height);
          if (failNextReady) {
            failNextReady = false;
            throw new Error("host busy");
          }
          return null as R;
        }
        if (op === AddDeviceOps.state) {
          return {
            screen: "home",
            canGoBackFromPair: false,
            invite: { kind: "idle" },
            deviceName: "Mac",
            pairedCount: 0,
            platforms: [],
          } as unknown as R;
        }
        return null as R;
      },
      async subscribe() {
        return () => {};
      },
      handle: () => () => {},
    };

    // Stub prototype getBoundingClientRect before mount so the first layout effect sees 420px.
    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    let currentHeight = 420;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("cmux-add-device")) {
        return {
          x: 0,
          y: 0,
          left: 0,
          top: 0,
          right: 400,
          bottom: currentHeight,
          width: 400,
          height: currentHeight,
          toJSON: () => ({}),
        } as DOMRect;
      }
      return origRect.call(this);
    };

    try {
      root = createRoot(mount);
      await act(async () => {
        root!.render(<AddDeviceSheetPage client={client} />);
      });

      // Must have reported 420 synchronously in useLayoutEffect WITHOUT waiting for rAF!
      expect(readyHeights).toEqual([420]);

      const sheetEl = mount.querySelector<HTMLElement>(".cmux-add-device")!;
      expect(sheetEl).not.toBeNull();

      // Same-height resize (e.g. width/no-op): must NOT spam another AddDeviceOps.ready RPC!
      triggerResizeBatch([sheetEl]);
      expect(readyHeights).toEqual([420]);

      // Height change to 500: Phase-1 probe must NOT see 500 yet; Phase 2 sends 500.
      currentHeight = 500;
      const probe = doc.createElement("div");
      doc.body.appendChild(probe);
      let countInPhase1 = -1;
      const stopProbe = observeElementResize(probe, () => {
        countInPhase1 = readyHeights.length;
      });

      triggerResizeBatch([sheetEl, probe]);
      expect(countInPhase1).toBe(1);
      expect(readyHeights).toEqual([420, 500]);

      // A rejected AddDeviceOps.ready call must clear its cached height so the next check retries.
      failNextReady = true;
      currentHeight = 540;
      triggerResizeBatch([sheetEl]);
      expect(readyHeights).toEqual([420, 500, 540]);
      await Promise.resolve();
      await Promise.resolve();
      triggerResizeBatch([sheetEl]);
      expect(readyHeights).toEqual([420, 500, 540, 540]);

      stopProbe();
    } finally {
      dom!.window.HTMLElement.prototype.getBoundingClientRect = origRect;
    }
  });
});
