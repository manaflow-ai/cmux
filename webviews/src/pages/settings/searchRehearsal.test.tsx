// The session's first search key ran the search and drew its result rows with code that had never
// run: in the real app that key's search took 2 ms (0 on later first letters) and its commit 3 ms
// (1), so the session's first letter stayed at 7 to 12 ms with its text prepared. Once the search
// text is ready, the page now rehearses one search unseen: it scores a sample query and draws its
// rows offscreen for two frames, then takes them away. The person's first letter runs warm code.
import { act } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue } = await import("./testing");
const { preparedSearchTiming } = await import("./preparedSearch");

let page: Rendered | null = null;
let undoIdle: (() => void) | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
  undoIdle?.();
  undoIdle = null;
  preparedSearchTiming.restMs = 200;
});

const rehearsal = () => page!.container.querySelector<HTMLElement>("[data-search-rehearsal]");
const field = () => page!.container.querySelector<HTMLInputElement>("input[data-settings-search]")!;

/** Runs macrotasks until `done` holds or `turns` run out. */
async function until(done: () => boolean, turns = 400): Promise<boolean> {
  for (let turn = 0; turn < turns && !done(); turn += 1) await settle();
  return done();
}

/** Idle callbacks the test runs itself: none runs until `flush`, each with time to spare. */
function manualIdle(): () => Promise<void> {
  const queue: Array<() => void> = [];
  const view = window as unknown as Record<string, unknown>;
  view.requestIdleCallback = (callback: (deadline: { didTimeout: boolean; timeRemaining(): number }) => void) => {
    queue.push(() => callback({ didTimeout: false, timeRemaining: () => 50 }));
    return queue.length;
  };
  view.cancelIdleCallback = () => {};
  undoIdle = () => {
    delete view.requestIdleCallback;
    delete view.cancelIdleCallback;
  };
  return async () => {
    for (let turn = 0; turn < 200 && queue.length > 0; turn += 1) {
      await act(async () => queue.shift()!());
      await settle();
    }
  };
}

test("once the search text is ready, the page rehearses one search unseen, then takes it away", async () => {
  preparedSearchTiming.restMs = 0;
  const seen: HTMLElement[] = [];
  const watch = new MutationObserver(() => {
    const shown = document.querySelector<HTMLElement>("[data-search-rehearsal]");
    if (shown && !seen.includes(shown)) seen.push(shown);
  });
  watch.observe(document.body, { subtree: true, childList: true });
  page = await renderPage({ path: "/settings/general" });
  expect(await until(() => seen.length > 0)).toBe(true);
  const drawn = seen[0]!;
  // It drew real result rows, unseen and out of reach.
  expect(drawn.querySelectorAll(".sidebar-search-item").length).toBeGreaterThan(0);
  expect(drawn.getAttribute("aria-hidden")).toBe("true");
  expect(drawn.hasAttribute("inert")).toBe(true);
  // Nothing in it reads as a result or a row to the page's own lookups.
  expect(drawn.querySelector("[data-row-key], [role='option'], [data-sidebar-search-results]")).toBeNull();
  expect(await until(() => rehearsal() === null)).toBe(true);
  // Once a page.
  for (let turn = 0; turn < 40; turn += 1) await settle();
  watch.disconnect();
  expect(seen.length).toBe(1);
  expect(rehearsal()).toBeNull();
});

test("a person who searched before the text was ready gets no rehearsal", async () => {
  const flush = manualIdle();
  page = await renderPage({ path: "/settings/general" });
  await changeValue(field(), "f");
  await flush();
  expect(rehearsal()).toBeNull();
  await changeValue(field(), "");
  await flush();
  for (let turn = 0; turn < 20; turn += 1) await settle();
  expect(rehearsal()).toBeNull();
});
