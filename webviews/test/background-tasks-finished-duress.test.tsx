// l10n-allow-file: duress benchmark fixtures, not shipped UI.
// Defuses the "Finished 51786 >" zip bomb: expanding 50,000 finished background commands mounts
// only the visible viewport window (<= 30 rows), stays O(1) fast, keeps scrolling smooth, and
// streams older pages progressively on demand over IPC instead of draining all 50,000 records.
import { afterAll, describe, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
import type { ProcessRegistry, ProcessSource } from "../src/agent-session/acpmux/session-info/processes";
import { teardownDom } from "./support/domTeardown";

const dom = new JSDOM("<!doctype html><div id=root></div>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
  virtualConsole: new VirtualConsole(),
});
const scope = globalThis as Record<string, unknown>;
const replacements: Record<string, unknown> = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  customElements: dom.window.customElements,
  Node: dom.window.Node,
  MutationObserver: dom.window.MutationObserver,
  IntersectionObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  ResizeObserver: class {
    observe() {}
    unobserve() {}
    disconnect() {}
  },
  localStorage: dom.window.localStorage,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: (cb: FrameRequestCallback) => {
    cb(performance.now());
    return 1;
  },
  cancelAnimationFrame: () => {},
  IS_REACT_ACT_ENVIRONMENT: true,
};
for (const key of Object.getOwnPropertyNames(dom.window))
  if (/^(HTML|SVG|CSS|Shadow|Document|Mutation)/.test(key) && !(key in scope))
    replacements[key] = (dom.window as unknown as Record<string, unknown>)[key];
replacements.CSS = { escape: (value: string) => value };
const saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]] as const);
dom.window.requestAnimationFrame = (cb: FrameRequestCallback) => {
  cb(performance.now());
  return 1;
};
dom.window.cancelAnimationFrame = () => {};
Object.assign(scope, replacements);
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 640 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 560 });

const { act, createElement } = await import("react");
const { createRoot } = await import("react-dom/client");
const { setPaneLanguage } = await import("../src/agent-session/acpmux/i18n");
const { BackgroundTasksPanel } = await import("../src/agent-session/acpmux/backgroundTasks/BackgroundTasksPanel");
const { backgroundGroups } = await import("../src/agent-session/acpmux/backgroundTasks/backgroundTasks");
const { finishedWindowRange, FINISHED_ROW_PX } =
  await import("../src/agent-session/acpmux/backgroundTasks/backgroundTasksPanelModel");
const { useProcessRegistry, PROCESS_LIST_RECENT } = await import("../src/agent-session/acpmux/session-info/processes");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});
setPaneLanguage("en");

function makeCommands(count: number) {
  const now = Date.now();
  return Array.from({ length: count }, (_, i) => ({
    id: `chat/proc-${i}`,
    command: `bun test test/suite-${i}.test.ts --timeout 30000`,
    description: `Run test suite ${i}`,
    state: "completed" as const,
    toolCallId: `toolu_${String(i).padStart(8, "0")}`,
    processId: `chat/proc-${i}`,
    startedAt: now - (count - i) * 1000,
    endedAt: now - (count - i) * 1000 + 850,
  }));
}

async function waitForCondition(check: () => boolean, label: string, maxTurns = 100): Promise<void> {
  for (let turn = 0; turn < maxTurns; turn += 1) {
    if (check()) return;
    await act(async () => {
      await new Promise<void>((resolve) => {
        if (typeof dom.window.requestAnimationFrame === "function") {
          dom.window.requestAnimationFrame(() => setTimeout(resolve, 0));
        } else {
          setTimeout(resolve, 0);
        }
      });
    });
  }
  throw new Error(`Timed out waiting for condition: ${label}`);
}

describe("Finished 50,000+ background commands zip-bomb defense", () => {
  test("finishedWindowRange clamps mounted window to <= 30 rows for 50,000 items", () => {
    const top = finishedWindowRange(50_000, 0, 640, 0);
    expect(top.end - top.start).toBeLessThanOrEqual(30);
    expect(top.start).toBe(0);

    const mid = finishedWindowRange(50_000, 25_000 * FINISHED_ROW_PX, 640, 0);
    expect(mid.end - mid.start).toBeLessThanOrEqual(30);
    expect(mid.start).toBeGreaterThan(24_900);
    expect(mid.end).toBeLessThan(25_100);
  });

  test("expanding Finished 50,000 mounts <= 30 DOM rows in O(1) time and scrolls smoothly", async () => {
    const N = 50_000;
    const commands = makeCommands(N);
    const groups = backgroundGroups({ rows: [], commands, sessions: [], chatName: "This chat", sessionId: "chat" });
    const host = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(host);
    const root = createRoot(host);

    const tMount0 = performance.now();
    await act(async () => {
      root.render(createElement(BackgroundTasksPanel, { groups, onClearFinished: () => {} }));
    });
    const mountCollapsedMs = performance.now() - tMount0;

    // Collapsed: 0 finished rows mounted, exact count shown.
    expect(host.querySelectorAll(".acpmux-bg__item").length).toBe(0);
    expect(host.querySelector('[data-section="finished"] .acpmux-bg__section-count')?.textContent).toBe("50000");

    // Expand Finished 50,000 >
    const headBtn = host.querySelector<HTMLButtonElement>('[data-section="finished"] .acpmux-bg__section-head')!;
    const tOpen0 = performance.now();
    await act(async () => {
      headBtn.click();
    });
    const openExpandedMs = performance.now() - tOpen0;

    const mountedRows = host.querySelectorAll(".acpmux-bg__item").length;
    expect(mountedRows).toBeGreaterThan(0);
    expect(mountedRows).toBeLessThanOrEqual(30);
    expect(host.querySelectorAll("*").length).toBeLessThan(1_000);
    expect(mountCollapsedMs).toBeLessThan(5_000);
    expect(openExpandedMs).toBeLessThan(5_000);

    // Scroll deep into the 50,000 list: mounted rows stay <= 30 and window moves to the new offset.
    const scroller = host.querySelector<HTMLDivElement>(".acpmux-bg__list")!;
    const firstRowBefore = host.querySelector(".acpmux-bg__item .acpmux-bg__label")?.textContent;
    await act(async () => {
      scroller.scrollTop = 10_000 * FINISHED_ROW_PX;
      scroller.dispatchEvent(new dom.window.Event("scroll"));
    });
    await waitForCondition(
      () => host.querySelector(".acpmux-bg__item .acpmux-bg__label")?.textContent !== firstRowBefore,
      "virtualized scroll window update",
    );
    const mountedAfterScroll = host.querySelectorAll(".acpmux-bg__item").length;
    const firstRowAfter = host.querySelector(".acpmux-bg__item .acpmux-bg__label")?.textContent;
    expect(mountedAfterScroll).toBeLessThanOrEqual(30);
    expect(firstRowAfter).not.toBe(firstRowBefore);

    // Collapsing releases all mounted finished rows.
    await act(async () => {
      headBtn.click();
    });
    expect(host.querySelectorAll(".acpmux-bg__item").length).toBe(0);

    await act(async () => root.unmount());
    host.remove();
  }, 30_000);

  test("progressive paging streams lightweight finished pages on demand and shows exact total count", async () => {
    const SESSION = "paged-50k";
    const TOTAL = 50_000;
    const allFinished = Array.from({ length: TOTAL }, (_, i) => ({
      id: `${SESSION}/p-${i}`,
      sessionId: SESSION,
      command: `echo task-${i}`,
      state: "exited",
      startedAt: i * 1000,
      endedAt: i * 1000 + 200,
    }));

    const pagedCalls: { limit: number; cursor?: string }[] = [];
    const listCalls: (number | undefined)[] = [];
    const source: ProcessSource = {
      listProcesses: async (_session, recent) => {
        listCalls.push(recent);
        const slice = allFinished.slice(-PROCESS_LIST_RECENT);
        return {
          processes: slice,
          recent: PROCESS_LIST_RECENT,
          omitted: TOTAL - slice.length,
          endedBefore: slice[0]?.endedAt,
        };
      },
      listProcessCalls: async () => [],
      listFinishedPage: async (_session, limit, cursor) => {
        pagedCalls.push({ limit, cursor });
        const idx = cursor ? allFinished.findIndex((p) => p.id === cursor) : TOTAL;
        const end = idx >= 0 ? idx : TOTAL;
        const start = Math.max(0, end - limit);
        const page = allFinished.slice(start, end).reverse();
        return {
          processes: page,
          nextCursor: start > 0 ? page.at(-1)?.id : null,
          hasMore: start > 0,
          totalFinished: TOTAL,
        };
      },
      watchProcesses: () => () => {},
    };

    let state: ProcessRegistry = { processes: [], listed: false };
    const WINDOW = { calls: [] as string[], endedWithin: 0 };
    function Probe() {
      state = useProcessRegistry(source, SESSION, true, WINDOW);
      return null;
    }

    const host = dom.window.document.createElement("div");
    dom.window.document.body.appendChild(host);
    const root = createRoot(host);
    await act(async () => root.render(createElement(Probe)));

    // Initial open sent ONLY 1 windowed IPC call (never drained all 50,000!).
    expect(listCalls).toEqual([PROCESS_LIST_RECENT]);
    expect(state.processes.length).toBe(PROCESS_LIST_RECENT);
    expect(state.omitted).toBe(TOTAL - PROCESS_LIST_RECENT);
    expect(state.hasMoreFinished).toBe(true);
    expect(typeof state.loadMoreFinished).toBe("function");

    // Request next page progressively.
    await act(async () => {
      state.loadMoreFinished?.();
    });
    await waitForCondition(() => state.processes.length === PROCESS_LIST_RECENT + 100, "next finished page loaded");
    expect(pagedCalls.length).toBe(1);
    expect(pagedCalls[0]?.limit).toBe(100);
    expect(state.processes.length).toBe(PROCESS_LIST_RECENT + 100);
    expect(state.omitted).toBe(TOTAL - (PROCESS_LIST_RECENT + 100));

    await act(async () => root.unmount());
    host.remove();
  });
});
