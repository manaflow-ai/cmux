// l10n-allow-file: test fixtures.
import { afterEach, describe, expect, test } from "bun:test";
import { act, useEffect, useLayoutEffect } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { observeElementResize } from "../src/ui/sharedResizeObserver";
import { SCROLLING_ATTRIBUTE } from "../src/scrollers";
import { settleReact } from "./support/domTeardown";

type ROCallback = (entries: ResizeObserverEntry[], observer: ResizeObserver) => void;

const scope = globalThis as Record<string, unknown>;
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "NodeFilter",
  "Element",
  "HTMLElement",
  "HTMLButtonElement",
  "HTMLTextAreaElement",
  "Text",
  "Range",
  "DOMRect",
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
let saved: Array<[string, boolean, unknown]> = [];
let roRecords: Array<{ cb: ROCallback; targets: Set<Element> }> = [];
let pendingRafs: Array<{ id: number; cb: FrameRequestCallback }> = [];
let nextRafId = 1;
let docHidden = false;

function makeRect(left: number, top: number, width: number, height: number): DOMRect {
  return {
    x: left,
    y: top,
    left,
    top,
    width,
    height,
    right: left + width,
    bottom: top + height,
    toJSON() {
      return this;
    },
  } as DOMRect;
}

function setVisibility(hidden: boolean) {
  docHidden = hidden;
  if (!dom) return;
  dom.window.document.dispatchEvent(new dom.window.Event("visibilitychange"));
}

function triggerResize(targets: Element[]) {
  const entries = targets.map((target) => ({
    target,
    contentRect: target.getBoundingClientRect(),
  })) as unknown as ResizeObserverEntry[];
  for (const rec of roRecords.slice()) {
    const matched = entries.filter((entry) => rec.targets.has(entry.target));
    if (matched.length > 0) rec.cb(matched, {} as ResizeObserver);
  }
}

function flushRafs() {
  const queued = [...pendingRafs];
  pendingRafs = [];
  for (const item of queued) item.cb(16);
}

function installDom(bodyHtml = "<main id=root></main>") {
  dom = new JSDOM(`<!doctype html><html><body>${bodyHtml}</body></html>`, {
    url: "https://cmux.test/",
    pretendToBeVisual: true,
  });
  roRecords = [];
  pendingRafs = [];
  nextRafId = 1;
  docHidden = false;

  const win = dom.window;
  Object.defineProperty(win.document, "hidden", {
    configurable: true,
    get: () => docHidden,
  });
  Object.defineProperty(win.document, "visibilityState", {
    configurable: true,
    get: () => (docHidden ? "hidden" : "visible"),
  });

  class MockResizeObserver {
    private readonly rec: { cb: ROCallback; targets: Set<Element> };
    constructor(cb: ROCallback) {
      this.rec = { cb, targets: new Set<Element>() };
      roRecords.push(this.rec);
    }
    observe(target: Element) {
      this.rec.targets.add(target);
    }
    unobserve(target: Element) {
      this.rec.targets.delete(target);
    }
    disconnect() {
      this.rec.targets.clear();
      roRecords = roRecords.filter((r) => r !== this.rec);
    }
  }

  const mockRaf = (cb: FrameRequestCallback) => {
    const id = nextRafId++;
    pendingRafs.push({ id, cb });
    return id;
  };
  const mockCancelRaf = (id: number) => {
    pendingRafs = pendingRafs.filter((item) => item.id !== id);
  };

  const Rect =
    win.DOMRect ??
    class DOMRectPolyfill {
      x: number;
      y: number;
      width: number;
      height: number;
      left: number;
      top: number;
      right: number;
      bottom: number;
      constructor(x = 0, y = 0, width = 0, height = 0) {
        this.x = x;
        this.y = y;
        this.width = width;
        this.height = height;
        this.left = x;
        this.top = y;
        this.right = x + width;
        this.bottom = y + height;
      }
      toJSON() {
        return this;
      }
    };

  Object.defineProperty(win, "ResizeObserver", { configurable: true, writable: true, value: MockResizeObserver });
  Object.defineProperty(win, "requestAnimationFrame", { configurable: true, writable: true, value: mockRaf });
  Object.defineProperty(win, "cancelAnimationFrame", { configurable: true, writable: true, value: mockCancelRaf });
  Object.defineProperty(win, "innerWidth", { configurable: true, writable: true, value: 1000 });
  Object.defineProperty(win, "innerHeight", { configurable: true, writable: true, value: 800 });

  saved = KEYS.map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    NodeFilter: win.NodeFilter,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLButtonElement: win.HTMLButtonElement,
    HTMLTextAreaElement: win.HTMLTextAreaElement,
    Text: win.Text,
    Range: win.Range,
    DOMRect: Rect,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    PointerEvent: win.MouseEvent,
    FocusEvent: win.FocusEvent,
    KeyboardEvent: win.KeyboardEvent,
    MutationObserver: win.MutationObserver,
    ResizeObserver: MockResizeObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: mockRaf,
    cancelAnimationFrame: mockCancelRaf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return win;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = undefined;
  }
  await settleReact();
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  saved = [];
  roRecords = [];
  pendingRafs = [];
  dom?.window.close();
  dom = undefined;
});

describe("Wave 30 zero-shift annotations, markdown file pane, lists, and GoBack", () => {
  test("AnnotationOverlay updates marker positions in Phase 2 without rAF lag, ignores 0x0 collapse, and defers while hidden", async () => {
    const win = installDom();
    const { AnnotationOverlay } = await import("../src/annotations/AnnotationOverlay");

    const scroller = win.document.createElement("div");
    scroller.style.position = "relative";
    const text = win.document.createTextNode("Annotated target prose");
    scroller.appendChild(text);
    const mount = win.document.getElementById("root")!;
    win.document.body.insertBefore(scroller, mount);

    let scrollerRect = makeRect(0, 0, 800, 600);
    let rangeRects: DOMRect[] = [makeRect(100, 120, 80, 20)];
    scroller.getBoundingClientRect = () => scrollerRect;
    Object.defineProperty(scroller, "clientWidth", { configurable: true, get: () => scrollerRect.width });

    const range = win.document.createRange();
    range.setStart(text, 0);
    range.setEnd(text, 9);
    range.getClientRects = () => rangeRects as unknown as DOMRectList;
    range.getBoundingClientRect = () => rangeRects[0] ?? makeRect(0, 0, 0, 0);

    const surface = {
      candidate: () => undefined,
      range: () => range,
      clip: () => ({ top: 0, bottom: 600 }),
      bounds: () => ({ left: 0, right: 800 }),
      watched: () => ({ root: scroller }),
      keeps: () => false,
      scroller: () => scroller,
    };
    const store = {
      draft: { annotations: [{ id: "ann-1", annotation: "note" }] },
      add: () => {},
      edit: () => {},
      close: () => {},
      save: () => {},
      remove: () => {},
    };
    const labels = {
      addToChat: "Add",
      marker: (n: number) => `Annotation ${n}`,
      note: "Note",
      placeholder: "Comment",
      send: "Send",
      comment: "Comment",
      add: "Add",
      delete: "Delete",
      cancel: "Cancel",
      save: "Save",
    };

    root = createRoot(mount);
    await act(async () => {
      root!.render(
        <AnnotationOverlay doc={win.document} enabled surface={surface} store={store as never} labels={labels} />,
      );
    });

    const marker = () => win.document.querySelector<HTMLButtonElement>(".cv-annotation-marker");
    expect(marker()).not.toBeNull();
    const initialTop = marker()!.style.top;
    pendingRafs = [];

    // ResizeObserver updates marker position in Phase 2 (sibling probe still sees old DOM in Phase 1)
    // and commits synchronously before paint without waiting for rAF.
    const probe = win.document.createElement("div");
    win.document.body.appendChild(probe);
    let topDuringPhase1 = "";
    const stopProbe = observeElementResize(probe, () => {
      topDuringPhase1 = marker()?.style.top ?? "";
    });

    rangeRects = [makeRect(100, 260, 80, 20)];
    act(() => {
      triggerResize([scroller, probe]);
    });
    expect(topDuringPhase1).toBe(initialTop);
    const movedTop = marker()!.style.top;
    expect(movedTop).not.toBe(initialTop);
    expect(pendingRafs.length).toBe(0);

    // Transient 0x0 root collapse during ResizeObserver preserves placed markers instead of wiping them.
    scrollerRect = makeRect(0, 0, 0, 0);
    rangeRects = [];
    act(() => {
      triggerResize([scroller]);
    });
    expect(marker()).not.toBeNull();
    expect(marker()!.style.top).toBe(movedTop);

    // Hidden tab defers resize updates without scheduling rAFs, then reconciles on visibility restore.
    setVisibility(true);
    scrollerRect = makeRect(0, 0, 800, 600);
    rangeRects = [makeRect(100, 340, 80, 20)];
    act(() => {
      triggerResize([scroller]);
      win.dispatchEvent(new win.Event("resize"));
    });
    expect(pendingRafs.length).toBe(0);
    expect(marker()!.style.top).toBe(movedTop);

    act(() => {
      setVisibility(false);
    });
    const afterRestoreTop = marker()!.style.top;
    expect(afterRestoreTop).not.toBe(movedTop);

    // P2 #1: Hiding while a window resize rAF is queued must mark pending so returning reconciles markers.
    rangeRects = [makeRect(100, 420, 80, 20)];
    act(() => {
      win.dispatchEvent(new win.Event("resize"));
    });
    expect(pendingRafs.length).toBeGreaterThan(0);
    act(() => {
      setVisibility(true);
    });
    expect(pendingRafs.length).toBe(0);
    expect(marker()!.style.top).toBe(afterRestoreTop);
    act(() => {
      setVisibility(false);
    });
    expect(marker()!.style.top).not.toBe(afterRestoreTop);

    stopProbe();
  });

  test("AnnotationOverlay reconciles selection toolbar after hiding with a queued or hidden selectionchange", async () => {
    const win = installDom();
    const { AnnotationOverlay } = await import("../src/annotations/AnnotationOverlay");

    const scroller = win.document.createElement("div");
    scroller.style.position = "relative";
    const text = win.document.createTextNode("Selectable annotated text");
    scroller.appendChild(text);
    const mount = win.document.getElementById("root")!;
    win.document.body.insertBefore(scroller, mount);
    scroller.getBoundingClientRect = () => makeRect(0, 0, 800, 600);
    Object.defineProperty(scroller, "clientWidth", { configurable: true, get: () => 800 });

    let currentCandidate: { rect: DOMRect } | undefined = { rect: makeRect(100, 120, 90, 20) };
    const surface = {
      candidate: () => currentCandidate,
      range: () => undefined,
      clip: () => ({ top: 0, bottom: 600 }),
      bounds: () => ({ left: 0, right: 800 }),
      watched: () => ({ root: scroller }),
      keeps: () => false,
      scroller: () => scroller,
    };
    const store = {
      draft: { annotations: [] },
      add: () => {},
      edit: () => {},
      close: () => {},
      save: () => {},
      remove: () => {},
    };
    const labels = {
      addToChat: "Add",
      marker: (n: number) => `Annotation ${n}`,
      note: "Note",
      placeholder: "Comment",
      send: "Send",
      comment: "Comment",
      add: "Add",
      delete: "Delete",
      cancel: "Cancel",
      save: "Save",
    };

    root = createRoot(mount);
    await act(async () => {
      root!.render(
        <AnnotationOverlay doc={win.document} enabled surface={surface} store={store as never} labels={labels} />,
      );
    });
    pendingRafs = [];

    // Queue selection update while visible, then hide before the rAF fires: returning must show toolbar.
    act(() => {
      win.document.dispatchEvent(new win.Event("selectionchange"));
    });
    expect(pendingRafs.length).toBe(1);
    act(() => {
      setVisibility(true);
    });
    expect(pendingRafs.length).toBe(0);
    expect(win.document.querySelector(".cv-annotation-toolbar")).toBeNull();

    act(() => {
      setVisibility(false);
    });
    expect(win.document.querySelector(".cv-annotation-toolbar")).not.toBeNull();

    // Clearing selection while hidden must clear the stale toolbar when returning.
    act(() => {
      setVisibility(true);
    });
    currentCandidate = undefined;
    act(() => {
      win.document.dispatchEvent(new win.Event("selectionchange"));
    });
    expect(pendingRafs.length).toBe(0);
    act(() => {
      setVisibility(false);
    });
    expect(win.document.querySelector(".cv-annotation-toolbar")).toBeNull();
  });

  test("MarkdownFilePane resets scrollTop synchronously in useLayoutEffect on file switch and pauses scrollspy while hidden", async () => {
    const win = installDom();
    const { MarkdownFilePane } = await import("../src/pages/files/MarkdownFilePane");
    const mount = win.document.getElementById("root")!;
    root = createRoot(mount);

    let scrollTopAtPassiveEffect = -1;
    function Spy({ file, seq }: { file: Parameters<typeof MarkdownFilePane>[0]["file"]; seq: number }) {
      useEffect(() => {
        const scroller = mount.querySelector<HTMLDivElement>(".fv-md-scroll");
        if (scroller) scrollTopAtPassiveEffect = scroller.scrollTop;
      }, [seq]);
      return (
        <MarkdownFilePane
          file={file}
          reading={{ font: "sans", size: 15, width: "68ch" }}
          onChange={() => {}}
          onSave={() => {}}
        />
      );
    }

    const fileA = {
      path: "/docs/a.md",
      name: "a.md",
      text: "# One\n\nBody\n\n## Two\n\nMore",
      savedText: "# One\n\nBody\n\n## Two\n\nMore",
      hash: "h1",
      navSeq: 1,
      loadSeq: 1,
      size: 28,
      binary: false,
      readOnly: false,
      loading: false,
      saving: false,
      dirty: false,
    };
    const fileB = {
      ...fileA,
      path: "/docs/b.md",
      name: "b.md",
      text: "# Alpha\n\nText\n\n## Beta\n\nMore",
      savedText: "# Alpha\n\nText\n\n## Beta\n\nMore",
      hash: "h2",
      navSeq: 2,
      loadSeq: 2,
    };

    const editorReady = new Promise<void>((resolve) => {
      const hasEditor = () => Boolean(mount.querySelector(".fv-outline, .ProseMirror, [contenteditable]"));
      if (hasEditor()) {
        resolve();
        return;
      }
      const mo = new win.MutationObserver(() => {
        if (hasEditor()) {
          mo.disconnect();
          resolve();
        }
      });
      mo.observe(mount, { childList: true, subtree: true });
    });

    await act(async () => {
      root!.render(<Spy file={fileA} seq={1} />);
    });
    await act(async () => {
      await editorReady;
    });

    const scroller = mount.querySelector<HTMLDivElement>(".fv-md-scroll")!;
    expect(scroller).not.toBeNull();
    scroller.scrollTop = 320;

    // Hidden scroll events must not queue scrollspy rAFs.
    setVisibility(true);
    pendingRafs = [];
    act(() => {
      scroller.dispatchEvent(new win.Event("scroll"));
    });
    expect(pendingRafs.length).toBe(0);
    setVisibility(false);

    // Switching files must reset scrollTop to 0 in useLayoutEffect BEFORE passive useEffect runs.
    await act(async () => {
      root!.render(<Spy file={fileB} seq={2} />);
    });
    expect(scroller.scrollTop).toBe(0);
    expect(scrollTopAtPassiveEffect).toBe(0);
  });

  test("NeedsYouPanel scrolls the focused row into view synchronously in useLayoutEffect before passive effects", async () => {
    const win = installDom();
    const { NeedsYouPanel } = await import("../src/agent-session/acpmux/needsYou/NeedsYou");
    const mount = win.document.getElementById("root")!;
    root = createRoot(mount);

    const events: string[] = [];
    const origScrollIntoView = win.HTMLElement.prototype.scrollIntoView;
    win.HTMLElement.prototype.scrollIntoView = function () {
      events.push("scrollIntoView");
    };

    try {
      const items = [
        {
          id: "ask-1",
          kind: "approval" as const,
          sessionId: "s1",
          who: { name: "Claude", chief: false },
          ask: "Run check 1?",
          answers: [{ id: "allow", label: "Allow", tone: "allow" as const }],
        },
        {
          id: "ask-2",
          kind: "approval" as const,
          sessionId: "s2",
          who: { name: "Claude", chief: false },
          ask: "Run check 2?",
          answers: [{ id: "allow", label: "Allow", tone: "allow" as const }],
        },
      ];
      const actions = {
        answer: () => Promise.resolve(),
        goTo: () => {},
        ask: () => Promise.resolve(),
      };

      function Wrapper({ focus }: { focus?: string }) {
        useEffect(() => {
          if (focus) events.push("passiveEffect");
        }, [focus]);
        return <NeedsYouPanel items={items} actions={actions} focus={focus} />;
      }

      await act(async () => {
        root!.render(<Wrapper focus="ask-2" />);
      });

      expect(events).toEqual(["scrollIntoView", "passiveEffect"]);
    } finally {
      win.HTMLElement.prototype.scrollIntoView = origScrollIntoView;
    }
  });

  test("QueueScreen scrolls the active row into view synchronously in useLayoutEffect before passive effects", async () => {
    const win = installDom();
    const { QueueScreen } = await import("../src/agent-session/acpmux/queue/QueueScreen");
    const { createQueueCache } = await import("../src/agent-session/acpmux/queue/useQueue");
    const mount = win.document.getElementById("root")!;
    root = createRoot(mount);

    const events: string[] = [];
    const origScrollIntoView = win.HTMLElement.prototype.scrollIntoView;
    win.HTMLElement.prototype.scrollIntoView = function () {
      events.push("scrollIntoView");
    };

    try {
      const reply = {
        now: 1_700_000_000_000,
        peersOmitted: [],
        total: 1,
        items: [
          {
            id: "q-1",
            kind: "approval" as const,
            sessionId: "s1",
            title: "Chat 1",
            ask: "Approve command?",
            at: 1_699_999_995_000,
            impact: 10,
            impactReasons: [],
            score: 100,
            options: [{ optionId: "allow", name: "Allow", kind: "allow_once" }],
          },
        ],
      };

      const cache = createQueueCache();
      cache.keep({ phase: "ready", reply: reply as never });
      cache.readAt("");

      function Wrapper() {
        useEffect(() => {
          events.push("passiveEffect");
        }, []);
        return (
          <QueueScreen
            load={() => Promise.resolve(reply as never)}
            answer={() => Promise.resolve("answered" as const)}
            verdict={() => Promise.resolve()}
            open={() => {}}
            exportAudit={() => Promise.resolve(0)}
            cache={cache as never}
          />
        );
      }

      await act(async () => {
        root!.render(<Wrapper />);
      });

      expect(events).toEqual(["scrollIntoView", "passiveEffect"]);
    } finally {
      win.HTMLElement.prototype.scrollIntoView = origScrollIntoView;
    }
  });

  test("GoBack installs scroller fade and flashes thumb synchronously in useLayoutEffect before passive effects", async () => {
    const win = installDom();
    const { GoBack } = await import("../src/pages/changelog/GoBack");
    const mount = win.document.getElementById("root")!;
    root = createRoot(mount);

    const strings = { language: "en", t: (key: string) => key, format: (key: string) => key };
    const builds = [
      {
        build: "101",
        version: "1.0.101",
        date: "2026-12-28",
        installed: false,
        kept: true,
        switchable: true,
        pulled: false,
        titles: ["Change 1"],
      },
      {
        build: "100",
        version: "1.0.100",
        date: "2026-12-27",
        installed: false,
        kept: true,
        switchable: true,
        pulled: false,
        titles: ["Change 2"],
      },
      {
        build: "99",
        version: "1.0.99",
        date: "2026-12-26",
        installed: false,
        kept: true,
        switchable: true,
        pulled: false,
        titles: ["Change 3"],
      },
    ];

    const origScrollHeight = Object.getOwnPropertyDescriptor(win.HTMLElement.prototype, "scrollHeight");
    const origClientHeight = Object.getOwnPropertyDescriptor(win.HTMLElement.prototype, "clientHeight");
    Object.defineProperty(win.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return (this as HTMLElement).classList.contains("wn-goback-builds") ? 300 : 0;
      },
    });
    Object.defineProperty(win.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return (this as HTMLElement).classList.contains("wn-goback-builds") ? 120 : 0;
      },
    });

    try {
      let scrollingAtLayout = false;
      let scrollingAtPassive = false;

      function Wrapper() {
        useLayoutEffect(() => {
          const list = mount.querySelector<HTMLElement>(".wn-goback-builds");
          scrollingAtLayout = Boolean(list?.hasAttribute(SCROLLING_ATTRIBUTE));
        }, []);
        useEffect(() => {
          const list = mount.querySelector<HTMLElement>(".wn-goback-builds");
          scrollingAtPassive = Boolean(list?.hasAttribute(SCROLLING_ATTRIBUTE));
        }, []);
        return (
          <GoBack
            goBack={{ build: "101", label: "nightly 101", kept: true, title: "Go Back" }}
            builds={builds as never}
            open
            strings={strings}
            actions={{ openChangelog: () => undefined, goBack: () => Promise.resolve(null) }}
          />
        );
      }

      await act(async () => {
        root!.render(<Wrapper />);
      });

      expect(scrollingAtLayout).toBe(true);
      expect(scrollingAtPassive).toBe(true);
      flushRafs();
    } finally {
      if (origScrollHeight) Object.defineProperty(win.HTMLElement.prototype, "scrollHeight", origScrollHeight);
      if (origClientHeight) Object.defineProperty(win.HTMLElement.prototype, "clientHeight", origClientHeight);
    }
  });
});
