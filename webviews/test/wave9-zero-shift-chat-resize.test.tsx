// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, describe, expect, test } from "bun:test";
import React, { act, useLayoutEffect, useRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxActivity } from "../src/agent-session/acpmux/model";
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
  "ResizeObserver",
  "MutationObserver",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
  "IS_REACT_ACT_ENVIRONMENT",
];

let roCallbacks: Array<{ cb: ResizeObserverCallback; targets: Set<Element> }> = [];

class MockMutationObserver implements MutationObserver {
  observe() {}
  disconnect() {}
  takeRecords(): MutationRecord[] {
    return [];
  }
}

function triggerResizeBatch(targets: Element[]) {
  for (const entry of roCallbacks.slice()) {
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
  class TestResizeObserver implements ResizeObserver {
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
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of GLOBALS) saved.set(key, scope[key]);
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
    ResizeObserver: TestResizeObserver,
    MutationObserver: MockMutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      cb(0);
      return 1;
    },
    cancelAnimationFrame: () => {},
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

const rectOf = (left: number, top: number, width: number, height: number): DOMRect =>
  ({
    x: left,
    y: top,
    left,
    top,
    width,
    height,
    right: left + width,
    bottom: top + height,
    toJSON: () => ({}),
  }) as DOMRect;

describe("Wave 9 zero-shift chat resize & two-phase sharedResizeObserver", () => {
  test("useListBox defers flushSync commit to Phase 2 so sibling observers read clean layout in Phase 1", async () => {
    const mount = installDom();
    const { useListBox } = await import("../src/agent-session/acpmux/list/useListView");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let scrollerH = 500;
    let scrollerW = 700;
    const scrollerRef: { current: HTMLDivElement | null } = { current: null };

    function Harness() {
      const ref = useRef<HTMLDivElement>(null);
      const box = useListBox(ref);
      return (
        <div
          ref={(el) => {
            ref.current = el;
            scrollerRef.current = el;
            if (el) {
              Object.defineProperty(el, "clientHeight", { configurable: true, get: () => scrollerH });
              Object.defineProperty(el, "clientWidth", { configurable: true, get: () => scrollerW });
              Object.defineProperty(el, "offsetWidth", { configurable: true, get: () => scrollerW });
            }
          }}
          data-box={`${box.width}x${box.height}`}
        />
      );
    }

    root = createRoot(mount);
    await act(async () => {
      root!.render(<Harness />);
    });
    const el = scrollerRef.current!;
    expect(el.dataset.box).toBe("700x500");

    // Sibling observer must see the OLD DOM during Phase 1, then NEW DOM synchronously after Phase 2.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let seenInPhase1: string | undefined;
    const stopProbe = observeElementResize(probe, () => {
      seenInPhase1 = el.dataset.box;
    });

    scrollerH = 620;
    scrollerW = 840;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([el, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(seenInPhase1).toBe("700x500");
    expect(el.dataset.box).toBe("840x620");

    // Hidden tab (0x0) must preserve the last visible box.
    scrollerH = 0;
    scrollerW = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([el]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(el.dataset.box).toBe("840x620");
  });

  test("useClearTop defers flushSync to Phase 2 and ignores 0x0 hidden-tab collapse", async () => {
    const mount = installDom();
    const { useClearTop } = await import("../src/agent-session/acpmux/list/useListView");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let headerH = 48;
    let scrollerW = 700;
    let scrollerH = 500;
    let scrollerTop = 0;
    let scrollerNode: HTMLDivElement | null = null;
    let headerNode: HTMLDivElement | null = null;

    function Harness() {
      const ref = useRef<HTMLDivElement>(null);
      const clearTop = useClearTop(ref, true, 12);
      return (
        <div>
          <div
            className="acpmux-header"
            ref={(el) => {
              headerNode = el;
              if (el) {
                Object.defineProperty(el, "offsetTop", { configurable: true, get: () => 0 });
                Object.defineProperty(el, "offsetHeight", { configurable: true, get: () => headerH });
              }
            }}
          />
          <div
            ref={(el) => {
              ref.current = el;
              scrollerNode = el;
              if (el) {
                Object.defineProperty(el, "offsetTop", { configurable: true, get: () => scrollerTop });
                Object.defineProperty(el, "clientWidth", { configurable: true, get: () => scrollerW });
                Object.defineProperty(el, "clientHeight", { configurable: true, get: () => scrollerH });
              }
            }}
            data-clear-top={String(clearTop)}
          />
        </div>
      );
    }

    root = createRoot(mount);
    await act(async () => {
      root!.render(<Harness />);
    });
    expect(scrollerNode!.dataset.clearTop).toBe("48");

    // Hidden tab (0x0 everywhere): must keep clearTop = 48 instead of collapsing to topInset (12).
    headerH = 0;
    scrollerW = 0;
    scrollerH = 0;
    scrollerTop = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([scrollerNode!, headerNode!]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(scrollerNode!.dataset.clearTop).toBe("48");

    // Visible resize: header grows to 72px -> Phase 1 probe sees 48, Phase 2 commits 72 synchronously.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let seenInPhase1: string | undefined;
    const stopProbe = observeElementResize(probe, () => {
      seenInPhase1 = scrollerNode!.dataset.clearTop;
    });

    headerH = 72;
    scrollerW = 700;
    scrollerH = 500;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([headerNode!, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(seenInPhase1).toBe("48");
    expect(scrollerNode!.dataset.clearTop).toBe("72");
  });

  test("SessionInfoPresence useDockHeight and usePaneRoom defer flushSync to Phase 2 and ignore 0x0 hidden-tab collapse", async () => {
    const mount = installDom();
    const mod = (await import("../src/agent-session/acpmux/session-info/SessionInfoPresence")) as Record<
      string,
      unknown
    >;
    const useDockHeight = mod.useDockHeight as (shell: HTMLElement | null | undefined, on: boolean) => number;
    const usePaneRoom = mod.usePaneRoom as (
      shell: HTMLElement | null | undefined,
      live: boolean,
      beside: unknown,
    ) => { width: number; side: number; height: number };
    expect(typeof useDockHeight).toBe("function");
    expect(typeof usePaneRoom).toBe("function");

    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    const shell = document.createElement("div");
    shell.className = "acpmux-shell";
    const dock = document.createElement("div");
    dock.className = "acpmux-dock";
    shell.appendChild(dock);
    mount.appendChild(shell);

    let shellW = 1000;
    let shellH = 800;
    let dockTop = 660;
    let dockH = 140;

    Object.defineProperty(shell, "clientWidth", { configurable: true, get: () => shellW });
    Object.defineProperty(shell, "clientHeight", { configurable: true, get: () => shellH });
    shell.getBoundingClientRect = () => rectOf(0, 0, shellW, shellH);
    dock.getBoundingClientRect = () => rectOf(0, dockTop, shellW, dockH);

    function Harness() {
      const dockHeight = useDockHeight(shell, true);
      const room = usePaneRoom(shell, true, null);
      return <div id="out" data-dock={String(dockHeight)} data-room={`${room.width}x${room.height}`} />;
    }

    const reactHost = document.createElement("div");
    mount.appendChild(reactHost);
    root = createRoot(reactHost);
    await act(async () => {
      root!.render(<Harness />);
    });
    const out = reactHost.querySelector<HTMLElement>("#out")!;
    expect(out.dataset.dock).toBe("140");
    expect(out.dataset.room).toBe("1000x800");

    // Hidden tab (0x0): must keep dockHeight=140 and room=1000x800.
    shellW = 0;
    shellH = 0;
    dockTop = 0;
    dockH = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([shell, dock]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(out.dataset.dock).toBe("140");
    expect(out.dataset.room).toBe("1000x800");

    // Visible resize: sibling probe in Phase 1 sees old values; Phase 2 commits new values synchronously.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let dockInPhase1: string | undefined;
    let roomInPhase1: string | undefined;
    const stopProbe = observeElementResize(probe, () => {
      dockInPhase1 = out.dataset.dock;
      roomInPhase1 = out.dataset.room;
    });

    shellW = 760;
    shellH = 640;
    dockTop = 460;
    dockH = 180;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([shell, dock, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(dockInPhase1).toBe("140");
    expect(roomInPhase1).toBe("1000x800");
    expect(out.dataset.dock).toBe("180");
    expect(out.dataset.room).toBe("760x640");
  });

  test("useChatCut defers CSS custom property writes to Phase 2 and ignores 0x0 hidden-tab collapse", async () => {
    const mount = installDom();
    const { useChatCut, CHAT_CUT } = await import("../src/agent-session/acpmux/session-info/chatCut");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    const shell = document.createElement("div");
    shell.className = "acpmux-shell";
    const main = document.createElement("div");
    main.className = "acpmux-main";
    const scroller = document.createElement("div");
    scroller.className = "acpmux-scroll";
    main.appendChild(scroller);
    const aside = document.createElement("aside");
    shell.appendChild(main);
    shell.appendChild(aside);
    mount.appendChild(shell);

    let scrollerRect = rectOf(0, 0, 1000, 800);
    let asideRect = rectOf(600, 0, 320, 300);
    scroller.getBoundingClientRect = () => scrollerRect;
    aside.getBoundingClientRect = () => asideRect;

    function Probe() {
      const frame = useRef<HTMLElement | null>(null);
      useLayoutEffect(() => {
        frame.current = aside;
      });
      frame.current = aside;
      useChatCut(frame, true, "");
      return null;
    }

    const reactHost = document.createElement("div");
    mount.appendChild(reactHost);
    root = createRoot(reactHost);
    await act(async () => {
      root!.render(<Probe />);
    });
    const initialCut = shell.style.getPropertyValue(CHAT_CUT);
    expect(initialCut).toContain("600px 300px");

    // Hidden tab (scroller & aside collapse to 0x0): must preserve existing cut instead of removing property.
    scrollerRect = rectOf(0, 0, 0, 0);
    asideRect = rectOf(0, 0, 0, 0);
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([aside, scroller]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(shell.style.getPropertyValue(CHAT_CUT)).toBe(initialCut);

    // Visible resize: sibling Phase-1 observer must see old CSS property; Phase 2 writes the new polygon.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let cutInPhase1: string | undefined;
    const stopProbe = observeElementResize(probe, () => {
      cutInPhase1 = shell.style.getPropertyValue(CHAT_CUT);
    });

    scrollerRect = rectOf(0, 0, 1000, 800);
    asideRect = rectOf(600, 0, 320, 440);
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([aside, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(cutInPhase1).toBe(initialCut);
    expect(shell.style.getPropertyValue(CHAT_CUT)).toContain("600px 440px");
  });

  test("useHeaderFold defers fold/shrink DOM writes to Phase 2 and preserves fold state on 0-width hidden tab", async () => {
    const mount = installDom();
    const { useHeaderFold } = await import("../src/agent-session/acpmux/header/headerOverflow");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let headerW = 120 + 4 * 26;
    const order = ["terminal", "browser", "splitDown"] as const;
    let headerEl: HTMLElement | null = null;

    const origRect = dom!.window.HTMLElement.prototype.getBoundingClientRect;
    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("acpmux-header") ? headerW : 0;
      },
    });
    dom!.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
      if (this.classList.contains("acpmux-header")) return rectOf(0, 0, headerW, 32);
      if (this.classList.contains("acpmux-header-row")) {
        const shrunk = [...this.querySelectorAll<HTMLElement>("[data-header-shrink]")].reduce(
          (sum, b) => sum + (Number.parseFloat(b.style.getPropertyValue("--acpmux-fold-shrink")) || 0),
          0,
        );
        return rectOf(0, 0, this.querySelectorAll("button").length * 26 - shrunk, 24);
      }
      if (this.tagName === "BUTTON") return rectOf(0, 0, 26, 24);
      return origRect.call(this);
    };

    function Harness() {
      const toolsRef = useRef<HTMLDivElement>(null);
      const fold = useHeaderFold(toolsRef, order);
      const visible = order.slice(0, order.length - fold);
      return (
        <header
          className="acpmux-header"
          ref={(el) => {
            headerEl = el;
          }}
        >
          <div className="acpmux-header-row" ref={toolsRef} data-fold={String(fold)}>
            {visible.map((id) => (
              <button key={id} data-quick-action={id} type="button">
                {id}
              </button>
            ))}
            <button className="acpmux-header-more" type="button">
              ...
            </button>
          </div>
        </header>
      );
    }

    root = createRoot(mount);
    await act(async () => {
      root!.render(<Harness />);
    });
    const row = mount.querySelector<HTMLElement>(".acpmux-header-row")!;
    expect(row.dataset.fold).toBe("0");

    // Narrow pane by 26px -> fold changes 0 -> 1.
    // Sibling observer in Phase 1 must still see fold="0"; Phase 2 commits fold="1" synchronously.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let foldInPhase1: string | undefined;
    const stopProbe = observeElementResize(probe, () => {
      foldInPhase1 = row.dataset.fold;
    });

    headerW = 120 + 3 * 26;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([headerEl!, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(foldInPhase1).toBe("0");
    expect(row.dataset.fold).toBe("1");

    // Hide tab (headerW -> 0): must preserve fold="1" instead of unfolding all buttons while hidden.
    headerW = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([headerEl!]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(row.dataset.fold).toBe("1");
  });

  test("useTabRowTools defers style/attribute/report writes to Phase 2 and ignores 0-width hidden resize", async () => {
    const mount = installDom();
    const { useTabRowTools } = await import("../src/agent-session/acpmux/header/tabRow");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let toolsW = 120;
    let rowW = 900;
    const reports: Array<[number, number]> = [];
    const report = (w: number, n: number) => reports.push([w, n]);
    let toolsEl: HTMLElement | null = null;
    let parentEl: HTMLElement | null = null;

    function Harness() {
      const ref = useTabRowTools({ height: 36, trailingInset: 8 }, report);
      return (
        <div
          ref={(el) => {
            parentEl = el;
            if (el) {
              Object.defineProperty(el, "clientWidth", { configurable: true, get: () => rowW });
            }
          }}
        >
          <div
            ref={(el) => {
              toolsEl = el;
              if (el) {
                el.getBoundingClientRect = () => rectOf(0, 0, toolsW, 24);
              }
              ref(el);
            }}
          />
        </div>
      );
    }

    root = createRoot(mount);
    await act(async () => {
      root!.render(<Harness />);
    });
    expect(reports).toEqual([[124, 124]]);
    const initialRoom = toolsEl!.style.getPropertyValue("--acpmux-tab-row-accessory-room");
    expect(initialRoom).toBe("326px");

    // Resize tools wider: sibling Phase-1 probe must see old CSS var and old report count; Phase 2 commits new values.
    const probe = document.createElement("div");
    mount.appendChild(probe);
    let roomInPhase1: string | undefined;
    let reportsInPhase1 = -1;
    const stopProbe = observeElementResize(probe, () => {
      roomInPhase1 = toolsEl!.style.getPropertyValue("--acpmux-tab-row-accessory-room");
      reportsInPhase1 = reports.length;
    });

    toolsW = 160;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([toolsEl!, probe]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    stopProbe();

    expect(roomInPhase1).toBe("326px");
    expect(reportsInPhase1).toBe(1);
    expect(toolsEl!.style.getPropertyValue("--acpmux-tab-row-accessory-room")).toBe("286px");
    expect(reports).toEqual([
      [124, 124],
      [164, 164],
    ]);

    // Hidden tab (toolsW = 0, rowW = 0): must NOT emit report(0, 0) or clobber accessory room.
    toolsW = 0;
    rowW = 0;
    scope.IS_REACT_ACT_ENVIRONMENT = false;
    triggerResizeBatch([toolsEl!, parentEl!]);
    scope.IS_REACT_ACT_ENVIRONMENT = true;
    expect(reports).toEqual([
      [124, 124],
      [164, 164],
    ]);
    expect(toolsEl!.style.getPropertyValue("--acpmux-tab-row-accessory-room")).toBe("286px");
  });

  test("ToolRow and McpCallRow ignore 0-width hidden resize and commit clipped state synchronously in Phase 2", async () => {
    const mount = installDom();
    const { ToolRow } = await import("../src/agent-session/acpmux/conversation/ToolRow");
    const { McpCallRow } = await import("../src/agent-session/acpmux/conversation/McpCallRows");
    const { resetTranscriptDisclosure } =
      await import("../src/agent-session/acpmux/conversation/transcriptDisclosureModel");
    const { observeElementResize } = await import("../src/ui/sharedResizeObserver");

    let clientW = 120;
    let scrollW = 240;

    Object.defineProperty(dom!.window.HTMLElement.prototype, "clientWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("cv-tool__text") ? clientW : 400;
      },
    });
    Object.defineProperty(dom!.window.HTMLElement.prototype, "scrollWidth", {
      configurable: true,
      get(this: HTMLElement) {
        return this.classList.contains("cv-tool__text") ? scrollW : 400;
      },
    });

    const toolItem: AcpmuxActivity = {
      kind: "tool",
      text: "Checked something very long that clips in a narrow pane",
      tool: {
        id: "w9-tool-1",
        title: "Checked something very long that clips in a narrow pane",
        description: "Checked something very long that clips in a narrow pane",
        kind: "other",
        status: "completed",
      },
    };
    const mcpItem: AcpmuxActivity = {
      kind: "tool",
      text: "mcp__demo__ping",
      tool: {
        id: "w9-mcp-1",
        title: "mcp__demo__ping",
        kind: "other",
        status: "completed",
        inputSummary: JSON.stringify({ description: "Very long MCP description that clips in a narrow pane" }),
      },
    };

    try {
      root = createRoot(mount);
      await act(async () => {
        root!.render(
          <div>
            <div id="t-wrap">
              <ToolRow item={toolItem} />
            </div>
            <div id="m-wrap">
              <McpCallRow item={mcpItem} />
            </div>
          </div>,
        );
      });

      const toolLabel = mount.querySelector<HTMLElement>("#t-wrap .cv-tool__text")!;
      const mcpLabel = mount.querySelector<HTMLElement>("#m-wrap .cv-tool__text")!;
      expect(toolLabel).not.toBeNull();
      expect(mcpLabel).not.toBeNull();
      expect(mount.querySelector("#t-wrap button.cv-tool")).not.toBeNull();
      expect(mount.querySelector("#m-wrap button.cv-tool")).not.toBeNull();

      // Hide tab (clientWidth -> 0): clipped rows MUST remain <button>, never thrash to <div>!
      clientW = 0;
      scrollW = 0;
      scope.IS_REACT_ACT_ENVIRONMENT = false;
      triggerResizeBatch([toolLabel, mcpLabel]);
      scope.IS_REACT_ACT_ENVIRONMENT = true;
      expect(mount.querySelector("#t-wrap button.cv-tool")).not.toBeNull();
      expect(mount.querySelector("#m-wrap button.cv-tool")).not.toBeNull();

      // Widen pane visibly (clientW = 400, scrollW = 240 -> no longer clipped):
      // Phase-1 probe still sees <button>, Phase 2 commits <div> synchronously before return.
      const probe = document.createElement("div");
      mount.appendChild(probe);
      let toolBtnInPhase1 = false;
      let mcpBtnInPhase1 = false;
      const stopProbe = observeElementResize(probe, () => {
        toolBtnInPhase1 = mount.querySelector("#t-wrap button.cv-tool") !== null;
        mcpBtnInPhase1 = mount.querySelector("#m-wrap button.cv-tool") !== null;
      });

      clientW = 400;
      scrollW = 240;
      scope.IS_REACT_ACT_ENVIRONMENT = false;
      triggerResizeBatch([toolLabel, mcpLabel, probe]);
      scope.IS_REACT_ACT_ENVIRONMENT = true;
      stopProbe();

      expect(toolBtnInPhase1).toBe(true);
      expect(mcpBtnInPhase1).toBe(true);
      expect(mount.querySelector("#t-wrap button.cv-tool")).toBeNull();
      expect(mount.querySelector("#m-wrap button.cv-tool")).toBeNull();
    } finally {
      resetTranscriptDisclosure();
    }
  });
});
