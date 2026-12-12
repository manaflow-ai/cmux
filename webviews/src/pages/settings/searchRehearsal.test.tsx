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
const { preparedSearchOptions } = await import("./preparedSearch");

const options = { ...preparedSearchOptions };

/** A page that rehearses, with no rest before its idle work (testing.tsx turns rehearsals off), shown
 * at once (the test page reports no first frame). */
function rehearsing(): void {
  preparedSearchOptions.rehearse = true;
  preparedSearchOptions.restMs = 0;
  preparedSearchOptions.whenShown = (listener) => {
    listener();
    return () => {};
  };
}

let page: Rendered | null = null;
let undoIdle: (() => void) | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
  undoIdle?.();
  undoIdle = null;
  Object.assign(preparedSearchOptions, options);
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
  rehearsing();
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
  expect(
    drawn.querySelector("[data-row-key], [role='option'], [data-sidebar-search-results], [data-active], [data-open]"),
  ).toBeNull();
  expect(await until(() => rehearsal() === null)).toBe(true);
  // Once a page.
  for (let turn = 0; turn < 40; turn += 1) await settle();
  watch.disconnect();
  expect(seen.length).toBe(1);
  expect(rehearsal()).toBeNull();
});

test("the rehearsal types its letter into a field off the page, out of every page listener's reach", async () => {
  rehearsing();
  const proto = (window as unknown as typeof globalThis).EventTarget.prototype;
  const dispatch = proto.dispatchEvent;
  const typed: Array<{ type: string; value: string }> = [];
  proto.dispatchEvent = function (this: EventTarget, event: Event) {
    if (this instanceof HTMLInputElement && !this.isConnected) typed.push({ type: event.type, value: this.value });
    return dispatch.call(this, event);
  };
  const heard: string[] = [];
  const hear = (event: Event) => heard.push(event.type);
  const types = ["keydown", "beforeinput", "input", "keyup"];
  for (const type of types) window.addEventListener(type, hear, true);
  try {
    page = await renderPage({ path: "/settings/general" });
    const href = window.location.href;
    expect(await until(() => typed.some(({ type }) => type === "keyup"))).toBe(true);
    expect(await until(() => rehearsal() === null)).toBe(true);
    expect(window.location.href).toBe(href);
  } finally {
    proto.dispatchEvent = dispatch;
    for (const type of types) window.removeEventListener(type, hear, true);
  }
  // One key, as a person's: down, the edit, its change, up; the change reads the new letter.
  expect(typed.map(({ type }) => type)).toEqual(types);
  expect(typed.find(({ type }) => type === "input")!.value).toBe("s");
  // No listener of the page or window heard it; the person's field keeps its text and the focus.
  expect(heard).toEqual([]);
  expect(field().value).toBe("");
  expect(document.activeElement).toBe(field());
});

test("a person who searched before the text was ready gets no rehearsal", async () => {
  rehearsing();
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

test("a key typed while the rehearsal shows takes it away, and it never comes back", async () => {
  rehearsing();
  page = await renderPage({ path: "/settings/general" });
  expect(await until(() => rehearsal() !== null)).toBe(true);
  await changeValue(field(), "f");
  expect(rehearsal()).toBeNull();
  await changeValue(field(), "");
  for (let turn = 0; turn < 40; turn += 1) await settle();
  expect(rehearsal()).toBeNull();
});

test("a page not shown yet types no rehearsal key and draws no rows until it is shown", async () => {
  rehearsing();
  const shown: Array<() => void> = [];
  preparedSearchOptions.whenShown = (listener) => {
    shown.push(listener);
    return () => shown.splice(shown.indexOf(listener) >>> 0, 1);
  };
  page = await renderPage({ path: "/settings/general" });
  expect(await until(() => shown.length > 0)).toBe(true);
  for (let turn = 0; turn < 20; turn += 1) await settle();
  expect(rehearsal()).toBeNull();
  await act(async () => shown.splice(0).forEach((show) => show()));
  expect(await until(() => rehearsal() !== null)).toBe(true);
  expect(await until(() => rehearsal() === null)).toBe(true);
});

test("a query from the route while the rehearsal waits ends it for good", async () => {
  rehearsing();
  const shown: Array<() => void> = [];
  preparedSearchOptions.whenShown = (listener) => {
    shown.push(listener);
    return () => shown.splice(shown.indexOf(listener) >>> 0, 1);
  };
  page = await renderPage({ path: "/settings/general" });
  expect(await until(() => shown.length > 0)).toBe(true);
  await act(async () => page!.history.push("/settings/general?q=font"));
  expect(field().value).toBe("font");
  await act(async () => page!.history.push("/settings/general"));
  expect(field().value).toBe("");
  await act(async () => shown.splice(0).forEach((show) => show()));
  for (let turn = 0; turn < 40; turn += 1) await settle();
  expect(rehearsal()).toBeNull();
});

test("a page opened on a search rehearses none: its search already ran", async () => {
  rehearsing();
  page = await renderPage({ path: "/settings/general?q=font" });
  expect(field().value).toBe("font");
  for (let turn = 0; turn < 60; turn += 1) await settle();
  expect(rehearsal()).toBeNull();
});
