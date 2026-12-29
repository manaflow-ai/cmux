import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act, createRef } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { QuickModelMenu } = await importWithDom(() => import("../src/agent-session/acpmux/QuickModelMenu"));
const { TaskGoalStrip } = await importWithDom(() => import("../src/agent-session/acpmux/TaskGoalStrip"));
const { SubagentTray } = await importWithDom(() => import("../src/agent-session/acpmux/subagents/SubagentTray"));
const { EnvQuickSection } = await importWithDom(
  () => import("../src/agent-session/acpmux/cloudOptions/EnvQuickSection"),
);
const { setPaneLanguage } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));
const { PAGE_HIDDEN_ATTRIBUTE } = await importWithDom(() => import("../src/ui/spinnerClock"));

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];

class FakeResizeObserver {
  static instances: FakeResizeObserver[] = [];
  readonly observed = new Set<Element>();
  constructor(readonly cb: ResizeObserverCallback) {
    FakeResizeObserver.instances.push(this);
  }
  observe(target: Element) {
    this.observed.add(target);
  }
  unobserve(target: Element) {
    this.observed.delete(target);
  }
  disconnect() {
    this.observed.clear();
  }
  static trigger(target: Element, width = 320, height = 40) {
    const entry = {
      target,
      contentRect: { width, height, top: 0, left: 0, bottom: height, right: width, x: 0, y: 0 },
    } as unknown as ResizeObserverEntry;
    for (const inst of FakeResizeObserver.instances) {
      if (inst.observed.has(target)) inst.cb([entry], inst as unknown as ResizeObserver);
    }
  }
}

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
  Object.assign(dom.window, { ResizeObserver: FakeResizeObserver });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    HTMLFieldSetElement: dom.window.HTMLFieldSetElement,
    HTMLUListElement: dom.window.HTMLUListElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: FakeResizeObserver,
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
  FakeResizeObserver.instances = [];
});

afterAll(async () => {
  await teardownDom(saved, { scope, window: dom.window });
});

describe("Wave 59 hidden-tab guards", () => {
  test("QuickModelMenu rail width observer skips hidden resize reads and replays on visible return", async () => {
    const trigger = createRef<HTMLButtonElement>();
    const menu = {
      models: [{ id: "claude-opus-4-6", label: "Claude Opus" }],
      more: [],
      current: "claude-opus-4-6",
      onModel: () => {},
      families: {
        list: [
          {
            id: "claude",
            name: "Claude",
            harness: "claude",
            models: [{ id: "claude-opus-4-6", label: "Claude Opus" }],
            more: [],
            onModel: () => {},
          },
          {
            id: "codex",
            name: "Codex",
            harness: "codex",
            models: [{ id: "gpt-5", label: "GPT-5" }],
            more: [],
            onModel: () => {},
          },
        ],
        current: "claude",
      },
      widthLook: "fit" as const,
    };
    const { root } = createHost();
    await act(async () => {
      root.render(
        <QuickModelMenu
          open
          onOpenChange={() => {}}
          trigger={trigger}
          chip={{ "data-menu": "model", label: "Model", title: "Model" }}
          menu={menu as never}
          onMore={() => {}}
        >
          Model
        </QuickModelMenu>,
      );
    });
    await flushMutations();

    const popup = dom.window.document.querySelector<HTMLElement>(".ui-popup");
    expect(popup).not.toBeNull();
    let reads = 0;
    let width = 260;
    popup!.getBoundingClientRect = () => {
      reads += 1;
      return {
        width,
        height: 200,
        top: 0,
        left: 0,
        right: width,
        bottom: 200,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    // Visible resize applies minWidth.
    await act(async () => {
      FakeResizeObserver.trigger(popup!, 260, 200);
    });
    const readsAfterVisible = reads;
    expect(readsAfterVisible).toBeGreaterThan(0);
    expect(popup!.style.minWidth).toContain("260px");

    // Hide and resize wider: railRef skips hidden width updates while hidden.
    setPageHidden(true);
    await flushMutations();
    width = 340;
    await act(async () => {
      FakeResizeObserver.trigger(popup!, 340, 200);
    });
    const readsAfterHidden = reads;
    expect(popup!.style.minWidth).toContain("260px");

    // Visible return replays dirty measurement and updates minWidth.
    setPageHidden(false);
    await flushMutations();
    expect(reads).toBeGreaterThan(readsAfterHidden);
    expect(popup!.style.minWidth).toContain("340px");
  });

  test("TaskGoalStrip skips hidden fold/cut measurements and settles immediately while hidden", async () => {
    const goal = {
      kind: "goal" as const,
      objective: "Keep zero layout shift across all webview transitions when tabs are parked or hidden",
      status: "active" as const,
      updatedAt: 1_700_000_000_000,
    };
    const { host, root } = createHost();
    await act(async () => {
      root.render(<TaskGoalStrip goal={goal as never} command={async () => {}} now={() => 1_700_000_000_000} />);
    });
    const textNode = host.querySelector<HTMLElement>(".acpmux-goal-objective")!;
    const clipNode = host.querySelector<HTMLElement>(".acpmux-goal-clip")!;
    expect(textNode).not.toBeNull();
    expect(clipNode).not.toBeNull();

    let widthReads = 0;
    let scrollW = 400;
    let clientW = 200;
    Object.defineProperty(textNode, "scrollWidth", {
      configurable: true,
      get: () => {
        widthReads += 1;
        return scrollW;
      },
    });
    Object.defineProperty(textNode, "clientWidth", {
      configurable: true,
      get: () => clientW,
    });

    // Visible resize triggers cut measurement.
    await act(async () => {
      FakeResizeObserver.trigger(textNode, 200, 20);
    });
    const readsAfterVisible = widthReads;
    expect(readsAfterVisible).toBeGreaterThan(0);

    // Hide: resize must not read scrollWidth; toggling while hidden settles immediately with zero clip gBCR reads.
    setPageHidden(true);
    await flushMutations();
    scrollW = 100;
    clientW = 240;
    let clipRectReads = 0;
    clipNode.getBoundingClientRect = () => {
      clipRectReads += 1;
      return {
        width: 240,
        height: 48,
        top: 0,
        left: 0,
        right: 240,
        bottom: 48,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };
    await act(async () => {
      FakeResizeObserver.trigger(textNode, 240, 20);
    });
    expect(widthReads).toBe(readsAfterVisible);

    // Click toggle while hidden: opens directly to height "auto" with zero clip getBoundingClientRect reads.
    const toggle = host.querySelector<HTMLButtonElement>("button")!;
    await act(async () => {
      toggle.click();
    });
    expect(clipRectReads).toBe(0);
    expect(clipNode.style.height).toBe("auto");

    // Toggle back closed while hidden, then become visible -> dirty cut measurement replays.
    await act(async () => {
      toggle.click();
    });
    expect(clipRectReads).toBe(0);
    expect(clipNode.style.height).toBe("");

    setPageHidden(false);
    await flushMutations();
    expect(widthReads).toBeGreaterThan(readsAfterVisible);
  });

  test("SubagentTray skips hidden width/gutter observer measurements and catches up on visible return", async () => {
    const items = [
      {
        kind: "agent" as const,
        id: "s1",
        depth: 0,
        agent: {
          id: "s1",
          toolCallId: "toolu_1",
          description: "Worker 1",
          state: "running" as const,
          startedAt: 1_000,
        },
      },
      {
        kind: "agent" as const,
        id: "s2",
        depth: 0,
        agent: {
          id: "s2",
          toolCallId: "toolu_2",
          description: "Worker 2",
          state: "running" as const,
          startedAt: 2_000,
        },
      },
    ];
    const { host, root } = createHost();
    await act(async () => {
      root.render(<SubagentTray items={items as never} finished={[]} working waiting={new Set()} onOpen={() => {}} />);
    });
    const tray = host.firstElementChild as HTMLElement;
    expect(tray).not.toBeNull();

    let trayReads = 0;
    let trayWidth = 520;
    tray.getBoundingClientRect = () => {
      trayReads += 1;
      return {
        width: trayWidth,
        height: 32,
        top: 0,
        left: 0,
        right: trayWidth,
        bottom: 32,
        x: 0,
        y: 0,
        toJSON: () => ({}),
      } as DOMRect;
    };

    // Visible resize sets wide state.
    await act(async () => {
      FakeResizeObserver.trigger(tray, 520, 32);
    });
    const readsAfterVisible = trayReads;

    // Hide and resize narrow: must not read tray gBCR while hidden.
    setPageHidden(true);
    await flushMutations();
    trayWidth = 320;
    await act(async () => {
      FakeResizeObserver.trigger(tray, 320, 32);
    });
    expect(trayReads).toBe(readsAfterVisible);

    // Visible return measures tray once to catch up on narrow width.
    setPageHidden(false);
    await flushMutations();
    expect(trayReads).toBe(readsAfterVisible + 1);
  });

  test("EnvQuickSection skips hidden resize slot reads and recalculates slots on visible return", async () => {
    const env = {
      id: "env-1",
      name: "Default",
      env_vars: [{ name: "API_KEY", value: "123" }],
      secrets: [],
      files: [],
      updated_at: "2026-12-29T00:00:00Z",
    };
    const call = async (method: string) => {
      if (method === "cloud.environment.list") return [env];
      return {};
    };
    const { host, root } = createHost();
    await act(async () => {
      root.render(
        <EnvQuickSection
          value={{ environment: "env-1" } as never}
          onChange={() => {}}
          call={call as never}
          onOpenSetup={() => {}}
        />,
      );
    });
    await flushMutations();

    const list = host.querySelector<HTMLUListElement>("ul")!;
    expect(list).not.toBeNull();
    let heightReads = 0;
    let listHeight = 120;
    Object.defineProperty(list, "clientHeight", {
      configurable: true,
      get: () => {
        heightReads += 1;
        return listHeight;
      },
    });

    // Visible resize computes initial slots.
    await act(async () => {
      FakeResizeObserver.trigger(list, 300, 120);
    });
    const readsAfterVisible = heightReads;
    const rowsBefore = list.querySelectorAll("li").length;
    expect(readsAfterVisible).toBeGreaterThan(0);

    // Hide and double height: zero clientHeight reads while hidden, row count unchanged.
    setPageHidden(true);
    await flushMutations();
    listHeight = 280;
    await act(async () => {
      FakeResizeObserver.trigger(list, 300, 280);
    });
    expect(heightReads).toBe(readsAfterVisible);
    expect(list.querySelectorAll("li").length).toBe(rowsBefore);

    // Visible return recalculates slots and pads trailing rows.
    setPageHidden(false);
    await flushMutations();
    expect(heightReads).toBeGreaterThan(readsAfterVisible);
    expect(list.querySelectorAll("li").length).toBeGreaterThan(rowsBefore);
  });
});
