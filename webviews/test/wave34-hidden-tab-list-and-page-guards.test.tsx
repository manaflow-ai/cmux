// l10n-allow-file: test fixtures.
import { afterEach, beforeEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { DrillList, VIRTUAL_THRESHOLD, type DrillSection } from "../src/ui/DrillList";
import { UpdatedNotes } from "../src/pages/changelog/UpdatedNotes";
import type { UpdateHighlights, UpdateSurfaceActions } from "../src/pages/changelog/updateHighlights";
import changelogStringsTable from "../src/pages/changelog/generated/strings.json";
import { AddDeviceSheetPage } from "../src/pages/add-device/AddDeviceSheetPage";
import { AddDeviceOps, type AddDeviceSnapshot } from "../src/pages/add-device/types";
import { MarkdownPage } from "../src/pages/markdown/MarkdownPage";
import { MarkdownStore } from "../src/pages/markdown/store";
import { createStrings } from "../src/pages/shared/i18n";
import markdownStringsTable from "../src/pages/markdown/generated/strings.json";
import type { PageClient } from "../src/pages/shared/pageClient";
import { MediaPlayer } from "../src/agent-session/acpmux/chips/ReplyMedia";
import { settleReact } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
let saved: Map<string, unknown>;
let dom: JSDOM;
let root: Root;
let hiddenFlag = false;

interface ResizeRecord {
  target: Element;
  callback: ResizeObserverCallback;
}

let resizeRecords: ResizeRecord[] = [];

function makeMockResizeObserver() {
  return class MockResizeObserver {
    private readonly callback: ResizeObserverCallback;
    private readonly targets = new Set<Element>();
    constructor(callback: ResizeObserverCallback) {
      this.callback = callback;
    }
    observe(target: Element) {
      this.targets.add(target);
      resizeRecords.push({ target, callback: this.callback });
    }
    unobserve(target: Element) {
      this.targets.delete(target);
      resizeRecords = resizeRecords.filter((r) => !(r.target === target && r.callback === this.callback));
    }
    disconnect() {
      for (const target of this.targets) this.unobserve(target);
    }
  };
}

function fireResize(target: Element, width = 400, height = 300) {
  const entry = {
    target,
    contentRect: {
      width,
      height,
      top: 0,
      left: 0,
      right: width,
      bottom: height,
      x: 0,
      y: 0,
      toJSON: () => ({}),
    } as DOMRectReadOnly,
    borderBoxSize: [],
    contentBoxSize: [],
    devicePixelContentBoxSize: [],
  } as unknown as ResizeObserverEntry;
  const snapshot = resizeRecords.slice();
  for (const record of snapshot) {
    if (record.target === target) {
      record.callback([entry], {} as ResizeObserver);
    }
  }
}

function setVisibility(hidden: boolean) {
  hiddenFlag = hidden;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

beforeEach(() => {
  hiddenFlag = false;
  resizeRecords = [];
  dom = new JSDOM('<!doctype html><html><body><div id="root"></div></body></html>', {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  Object.defineProperty(dom.window.document, "hidden", {
    configurable: true,
    get: () => hiddenFlag,
  });
  Object.defineProperty(dom.window.document, "visibilityState", {
    configurable: true,
    get: () => (hiddenFlag ? "hidden" : "visible"),
  });
  const MockRO = makeMockResizeObserver();
  (dom.window as unknown as Record<string, unknown>).ResizeObserver = MockRO;

  const keys = [
    "window",
    "document",
    "navigator",
    "Node",
    "Element",
    "HTMLElement",
    "HTMLInputElement",
    "HTMLVideoElement",
    "Event",
    "MouseEvent",
    "PointerEvent",
    "FocusEvent",
    "KeyboardEvent",
    "ResizeObserver",
    "getComputedStyle",
    "requestAnimationFrame",
    "cancelAnimationFrame",
    "IS_REACT_ACT_ENVIRONMENT",
  ];
  saved = new Map(keys.map((k) => [k, scope[k]]));
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    Element: dom.window.Element,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    HTMLVideoElement: dom.window.HTMLVideoElement,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    PointerEvent: dom.window.PointerEvent,
    FocusEvent: dom.window.FocusEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    ResizeObserver: MockRO,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  root = createRoot(dom.window.document.getElementById("root")!);
});

afterEach(async () => {
  await act(async () => {
    root.unmount();
  });
  await settleReact();
  for (const [k, v] of saved) {
    if (v === undefined) delete scope[k];
    else scope[k] = v;
  }
  dom.window.close();
});

describe("Wave 34 hidden-tab resize & measurement guards", () => {
  test("DrillList defers windowed resize flushSync while hidden and reconciles on visibility restore", async () => {
    const items = Array.from({ length: VIRTUAL_THRESHOLD + 30 }, (_, i) => ({ id: `row-${i}`, label: `Item ${i}` }));
    const sections: DrillSection<{ id: string; label: string }>[] = [{ id: "all", items }];
    let heightReads = 0;
    let currentHeight = 120;

    hiddenFlag = true;
    await act(async () => {
      root.render(
        <DrillList
          sections={sections}
          getKey={(item) => item.id}
          renderItem={(item) => <span>{item.label}</span>}
          query=""
          onQueryChange={() => {}}
          label="Filter"
          placeholder="Filter"
          listLabel="Items"
          highlight={0}
          onHighlight={() => {}}
          onEnter={() => {}}
          onUp={() => {}}
          onChoose={() => {}}
          onCancel={() => {}}
          onActivate={() => {}}
        />,
      );
    });

    const scroller = dom.window.document.querySelector<HTMLElement>('[role="listbox"]')!;
    expect(scroller).toBeTruthy();
    Object.defineProperty(scroller, "clientHeight", {
      configurable: true,
      get: () => {
        heightReads += 1;
        return currentHeight;
      },
    });
    const beforeHiddenResize = heightReads;

    await act(async () => {
      currentHeight = 360;
      fireResize(scroller, 320, 360);
    });
    expect(heightReads).toBe(beforeHiddenResize);

    await act(async () => {
      setVisibility(false);
    });
    expect(heightReads).toBeGreaterThan(beforeHiddenResize);
  });

  test("UpdatedNotes defers below-count measurements while hidden and reconciles on visibility restore", async () => {
    const data: UpdateHighlights = {
      version: "2.0.0-nightly.100",
      build: "100",
      fromVersion: "2.0.0-nightly.99",
      fromBuild: "99",
      source: "whatsNew",
      language: "en",
      items: Array.from({ length: 6 }, (_, i) => ({
        id: `n-${i}`,
        title: `Change ${i}`,
        summary: `Summary ${i}`,
        category: "new" as const,
      })),
      rest: [],
      moreCount: 0,
      changelog: { from: "2.0.0-nightly.99", to: "2.0.0-nightly.100" },
    };
    const strings = createStrings(changelogStringsTable);
    const actions: UpdateSurfaceActions = {
      openChangelog: () => {},
      dismiss: () => {},
    };

    hiddenFlag = true;
    await act(async () => {
      root.render(<UpdatedNotes data={data} look="flat" head="mono" strings={strings} actions={actions} />);
    });

    const scrollerEl = dom.window.document.querySelector<HTMLElement>(".wn-notes-scroll")!;
    expect(scrollerEl).toBeTruthy();
    let rectCalls = 0;
    let scrollerBottom = 100;
    Object.defineProperty(scrollerEl, "clientHeight", { configurable: true, get: () => 100 });
    Object.defineProperty(scrollerEl, "clientWidth", { configurable: true, get: () => 300 });
    scrollerEl.getBoundingClientRect = () => {
      rectCalls += 1;
      return {
        top: 0,
        left: 0,
        right: 300,
        bottom: scrollerBottom,
        width: 300,
        height: scrollerBottom,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    await act(async () => {
      scrollerBottom = 240;
      fireResize(scrollerEl, 300, 240);
    });
    expect(rectCalls).toBe(0);

    await act(async () => {
      setVisibility(false);
    });
    expect(rectCalls).toBeGreaterThan(0);
  });

  test("AddDeviceSheetPage skips hidden getBoundingClientRect and AddDeviceOps.ready until visible", async () => {
    const readyCalls: number[] = [];
    const snapshot: AddDeviceSnapshot = {
      screen: "home",
      localDeviceName: "Mac",
      platform: "macOrLinux",
      installMode: "script",
      scriptCommand: "curl -fsSL https://cmux.com/install.sh | sh",
      brewCommand: "brew install cmux",
      windowsCommand: "irm https://cmux.com/install.ps1 | iex",
      canPair: true,
      canEnterCode: true,
    } as unknown as AddDeviceSnapshot;

    const client: PageClient = {
      async call<R>(op: string, params?: unknown): Promise<R> {
        if (op === AddDeviceOps.ready) {
          readyCalls.push((params as { height: number }).height);
          return {} as R;
        }
        if (op === AddDeviceOps.state) return snapshot as unknown as R;
        return {} as R;
      },
      async subscribe() {
        return () => {};
      },
      handle: () => () => {},
    };

    hiddenFlag = true;
    await act(async () => {
      root.render(<AddDeviceSheetPage client={client} />);
    });
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });

    const sheet = dom.window.document.querySelector<HTMLElement>(".cmux-add-device")!;
    expect(sheet).toBeTruthy();
    let rectCalls = 0;
    let sheetHeight = 420;
    sheet.getBoundingClientRect = () => {
      rectCalls += 1;
      return {
        top: 0,
        left: 0,
        right: 480,
        bottom: sheetHeight,
        width: 480,
        height: sheetHeight,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    expect(readyCalls).toEqual([]);
    await act(async () => {
      sheetHeight = 510;
      fireResize(sheet, 480, 510);
    });
    expect(rectCalls).toBe(0);
    expect(readyCalls).toEqual([]);

    await act(async () => {
      setVisibility(false);
    });
    expect(rectCalls).toBeGreaterThan(0);
    expect(readyCalls).toEqual([510]);
  });

  test("MarkdownPage paneWidth skips --md-pane-width writes while hidden and reconciles on restore", async () => {
    const client: PageClient = {
      async call<R>(): Promise<R> {
        return {} as R;
      },
      async subscribe() {
        return () => {};
      },
      handle: () => () => {},
    };
    const store = new MarkdownStore(client);
    const strings = createStrings(markdownStringsTable);

    hiddenFlag = true;
    await act(async () => {
      root.render(<MarkdownPage store={store} strings={strings} editorRef={() => {}} />);
    });

    const main = dom.window.document.querySelector<HTMLElement>("main.md-scroll")!;
    expect(main).toBeTruthy();
    let currentWidth = 720;
    Object.defineProperty(main, "clientWidth", {
      configurable: true,
      get: () => currentWidth,
    });
    expect(main.style.getPropertyValue("--md-pane-width")).toBe("");

    await act(async () => {
      currentWidth = 860;
      fireResize(main, 860, 500);
    });
    expect(main.style.getPropertyValue("--md-pane-width")).toBe("");

    await act(async () => {
      setVisibility(false);
    });
    expect(main.style.getPropertyValue("--md-pane-width")).toBe("860px");
  });

  test("ReplyMedia MediaPlayer defers video height reads while hidden and reconciles short layout on restore", async () => {
    hiddenFlag = true;
    await act(async () => {
      root.render(
        <MediaPlayer src="blob:test-video" source="/tmp/clip.mp4" kind="video" name="clip.mp4" onError={() => {}} />,
      );
    });

    const video = dom.window.document.querySelector<HTMLVideoElement>("video")!;
    const media = dom.window.document.querySelector<HTMLElement>(".cv-media")!;
    expect(video).toBeTruthy();
    let rectCalls = 0;
    let videoHeight = 90;
    video.getBoundingClientRect = () => {
      rectCalls += 1;
      return {
        top: 0,
        left: 0,
        right: 320,
        bottom: videoHeight,
        width: 320,
        height: videoHeight,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    expect(media.classList.contains("has-short-video")).toBe(false);
    await act(async () => {
      fireResize(video, 320, 90);
    });
    expect(rectCalls).toBe(0);
    expect(media.classList.contains("has-short-video")).toBe(false);

    await act(async () => {
      setVisibility(false);
    });
    expect(rectCalls).toBeGreaterThan(0);
    expect(media.classList.contains("has-short-video")).toBe(true);
  });
});
