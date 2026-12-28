import { afterEach, describe, expect, test } from "bun:test";
import React, { act } from "react";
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

let roCallbacks: Array<{ cb: ResizeObserverCallback; targets: Set<Element> }> = [];

class MockResizeObserver implements ResizeObserver {
  private readonly record: { cb: ResizeObserverCallback; targets: Set<Element> };
  constructor(cb: ResizeObserverCallback) {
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

function triggerResizeBatch(targets: Element[]) {
  for (const entry of roCallbacks) {
    const matched = targets.filter((t) => entry.targets.has(t));
    if (matched.length === 0) continue;
    entry.cb(
      matched.map(
        (target) =>
          ({
            target,
            contentRect: target.getBoundingClientRect(),
            borderBoxSize: [],
            contentBoxSize: [],
            devicePixelContentBoxSize: [],
          }) as unknown as ResizeObserverEntry,
      ),
      {} as ResizeObserver,
    );
  }
}

function installDom(): HTMLElement {
  roCallbacks = [];
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const raf = (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number;
  const caf = (id: number) => clearTimeout(id);
  win.requestAnimationFrame = raf;
  win.cancelAnimationFrame = caf;
  for (const key of GLOBALS) saved.set(key, scope[key]);
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    DOMParser: win.DOMParser,
    ResizeObserver: MockResizeObserver,
    MutationObserver: MockMutationObserver,
    getComputedStyle: win.getComputedStyle.bind(win),
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return win.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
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

function rect(width: number, height: number, left = 0, top = 0): DOMRect {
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
      return {};
    },
  } as DOMRect;
}

describe("Wave 6 zero-shift resize & two-phase sharedResizeObserver guards", () => {
  test("SubagentTray preserves wide layout across 0-width hidden-tab delivery", async () => {
    const host = installDom();
    const { SubagentTray } = await import("../src/agent-session/acpmux/subagents/SubagentTray");
    let currentWidth = 560;
    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.tagName === "SECTION") return rect(currentWidth, 44);
      return origRect.call(this);
    };

    root = createRoot(host);
    await act(async () => {
      root!.render(
        <SubagentTray
          chat="c1"
          items={[
            {
              kind: "command",
              key: "c1",
              command: {
                id: "c1",
                command: "bun test",
                startedAt: 1000,
              },
            } as any,
          ]}
          finished={[]}
          working={true}
          waiting={new Set()}
          onOpen={() => undefined}
        />,
      );
    });

    const tray = host.querySelector<HTMLElement>("section")!;
    expect(tray).toBeTruthy();
    expect(tray.hasAttribute("data-narrow")).toBe(false);

    // Hidden/parked tab reports 0px width: must NOT flip data-narrow to true.
    currentWidth = 0;
    await act(async () => {
      triggerResizeBatch([tray]);
    });
    expect(tray.hasAttribute("data-narrow")).toBe(false);
  });

  test("StatusIsland preserves box size and pane room across 0x0 hidden-tab delivery", async () => {
    const host = installDom();
    const { StatusIsland } = await import("../src/agent-session/acpmux/statusIsland/StatusIsland");
    let innerW = 140;
    let innerH = 34;
    let paneH = 600;

    const shell = dom!.window.document.createElement("div");
    Object.defineProperty(shell, "clientHeight", { configurable: true, get: () => paneH });
    host.appendChild(shell);
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetParent", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-status-island") ? shell : null;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetTop", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-status-island") ? 20 : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetWidth", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-status-island__content") ? innerW : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-status-island__content") ? innerH : 0;
      },
    });

    root = createRoot(shell);
    await act(async () => {
      root!.render(
        <StatusIsland
          state={{ running: 2, waiting: 0, tone: "running" } as any}
          actions={{
            answer: async () => undefined,
            goTo: () => undefined,
            openSession: () => undefined,
          }}
        />,
      );
    });

    const liveIsland = shell.querySelector<HTMLElement>(".acpmux-status-island")!;
    const liveInner = shell.querySelector<HTMLElement>(".acpmux-status-island__content")!;
    expect(liveIsland.style.width).toBe("140px");
    expect(liveIsland.style.height).toBe("34px");
    expect(liveIsland.style.getPropertyValue("--acpmux-status-island-room")).toBe("580px");

    innerW = 0;
    innerH = 0;
    paneH = 0;
    await act(async () => {
      triggerResizeBatch([liveInner, shell]);
    });

    expect(liveIsland.style.width).toBe("140px");
    expect(liveIsland.style.height).toBe("34px");
    expect(liveIsland.style.getPropertyValue("--acpmux-status-island-room")).toBe("580px");
  });

  test("SubsessionCallCard Cut preserves overflow disclosure across 0-height hidden-tab delivery", async () => {
    const host = installDom();
    const { Cut } = await import("../src/agent-session/acpmux/conversation/SubsessionCallCard");
    let clientH = 60;
    let scrollH = 180;
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("cv-subsession__markdown") ? clientH : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("cv-subsession__markdown") ? scrollH : 0;
      },
    });

    root = createRoot(host);
    await act(async () => {
      root!.render(<Cut text={"Line 1\nLine 2\nLine 3\nLine 4\nLine 5"} disclosureKey="k1" />);
    });

    const md = host.querySelector<HTMLElement>(".cv-subsession__markdown")!;
    expect(md.hasAttribute("data-more")).toBe(true);
    expect(host.querySelector(".cv-subsession__toggle")).toBeTruthy();

    clientH = 0;
    scrollH = 0;
    await act(async () => {
      triggerResizeBatch([md]);
    });

    expect(md.hasAttribute("data-more")).toBe(true);
    expect(host.querySelector(".cv-subsession__toggle")).toBeTruthy();

    // Update text to short while hidden (0x0), then reveal: stale overflow state must clear.
    await act(async () => {
      root!.render(<Cut text="Short reply" disclosureKey="k1" />);
    });
    clientH = 20;
    scrollH = 20;
    await act(async () => {
      triggerResizeBatch([md]);
    });
    expect(md.hasAttribute("data-more")).toBe(false);
    expect(host.querySelector(".cv-subsession__toggle")).toBeNull();
  });

  test("NextStepCard preserves clipped disclosure across 0-height hidden-tab delivery", async () => {
    const host = installDom();
    const { NextStepCard } = await import("../src/agent-session/acpmux/conversation/NextStepCard");
    let clientH = 40;
    let scrollH = 140;
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        if (
          this.classList?.contains("acpmux-next-step__text") ||
          this.classList?.contains("acpmux-next-step__question")
        ) {
          return clientH;
        }
        return 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        if (this.classList?.contains("acpmux-next-step__question")) return scrollH;
        return clientH;
      },
    });

    root = createRoot(host);
    await act(async () => {
      root!.render(
        <NextStepCard
          ask={{
            tag: "ask",
            question: "Should we proceed with the full migration?",
            options: [{ label: "Yes" }],
            rest: "",
          }}
        />,
      );
    });

    const textBox = host.querySelector<HTMLElement>(".acpmux-next-step__text")!;
    expect(host.querySelector(".acpmux-next-step__more")).toBeTruthy();

    clientH = 0;
    scrollH = 0;
    await act(async () => {
      triggerResizeBatch([textBox]);
    });

    expect(host.querySelector(".acpmux-next-step__more")).toBeTruthy();

    // Update ask to short while hidden (0x0), then reveal: stale clipped state must clear.
    await act(async () => {
      root!.render(
        <NextStepCard
          ask={{
            tag: "ask",
            question: "Proceed?",
            options: [{ label: "Yes" }],
            rest: "",
          }}
        />,
      );
    });
    clientH = 20;
    scrollH = 20;
    await act(async () => {
      triggerResizeBatch([textBox]);
    });
    expect(host.querySelector(".acpmux-next-step__more")).toBeNull();
  });

  test("MenuWindowRows preserves viewport height across 0-height hidden-tab delivery", async () => {
    const host = installDom();
    const { MenuWindowRows } = await import("../src/ui/MenuWindowRows");
    const { MenuWindow } = await import("../src/ui/menuWindow");
    let scrollerH = 300;
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("ui-popup-scroll") ? scrollerH : 0;
      },
    });
    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("ui-popup-scroll")) return rect(300, scrollerH);
      return origRect.call(this);
    };

    const menu = new MenuWindow();
    root = createRoot(host);
    await act(async () => {
      root!.render(
        <div className="ui-popup-scroll">
          <MenuWindowRows
            menu={menu}
            section={0}
            start={0}
            count={40}
            estimate={30}
            row={(i) => (
              <div key={i} className="row-item">
                {i}
              </div>
            )}
          />
        </div>,
      );
    });

    const scroller = host.querySelector<HTMLElement>(".ui-popup-scroll")!;
    const beforeCount = host.querySelectorAll(".row-item").length;
    expect(beforeCount).toBeGreaterThan(5);

    scrollerH = 0;
    await act(async () => {
      triggerResizeBatch([scroller]);
    });

    expect(host.querySelectorAll(".row-item").length).toBe(beforeCount);
  });

  test("QuickModelColumns defers frame minHeight and scroll-fade DOM mutations to Phase 2", async () => {
    const host = installDom();
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");
    const { QuickModelColumns } = await import("../src/agent-session/acpmux/QuickModelColumns");

    let frameHeight = 260;
    let listScrollH = 400;
    let listClientH = 200;
    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function () {
      if (this.classList.contains("acpmux-cols-frame")) return rect(460, frameHeight);
      if (this.classList.contains("acpmux-chat-column")) return rect(800, 600);
      return origRect.call(this);
    };
    Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-cols-list") ? listScrollH : 0;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientHeight", {
      configurable: true,
      get() {
        return this.classList?.contains("acpmux-cols-list") ? listClientH : 0;
      },
    });

    root = createRoot(host);
    await act(async () => {
      root!.render(
        <div className="acpmux-chat-column">
          <QuickModelColumns
            trigger={React.createRef<HTMLButtonElement>()}
            chip={{ "data-menu": "model", label: "Model", title: "Model" }}
            open={true}
            onOpenChange={() => undefined}
            menu={{
              models: [],
              current: "claude-sonnet",
              onModel: () => undefined,
              families: {
                current: "claude",
                list: [
                  {
                    id: "claude",
                    name: "Claude",
                    models: [{ id: "claude-sonnet", name: "Claude Sonnet", family: "claude" } as any],
                    more: [],
                  },
                ],
                onPick: () => undefined,
                stars: { has: () => false, toggle: () => undefined },
              },
            }}
            onMore={() => undefined}
          >
            Model
          </QuickModelColumns>
        </div>,
      );
    });

    const frame = dom!.window.document.querySelector<HTMLElement>(".acpmux-cols-frame")!;
    const list = dom!.window.document.querySelector<HTMLElement>(".acpmux-cols-list")!;
    expect(frame).toBeTruthy();
    expect(list).toBeTruthy();

    frame.style.minHeight = "";
    list.removeAttribute("data-fade-bottom");
    frameHeight = 320;
    listScrollH = 500;

    const phase1Observed: { minHeight: string | null; fadeBottom: boolean | null } = {
      minHeight: null,
      fadeBottom: null,
    };
    const probe = dom!.window.document.createElement("div");
    host.appendChild(probe);
    const stopProbe = observeElementResize(probe, () => {
      phase1Observed.minHeight = frame.style.minHeight;
      phase1Observed.fadeBottom = list.hasAttribute("data-fade-bottom");
    });

    await act(async () => {
      triggerResizeBatch([frame, list, probe]);
    });
    stopProbe();

    // Phase 1 MUST NOT have mutated DOM before sibling Phase-1 readers ran!
    expect(phase1Observed.minHeight).toBe("");
    expect(phase1Observed.fadeBottom).toBe(false);
    // Phase 2 MUST have applied both updates!
    expect(frame.style.minHeight).toContain("320px");
    expect(list.hasAttribute("data-fade-bottom")).toBe(true);
  });
});
