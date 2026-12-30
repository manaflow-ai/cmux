// l10n-allow-file: test fixture markup, not shipped UI.
// A wide table in a reply scrolls sideways in its own box and fades the edge with more table past
// it: the right edge at rest, both while scrolled partway, the left alone at the end (user
// 2026-11-07: "markdown missing fade now", on a table cut hard at the right edge). Before, only the
// right edge was ever marked, so a scrolled table's left edge stayed hard. The marks drive the
// mask in conversation.css and the Markdown viewer's styles.css.
import { afterAll, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { importWithDom } from "./support/importWithDom";

const { watchSideways } = await importWithDom(() => import("../src/agent-session/acpmux/conversation/sideways"));

let window: JSDOM["window"];

beforeAll(() => {
  ({ window } = new JSDOM("<!doctype html><body></body>", { url: "http://localhost/", pretendToBeVisual: true }));
});
afterAll(() => window.close());

/** A box `width` wide holding content `content` wide, scrolled to `left`. */
function box(width: number, content: number) {
  const element = window.document.createElement("div");
  element.className = "cv-table-wrap";
  window.document.body.append(element);
  let left = 0;
  Object.defineProperties(element, {
    clientWidth: { get: () => width },
    scrollWidth: { get: () => content },
    scrollLeft: { get: () => left, set: (value: number) => (left = Math.max(0, Math.min(content - width, value))) },
  });
  const nextFrame = () => new Promise<void>((resolve) => window.requestAnimationFrame(() => resolve()));
  const scroll = async (to: number) => {
    element.scrollLeft = to;
    element.dispatchEvent(new window.Event("scroll"));
    await nextFrame();
  };
  return { element, scroll };
}

const edges = (element: Element) => ({
  left: element.hasAttribute("data-more-left"),
  right: element.hasAttribute("data-more-right"),
});

test("a wide table marks its right edge at rest, both edges mid-scroll, and its left edge at the end", async () => {
  const { element, scroll } = box(300, 900);
  const stop = watchSideways(element);
  expect(edges(element)).toEqual({ left: false, right: true });
  await scroll(200);
  expect(edges(element)).toEqual({ left: true, right: true });
  await scroll(600);
  expect(edges(element)).toEqual({ left: true, right: false });
  await scroll(0);
  expect(edges(element)).toEqual({ left: false, right: true });
  stop();
});

test("a table that fits marks neither edge", () => {
  const { element } = box(300, 300);
  const stop = watchSideways(element);
  expect(edges(element)).toEqual({ left: false, right: false });
  stop();
});

test("watchSideways reads all boxes before writing any attribute and skips no-op scroll writes", async () => {
  const host = window.document.createElement("div");
  window.document.body.append(host);
  const events: string[] = [];
  const makeCode = (name: string, contentWidth: number, contentHeight: number) => {
    const el = window.document.createElement("div");
    el.setAttribute("data-code", "");
    let left = 0;
    Object.defineProperties(el, {
      clientWidth: {
        get: () => {
          events.push(`read:${name}`);
          return 300;
        },
      },
      scrollWidth: { get: () => contentWidth },
      scrollLeft: {
        get: () => left,
        set: (value: number) => (left = Math.max(0, Math.min(contentWidth - 300, value))),
      },
      clientHeight: { get: () => 120 },
      scrollHeight: { get: () => contentHeight },
      scrollTop: { get: () => 0 },
    });
    const origToggle = el.toggleAttribute.bind(el);
    el.toggleAttribute = (attr: string, force?: boolean) => {
      events.push(`write:${name}:${attr}`);
      return origToggle(attr, force);
    };
    host.append(el);
    return el;
  };
  const a = makeCode("a", 900, 400);
  const b = makeCode("b", 900, 400);
  const c = makeCode("c", 900, 400);

  const stop = watchSideways(host);
  try {
    // Every layout read across all three boxes precedes the first attribute write (zero R-W-R thrash).
    const firstWrite = events.findIndex((entry) => entry.startsWith("write:"));
    let lastRead = -1;
    for (let i = events.length - 1; i >= 0; i -= 1)
      if (events[i]!.startsWith("read:")) {
        lastRead = i;
        break;
      }
    expect(firstWrite).toBeGreaterThan(0);
    expect(lastRead).toBeLessThan(firstWrite);
    for (const el of [a, b, c]) {
      expect(el.hasAttribute("data-more-right")).toBe(true);
      expect(el.hasAttribute("data-cmux-sideways")).toBe(true);
      expect(el.hasAttribute("data-more-below")).toBe(true);
    }

    // Mid-scroll events that do not change edge states perform zero attribute writes.
    const nextFrame = () => new Promise<void>((resolve) => window.requestAnimationFrame(() => resolve()));
    a.scrollLeft = 100;
    a.dispatchEvent(new window.Event("scroll"));
    await nextFrame();
    events.length = 0;
    a.scrollLeft = 140;
    a.dispatchEvent(new window.Event("scroll"));
    await nextFrame();
    expect(events.filter((entry) => entry.startsWith("write:"))).toEqual([]);
  } finally {
    stop();
    host.remove();
  }
});
