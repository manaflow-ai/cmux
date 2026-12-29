import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, useMemo, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "./support/domTeardown";
import { PromptText } from "../src/agent-session/acpmux/conversation/PromptText";
import { useStepWindow, windowedSteps } from "../src/agent-session/acpmux/conversation/stepWindow";

type ROEntry = { target: Element; contentRect?: { width: number } };
type ROCallback = (entries: ROEntry[]) => void;

class ControlledResizeObserver {
  static instances: ControlledResizeObserver[] = [];
  cb: ROCallback;
  targets = new Set<Element>();
  constructor(cb: ROCallback) {
    this.cb = cb;
    ControlledResizeObserver.instances.push(this);
  }
  observe(target: Element) {
    this.targets.add(target);
  }
  unobserve(target: Element) {
    this.targets.delete(target);
  }
  disconnect() {
    this.targets.clear();
  }
  static trigger(target: Element, width = 320) {
    for (const inst of ControlledResizeObserver.instances) {
      if (!inst.targets.has(target)) continue;
      inst.cb([{ target, contentRect: { width } }]);
    }
  }
}

function setDocHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

const scope = globalThis as Record<string, unknown>;
let activeDom: JSDOM | null = null;
let activeRoot: Root | null = null;
let saved: Array<[string, boolean, unknown]> = [];

function installDom() {
  ControlledResizeObserver.instances = [];
  const dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  activeDom = dom;
  const win = dom.window as unknown as Window & typeof globalThis;
  const pendingRaf = new Map<number, FrameRequestCallback>();
  let nextRaf = 1;
  let rafScheduled = 0;
  let rafCancelled = 0;
  win.requestAnimationFrame = ((cb: FrameRequestCallback) => {
    rafScheduled += 1;
    const id = nextRaf++;
    pendingRaf.set(id, cb);
    return id;
  }) as typeof win.requestAnimationFrame;
  win.cancelAnimationFrame = (id: number) => {
    if (pendingRaf.delete(id)) rafCancelled += 1;
  };
  (win as unknown as { ResizeObserver: unknown }).ResizeObserver = ControlledResizeObserver;

  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    ResizeObserver: ControlledResizeObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: win.requestAnimationFrame,
    cancelAnimationFrame: win.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((k) => [k, k in scope, scope[k]]);
  Object.assign(scope, replacements);

  return {
    win,
    doc: win.document,
    container: win.document.getElementById("root")!,
    get rafScheduled() {
      return rafScheduled;
    },
    get rafCancelled() {
      return rafCancelled;
    },
    get rafPending() {
      return pendingRaf.size;
    },
  };
}

afterEach(async () => {
  if (activeRoot) {
    await act(async () => {
      activeRoot?.unmount();
    });
    activeRoot = null;
  }
  await settleReact();
  for (const [k, had, v] of saved) {
    if (had) scope[k] = v;
    else delete scope[k];
  }
  saved = [];
  activeDom?.window.close();
  activeDom = null;
  ControlledResizeObserver.instances = [];
});

test("PromptText shared ResizeObserver defers hidden-tab measurement and flushSync until visible", async () => {
  const { win, doc, container } = installDom();
  setDocHidden(doc, true);
  activeRoot = createRoot(container);
  await act(async () => {
    activeRoot!.render(
      <div className="cv-user__bubble">
        <PromptText rowId="wave40-prompt-1" text={"Short prompt that wraps tall when narrow"} show={(s) => s} />
      </div>,
    );
  });

  const bubble = doc.querySelector(".cv-user__bubble") as HTMLDivElement | null;
  const textNode = doc.querySelector(".cv-user__text") as HTMLDivElement | null;
  expect(bubble).not.toBeNull();
  expect(textNode).not.toBeNull();
  textNode!.style.lineHeight = "20px";

  let styleReads = 0;
  const origStyle = win.getComputedStyle.bind(win);
  win.getComputedStyle = ((el: Element, pseudo?: string | null) => {
    if (el === textNode) styleReads += 1;
    return origStyle(el, pseudo);
  }) as typeof win.getComputedStyle;
  Object.defineProperty(bubble!, "clientWidth", { configurable: true, get: () => 300 });
  const typed = textNode!.firstElementChild as HTMLElement | null;
  expect(typed).not.toBeNull();
  (win.Range.prototype as unknown as { getBoundingClientRect: () => DOMRect }).getBoundingClientRect = () =>
    ({ left: 0, top: 0, right: 300, bottom: 600, width: 300, height: 600, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
  typed!.getBoundingClientRect = () =>
    ({ left: 0, top: 0, right: 300, bottom: 600, width: 300, height: 600, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
  textNode!.getBoundingClientRect = () =>
    ({ left: 0, top: 0, right: 300, bottom: 600, width: 300, height: 600, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
  Object.defineProperty(textNode!, "scrollHeight", { configurable: true, get: () => 260 });

  // Hidden ResizeObserver delivery must not read styles/layout or flip collapse state.
  await act(async () => {
    ControlledResizeObserver.trigger(bubble!, 300);
  });
  expect(styleReads).toBe(0);
  expect(textNode!.classList.contains("is-clamped")).toBe(false);

  // Becoming visible reconciles the queued measurement and reveals the Show more toggle.
  await act(async () => {
    setDocHidden(doc, false);
  });
  expect(styleReads).toBeGreaterThan(0);
  expect(textNode!.classList.contains("is-clamped")).toBe(true);
});

test("useStepWindow cancels queued scroll rAF on hide, skips hidden resize/scroll work, and reconciles on show", async () => {
  const env = installDom();
  const { doc, win, container } = env;

  function Harness() {
    const listRef = useRef<HTMLDivElement>(null);
    const keys = useMemo(() => Array.from({ length: 60 }, (_, i) => `s${i}`), []);
    const pieces = useStepWindow({ list: listRef, keys });
    return (
      <div className="acpmux-scroll" style={{ height: 240, overflow: "auto" }}>
        <div ref={listRef} className="cv-steps__list">
          {windowedSteps(pieces, (from, to) =>
            keys.slice(from, to).map((k) => (
              <div key={k} data-step={k} style={{ height: 24 }}>
                {k}
              </div>
            )),
          )}
        </div>
      </div>
    );
  }

  activeRoot = createRoot(container);
  await act(async () => {
    activeRoot!.render(<Harness />);
  });

  const scroller = doc.querySelector(".acpmux-scroll") as HTMLDivElement;
  const list = doc.querySelector(".cv-steps__list") as HTMLDivElement;
  let rectReads = 0;
  list.getClientRects = () =>
    [{ left: 0, top: 0, right: 300, bottom: 1440, width: 300, height: 1440 } as DOMRect] as unknown as DOMRectList;
  list.getBoundingClientRect = () => {
    rectReads += 1;
    return {
      left: 0,
      top: 0,
      right: 300,
      bottom: 1440,
      width: 300,
      height: 1440,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    } as DOMRect;
  };
  scroller.getBoundingClientRect = () =>
    ({ left: 0, top: 0, right: 300, bottom: 240, width: 300, height: 240, x: 0, y: 0, toJSON: () => ({}) }) as DOMRect;
  Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => 240 });
  Object.defineProperty(scroller, "scrollHeight", { configurable: true, get: () => 1440 });

  // Scroll while visible queues rAF; hiding cancels it and marks work pending.
  await act(async () => {
    scroller.dispatchEvent(new win.Event("scroll"));
  });
  expect(env.rafPending).toBe(1);

  await act(async () => {
    setDocHidden(doc, true);
  });
  expect(env.rafPending).toBe(0);
  expect(env.rafCancelled).toBeGreaterThanOrEqual(1);

  // Hidden scroll & ResizeObserver deliveries schedule no rAF and do no layout reads.
  const scheduledBeforeHidden = env.rafScheduled;
  const readsBeforeHidden = rectReads;
  await act(async () => {
    scroller.dispatchEvent(new win.Event("scroll"));
    ControlledResizeObserver.trigger(list, 300);
  });
  expect(env.rafScheduled).toBe(scheduledBeforeHidden);
  expect(rectReads).toBe(readsBeforeHidden);

  // Restoring visibility reconciles the deferred step window measurement.
  await act(async () => {
    setDocHidden(doc, false);
  });
  expect(rectReads).toBeGreaterThan(readsBeforeHidden);
});
