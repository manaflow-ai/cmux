// l10n-allow-file: regression test fixtures, not shipped UI.
// Closing a focused finished command must clear `target` so the virtualized finished list does not
// stay clamped around the offscreen `focusIndex` (rendering only blank spacers at scrollTop = 0),
// and user scrolling in VirtualizedFinishedRows must stop re-clamping to `focusIndex` even when
// finished entries change later.
import { afterAll, expect, test } from "bun:test";
import { JSDOM, VirtualConsole } from "jsdom";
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
Object.defineProperty(dom.window.HTMLElement.prototype, "clientHeight", { configurable: true, get: () => 480 });
Object.defineProperty(dom.window.HTMLElement.prototype, "clientWidth", { configurable: true, get: () => 560 });

const { act, createElement } = await import("react");
const { createRoot } = await import("react-dom/client");
const { setPaneLanguage } = await import("../src/agent-session/acpmux/i18n");
const { BackgroundTasksPanel } = await import("../src/agent-session/acpmux/backgroundTasks/BackgroundTasksPanel");
const { backgroundGroups } = await import("../src/agent-session/acpmux/backgroundTasks/backgroundTasks");

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});
setPaneLanguage("en");

function makeFinishedCommands(count: number) {
  const now = Date.now();
  return Array.from({ length: count }, (_, i) => ({
    id: `chat/proc-${i}`,
    command: `echo task-${i}`,
    description: `Finished task ${i}`,
    state: "completed" as const,
    toolCallId: `toolu_${String(i).padStart(4, "0")}`,
    processId: `chat/proc-${i}`,
    startedAt: now - (count - i) * 1000,
    endedAt: now - (count - i) * 1000 + 200,
  }));
}

test("closing a focused finished command clears target and renders rows at scrollTop = 0 without blank spacers", async () => {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  const commands = makeFinishedCommands(60);
  const groups = backgroundGroups({ rows: [], commands, sessions: [], chatName: "test" });
  // Commands are newest-first in finished, so index 59 (oldest) sits far below scrollTop = 0.
  const deep = commands[0]!;
  const focus = {
    at: Date.now(),
    taskId: `command:${deep.toolCallId}`,
    toolCallId: deep.toolCallId,
    processId: deep.processId,
  };
  try {
    await act(async () => {
      root.render(createElement(BackgroundTasksPanel, { groups, focus, onClearFinished: () => {}, onClose: () => {} }));
    });
    // Panel opened directly into the focused command output drill-in.
    const backBtn = host.querySelector<HTMLButtonElement>('button[aria-label="Background tasks"]');
    expect(backBtn).not.toBeNull();

    // Closing the drilled command clears target so the virtualized finished list is NOT stuck at focusIndex.
    await act(async () => {
      backBtn!.click();
    });
    const list = host.querySelector<HTMLElement>(".acpmux-bg__list")!;
    expect(list).not.toBeNull();
    const finishedToggle = [...host.querySelectorAll<HTMLButtonElement>(".acpmux-bg__section-head")].find((btn) =>
      btn.textContent?.includes("Finished"),
    );
    if (finishedToggle?.getAttribute("aria-expanded") === "false") {
      await act(async () => {
        finishedToggle.click();
      });
    }
    const virtual = host.querySelector<HTMLElement>(".acpmux-bg__virtual")!;
    expect(virtual).not.toBeNull();
    // Top spacer must NOT push all rows below scrollTop = 0.
    const firstChild = virtual.firstElementChild as HTMLElement | null;
    expect(firstChild?.classList.contains("acpmux-bg__spacer")).toBe(false);
    expect(virtual.textContent).toContain("Finished task 59");

    // Scrolling stays anchored to scrollTop without snapping back to the old focused command.
    list.scrollTop = 64;
    await act(async () => {
      list.dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(virtual.textContent).toContain("Finished task 58");
  } finally {
    await act(async () => {
      root.unmount();
    });
    host.remove();
  }
});

test("scrolling away from a focused finished command stops re-clamping to focusIndex even after list growth", async () => {
  const host = dom.window.document.createElement("div");
  dom.window.document.body.append(host);
  const root = createRoot(host);
  const commands = makeFinishedCommands(60);
  const groups = backgroundGroups({ rows: [], commands, sessions: [], chatName: "test" });
  const deep = commands[0]!;
  const focus = {
    at: Date.now(),
    taskId: `command:${deep.toolCallId}`,
    toolCallId: deep.toolCallId,
    processId: deep.processId,
  };
  try {
    await act(async () => {
      root.render(createElement(BackgroundTasksPanel, { groups, focus, onClearFinished: () => {}, onClose: () => {} }));
    });
    const finishedToggle = [...host.querySelectorAll<HTMLButtonElement>(".acpmux-bg__section-head")].find((btn) =>
      btn.textContent?.includes("Finished"),
    );
    if (finishedToggle?.getAttribute("aria-expanded") === "false") {
      await act(async () => {
        finishedToggle.click();
      });
    }
    const list = host.querySelector<HTMLElement>(".acpmux-bg__list")!;
    const virtual = host.querySelector<HTMLElement>(".acpmux-bg__virtual")!;
    // Initially clamped near the bottom (has top spacer, does not mount Finished task 59 at index 0).
    expect(virtual.firstElementChild?.classList.contains("acpmux-bg__spacer")).toBe(true);
    expect(virtual.textContent).not.toContain("Finished task 59");

    // Once the user scrolls at scrollTop = 0, VirtualizedFinishedRows releases focus clamping.
    list.scrollTop = 0;
    await act(async () => {
      list.dispatchEvent(new dom.window.Event("scroll"));
    });
    expect(virtual.firstElementChild?.classList.contains("acpmux-bg__spacer")).toBe(false);
    expect(virtual.textContent).toContain("Finished task 59");

    // Even when a new finished command arrives (entries.length grows), the list must NOT snap back to focusIndex.
    const grown = makeFinishedCommands(61);
    const grownGroups = backgroundGroups({ rows: [], commands: grown, sessions: [], chatName: "test" });
    await act(async () => {
      root.render(
        createElement(BackgroundTasksPanel, {
          groups: grownGroups,
          focus,
          onClearFinished: () => {},
          onClose: () => {},
        }),
      );
    });
    expect(virtual.firstElementChild?.classList.contains("acpmux-bg__spacer")).toBe(false);
    expect(virtual.textContent).toContain("Finished task 60");
  } finally {
    await act(async () => {
      root.unmount();
    });
    host.remove();
  }
});
