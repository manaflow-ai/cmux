// Change default size… (the composer's Cloud options) opens `cmux://settings/machines/cloud.defaultMachineSize`,
// which lands on Settings > Cloud's Default Machine Size row. That row is drawn under the Cloud Models,
// Environment Vault and Cloud Compute cards, and the vault card grows from one Loading row once its read
// arrives. WebKit has no scroll anchoring, so the row slid off screen after it had been scrolled to. The
// landing holds its target in view while the page grows, until the person scrolls, clicks or types.
import { afterAll, afterEach, beforeEach, expect, test } from "bun:test";
import { installDom } from "./testDom";
import type { Rendered } from "./testing";

const restore = installDom();
afterAll(() => restore());
const { renderPage, settle } = await import("./testing");
const { act } = await import("react");

const KEY = "cloud.defaultMachineSize";

/** The page's ResizeObservers: `grow()` reports a size change to each, as a card drawing its read would. */
const observers = new Set<{ fire(): void }>();
const grow = () => act(() => observers.forEach((observer) => observer.fire()));
const scrolls: { key: string | null; block: string | undefined }[] = [];
const view = globalThis.window.HTMLElement.prototype;
const originalScroll = view.scrollIntoView;
const originalObserver = (globalThis as { ResizeObserver?: unknown }).ResizeObserver;

beforeEach(() => {
  class FakeResizeObserver {
    constructor(private readonly callback: () => void) {}
    observe() {
      observers.add(this);
    }
    unobserve() {}
    disconnect() {
      observers.delete(this);
    }
    fire() {
      this.callback();
    }
  }
  (globalThis as { ResizeObserver?: unknown }).ResizeObserver = FakeResizeObserver;
  view.scrollIntoView = function (this: HTMLElement, arg?: boolean | ScrollIntoViewOptions) {
    scrolls.push({ key: this.dataset.rowKey ?? null, block: typeof arg === "object" ? arg.block : undefined });
  };
});

let page: Rendered | null = null;
afterEach(() => {
  page?.unmount();
  page = null;
  observers.clear();
  scrolls.length = 0;
  view.scrollIntoView = originalScroll;
  (globalThis as { ResizeObserver?: unknown }).ResizeObserver = originalObserver;
});

const rowScrolls = () => scrolls.filter((scroll) => scroll.key === KEY);

test("Change default size…'s link keeps Default Machine Size in view while the Cloud page grows above it", async () => {
  page = await renderPage({ path: `/settings/machines?focus=${KEY}` });
  await settle();
  expect(page.container.querySelector(`[data-section="cloud"] [data-row-key="${KEY}"]`)).not.toBeNull();
  scrolls.length = 0;
  // A card above the row draws its read: the row is scrolled back to the middle.
  await grow();
  expect(rowScrolls()).toEqual([{ key: KEY, block: "center" }]);
  await grow();
  expect(rowScrolls()).toHaveLength(2);
});

test("once the person scrolls, the page growing no longer moves it", async () => {
  page = await renderPage({ path: `/settings/machines?focus=${KEY}` });
  await settle();
  scrolls.length = 0;
  document.dispatchEvent(new window.WheelEvent("wheel", { bubbles: true }));
  await grow();
  expect(rowScrolls()).toEqual([]);
});

test("leaving the page lets go of the row", async () => {
  page = await renderPage({ path: `/settings/machines?focus=${KEY}` });
  await settle();
  page.unmount();
  page = null;
  expect(observers.size).toBe(0);
});
