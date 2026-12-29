import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;

type FakeResizeObserverController = {
  trigger: (target: Element, rect: DOMRect) => void;
};

function makeRect(width: number, height: number, top = 0): DOMRect {
  return {
    x: 0,
    y: top,
    top,
    left: 0,
    width,
    height,
    right: width,
    bottom: top + height,
    toJSON: () => ({}),
  } as DOMRect;
}

function installFakeResizeObserver(win: Window & typeof globalThis): FakeResizeObserverController {
  const listeners = new Map<Element, Set<ResizeObserverCallback>>();
  const instances = new Map<ResizeObserverCallback, ResizeObserver>();

  class FakeResizeObserver {
    private readonly cb: ResizeObserverCallback;
    private readonly targets = new Set<Element>();

    constructor(cb: ResizeObserverCallback) {
      this.cb = cb;
      instances.set(cb, this as unknown as ResizeObserver);
    }

    observe(target: Element) {
      this.targets.add(target);
      let set = listeners.get(target);
      if (!set) {
        set = new Set();
        listeners.set(target, set);
      }
      set.add(this.cb);
    }

    unobserve(target: Element) {
      this.targets.delete(target);
      listeners.get(target)?.delete(this.cb);
    }

    disconnect() {
      for (const target of this.targets) listeners.get(target)?.delete(this.cb);
      this.targets.clear();
    }
  }

  win.ResizeObserver = FakeResizeObserver as unknown as typeof ResizeObserver;
  scope.ResizeObserver = FakeResizeObserver;

  return {
    trigger(target, rect) {
      const cbs = [...(listeners.get(target) ?? [])];
      for (const cb of cbs) {
        const observer = instances.get(cb)!;
        cb(
          [
            {
              target,
              contentRect: rect,
              borderBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
              contentBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
              devicePixelContentBoxSize: [{ blockSize: rect.height, inlineSize: rect.width }],
            } as unknown as ResizeObserverEntry,
          ],
          observer,
        );
      }
    },
  };
}

function setDocHidden(doc: Document, hidden: boolean) {
  Object.defineProperty(doc, "hidden", { configurable: true, get: () => hidden });
  Object.defineProperty(doc, "visibilityState", {
    configurable: true,
    get: () => (hidden ? "hidden" : "visible"),
  });
  doc.dispatchEvent(new doc.defaultView!.Event("visibilitychange"));
}

function setupDom() {
  const dom = new JSDOM("<!doctype html><html><body><div id='root'></div></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLDivElement: win.HTMLDivElement,
    HTMLSpanElement: win.HTMLSpanElement,
    HTMLButtonElement: win.HTMLButtonElement,
    Event: win.Event,
    CustomEvent: win.CustomEvent,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      void Promise.resolve().then(() => cb(0));
      return 1;
    },
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, replacements);
  return { dom, saved };
}

const moduleDom = setupDom();
const [
  nextStepMod,
  subsessionMod,
  subsessionsStoreMod,
  disclosureMod,
  statusIslandMod,
  statusIslandModelMod,
  needsYouModelMod,
  hatQuestionsMod,
  menuWindowRowsMod,
] = await Promise.all([
  import("../src/agent-session/acpmux/conversation/NextStepCard"),
  import("../src/agent-session/acpmux/conversation/SubsessionCallCard"),
  import("../src/agent-session/acpmux/subagents/subsessions"),
  import("../src/agent-session/acpmux/conversation/transcriptDisclosure"),
  import("../src/agent-session/acpmux/statusIsland/StatusIsland"),
  import("../src/agent-session/acpmux/statusIsland/model"),
  import("../src/agent-session/acpmux/needsYou/model"),
  import("../src/agent-session/acpmux/question/HatQuestions"),
  import("../src/ui/MenuWindowRows"),
]);

afterAll(async () => {
  await teardownDom(moduleDom.saved, { window: moduleDom.dom.window, scope });
});

describe("Wave 28 zero-shift NextStepCard, SubsessionCallCard, StatusIsland, HatQuestions, and MenuWindowRows", () => {
  test("NextStepCard defers hidden ResizeObserver overflow updates and flushes synchronously on visibility return", async () => {
    const { dom, saved } = setupDom();
    try {
      const ro = installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, false);

      let containerHeight = 80;
      let childScrollHeight = 140;
      let childClientHeight = 60;

      const host = doc.getElementById("root")!;
      const root = createRoot(host);

      await act(async () => {
        root.render(
          createElement(nextStepMod.NextStepCard, {
            ask: {
              question: "Proceed with the database migration now?",
              detail: "Applies three schema indexes on the staging cluster.",
              options: [{ label: "Yes, proceed" }, { label: "Wait" }],
            },
            onAnswer: async () => {},
          }),
        );
      });

      const textEl = host.querySelector<HTMLElement>(".cv-next-step__text")!;
      expect(textEl).not.toBeNull();
      Object.defineProperty(textEl, "clientHeight", { configurable: true, get: () => containerHeight });
      const firstChild = textEl.children[0] as HTMLElement;
      Object.defineProperty(firstChild, "clientHeight", { configurable: true, get: () => childClientHeight });
      Object.defineProperty(firstChild, "scrollHeight", { configurable: true, get: () => childScrollHeight });

      // Trigger visible resize -> clipped becomes true ("Show more" button appears).
      await act(async () => {
        ro.trigger(textEl, makeRect(300, 80));
      });
      expect(host.querySelector(".cv-next-step__more")).not.toBeNull();

      // Hide page and fire a resize while hidden where text would no longer overflow.
      setDocHidden(doc, true);
      childScrollHeight = 60;
      ro.trigger(textEl, makeRect(600, 80));
      // Clipped state is preserved while hidden.
      expect(host.querySelector(".cv-next-step__more")).not.toBeNull();

      // Reveal synchronously outside act(): flushSync updates DOM immediately.
      setDocHidden(doc, false);
      expect(host.querySelector(".cv-next-step__more")).toBeNull();

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window, scope });
    }
  });

  test("SubsessionCallCard defers hidden ResizeObserver overflow updates and flushes synchronously on visibility return", async () => {
    const { dom, saved } = setupDom();
    try {
      const ro = installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, false);

      let clientHeight = 60;
      let scrollHeight = 140;

      const host = doc.getElementById("root")!;
      const root = createRoot(host);
      const store = new subsessionsStoreMod.SubsessionStore();

      await act(async () => {
        root.render(
          createElement(
            disclosureMod.TranscriptDisclosureProvider,
            null,
            createElement(
              subsessionsStoreMod.SubsessionContext.Provider,
              { value: store },
              createElement(subsessionMod.SubsessionCallCard, {
                call: {
                  tool: "start",
                  running: false,
                  sessionId: "worker-1",
                  name: "review",
                  prompt: "Run the full verification suite and report back.",
                  harness: "claude",
                  model: "opus",
                },
                tool: {
                  id: "tool-1",
                  title: "mcp__cmux-subsessions__start_session",
                  status: "completed",
                  inputSummary: "{}",
                  output: "ok",
                } as never,
              }),
            ),
          ),
        );
      });

      const mdEl = host.querySelector<HTMLElement>(".cv-subsession__markdown")!;
      expect(mdEl).not.toBeNull();
      Object.defineProperty(mdEl, "clientHeight", { configurable: true, get: () => clientHeight });
      Object.defineProperty(mdEl, "scrollHeight", { configurable: true, get: () => scrollHeight });

      await act(async () => {
        ro.trigger(mdEl, makeRect(320, 60));
      });
      expect(mdEl.hasAttribute("data-more")).toBe(true);

      // Hide page and fire resize where prompt fits completely.
      setDocHidden(doc, true);
      scrollHeight = 60;
      ro.trigger(mdEl, makeRect(640, 60));
      expect(mdEl.hasAttribute("data-more")).toBe(true);

      // Reveal synchronously: flushSync clears data-more immediately before next paint.
      setDocHidden(doc, false);
      expect(mdEl.hasAttribute("data-more")).toBe(false);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window, scope });
    }
  });

  test("StatusIsland defers hidden content/pane resizes and flushes size and room synchronously on visibility return", async () => {
    const { dom, saved } = setupDom();
    try {
      const ro = installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, false);

      const shell = doc.createElement("div");
      let paneHeight = 320;
      Object.defineProperty(shell, "clientHeight", { configurable: true, get: () => paneHeight });

      const host = doc.getElementById("root")!;
      const root = createRoot(host);

      const proto = dom.window.HTMLElement.prototype;
      const savedOffsetParent = Object.getOwnPropertyDescriptor(proto, "offsetParent");
      const savedOffsetTop = Object.getOwnPropertyDescriptor(proto, "offsetTop");
      Object.defineProperty(proto, "offsetParent", { configurable: true, get: () => shell });
      Object.defineProperty(proto, "offsetTop", { configurable: true, get: () => 20 });

      try {
        const items = needsYouModelMod.needsYouItems(
          [{ sessionId: "s1", title: "Review", harness: "claude" }],
          [
            {
              sessionId: "s1",
              at: 1000,
              permission: {
                permissionId: "p1",
                title: "Run tests",
                command: "bun test",
                pending: true,
              },
            },
          ],
          {},
        );
        const state = statusIslandModelMod.islandState(items, 1, null);
        const actions = { answer: async () => undefined, goTo: () => undefined, openSession: () => undefined };

        await act(async () => {
          root.render(createElement(statusIslandMod.StatusIsland, { state, actions }));
        });

        const island = host.querySelector<HTMLElement>(".acpmux-status-island")!;
        const content = host.querySelector<HTMLElement>(".acpmux-status-island__content")!;
        expect(island).not.toBeNull();
        expect(content).not.toBeNull();
        expect(island.style.getPropertyValue("--acpmux-status-island-room")).toBe("300px");

        let contentW = 280;
        let contentH = 120;
        Object.defineProperty(content, "offsetWidth", { configurable: true, get: () => contentW });
        Object.defineProperty(content, "offsetHeight", { configurable: true, get: () => contentH });

        await act(async () => {
          ro.trigger(content, makeRect(280, 120));
        });
        expect(island.style.width).toBe("280px");
        expect(island.style.height).toBe("120px");

        // Hide page and resize both content and pane.
        setDocHidden(doc, true);
        contentW = 360;
        contentH = 160;
        paneHeight = 520;
        ro.trigger(content, makeRect(360, 160));
        ro.trigger(shell, makeRect(600, 520));
        // Preserves pre-hide measurements while hidden.
        expect(island.style.width).toBe("280px");
        expect(island.style.getPropertyValue("--acpmux-status-island-room")).toBe("300px");

        // Reveal synchronously: flushSync applies both content size and pane room immediately.
        setDocHidden(doc, false);
        expect(island.style.width).toBe("360px");
        expect(island.style.height).toBe("160px");
        expect(island.style.getPropertyValue("--acpmux-status-island-room")).toBe("500px");

        await act(async () => {
          root.unmount();
        });
      } finally {
        if (savedOffsetParent) Object.defineProperty(proto, "offsetParent", savedOffsetParent);
        else delete (proto as unknown as Record<string, unknown>).offsetParent;
        if (savedOffsetTop) Object.defineProperty(proto, "offsetTop", savedOffsetTop);
        else delete (proto as unknown as Record<string, unknown>).offsetTop;
      }
    } finally {
      await teardownDom(saved, { window: dom.window, scope });
    }
  });

  test("HatQuestions defers hidden ResizeObserver height updates and flushes synchronously on visibility return", async () => {
    const { dom, saved } = setupDom();
    try {
      const ro = installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, false);

      const host = doc.getElementById("root")!;
      const root = createRoot(host);

      const questions = [
        {
          id: "q1",
          source: "own" as const,
          prompt: "Which deployment target should we run first?",
          answers: [{ id: "staging", label: "Staging" }],
          typed: true,
        },
      ];
      const actions = {
        answer: () => Promise.resolve(),
        reply: () => Promise.resolve(),
        type: () => undefined,
        showCard: () => undefined,
        open: () => undefined,
        dismiss: () => undefined,
      };

      await act(async () => {
        root.render(createElement(hatQuestionsMod.HatQuestions, { questions, actions }));
      });

      const band = host.querySelector<HTMLElement>(".acpmux-hat-questions")!;
      const inner = host.querySelector<HTMLElement>(".acpmux-hat-questions__inner")!;
      expect(band).not.toBeNull();
      expect(inner).not.toBeNull();

      let innerHeight = 92;
      Object.defineProperty(inner, "offsetHeight", { configurable: true, get: () => innerHeight });

      await act(async () => {
        ro.trigger(inner, makeRect(400, 92));
      });
      expect(band.style.getPropertyValue("--acpmux-hat-questions-height")).toBe("92px");

      // Hide page and resize inner height while hidden.
      setDocHidden(doc, true);
      innerHeight = 148;
      ro.trigger(inner, makeRect(400, 148));
      expect(band.style.getPropertyValue("--acpmux-hat-questions-height")).toBe("92px");

      // Reveal synchronously: flushSync commits new band height immediately.
      setDocHidden(doc, false);
      expect(band.style.getPropertyValue("--acpmux-hat-questions-height")).toBe("148px");

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window, scope });
    }
  });

  test("MenuWindowRows flushes deferred hidden-tab viewport resize synchronously on visibility return", async () => {
    const { dom, saved } = setupDom();
    try {
      const ro = installFakeResizeObserver(dom.window as unknown as Window & typeof globalThis);
      const doc = dom.window.document;
      setDocHidden(doc, false);

      const host = doc.getElementById("root")!;
      const scroller = doc.createElement("div");
      let scrollerHeight = 120;
      Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => scrollerHeight });
      scroller.getBoundingClientRect = () => makeRect(260, scrollerHeight, 0);
      host.appendChild(scroller);

      const menu = {
        scroller: { current: scroller },
        focused: 0,
        sections: { current: [] },
        rows: { current: new Map() },
      } as never;

      const root = createRoot(scroller);
      await act(async () => {
        root.render(
          createElement(menuWindowRowsMod.MenuWindowRows, {
            menu,
            section: 0,
            start: 0,
            count: 60,
            estimate: 24,
            row: (index: number) => createElement("div", { "data-row": index }, `Row ${index}`),
          }),
        );
      });

      const initialCount = scroller.querySelectorAll("[data-row]").length;
      expect(initialCount).toBeGreaterThan(0);

      // Hide page and grow viewport while hidden -> deferred.
      setDocHidden(doc, true);
      scrollerHeight = 480;
      ro.trigger(scroller, makeRect(260, 480));
      expect(scroller.querySelectorAll("[data-row]").length).toBe(initialCount);

      // Reveal synchronously: flushSync immediately expands rendered virtual window without waiting for passive flush.
      setDocHidden(doc, false);
      expect(scroller.querySelectorAll("[data-row]").length).toBeGreaterThan(initialCount);

      await act(async () => {
        root.unmount();
      });
    } finally {
      await teardownDom(saved, { window: dom.window, scope });
    }
  });
});
