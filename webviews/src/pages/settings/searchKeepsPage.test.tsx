// While a search shows, the category page stays mounted and laid out in its place (SettingsApp,
// layout.css `content-visibility: hidden`): the key that ends the search shows it as it was, and
// builds none of its effects again. The page's own keys stop while it is hidden (pageShown.ts).
import { afterAll, afterEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { changeValue, click, fire, renderCard, renderPage, run, settle } = await import("./testing");
const { AppearanceBar } = await import("./components/AppearanceBar");

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
});

const field = () => page!.container.querySelector<HTMLInputElement>("[data-settings-search]")!;

test("a search and the key that ends it take down and build again none of the page's listeners", async () => {
  // A hidden Activity ran every effect cleanup of the page on the first letter and every effect
  // again on the key that ended the search (real app: that key's p50 10 ms, 7 kept laid out).
  // Accounts' card reads its sign-ins again when the window comes back (a window focus listener).
  // The page's own listeners: those added while it loads. A search's results add and take their
  // own (a row's editor), which leave with the results.
  const pageListeners = new Set<unknown>();
  let loading = true;
  const taken: unknown[] = [];
  const add = window.addEventListener.bind(window);
  const remove = window.removeEventListener.bind(window);
  window.addEventListener = ((type: string, listener: unknown, ...rest: unknown[]) => {
    if (loading && type === "focus") pageListeners.add(listener);
    return (add as (...args: unknown[]) => void)(type, listener, ...rest);
  }) as typeof window.addEventListener;
  window.removeEventListener = ((type: string, listener: unknown, ...rest: unknown[]) => {
    if (pageListeners.has(listener)) taken.push(listener);
    return (remove as (...args: unknown[]) => void)(type, listener, ...rest);
  }) as typeof window.removeEventListener;
  try {
    page = await renderPage({ path: "/settings/accounts" });
    await settle();
    loading = false;
    // The page listens: the check below is not empty.
    expect(pageListeners.size).toBeGreaterThan(0);
    await changeValue(field(), "f");
    await settle();
    expect(page.container.querySelector("[data-search-results]")).not.toBeNull();
    await changeValue(field(), "");
    await settle();
    expect(page.container.querySelector("[data-category-page][data-shown]")).not.toBeNull();
  } finally {
    window.addEventListener = add;
    window.removeEventListener = remove;
  }
  expect(taken.length).toBe(0);
});

test("while a search hides the page, its Cmd-Z is not the page's undo; shown again, it is", async () => {
  page = await renderCard(
    <div data-category-page="">
      <AppearanceBar section="appearance" />
    </div>,
  );
  await run(() => page!.store.set("appearance.backgroundOpacity", 0.5));
  (document.activeElement as HTMLElement | null)?.blur();
  const press = () => fire(document.body, "keydown", { key: "z", metaKey: true });
  await press();
  expect(page.store.getSnapshot().rows.get("appearance.backgroundOpacity")?.value).toBe(0.5);
  page.container.querySelector("[data-category-page]")!.setAttribute("data-shown", "");
  await press();
  expect(page.store.getSnapshot().rows.get("appearance.backgroundOpacity")?.customized).toBe(false);
});

test("Return on the place the hidden page shows reveals its row again", async () => {
  // Kept mounted, the page whose route already names the row (section and focus) drew nothing
  // new for a second Return on it: the row was not scrolled to, and the focus stayed in the field.
  page = await renderPage({ path: "/settings/general" });
  const focusedRow = () =>
    (document.activeElement as HTMLElement | null)?.closest("[data-row-key]")?.getAttribute("data-row-key");
  await changeValue(field(), "appearance.backgroundOpacity");
  await fire(field(), "keydown", { key: "Enter" });
  expect(page.history.location.search).toBe("?focus=appearance.backgroundOpacity");
  expect(focusedRow()).toBe("appearance.backgroundOpacity");
  field().focus();
  await changeValue(field(), "appearance.backgroundOpacity");
  expect(page.container.querySelector("[data-search-results]")).not.toBeNull();
  await fire(field(), "keydown", { key: "Enter" });
  expect(page.history.location.search).toBe("?focus=appearance.backgroundOpacity");
  expect(page.container.querySelector("[data-category-page][data-shown]")).not.toBeNull();
  expect(focusedRow()).toBe("appearance.backgroundOpacity");
});

test("a search closes the Background popover the page drew over itself", async () => {
  // The popover draws from the document's root (a portal): the page's skipped content does not hide it.
  page = await renderPage({ path: "/settings/appearance", mock: { values: { "appearance.background": "none" } } });
  const shelf = page.container.querySelector<HTMLElement>('[data-card="backgroundShelf"]')!;
  await click(shelf.querySelector<HTMLButtonElement>('[data-bg-custom-seg="closed"] button')!);
  expect(document.querySelector("[data-bg-shelf-drawer]")).not.toBeNull();
  await changeValue(field(), "font");
  expect(page.container.querySelector("[data-search-results]")).not.toBeNull();
  expect(document.querySelector("[data-bg-shelf-drawer]")).toBeNull();
});
