import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import React, { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { BranchBasePicker } = await importWithDom(() => import("../src/BranchBasePicker"));
const { BackgroundTasksPanel } = await importWithDom(
  () => import("../src/agent-session/acpmux/backgroundTasks/BackgroundTasksPanel"),
);
const { backgroundGroups } = await importWithDom(
  () => import("../src/agent-session/acpmux/backgroundTasks/backgroundTasks"),
);
const { setPaneLanguage } = await importWithDom(() => import("../src/agent-session/acpmux/i18n"));
const { Listbox } = await importWithDom(() => import("../src/ui/Listbox"));
const { NewTabPage } = await importWithDom(() => import("../src/agent-session/acpmux/NewTabPage"));
const { noChat } = await importWithDom(() => import("../src/gallery/fixtures/acpmux"));
const { proseMirrorGlobals } = await importWithDom(() => import("../src/agent-session/acpmux/promptFieldTesting"));
const { PAGE_HIDDEN_ATTRIBUTE } = await importWithDom(() => import("../src/ui/spinnerClock"));

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: ReadonlyArray<readonly [string, boolean, unknown]> = [];
let activeRoots: Array<{ root: Root; host: HTMLElement }> = [];

type RafEntry = { id: number; cb: FrameRequestCallback };
let nextRafId = 1;
let pendingRafs: RafEntry[] = [];
let rafScheduledCount = 0;
let rafCancelledCount = 0;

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

async function flushRafs() {
  const batch = pendingRafs.splice(0, pendingRafs.length);
  await act(async () => {
    for (const entry of batch) entry.cb(performance.now());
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
  const raf = (cb: FrameRequestCallback): number => {
    const id = nextRafId++;
    rafScheduledCount += 1;
    pendingRafs.push({ id, cb });
    return id;
  };
  const caf = (id: number): void => {
    const idx = pendingRafs.findIndex((entry) => entry.id === id);
    if (idx >= 0) {
      pendingRafs.splice(idx, 1);
      rafCancelledCount += 1;
    }
  };
  dom.window.requestAnimationFrame = raf;
  dom.window.cancelAnimationFrame = caf;
  Object.assign(dom.window, { ResizeObserver: FakeResizeObserver });

  const replacements: Record<string, unknown> = {
    ...proseMirrorGlobals(dom.window as unknown as Window & typeof globalThis),
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLButtonElement: dom.window.HTMLButtonElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    InputEvent: dom.window.InputEvent,
    FocusEvent: dom.window.FocusEvent,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: FakeResizeObserver,
    getSelection: dom.window.getSelection.bind(dom.window),
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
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
  pendingRafs = [];
  rafScheduledCount = 0;
  rafCancelledCount = 0;
  FakeResizeObserver.instances = [];
});

afterAll(async () => {
  await teardownDom(saved, { scope, window: dom.window });
});

describe("Wave 58 hidden-tab guards", () => {
  test("BranchBasePicker skips hidden reposition/rAF and snaps on visible return", async () => {
    const { host, root } = createHost();
    const picker = {
      available: true,
      currentBaseRef: "main",
      currentHeadRef: "feat/test",
      localBranches: ["main", "develop"],
      remoteBranches: [],
      tags: [],
      repoPath: "/tmp/repo",
      sessionId: "s1",
    };
    await act(async () => {
      root.render(<BranchBasePicker label={(k) => k} onNavigate={() => {}} picker={picker as never} />);
    });
    const button = host.querySelector<HTMLButtonElement>("button.base-picker-button")!;
    expect(button).not.toBeNull();

    let rectReads = 0;
    let rectTop = 60;
    button.getBoundingClientRect = () => {
      rectReads += 1;
      return {
        top: rectTop,
        bottom: rectTop + 28,
        left: 20,
        right: 140,
        width: 120,
        height: 28,
        x: 20,
        y: rectTop,
        toJSON: () => ({}),
      } as DOMRect;
    };

    // Open while visible: measures once and positions popover.
    await act(async () => {
      button.click();
    });
    expect(rectReads).toBe(1);
    const popover = dom.window.document.querySelector<HTMLElement>(".base-picker-popover")!;
    expect(popover).not.toBeNull();

    // Hide page, move anchor, and fire resize + ancestor scroll: zero layout reads and zero rAFs.
    setPageHidden(true);
    await flushMutations();
    rectTop = 180;
    const rafBefore = rafScheduledCount;
    const readsBefore = rectReads;
    await act(async () => {
      dom.window.dispatchEvent(new dom.window.Event("resize"));
      dom.window.dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(rafScheduledCount).toBe(rafBefore);
    expect(rectReads).toBe(readsBefore);

    // Visible return replays dirty reposition once with the updated rect.
    setPageHidden(false);
    await flushMutations();
    expect(rectReads).toBe(readsBefore + 1);
  });

  test("BackgroundTasksPanel finished list skips hidden scroll rAF and re-syncs on visible return", async () => {
    const now = Date.now();
    const commands = Array.from({ length: 120 }, (_, i) => ({
      id: `chat/proc-${i}`,
      command: `echo task-${i}`,
      description: `Finished task ${i}`,
      state: "completed" as const,
      toolCallId: `toolu_${String(i).padStart(4, "0")}`,
      processId: `chat/proc-${i}`,
      startedAt: now - (120 - i) * 1000,
      endedAt: now - (120 - i) * 1000 + 200,
    }));
    const groups = backgroundGroups({ rows: [], commands, sessions: [], chatName: "test" });
    const { host, root } = createHost();
    await act(async () => {
      root.render(<BackgroundTasksPanel groups={groups} onClearFinished={() => {}} onClose={() => {}} />);
    });
    // Expand the Finished section so FinishedWindowedList mounts.
    const finishedToggle = Array.from(host.querySelectorAll<HTMLButtonElement>(".acpmux-bg__section-head")).find(
      (btn) => btn.textContent?.includes("Finished"),
    );
    expect(finishedToggle).toBeDefined();
    if (finishedToggle!.getAttribute("aria-expanded") === "false") {
      await act(async () => {
        finishedToggle!.click();
      });
    }
    const scroller = host.querySelector<HTMLElement>(".acpmux-bg__list")!;
    expect(scroller).not.toBeNull();
    Object.defineProperty(scroller, "clientHeight", { configurable: true, value: 320 });

    // Hide and scroll deep down: must NOT schedule rAF while hidden.
    setPageHidden(true);
    await flushMutations();
    const rafBefore = rafScheduledCount;
    Object.defineProperty(scroller, "scrollTop", { configurable: true, value: 2400 });
    await act(async () => {
      scroller.dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(rafScheduledCount).toBe(rafBefore);

    // Visible return immediately syncs the window to the deep scrollTop.
    setPageHidden(false);
    await flushMutations();
    const spacer = host.querySelector<HTMLElement>(".acpmux-bg__spacer");
    expect(spacer).not.toBeNull();
    expect(Number.parseFloat(spacer!.style.height)).toBeGreaterThan(0);
  });

  test("Listbox skips hidden scroll rAF and hidden ResizeObserver updates, then catches up on visible return", async () => {
    const items = Array.from({ length: 200 }, (_, i) => ({ id: `row-${i}`, label: `Row ${i}` }));
    const { host, root } = createHost();
    await act(async () => {
      root.render(
        <Listbox
          items={items}
          getKey={(item) => item.id}
          textValue={(item) => item.label}
          renderItem={(item) => <span>{item.label}</span>}
          label="Items"
          onOpen={() => {}}
        />,
      );
    });
    const listbox = host.querySelector<HTMLElement>('[role="listbox"]')!;
    expect(listbox).not.toBeNull();
    let clientHeightReads = 0;
    let currentHeight = 240;
    let currentScrollTop = 0;
    Object.defineProperty(listbox, "clientHeight", {
      configurable: true,
      get: () => {
        clientHeightReads += 1;
        return currentHeight;
      },
    });
    Object.defineProperty(listbox, "scrollTop", {
      configurable: true,
      get: () => currentScrollTop,
    });

    // Visible resize applies height cleanly.
    await act(async () => {
      FakeResizeObserver.trigger(listbox, 320, 240);
    });
    const readsAfterVisible = clientHeightReads;
    expect(readsAfterVisible).toBeGreaterThan(0);

    // Hide: scroll and resize must not schedule rAF or read clientHeight.
    setPageHidden(true);
    await flushMutations();
    const rafBefore = rafScheduledCount;
    currentHeight = 360;
    currentScrollTop = 900;
    await act(async () => {
      listbox.dispatchEvent(new dom.window.Event("scroll"));
      FakeResizeObserver.trigger(listbox, 320, 360);
    });
    expect(rafScheduledCount).toBe(rafBefore);
    expect(clientHeightReads).toBe(readsAfterVisible);

    // Visible return reads the updated viewport geometry once.
    setPageHidden(false);
    await flushMutations();
    expect(clientHeightReads).toBeGreaterThan(readsAfterVisible);
  });

  test("NewTabPage skips kind-switch rAF while hidden and cancels in-flight kind-switch transition on hide", async () => {
    const { host, root } = createHost();
    await act(async () => {
      root.render(
        <NewTabPage
          snapshot={noChat() as never}
          initialKind="agent"
          onSubmit={() => {}}
          onOpenSession={() => {}}
          onShowAll={() => {}}
        />,
      );
    });
    await flushRafs();

    const kindButtons = Array.from(host.querySelectorAll<HTMLButtonElement>("button.acpmux-newtab-kind"));
    expect(kindButtons.length).toBeGreaterThanOrEqual(2);
    const firstKindButton = kindButtons[0]!;
    const secondKindButton = kindButtons[1]!;

    // Switching kind while hidden must NOT schedule rAF or set data-kind-switch.
    setPageHidden(true);
    await flushMutations();
    const rafBeforeHiddenSwitch = rafScheduledCount;
    await act(async () => {
      secondKindButton.click();
    });
    expect(rafScheduledCount).toBe(rafBeforeHiddenSwitch);
    expect(host.querySelector("[data-kind-switch]")).toBeNull();

    // Switching kind while visible queues rAF; hiding before rAF fires cancels it and keeps data-kind-switch clear.
    setPageHidden(false);
    await flushMutations();
    const rafBeforeVisibleSwitch = rafScheduledCount;
    const cancelBeforeHide = rafCancelledCount;
    await act(async () => {
      firstKindButton.click();
    });
    expect(rafScheduledCount).toBeGreaterThan(rafBeforeVisibleSwitch);

    setPageHidden(true);
    await flushMutations();
    expect(rafCancelledCount).toBeGreaterThan(cancelBeforeHide);
    await flushRafs();
    expect(host.querySelector("[data-kind-switch]")).toBeNull();
  });
});
