import { afterEach, describe, expect, test } from "bun:test";
import { act, useRef } from "react";
import { flushSync } from "react-dom";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "./support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

const GLOBALS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "MouseEvent",
  "KeyboardEvent",
  "DOMParser",
  "ResizeObserver",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

let roCount = 0;
let roCallbacks: Array<{ cb: ResizeObserverCallback; targets: Set<Element> }> = [];
let queuedRafs: Array<{ id: number; cb: FrameRequestCallback }> = [];
let nextRafId = 1;

class MockResizeObserver implements ResizeObserver {
  private readonly record: { cb: ResizeObserverCallback; targets: Set<Element> };
  constructor(cb: ResizeObserverCallback) {
    roCount += 1;
    this.record = { cb, targets: new Set() };
    roCallbacks.push(this.record);
  }
  observe(target: Element) {
    this.record.targets.add(target);
  }
  unobserve(target: Element) {
    this.record.targets.delete(target);
  }
  disconnect() {
    this.record.targets.clear();
  }
}

class MockMutationObserver implements MutationObserver {
  observe() {}
  disconnect() {}
  takeRecords(): MutationRecord[] {
    return [];
  }
}

function triggerResize(target: Element) {
  for (const entry of roCallbacks) {
    if (!entry.targets.has(target)) continue;
    entry.cb(
      [
        {
          target,
          contentRect: target.getBoundingClientRect(),
          borderBoxSize: [],
          contentBoxSize: [],
          devicePixelContentBoxSize: [],
        } as unknown as ResizeObserverEntry,
      ],
      {} as ResizeObserver,
    );
  }
}

function installDom(): HTMLElement {
  roCount = 0;
  roCallbacks = [];
  queuedRafs = [];
  nextRafId = 1;
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) saved.set(key, scope[key]);
  const raf = (cb: FrameRequestCallback) => {
    const id = nextRafId++;
    queuedRafs.push({ id, cb });
    return id;
  };
  const caf = (id: number) => {
    queuedRafs = queuedRafs.filter((item) => item.id !== id);
  };
  Object.defineProperty(dom.window, "innerWidth", { value: 1200, configurable: true });
  Object.defineProperty(dom.window, "innerHeight", { value: 800, configurable: true });
  Object.defineProperty(dom.window, "ResizeObserver", { value: MockResizeObserver, configurable: true });
  Object.defineProperty(dom.window, "MutationObserver", { value: MockMutationObserver, configurable: true });
  Object.defineProperty(dom.window, "requestAnimationFrame", { value: raf, configurable: true });
  Object.defineProperty(dom.window, "cancelAnimationFrame", { value: caf, configurable: true });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    DOMParser: dom.window.DOMParser,
    ResizeObserver: MockResizeObserver,
    MutationObserver: MockMutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root!.unmount();
    });
  }
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function setRect(el: Element, rect: Partial<DOMRect>) {
  const full: DOMRect = {
    x: rect.left ?? 0,
    y: rect.top ?? 0,
    top: rect.top ?? 0,
    left: rect.left ?? 0,
    width: rect.width ?? 0,
    height: rect.height ?? 0,
    right: (rect.left ?? 0) + (rect.width ?? 0),
    bottom: (rect.top ?? 0) + (rect.height ?? 0),
    toJSON: () => ({}),
  };
  el.getBoundingClientRect = () => full;
}

describe("Wave 5 zero-shift pre-paint and two-phase ResizeObserver", () => {
  test("EnvQuickSection uses sharedResizeObserver and commits synchronously pre-paint", async () => {
    const hostEl = installDom();
    const { EnvQuickSection } = await import("../src/agent-session/acpmux/cloudOptions/EnvQuickSection");
    const { UiProvider } = await import("../src/ui/UiProvider");

    let listHeight = 180;
    const origDesc = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "clientHeight");
    Object.defineProperty(HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList?.contains("cloud-options-envq-rows")) return listHeight;
        return origDesc?.get?.call(this) ?? 0;
      },
    });

    try {
      const env = {
        id: "env_1",
        scope: "personal" as const,
        name: "Default",
        is_default: true,
        setup_script: null,
        env_vars: [{ name: "API_KEY", value: "abc" }],
        secrets: [],
        network: { mode: "full" as const, package_managers: true, domains: [] },
        created_at: "2026-12-01T00:00:00Z",
        updated_at: "2026-12-01T00:00:00Z",
        updated_by: "user_1",
      };
      root = createRoot(hostEl);
      await act(async () => {
        root!.render(
          <UiProvider container={hostEl}>
            <EnvQuickSection
              value={{ environment: "env_1" }}
              onChange={() => {}}
              disabled={false}
              call={async (method) => (method === "cloud.environment.list" ? [env] : env)}
              onOpenSetup={() => {}}
            />
          </UiProvider>,
        );
      });
      await act(async () => {
        await Promise.resolve();
      });

      const list = hostEl.querySelector<HTMLElement>(".cloud-options-envq-rows");
      expect(list).toBeTruthy();
      const countBefore = hostEl.querySelectorAll(".cloud-options-envq-row").length;
      expect(countBefore).toBeGreaterThanOrEqual(4);

      // Uses sharedResizeObserver (1 shared RO, not a dedicated new ResizeObserver per component).
      expect(roCount).toBe(1);

      // Resize grows container: updates synchronously pre-paint (without waiting for async act/rAF).
      listHeight = 320;
      triggerResize(list!);
      const countGrown = hostEl.querySelectorAll(".cloud-options-envq-row").length;
      expect(countGrown).toBeGreaterThan(countBefore);

      // Hidden tab 0-height delivery preserves rows.
      listHeight = 0;
      triggerResize(list!);
      expect(hostEl.querySelectorAll(".cloud-options-envq-row").length).toBe(countGrown);
    } finally {
      if (origDesc) Object.defineProperty(HTMLElement.prototype, "clientHeight", origDesc);
    }
  });

  test("QuickModelMenu defers popup minWidth write to Phase 2 of sharedResizeObserver", async () => {
    const hostEl = installDom();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { QuickModelMenu } = await import("../src/agent-session/acpmux/QuickModelMenu");
    const { OnNewTab } = await import("../src/agent-session/acpmux/newTabComposer");

    const families = {
      current: "claude",
      list: [
        {
          id: "claude",
          name: "Claude",
          icon: "claude",
          models: [{ id: "sonnet", name: "Sonnet", family: "claude" }],
          more: [],
        },
        {
          id: "codex",
          name: "Codex",
          icon: "codex",
          models: [{ id: "gpt5", name: "GPT-5", family: "codex" }],
          more: [],
        },
      ],
    };

    function Harness() {
      const trigger = useRef<HTMLButtonElement | null>(null);
      return (
        <OnNewTab.Provider value={true}>
          <QuickModelMenu
            open={true}
            onOpenChange={() => {}}
            trigger={trigger}
            chip={{ "data-menu": "model", label: "Model", title: "Model" }}
            menu={
              {
                widthLook: "compact",
                models: families.list[0].models,
                current: "sonnet",
                families: families as never,
                onPick: () => {},
              } as never
            }
            onMore={() => {}}
          >
            <button ref={trigger} type="button">
              Model
            </button>
          </QuickModelMenu>
        </OnNewTab.Provider>
      );
    }

    root = createRoot(hostEl);
    await act(async () => {
      root!.render(<Harness />);
    });

    const popup = document.body.querySelector<HTMLElement>(".ui-popup")!;
    expect(popup).toBeTruthy();
    setRect(popup, { width: 320, height: 240 });

    let phase1SawMinWidth = "";
    const stopPeer = observeElementResize(popup, () => {
      phase1SawMinWidth = popup.style.minWidth;
    });
    triggerResize(popup);
    stopPeer();

    expect(phase1SawMinWidth).toBe("");
    expect(popup.style.minWidth).toContain("320px");
  });

  test("HtmlPreview ignores 0-size hidden resize and commits height synchronously in Phase 2", async () => {
    const hostEl = installDom();
    const { HtmlPreview } = await import("../src/agent-session/acpmux/question/HtmlPreview");

    let docHeight = 140;
    let frameWidth = 400;
    root = createRoot(hostEl);
    await act(async () => {
      root!.render(<HtmlPreview html="<p>hello</p>" title="Preview" />);
    });

    const iframe = hostEl.querySelector<HTMLIFrameElement>("iframe.acpmux-question-html")!;
    expect(iframe).toBeTruthy();
    const fakeRoot = document.createElement("html");
    setRect(fakeRoot, { width: 400, height: docHeight });
    Object.defineProperty(iframe, "contentDocument", {
      configurable: true,
      get: () => ({ documentElement: fakeRoot }),
    });
    Object.defineProperty(iframe, "clientWidth", {
      configurable: true,
      get: () => frameWidth,
    });

    // Initial load sets height to 140px.
    await act(async () => {
      iframe.dispatchEvent(new Event("load"));
    });
    expect(iframe.style.height).toBe("140px");

    // Pane resize reflows content to 210px -> commits synchronously pre-paint in Phase 2 (no act wrapper needed).
    docHeight = 210;
    setRect(fakeRoot, { width: 300, height: docHeight });
    triggerResize(iframe);
    expect(iframe.style.height).toBe("210px");

    // Hidden tab 0-width / 0-height resize must NOT collapse height back to min.
    frameWidth = 0;
    setRect(fakeRoot, { width: 0, height: 0 });
    triggerResize(iframe);
    expect(iframe.style.height).toBe("210px");
  });

  test("HatQuestions preserves height on 0-size hidden resize and commits synchronously in Phase 2", async () => {
    const hostEl = installDom();
    const { HatQuestions } = await import("../src/agent-session/acpmux/question/HatQuestions");

    let innerHeight = 96;
    const origOffsetH = Object.getOwnPropertyDescriptor(HTMLElement.prototype, "offsetHeight");
    Object.defineProperty(HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get(this: HTMLElement) {
        if (this.classList?.contains("acpmux-hat-questions__room")) return innerHeight;
        return origOffsetH?.get?.call(this) ?? 0;
      },
    });

    try {
      const q = {
        id: "q1",
        prompt: "Proceed with deploy?",
        answers: [{ id: "yes", label: "Yes" }],
      };
      root = createRoot(hostEl);
      await act(async () => {
        root!.render(
          <HatQuestions
            questions={[q as never]}
            actions={{ answer: async () => "answered", reply: async () => "answered", dismiss: () => {} } as never}
          />,
        );
      });

      const outer = hostEl.querySelector<HTMLElement>(".acpmux-hat-questions")!;
      const inner = hostEl.querySelector<HTMLElement>(".acpmux-hat-questions__room")!;
      expect(outer.style.getPropertyValue("--acpmux-hat-questions-height")).toBe("96px");

      // Pane resize changes inner height to 128px -> commits synchronously pre-paint without async act.
      innerHeight = 128;
      triggerResize(inner);
      expect(outer.style.getPropertyValue("--acpmux-hat-questions-height")).toBe("128px");

      // Hidden tab 0-height delivery must NOT collapse band height to 0px.
      innerHeight = 0;
      triggerResize(inner);
      expect(outer.style.getPropertyValue("--acpmux-hat-questions-height")).toBe("128px");
    } finally {
      if (origOffsetH) Object.defineProperty(HTMLElement.prototype, "offsetHeight", origOffsetH);
    }
  });

  test("ChatFindBar updates cutout vars synchronously in Phase 2 without rAF lag and ignores 0x0 hidden boxes", async () => {
    const hostEl = installDom();
    const { ChatFindBar } = await import("../src/agent-session/acpmux/conversation/ChatFindBar");

    root = createRoot(hostEl);
    await act(async () => {
      root!.render(
        <div className="acpmux-shell">
          <div className="acpmux-scroll" data-testid="scroller">
            <ChatFindBar
              find={
                {
                  open: true,
                  query: "hello",
                  matches: [{ id: "m1" }],
                  active: 0,
                  pending: false,
                  focusRequest: 0,
                  setQuery: () => {},
                  next: () => {},
                  previous: () => {},
                  hide: () => {},
                } as never
              }
            />
          </div>
        </div>,
      );
    });

    const scroller = hostEl.querySelector<HTMLElement>('[data-testid="scroller"]')!;
    const bar = scroller.querySelector<HTMLElement>(".acpmux-find__bar")!;
    setRect(scroller, { left: 100, top: 50, width: 600, height: 500 });
    setRect(bar, { left: 420, top: 62, width: 260, height: 34 });

    // Resize updates CSS vars in the same frame (Phase 2) with ZERO rAF callbacks flushed!
    const rafCountBefore = queuedRafs.length;
    triggerResize(bar);
    expect(queuedRafs.length).toBe(rafCountBefore);
    expect(scroller.style.getPropertyValue("--acpmux-find-x")).toBe("320px");
    expect(scroller.style.getPropertyValue("--acpmux-find-y")).toBe("12px");
    expect(scroller.style.getPropertyValue("--acpmux-find-width")).toBe("260px");

    // Hidden tab 0x0 box must NOT overwrite cutout vars with 0px.
    setRect(scroller, { left: 0, top: 0, width: 0, height: 0 });
    setRect(bar, { left: 0, top: 0, width: 0, height: 0 });
    triggerResize(bar);
    expect(scroller.style.getPropertyValue("--acpmux-find-width")).toBe("260px");
  });

  test("BranchBasePicker positions anchored popover synchronously pre-paint via useLayoutEffect", async () => {
    const hostEl = installDom();
    const { BranchBasePicker } = await import("../src/BranchBasePicker");

    root = createRoot(hostEl);
    await act(async () => {
      root!.render(
        <BranchBasePicker
          label={(key) => key}
          onNavigate={() => {}}
          transport={
            {
              request: async () => ({ ok: true, result: { groups: [] } }),
            } as never
          }
          picker={{
            repoRoot: "/repo",
            capabilityToken: "tok",
            headRef: "feature",
            currentRef: "main",
            currentReason: "default",
            confidence: "high",
            aheadBehind: null,
            refsURL: "",
            regenerateURLTemplate: "",
          }}
        />,
      );
    });

    const btn = hostEl.querySelector<HTMLButtonElement>("button")!;
    setRect(btn, { left: 120, top: 10, width: 90, height: 28 });

    // Synchronous flushSync click must position popover in the commit's useLayoutEffect (before paint/useEffect).
    flushSync(() => {
      btn.click();
    });
    const popover = document.body.querySelector<HTMLElement>(".base-picker-popover");
    expect(popover).toBeTruthy();
    expect(popover!.style.left).not.toBe("");
    expect(popover!.style.top).not.toBe("");
  });

  test("DiffToolbar anchored popover positions synchronously pre-paint via useLayoutEffect", async () => {
    const hostEl = installDom();
    const { SourceMenu } = await import("../src/DiffToolbar");

    const selected = { id: "working", text: "Working tree", target: { kind: "working" }, checked: true };
    root = createRoot(hostEl);
    await act(async () => {
      root!.render(
        <SourceMenu
          additions={10}
          deletions={2}
          label={(key) => key}
          model={
            {
              selected,
              sections: [[selected, { id: "branch", text: "Branch diff", target: { kind: "branch" }, checked: false }]],
              committed: [],
            } as never
          }
          onSelect={() => {}}
        />,
      );
    });

    const trigger = hostEl.querySelector<HTMLButtonElement>("#source-menu-button")!;
    setRect(trigger, { left: 80, top: 12, width: 140, height: 28 });

    flushSync(() => {
      trigger.click();
    });
    const menu = document.body.querySelector<HTMLElement>('[role="menu"]');
    expect(menu).toBeTruthy();
    expect(menu!.style.left).not.toBe("");
    expect(menu!.style.top).not.toBe("");
  });

  test("MarkdownFilePane uses useLayoutEffect for outline railFade and guards 0-height hidden tabs", async () => {
    const fs = await import("node:fs");
    const path = await import("node:path");
    const src = fs.readFileSync(path.resolve(import.meta.dir, "../src/pages/files/MarkdownFilePane.tsx"), "utf8");
    const railBlock = src.slice(src.indexOf("const rail = railRef.current;") - 80, src.indexOf("setRailFade(") + 120);
    expect(railBlock).toContain("useLayoutEffect");
    expect(railBlock).toContain("rail.clientHeight <= 0");
    const listBlock = src.slice(
      src.indexOf("const list = listRef.current;") - 80,
      src.indexOf("list.scrollTop =") + 120,
    );
    expect(listBlock).toContain("useLayoutEffect");
  });
});
