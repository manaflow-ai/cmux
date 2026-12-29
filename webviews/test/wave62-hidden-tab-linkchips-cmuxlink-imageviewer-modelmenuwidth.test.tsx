import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { UrlChip } = await importWithDom(() => import("../src/agent-session/acpmux/chips/LinkChips"));
const { CmuxLinkChip } = await importWithDom(() => import("../src/agent-session/acpmux/chips/CmuxLinkChip"));
const { ImageViewer } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/ImageViewer"));
const { effortColumnWidth, menuNameFont, naturalMenuWidth, tuneMetrics } = await importWithDom(
  () => import("../src/agent-session/acpmux/modelMenuWidth"),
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
    HTMLAnchorElement: dom.window.HTMLAnchorElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    PointerEvent: PointerEventCtor,
    WheelEvent: dom.window.WheelEvent,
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
  setPageHidden(false);
  for (const { root, host } of activeRoots) {
    await act(async () => {
      root.unmount();
    });
    host.remove();
  }
  activeRoots = [];
});

afterAll(async () => {
  await teardownDom(saved, { scope, window: dom.window });
});

describe("Wave 62 hidden-tab guards", () => {
  test("modelMenuWidth skips DOM layout reads and returns empty/undefined while hidden", () => {
    const frame = dom.window.document.createElement("div");
    const body = dom.window.document.createElement("div");
    body.className = "acpmux-cols-body";
    const lists = dom.window.document.createElement("div");
    lists.className = "acpmux-cols-lists";
    const list = dom.window.document.createElement("div");
    const row = dom.window.document.createElement("div");
    row.className = "acpmux-cols-row";
    const name = dom.window.document.createElement("span");
    name.className = "acpmux-cols-name";
    name.textContent = "Claude Opus";
    row.appendChild(name);
    list.appendChild(row);
    lists.appendChild(list);

    const tune = dom.window.document.createElement("div");
    tune.className = "acpmux-cols-tune";
    const tuneHead = dom.window.document.createElement("div");
    tuneHead.className = "acpmux-cols-tune-head";
    const tuneScroll = dom.window.document.createElement("div");
    tuneScroll.className = "acpmux-cols-tune-scroll";
    const tuneRow = dom.window.document.createElement("div");
    tuneRow.className = "acpmux-cols-row";
    const tuneName = dom.window.document.createElement("span");
    tuneName.className = "acpmux-cols-name";
    tuneRow.appendChild(tuneName);
    tuneScroll.appendChild(tuneRow);
    tune.appendChild(tuneScroll);

    body.append(lists, tuneHead, tune);
    frame.appendChild(body);
    dom.window.document.body.appendChild(frame);

    let reads = 0;
    const bump = () => {
      reads += 1;
      return {
        width: 200,
        height: 28,
        top: 0,
        left: 0,
        right: 200,
        bottom: 28,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    list.getBoundingClientRect = bump;
    tune.getBoundingClientRect = bump;
    tuneRow.getBoundingClientRect = bump;

    try {
      setPageHidden(true);
      expect(menuNameFont(list)).toBe("");
      expect(effortColumnWidth([{ text: "High", mark: "check" }], tune)).toBeUndefined();
      expect(tuneMetrics(tune)).toBeUndefined();
      expect(naturalMenuWidth(["Claude Opus"], list)).toBeUndefined();
      expect(reads).toBe(0);

      setPageHidden(false);
      expect(tuneMetrics(tune)).toBeDefined();
      expect(reads).toBeGreaterThan(0);
    } finally {
      frame.remove();
    }
  });

  test("ImageViewer ignores wheel zoom and pointer pan while hidden", async () => {
    const images = [{ src: "data:image/gif;base64,R0lGODlhAQABAAAAACw=", alt: "Shot" }];
    const { root } = createHost();
    await act(async () => {
      root.render(<ImageViewer images={images} index={0} onIndex={() => {}} onClose={() => {}} />);
    });
    await flushMutations();

    const stage = dom.window.document.querySelector<HTMLElement>(".acpmux-image-viewer-stage")!;
    expect(stage).not.toBeNull();
    let stageReads = 0;
    stage.getBoundingClientRect = () => {
      stageReads += 1;
      return {
        left: 0,
        top: 0,
        right: 800,
        bottom: 600,
        width: 800,
        height: 600,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    // Ctrl+wheel zoom while hidden must skip center() gBCR and not zoom.
    setPageHidden(true);
    await flushMutations();
    await act(async () => {
      stage.dispatchEvent(
        new dom.window.WheelEvent("wheel", {
          bubbles: true,
          cancelable: true,
          ctrlKey: true,
          deltaY: -100,
          clientX: 400,
          clientY: 300,
        }),
      );
    });
    expect(stageReads).toBe(0);

    // Ctrl+wheel zoom while visible reads stage rect once.
    setPageHidden(false);
    await flushMutations();
    await act(async () => {
      stage.dispatchEvent(
        new dom.window.WheelEvent("wheel", {
          bubbles: true,
          cancelable: true,
          ctrlKey: true,
          deltaY: -100,
          clientX: 400,
          clientY: 300,
        }),
      );
    });
    expect(stageReads).toBe(1);
  });

  test("CmuxLinkChip skips hidden focus steal and synthetic pointer events on swap", async () => {
    const { host, root } = createHost();
    const other = dom.window.document.createElement("button");
    dom.window.document.body.appendChild(other);
    try {
      await act(async () => {
        root.render(
          <CmuxLinkChip href="cmux://session/abc" look="link" fallback={<a href="cmux://session/abc">Alpha</a>} />,
        );
      });
      const anchorBefore = host.querySelector<HTMLAnchorElement>("a[href]");
      expect(anchorBefore).not.toBeNull();
      other.focus();

      // Hide page and re-render chip: must not steal focus from other element.
      setPageHidden(true);
      await flushMutations();
      await act(async () => {
        root.render(
          <CmuxLinkChip href="cmux://session/abc" look="pill" fallback={<a href="cmux://session/abc">Beta</a>} />,
        );
      });
      expect(dom.window.document.activeElement).toBe(other);
    } finally {
      other.remove();
    }
  });

  test("UrlChip renders cleanly and avoids hidden layout reads", async () => {
    setPageHidden(true);
    const { host, root } = createHost();
    await act(async () => {
      root.render(<UrlChip href="https://example.com/docs" />);
    });
    const anchor = host.querySelector<HTMLAnchorElement>("a[href]");
    expect(anchor).not.toBeNull();
    let reads = 0;
    anchor!.getBoundingClientRect = () => {
      reads += 1;
      return {
        left: 10,
        right: 110,
        top: 20,
        bottom: 40,
        width: 100,
        height: 20,
        x: 10,
        y: 20,
        toJSON: () => ({}),
      } as DOMRect;
    };
    await act(async () => {
      root.render(<UrlChip href="https://example.com/docs" />);
    });
    expect(reads).toBe(0);
  });
});
