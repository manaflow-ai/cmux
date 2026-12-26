// A search key builds no search text. The first search of a session built every searchable row's
// text (titles, keywords, summaries and help, tokenized) on the key that started it, and the first
// key after a value changed formatted every row's value again: in the real app that first letter
// took 11 to 21 ms, every other first letter at most 9. The page now prepares that text in small
// idle slices after it loads and after each change, so the keys only score it.
import { act, Profiler } from "react";
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle, changeValue, run } = await import("./testing");
const { searchTextBuilds } = await import("./search");
const { preparedSearchOptions, searchPreparationRunning } = await import("./preparedSearch");
const restMs = preparedSearchOptions.restMs;
preparedSearchOptions.restMs = 0;
afterAll(() => {
  preparedSearchOptions.restMs = restMs;
});

let page: Rendered | null = null;
let undoIdle: (() => void) | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
  undoIdle?.();
  undoIdle = null;
});

/** Lets the page's idle work run to its end. */
async function idle(): Promise<void> {
  for (let turn = 0; turn < 2000 && searchPreparationRunning(); turn += 1) await settle();
}

/** Gives the page idle callbacks (the test DOM has none, as WebKit by default): each runs on a
 * macrotask with `remaining` ms left, or timed out with none when `remaining` is 0. */
let idleRequests = 0;
function installIdle(remaining: number): void {
  const view = window as unknown as Record<string, unknown>;
  view.requestIdleCallback = (callback: (deadline: { didTimeout: boolean; timeRemaining(): number }) => void) => {
    idleRequests += 1;
    return setTimeout(() => callback({ didTimeout: remaining === 0, timeRemaining: () => remaining }), 0);
  };
  view.cancelIdleCallback = (id: number) => clearTimeout(id);
  undoIdle = () => {
    delete view.requestIdleCallback;
    delete view.cancelIdleCallback;
  };
}

const field = () => page!.container.querySelector<HTMLInputElement>("input[data-settings-search]")!;
const results = () => page!.container.querySelectorAll("[data-sidebar-search-results] [role='option']").length;

test("a key typed before the text is ready draws its letter a pass before its results", async () => {
  // Idle callbacks that never come: the text stays unprepared.
  const view = window as unknown as Record<string, unknown>;
  view.requestIdleCallback = () => 1;
  view.cancelIdleCallback = () => {};
  undoIdle = () => {
    delete view.requestIdleCallback;
    delete view.cancelIdleCallback;
  };
  const drawn: Array<{ value: string; results: number }> = [];
  page = await renderPage({
    path: "/settings/general",
    wrap: (settings) => (
      <Profiler
        id="settings"
        onRender={() =>
          drawn.push({
            value: document.querySelector<HTMLInputElement>("input[data-settings-search]")?.value ?? "",
            results: document.querySelectorAll("[data-sidebar-search-results] [role='option']").length,
          })
        }
      >
        {settings}
      </Profiler>
    ),
  });
  drawn.length = 0;
  await changeValue(field(), "f");
  // The letter's own pass draws no results; the next one does, the search's text built in it.
  expect(drawn[0]).toEqual({ value: "f", results: 0 });
  expect(drawn.at(-1)!.results).toBeGreaterThan(0);
});

test("the first search key builds no search text: the page prepared it while idle", async () => {
  page = await renderPage({ path: "/settings/general" });
  await idle();
  const before = searchTextBuilds();
  await changeValue(field(), "f");
  expect(results()).toBeGreaterThan(0);
  expect(searchTextBuilds()).toBe(before);
});

test("the first search key after a value changes builds no search text", async () => {
  page = await renderPage({ path: "/settings/general" });
  await idle();
  await run(() => page!.store.set("appearance.backgroundOpacity", 0.5));
  await idle();
  const before = searchTextBuilds();
  await changeValue(field(), "o");
  expect(results()).toBeGreaterThan(0);
  expect(searchTextBuilds()).toBe(before);
});

test("with idle callbacks, idle time prepares the text", async () => {
  installIdle(50);
  page = await renderPage({ path: "/settings/general" });
  await run(() => page!.store.set("appearance.backgroundOpacity", 0.25));
  await idle();
  const before = searchTextBuilds();
  await changeValue(field(), "c");
  expect(results()).toBeGreaterThan(0);
  expect(searchTextBuilds()).toBe(before);
});

test("a page that is never idle still prepares the text: after a timed-out callback, in timer slices", async () => {
  installIdle(0);
  page = await renderPage({ path: "/settings/general" });
  await run(() => page!.store.set("appearance.backgroundOpacity", 0.75));
  const requests = idleRequests;
  await idle();
  // One idle callback for the pass, not one per slice (each would wait out the idle timeout).
  expect(idleRequests - requests).toBeLessThanOrEqual(1);
  const before = searchTextBuilds();
  await changeValue(field(), "n");
  expect(results()).toBeGreaterThan(0);
  expect(searchTextBuilds()).toBe(before);
});

test("a change of the host lists alone starts no preparation again", async () => {
  installIdle(50);
  page = await renderPage({ path: "/settings/general" });
  await idle();
  const requests = idleRequests;
  const prior = page.store.getSnapshot();
  await act(async () => page!.provider.setHost({ ...page!.provider.host, machines: [] }));
  await idle();
  // The state is new (the host lists), but the rows the text reads are the same.
  expect(page.store.getSnapshot()).not.toBe(prior);
  expect(idleRequests).toBe(requests);
});

test("Enter after typing a new query before deferred results catch up selects the new query's default hit, not a stale index", async () => {
  const view = window as unknown as Record<string, unknown>;
  view.requestIdleCallback = () => 1;
  view.cancelIdleCallback = () => {};
  undoIdle = () => {
    delete view.requestIdleCallback;
    delete view.cancelIdleCallback;
  };
  page = await renderPage({ path: "/settings/general" });
  const input = field();
  await changeValue(input, "f");
  await settle();
  // Step far down in "f" results so activeIndex is large.
  for (let i = 0; i < 6; i += 1) {
    await act(async () => {
      input.dispatchEvent(new window.KeyboardEvent("keydown", { key: "ArrowDown", bubbles: true, cancelable: true }));
    });
  }
  const { buildSidebarSearch } = await import("./components/sidebarSearch");
  const expectedModel = buildSidebarSearch("appearance.theme", page.store.getSnapshot());
  const expectedDefault = expectedModel.items[expectedModel.defaultActiveIndex]!;
  expect(expectedModel.items.length).toBeGreaterThan(0);

  // Type a more specific query and press Enter in the same turn before deferred shownQuery catches up.
  await act(async () => {
    const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")!.set!;
    setter.call(input, "appearance.theme");
    input.dispatchEvent(new window.Event("input", { bubbles: true }));
  });
  await act(async () => {
    input.dispatchEvent(new window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  await settle();

  const href = page.history.location.href;
  expect(href).toContain(`/settings/${expectedDefault.section}`);
  if (expectedDefault.kind === "row") {
    expect(href).toContain(`focus=${encodeURIComponent(expectedDefault.key)}`);
  }
});
