// l10n-allow-file: test fixtures.
import { afterEach, describe, expect, test } from "bun:test";
import { act, useState } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { observeElementResize } from "../src/ui/sharedResizeObserver";
import { MORE_ABOVE_ATTRIBUTE, MORE_BELOW_ATTRIBUTE, installScrollEdges } from "../src/scrollers";
import { followTextCenter } from "../src/agent-session/acpmux/composerTextCenter";
import { ComposerListAnchor, ComposerListLayer } from "../src/agent-session/acpmux/backdropLayer";
import { drawSkeleton, dropSkeleton } from "../src/agent-session/acpmux/chatSnapshot/skeleton";
import {
  useUnderSessionInfo,
  useUnderSessionInfoRoom,
} from "../src/agent-session/acpmux/session-info/underSessionInfo";
import { useStepAside } from "../src/agent-session/acpmux/session-info/stepAside";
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
  "HTMLCanvasElement",
  "Event",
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

function installDom(bodyHtml = "<main id=root></main>") {
  dom = new JSDOM(`<!doctype html><html><body>${bodyHtml}</body></html>`, {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  roCallbacks = [];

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
  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: MockResizeObserver });

  for (const key of KEYS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLCanvasElement: win.HTMLCanvasElement,
    Event: win.Event,
    MutationObserver: win.MutationObserver,
    ResizeObserver: MockResizeObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame.bind(win),
    cancelAnimationFrame: win.cancelAnimationFrame.bind(win),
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
    scrollHeight,
    scrollTop,
    offsetWidth,
    offsetHeight,
    offsetTop,
  }: {
    width: number;
    height: number;
    top?: number;
    left?: number;
    scrollHeight?: number;
    scrollTop?: number;
    offsetWidth?: number;
    offsetHeight?: number;
    offsetTop?: number;
  },
) {
  Object.defineProperty(el, "clientWidth", { configurable: true, get: () => width });
  Object.defineProperty(el, "clientHeight", { configurable: true, get: () => height });
  if (scrollHeight !== undefined) {
    Object.defineProperty(el, "scrollHeight", { configurable: true, get: () => scrollHeight });
  }
  if (scrollTop !== undefined) {
    Object.defineProperty(el, "scrollTop", { configurable: true, writable: true, value: scrollTop });
  }
  if (offsetWidth !== undefined) {
    Object.defineProperty(el, "offsetWidth", { configurable: true, get: () => offsetWidth });
  }
  if (offsetHeight !== undefined) {
    Object.defineProperty(el, "offsetHeight", { configurable: true, get: () => offsetHeight });
  }
  if (offsetTop !== undefined) {
    Object.defineProperty(el, "offsetTop", { configurable: true, get: () => offsetTop });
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
});

describe("Wave 13 zero-shift composer, backdrop, scrollers, skeleton, and session-info", () => {
  test("followTextCenter defers DOM probe & --acpmux-text-drop write to Phase 2 on resize", () => {
    const { win, doc } = installDom(
      `<div class="acpmux-composer-box" data-composer-grid=""><div id="field"><div contenteditable="true">hi</div></div></div>`,
    );
    const box = doc.querySelector<HTMLElement>(".acpmux-composer-box")!;
    const field = doc.getElementById("field")!;
    const editable = field.querySelector<HTMLElement>("[contenteditable]")!;
    editable.style.fontSize = "14px";
    editable.style.fontFamily = "sans-serif";
    editable.style.lineHeight = "20px";

    // Stub canvas 2d context so capHeight measurement runs deterministically in JSDOM.
    const origGetContext = win.HTMLCanvasElement.prototype.getContext;
    win.HTMLCanvasElement.prototype.getContext = (() => ({
      font: "",
      measureText: () => ({ actualBoundingBoxAscent: 10 }),
    })) as unknown as typeof win.HTMLCanvasElement.prototype.getContext;

    try {
      const stop = followTextCenter(field)!;
      expect(stop).toBeDefined();
      const initialDrop = box.style.getPropertyValue("--acpmux-text-drop");
      expect(initialDrop).not.toBe("");

      // Change line-height so resize triggers a real re-probe: Phase-1 probe must still see old drop.
      editable.style.lineHeight = "28px";
      const probe = doc.createElement("div");
      doc.body.appendChild(probe);
      let dropInPhase1 = "";
      const stopProbe = observeElementResize(probe, () => {
        dropInPhase1 = box.style.getPropertyValue("--acpmux-text-drop");
      });

      triggerResizeBatch([field, probe]);
      expect(dropInPhase1).toBe(initialDrop);
      expect(box.style.getPropertyValue("--acpmux-text-drop")).not.toBe(initialDrop);

      stopProbe();
      stop();
    } finally {
      win.HTMLCanvasElement.prototype.getContext = origGetContext;
    }
  });

  test("ComposerListLayer defers resize placement to Phase 2 and ignores hidden 0x0 collapse", () => {
    const { doc, mount } = installDom(
      `<div class="acpmux-backdrop-host" id="host"><div class="acpmux-composer-box" id="box"></div></div><main id="root"></main>`,
    );
    const box = doc.getElementById("box")!;
    setBoxMetrics(box, { width: 400, height: 60, left: 20, top: 300 });

    root = createRoot(mount);
    act(() => {
      root!.render(
        <ComposerListAnchor box={box}>
          <ComposerListLayer>
            <div className="list-content">Item</div>
          </ComposerListLayer>
        </ComposerListAnchor>,
      );
    });

    const layer = doc.querySelector<HTMLElement>(".acpmux-composer-list-layer")!;
    expect(layer).not.toBeNull();
    expect(layer.style.width).toBe("400px");

    // Resize box to 520x80: Phase-1 probe must see old width ("400px"); Phase 2 writes "520px".
    setBoxMetrics(box, { width: 520, height: 80, left: 20, top: 280 });
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let widthInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      widthInPhase1 = layer.style.width;
    });

    triggerResizeBatch([box, probe]);
    expect(widthInPhase1).toBe("400px");
    expect(layer.style.width).toBe("520px");

    // Hidden-tab 0x0 collapse: layer must preserve its last placed width ("520px")!
    setBoxMetrics(box, { width: 0, height: 0, left: 0, top: 0 });
    triggerResizeBatch([box]);
    expect(layer.style.width).toBe("520px");

    stopProbe();
  });

  test("installScrollEdges defers attribute writes to Phase 2 and preserves fade attrs on hidden 0x0 collapse", () => {
    const { doc } = installDom(`<div id="scroller"><div id="child"></div></div>`);
    const scroller = doc.getElementById("scroller")!;
    setBoxMetrics(scroller, { width: 300, height: 200, scrollHeight: 800, scrollTop: 100 });

    const stop = installScrollEdges(scroller);
    expect(scroller.hasAttribute(MORE_ABOVE_ATTRIBUTE)).toBe(true);
    expect(scroller.hasAttribute(MORE_BELOW_ATTRIBUTE)).toBe(true);

    // Resize so content fits without scrolling: Phase-1 probe still sees MORE_BELOW=true; Phase 2 clears it.
    setBoxMetrics(scroller, { width: 300, height: 900, scrollHeight: 800, scrollTop: 0 });
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let belowInPhase1 = false;
    const stopProbe = observeElementResize(probe, () => {
      belowInPhase1 = scroller.hasAttribute(MORE_BELOW_ATTRIBUTE);
    });

    triggerResizeBatch([scroller, probe]);
    expect(belowInPhase1).toBe(true);
    expect(scroller.hasAttribute(MORE_BELOW_ATTRIBUTE)).toBe(false);

    // Re-enter overflowing state, then collapse to hidden 0x0: fade attributes must be preserved!
    setBoxMetrics(scroller, { width: 300, height: 200, scrollHeight: 800, scrollTop: 100 });
    triggerResizeBatch([scroller]);
    expect(scroller.hasAttribute(MORE_ABOVE_ATTRIBUTE)).toBe(true);
    expect(scroller.hasAttribute(MORE_BELOW_ATTRIBUTE)).toBe(true);

    setBoxMetrics(scroller, { width: 0, height: 0, scrollHeight: 0, scrollTop: 0 });
    triggerResizeBatch([scroller]);
    expect(scroller.hasAttribute(MORE_ABOVE_ATTRIBUTE)).toBe(true);
    expect(scroller.hasAttribute(MORE_BELOW_ATTRIBUTE)).toBe(true);

    stopProbe();
    stop();
  });

  test("chatSnapshot skeleton followShownPrompt defers field placement writes to Phase 2 on resize", () => {
    const { doc } = installDom(
      `<div id="copy"><div class="acpmux-composer"><div class="acpmux-composer-prompt"><div contenteditable="true" id="prompt"></div></div></div></div>`,
    );
    const copy = doc.getElementById("copy")!;
    const prompt = doc.getElementById("prompt")!;
    setBoxMetrics(prompt, { width: 360, height: 40, left: 24, top: 500 });

    const field = drawSkeleton(doc, copy, prompt)!;
    expect(field).not.toBeNull();
    expect(field.style.width).toBe("360px");
    expect(field.style.top).toBe("500px");

    // Resize prompt to 480x44 at top 460: Phase-1 probe must still see old width ("360px"); Phase 2 writes "480px".
    setBoxMetrics(prompt, { width: 480, height: 44, left: 24, top: 460 });
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let widthInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      widthInPhase1 = field.style.width;
    });

    triggerResizeBatch([prompt, probe]);
    expect(widthInPhase1).toBe("360px");
    expect(field.style.width).toBe("480px");
    expect(field.style.top).toBe("460px");

    stopProbe();
    dropSkeleton(field);
  });

  test("useUnderSessionInfo and useUnderSessionInfoRoom preserve CSS vars across hidden-tab 0x0 collapse", () => {
    const { doc, mount } = installDom(
      `<div class="acpmux-shell" id="shell"><aside class="acpmux-session-info" id="panel"></aside><div class="acpmux-main"><div class="acpmux-stage" id="stage"></div></div><div id="card"></div></div><main id="root"></main>`,
    );
    const shell = doc.getElementById("shell")!;
    const panel = doc.getElementById("panel")!;
    const card = doc.getElementById("card")!;

    setBoxMetrics(panel, { width: 280, height: 180, offsetWidth: 280, offsetHeight: 180, offsetTop: 12 });
    setBoxMetrics(card, { width: 280, height: 96, offsetWidth: 280, offsetHeight: 96 });

    function Harness() {
      useUnderSessionInfo(shell, true, false, 12);
      useUnderSessionInfoRoom(card);
      return null;
    }

    root = createRoot(mount);
    act(() => {
      root!.render(<Harness />);
    });

    const initialTop = shell.style.getPropertyValue("--acpmux-session-info-under-top");
    const initialRight = shell.style.getPropertyValue("--acpmux-session-info-under-right");
    const initialRoom = shell.style.getPropertyValue("--acpmux-session-info-under-room");
    expect(initialTop).not.toBe("");
    expect(initialRight).not.toBe("");
    expect(initialRoom).not.toBe("0px");

    // Hidden-tab 0x0 collapse: panel and card collapse to 0x0 while visibilityState stays visible.
    setBoxMetrics(panel, { width: 0, height: 0, offsetWidth: 0, offsetHeight: 0, offsetTop: 0 });
    setBoxMetrics(card, { width: 0, height: 0, offsetWidth: 0, offsetHeight: 0 });
    triggerResizeBatch([panel, card]);

    expect(shell.style.getPropertyValue("--acpmux-session-info-under-top")).toBe(initialTop);
    expect(shell.style.getPropertyValue("--acpmux-session-info-under-right")).toBe(initialRight);
    expect(shell.style.getPropertyValue("--acpmux-session-info-under-room")).toBe(initialRoom);
  });

  test("useStepAside commits return from narrowed split synchronously in Phase 2 via flushSync", () => {
    const { doc, mount } = installDom(`<div class="acpmux-shell" id="shell"></div><main id="root"></main>`);
    const shell = doc.getElementById("shell")!;
    setBoxMetrics(shell, { width: 800, height: 600 });

    let triggerStep: (() => void) | undefined;
    function Harness() {
      const [lit] = useState<readonly string[]>([]);
      const sa = useStepAside(lit, shell);
      triggerStep = sa.step;
      return <div id="aside-state" data-aside={String(sa.aside)} />;
    }

    root = createRoot(mount);
    act(() => {
      root!.render(<Harness />);
    });
    act(() => {
      triggerStep!();
    });
    const marker = mount.querySelector<HTMLElement>("#aside-state")!;
    expect(marker.dataset.aside).toBe("true");

    // Narrow the shell (a split opened beside chat) so `opened` becomes true.
    setBoxMetrics(shell, { width: 500, height: 600 });
    triggerResizeBatch([shell]);
    expect(marker.dataset.aside).toBe("true");

    // Widen back to 800: Phase-1 probe sees aside="true", Phase 2 synchronously commits aside="false".
    setBoxMetrics(shell, { width: 800, height: 600 });
    const probe = doc.createElement("div");
    doc.body.appendChild(probe);
    let asideInPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      asideInPhase1 = marker.dataset.aside ?? "";
    });

    triggerResizeBatch([shell, probe]);
    expect(asideInPhase1).toBe("true");
    expect(marker.dataset.aside).toBe("false");

    stopProbe();
  });
});
