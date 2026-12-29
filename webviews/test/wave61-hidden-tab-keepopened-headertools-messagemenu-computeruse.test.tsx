import { afterAll, afterEach, beforeAll, describe, expect, jest, mock, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { keepOpenedLine, openedLineAt } = await importWithDom(
  () => import("../src/agent-session/acpmux/conversation/keepOpenedLineModel"),
);
const { ChatHeaderTools } = await importWithDom(() => import("../src/agent-session/acpmux/header/ChatHeaderTools"));
const { PREVIEW_INTENT_DELAY } = await importWithDom(
  () => import("../src/agent-session/acpmux/header/headerToolPreviewPlacement"),
);
const { installMessageMenuReporter, openForkMenu, openMessageMenu, setMessageMenuSource } = await importWithDom(
  () => import("../src/agent-session/acpmux/conversation/messageMenu"),
);
const { ComputerUsePreviewCard } = await importWithDom(
  () => import("../src/agent-session/acpmux/computerUse/ComputerUsePreviewCard"),
);
const { setComputerUsePreviewControls } = await importWithDom(
  () => import("../src/agent-session/acpmux/computerUse/computerUsePreview"),
);
const { setPaneLanguage } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));
const { PAGE_HIDDEN_ATTRIBUTE } = await importWithDom(() => import("../src/ui/spinnerClock"));

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];

function setPageHidden(hidden: boolean) {
  if (hidden) dom.window.document.documentElement.setAttribute(PAGE_HIDDEN_ATTRIBUTE, "true");
  else dom.window.document.documentElement.removeAttribute(PAGE_HIDDEN_ATTRIBUTE);
}

async function flushMutations() {
  await act(async () => {
    await Promise.resolve();
    await Promise.resolve();
  });
}

function createHost(): { host: HTMLDivElement; root: Root } {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.appendChild(host);
  const root = createRoot(host);
  activeRoots.push({ root, host });
  return { host, root };
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const PointerEventCtor =
    (dom.window as unknown as { PointerEvent?: typeof PointerEvent }).PointerEvent ??
    (class FakePointerEvent extends dom.window.MouseEvent {
      pointerId: number;
      constructor(type: string, init: PointerEventInit = {}) {
        super(type, init);
        this.pointerId = init.pointerId ?? 1;
      }
    } as unknown as typeof PointerEvent);
  Object.assign(dom.window, { PointerEvent: PointerEventCtor });

  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    MouseEvent: dom.window.MouseEvent,
    PointerEvent: PointerEventCtor,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, replacements);
  setPaneLanguage("en");
});

afterEach(async () => {
  jest.useRealTimers();
  setPageHidden(false);
  for (const { root, host } of activeRoots) {
    await act(async () => {
      root.unmount();
    });
    host.remove();
  }
  setComputerUsePreviewControls(false);
  activeRoots = [];
});

afterAll(async () => {
  await teardownDom(saved, { scope, window: dom.window });
});

describe("Wave 61 hidden-tab guards", () => {
  test("keepOpenedLineModel skips hidden layout reads and scroll adjustments", () => {
    const box = dom.window.document.createElement("div");
    const btn = dom.window.document.createElement("button");
    btn.setAttribute("aria-expanded", "true");
    btn.setAttribute("data-tool-id", "call-1");
    box.appendChild(btn);
    dom.window.document.body.appendChild(box);

    let reads = 0;
    btn.getBoundingClientRect = () => {
      reads += 1;
      return {
        top: 120,
        bottom: 148,
        left: 0,
        right: 200,
        width: 200,
        height: 28,
        x: 0,
        y: 120,
        toJSON: () => ({}),
      } as DOMRect;
    };

    try {
      setPageHidden(true);
      expect(openedLineAt(box)).toBeUndefined();
      keepOpenedLine(box, { selector: 'button[data-tool-id="call-1"]', top: 60 });
      expect(reads).toBe(0);

      setPageHidden(false);
      const found = openedLineAt(box);
      expect(found).toEqual({ selector: 'button[data-tool-id="call-1"]', top: 120 });
      expect(reads).toBe(1);
    } finally {
      box.remove();
    }
  });

  test("ChatHeaderTools skips hidden hover preview layout reads/timers and dismisses active preview on hide", async () => {
    const { host, root } = createHost();
    await act(async () => {
      root.render(
        <ChatHeaderTools
          motion="animated-morph"
          onTerminal={() => {}}
          onBrowser={() => {}}
          menu={() => []}
          summary={() => undefined}
        />,
      );
    });
    const toolBtn = host.querySelector<HTMLButtonElement>("button[data-quick-action]")!;
    expect(toolBtn).not.toBeNull();

    let reads = 0;
    toolBtn.getBoundingClientRect = () => {
      reads += 1;
      return {
        left: 100,
        right: 132,
        top: 8,
        bottom: 36,
        width: 32,
        height: 28,
        x: 100,
        y: 8,
        toJSON: () => ({}),
      } as DOMRect;
    };

    jest.useFakeTimers();

    // Pointer enter while hidden must skip gBCR and skip dwell timer.
    setPageHidden(true);
    await flushMutations();
    await act(async () => {
      toolBtn.dispatchEvent(new dom.window.MouseEvent("pointerover", { bubbles: true }));
      jest.advanceTimersByTime(PREVIEW_INTENT_DELAY + 50);
    });
    expect(reads).toBe(0);
    expect(dom.window.document.querySelector(".acpmux-tool-preview")).toBeNull();

    // Pointer enter while visible schedules dwell; hiding before dwell fires cancels it.
    setPageHidden(false);
    await flushMutations();
    await act(async () => {
      toolBtn.dispatchEvent(new dom.window.MouseEvent("pointerout", { bubbles: true }));
      toolBtn.dispatchEvent(new dom.window.MouseEvent("pointerover", { bubbles: true }));
    });
    expect(reads).toBe(1);
    setPageHidden(true);
    await flushMutations();
    await act(async () => {
      jest.advanceTimersByTime(PREVIEW_INTENT_DELAY + 50);
    });
    expect(dom.window.document.querySelector(".acpmux-tool-preview")).toBeNull();
  });

  test("messageMenu skips hidden openForkMenu/openMessageMenu calls and clears open popup mark on hide", async () => {
    const posted: unknown[] = [];
    const uninstallReporter = installMessageMenuReporter(dom.window.document, () => ({
      postMessage: (body) => posted.push(body),
    }));
    setMessageMenuSource((rowId) =>
      rowId === "row-1" ? ({ rowId, kind: "assistant", text: "Hello", actions: [] } as never) : undefined,
    );
    const anchor = dom.window.document.createElement("button");
    dom.window.document.body.appendChild(anchor);
    let reads = 0;
    anchor.getBoundingClientRect = () => {
      reads += 1;
      return {
        left: 40,
        top: 80,
        right: 70,
        bottom: 104,
        width: 30,
        height: 24,
        x: 40,
        y: 80,
        toJSON: () => ({}),
      } as DOMRect;
    };

    try {
      setPageHidden(true);
      expect(openForkMenu(3, anchor)).toBe(false);
      expect(openMessageMenu("row-1", anchor)).toBe(false);
      expect(reads).toBe(0);
      expect(posted.length).toBe(0);
      expect(anchor.hasAttribute("data-popup-open")).toBe(false);

      setPageHidden(false);
      expect(openMessageMenu("row-1", anchor)).toBe(true);
      expect(reads).toBe(1);
      expect(posted.length).toBe(1);
      expect(anchor.hasAttribute("data-popup-open")).toBe(true);

      // Hiding clears the open popup mark cleanly.
      setPageHidden(true);
      await flushMutations();
      expect(anchor.hasAttribute("data-popup-open")).toBe(false);
    } finally {
      anchor.remove();
      setMessageMenuSource(undefined);
      uninstallReporter();
    }
  });

  test("ComputerUsePreviewCard ignores hidden pointerdown/resize and cancels in-flight drag on hide", async () => {
    setComputerUsePreviewControls(true);
    const onMove = mock(() => {});
    const preview = {
      session: "cu-1",
      app: "Safari",
      done: false,
      frame: "data:image/gif;base64,R0lGODlhAQABAAAAACw=",
    };
    const { host, root } = createHost();
    // Mount with null preview first so transitioning null -> active verifies stable hook order.
    await act(async () => {
      root.render(<ComputerUsePreviewCard preview={null} onClose={() => {}} onMove={onMove} />);
    });
    expect(host.firstElementChild).toBeNull();
    await act(async () => {
      root.render(<ComputerUsePreviewCard preview={preview} onClose={() => {}} onMove={onMove} />);
    });
    const card = host.firstElementChild as HTMLElement;
    const bodyBtn = card.querySelector<HTMLButtonElement>("button.cu-preview__surface, button")!;
    expect(card).not.toBeNull();
    expect(bodyBtn).not.toBeNull();

    let cardReads = 0;
    Object.defineProperty(card, "offsetParent", { configurable: true, get: () => host });
    host.getBoundingClientRect = () =>
      ({
        left: 0,
        top: 0,
        right: 900,
        bottom: 700,
        width: 900,
        height: 700,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      }) as DOMRect;
    card.getBoundingClientRect = () => {
      cardReads += 1;
      return {
        left: 600,
        top: 60,
        right: 860,
        bottom: 260,
        width: 260,
        height: 200,
        x: 600,
        y: 60,
        toJSON: () => ({}),
      } as DOMRect;
    };

    // Pointer down while hidden skips layout reads and does not start drag.
    setPageHidden(true);
    await flushMutations();
    await act(async () => {
      bodyBtn.dispatchEvent(
        new (dom.window as unknown as { PointerEvent: typeof PointerEvent }).PointerEvent("pointerdown", {
          bubbles: true,
          button: 0,
          pointerId: 1,
          clientX: 650,
          clientY: 100,
        }),
      );
    });
    expect(cardReads).toBe(0);

    // Start drag while visible, hide mid-drag, then release -> drag was cancelled so onMove is not called.
    setPageHidden(false);
    await flushMutations();
    const PE = (dom.window as unknown as { PointerEvent: typeof PointerEvent }).PointerEvent;
    await act(async () => {
      bodyBtn.dispatchEvent(
        new PE("pointerdown", { bubbles: true, button: 0, pointerId: 2, clientX: 650, clientY: 100 }),
      );
      bodyBtn.dispatchEvent(
        new PE("pointermove", { bubbles: true, button: 0, pointerId: 2, clientX: 520, clientY: 180 }),
      );
    });
    expect(cardReads).toBeGreaterThan(0);

    setPageHidden(true);
    await flushMutations();
    await act(async () => {
      bodyBtn.dispatchEvent(
        new PE("pointerup", { bubbles: true, button: 0, pointerId: 2, clientX: 520, clientY: 180 }),
      );
    });
    expect(onMove).not.toHaveBeenCalled();

    // Toggling preview between null and active keeps hook order stable across early returns.
    await act(async () => {
      root.render(<ComputerUsePreviewCard preview={null} onClose={() => {}} onMove={onMove} />);
    });
    await act(async () => {
      root.render(<ComputerUsePreviewCard preview={preview} onClose={() => {}} onMove={onMove} />);
    });
    expect(host.firstElementChild).not.toBeNull();
  });
});
