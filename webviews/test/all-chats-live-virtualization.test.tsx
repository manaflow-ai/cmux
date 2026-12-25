// All chats live-section virtualization, shared ContextMenu, and scrollParent zero-FSL tests.
import { createRoot, rowRenders } from "./support/rowRenders";
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { settleReact, teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: readonly (readonly [string, boolean, unknown])[] = [];
let root: Root | undefined;
let host: HTMLElement;
let rectTopByElement = new WeakMap<Element, number>();
let rectReadCount = 0;

class MockResizeObserver {
  observe() {}
  unobserve() {}
  disconnect() {}
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div id=root></div>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
    virtualConsole: new VirtualConsole(),
  });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    localStorage: dom.window.localStorage,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    MutationObserver: dom.window.MutationObserver,
    ResizeObserver: MockResizeObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: (cb: FrameRequestCallback) => {
      queueMicrotask(() => cb(performance.now()));
      return 1;
    },
    cancelAnimationFrame: () => {},
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.getOwnPropertyNames(dom.window)) {
    if (
      /^(HTML|SVG|CSS|Shadow|Document|Mutation|KeyboardEvent|PointerEvent|MouseEvent|FocusEvent)/.test(key) &&
      !(key in scope)
    ) {
      replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
    }
  }
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, replacements);
  Object.assign(dom.window, { ResizeObserver: MockResizeObserver });
  dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
    rectReadCount += 1;
    const top = rectTopByElement.get(this) ?? 0;
    return {
      x: 0,
      y: top,
      top,
      left: 0,
      right: 600,
      bottom: top + 800,
      width: 600,
      height: 800,
      toJSON() {},
    } as DOMRect;
  };
  Object.defineProperty(dom.window.HTMLElement.prototype, "offsetHeight", { configurable: true, get: () => 800 });
  Object.defineProperty(dom.window.HTMLElement.prototype, "offsetWidth", { configurable: true, get: () => 600 });
  Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 800 });
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  rectTopByElement = new WeakMap();
  rectReadCount = 0;
  const { resetSettledChatsForTests } = await import("../src/agent-session/acpmux/newtab/settledCache");
  const { resetDeviceChatsForTests } = await import("../src/agent-session/acpmux/newtab/deviceChats");
  resetSettledChatsForTests();
  resetDeviceChatsForTests();
  await settleReact();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const flushMicrotasks = async () => {
  for (let i = 0; i < 6; i += 1) {
    await act(async () => {
      await Promise.resolve();
    });
  }
};

const makeLive = (count: number) =>
  Array.from({ length: count }, (_, index) => ({
    id: `live-${index}`,
    title: `Live workspace ${index}`,
    harness: index % 2 === 0 ? "claude" : "codex",
    state: (index % 3 === 0 ? "running" : index % 3 === 1 ? "input" : "idle") as "running" | "input" | "idle",
    label: index % 3 === 0 ? "Working" : index % 3 === 1 ? "Needs input" : "Idle",
  }));

const makeIndexed = (count: number) =>
  Array.from({ length: count }, (_, index) => ({
    key: `claude-code:idx-${index}`,
    harness: "claude",
    title: `Indexed chat ${index}`,
    cwd: `/Users/me/Projects/repo-${index % 4}/`,
    updatedAt: 1_700_000_000_000 - index * 60_000,
  }));

test("500 live chats under scrollParent virtualize to a bounded window and share one ContextMenu", async () => {
  const { AllChatsList } = await import("../src/agent-session/acpmux/newtab/AllChatsList");
  const active = makeLive(500);
  const indexed = makeIndexed(100);
  const opened: string[] = [];
  root = createRoot(host);
  rowRenders.reset();
  await act(async () =>
    root!.render(
      <div className="nt-screen">
        <AllChatsList
          scrollParent=".nt-screen"
          load={async () => ({ chats: indexed, ready: true, design: "project" })}
          onOpen={() => {}}
          active={active}
          onOpenActive={(id) => opened.push(id)}
          now={1_700_000_060_000}
        />
      </div>,
    ),
  );
  await flushMicrotasks();

  const liveRows = host.querySelectorAll(".nt-all-active .nt-all-row");
  expect(liveRows.length).toBeGreaterThan(20);
  expect(liveRows.length).toBeLessThan(60);

  // Only one shared ContextMenu host wraps the live section instead of 500 per-row menus.
  expect(host.querySelectorAll(".nt-row-host").length).toBe(1);

  // Pressing a visible live row opens that exact chat.
  const third = liveRows[2] as HTMLButtonElement;
  await act(async () => {
    third.dispatchEvent(new dom.window.MouseEvent("mousedown", { bubbles: true, button: 0 }));
  });
  expect(opened).toEqual(["live-2"]);

  // Right-clicking a live row opens the shared ContextMenu and selecting Open invokes onOpenActive with that row id.
  const fourth = liveRows[3] as HTMLButtonElement;
  await act(async () => {
    fourth.dispatchEvent(
      new dom.window.MouseEvent("contextmenu", { bubbles: true, button: 2, clientX: 40, clientY: 120 }),
    );
  });
  await flushMicrotasks();
  const openItem = [...dom.window.document.querySelectorAll<HTMLButtonElement>("[role=menuitem]")].find(
    (item) => item.textContent?.trim() === "Open",
  );
  expect(openItem).toBeDefined();
  expect(openItem?.disabled).toBe(false);
  await act(async () => openItem!.click());
  expect(opened).toEqual(["live-2", "live-3"]);

  // Re-rendering with fresh live objects of identical values draws zero LiveChatRows.
  rowRenders.reset();
  await act(async () =>
    root!.render(
      <div className="nt-screen">
        <AllChatsList
          scrollParent=".nt-screen"
          load={async () => ({ chats: indexed, ready: true, design: "project" })}
          onOpen={() => {}}
          active={makeLive(500)}
          onOpenActive={(id) => opened.push(id)}
          now={1_700_000_060_000}
        />
      </div>,
    ),
  );
  expect(rowRenders.count("LiveChatRow")).toBe(0);

  // Changing one visible live chat draws only that one LiveChatRow.
  const updated = makeLive(500);
  updated[1] = { ...updated[1]!, state: "running", label: "Working" };
  rowRenders.reset();
  await act(async () =>
    root!.render(
      <div className="nt-screen">
        <AllChatsList
          scrollParent=".nt-screen"
          load={async () => ({ chats: indexed, ready: true, design: "project" })}
          onOpen={() => {}}
          active={updated}
          onOpenActive={(id) => opened.push(id)}
          now={1_700_000_060_000}
        />
      </div>,
    ),
  );
  expect(rowRenders.count("LiveChatRow")).toBe(1);
});

test("100 leaders under scrollParent virtualize with header and open on press", async () => {
  const { AllChatsList } = await import("../src/agent-session/acpmux/newtab/AllChatsList");
  const leads = makeLive(100).map((chat, index) => ({
    ...chat,
    id: `lead-${index}`,
    label: `${index + 1} reporting`,
  }));
  const opened: string[] = [];
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <div className="nt-screen">
        <AllChatsList
          scrollParent=".nt-screen"
          load={async () => ({ chats: [], ready: true })}
          onOpen={() => {}}
          leads={leads}
          onOpenActive={(id) => opened.push(id)}
          now={1_700_000_060_000}
        />
      </div>,
    ),
  );
  await flushMicrotasks();

  const leadsList = host.querySelector(".nt-all-leads");
  expect(leadsList).not.toBeNull();
  expect(leadsList?.querySelector(".nt-all-leads-head")?.textContent).toBe("Leads100");
  const rows = leadsList?.querySelectorAll<HTMLButtonElement>(".nt-all-row") ?? [];
  expect(rows.length).toBeGreaterThan(20);
  expect(rows.length).toBeLessThan(60);

  await act(async () => {
    rows[1]!.dispatchEvent(new dom.window.MouseEvent("mousedown", { bubbles: true, button: 0 }));
  });
  expect(opened).toEqual(["lead-1"]);
});

test("VirtualList with scrollParent defers offscreen row mounts until scrollMargin is measured and skips FSL on scroll", async () => {
  const { VirtualList } = await import("../src/ui/VirtualList");
  let renders = 0;
  const renderedIndices: number[] = [];

  // Mount an offscreen list whose space sits at top = 5000px inside an 800px scroller.
  const screen = dom.window.document.createElement("div");
  screen.className = "nt-screen";
  let scrollTop = 0;
  Object.defineProperty(screen, "scrollTop", {
    configurable: true,
    get: () => scrollTop,
    set: (v: number) => {
      scrollTop = v;
    },
  });
  host.append(screen);
  rectTopByElement.set(screen, 0);

  // Intercept getBoundingClientRect for `.ui-virtual-space` so it reports 5000 - scrollTop.
  const origRect = dom.window.HTMLElement.prototype.getBoundingClientRect;
  dom.window.HTMLElement.prototype.getBoundingClientRect = function (this: HTMLElement) {
    rectReadCount += 1;
    const top = this.classList.contains("ui-virtual-space") ? 5000 - scrollTop : (rectTopByElement.get(this) ?? 0);
    return {
      x: 0,
      y: top,
      top,
      left: 0,
      right: 600,
      bottom: top + 800,
      width: 600,
      height: 800,
      toJSON() {},
    } as DOMRect;
  };

  try {
    const innerRoot = createRoot(screen);
    root = innerRoot;
    await act(async () =>
      innerRoot.render(
        <VirtualList
          scrollParent=".nt-screen"
          count={200}
          estimateSize={() => 30}
          overscan={5}
          renderRow={(index, style) => {
            renders += 1;
            renderedIndices.push(index);
            return (
              <div
                key={index}
                // oxlint-disable-next-line jsx-a11y/prefer-tag-over-role -- virtualized row in test
                role="listitem"
                style={style}
              >
                Row {index}
              </div>
            );
          }}
        />,
      ),
    );
    await flushMicrotasks();

    // Offscreen at scrollTop=0: never mounted and unmounted rows 0..30!
    expect(renders).toBe(0);
    expect(screen.querySelectorAll("[role=listitem]").length).toBe(0);

    // Scroll into the list (scrollTop = 5000): rows appear, and scroll-only re-renders do NOT call getBoundingClientRect.
    rectReadCount = 0;
    await act(async () => {
      scrollTop = 5000;
      screen.dispatchEvent(new dom.window.Event("scroll"));
    });
    await flushMicrotasks();
    expect(screen.querySelectorAll("[role=listitem]").length).toBeGreaterThan(20);
    expect(renderedIndices[0]).toBe(0);

    // Next scroll step: zero forced layout reads in measureMargin during scroll!
    rectReadCount = 0;
    await act(async () => {
      scrollTop = 5060;
      screen.dispatchEvent(new dom.window.Event("scroll"));
    });
    await flushMicrotasks();
    expect(rectReadCount).toBe(0);
  } finally {
    dom.window.HTMLElement.prototype.getBoundingClientRect = origRect;
  }
});
