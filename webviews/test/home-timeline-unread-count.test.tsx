// Home's Jump to latest badge (pages/home-channels/Timeline.tsx, useTimelineWindow.ts): while the
// reader is scrolled up, each newly appended message from someone else adds one to the count on
// `.hc-jump-latest-count`; the reader's own messages do not. The count resets when the reader clicks
// the button, presses End / Cmd+Down (requestHomeJumpToLatest), or scrolls back to the bottom.
// jsdom has no layout, so the scroller's geometry is a fixed 200 px viewport over 2000 px of content.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { HomeMessage } from "../src/pages/home-channels/types";
import type { TimelineRow } from "../src/pages/home-channels/model";
import table from "../src/pages/home-channels/generated/strings.json";
import paneTable from "../src/pages/home-channels/generated/pane-strings.json";
import { settleReact } from "./support/domTeardown";
import { importWithDom } from "./support/importWithDom";

const { Timeline } = await importWithDom(() => import("../src/pages/home-channels/Timeline"));
const { requestHomeJumpToLatest } = await import("../src/pages/home-channels/jumpToLatest");
const { createStrings } = await importWithDom(() => import("../src/pages/shared/i18n"));

const strings = createStrings(table, ["en"]);
const ME = "me";
const OTHER = "chief";
const CONTENT_PX = 2000;
const VIEWPORT_PX = 200;

let dom: JSDOM;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom() {
  dom = new JSDOM("<main id='root'></main>", { url: "https://cmux.test/", pretendToBeVisual: true });
  const scrollTops = new WeakMap<Element, number>();
  const proto = dom.window.HTMLElement.prototype;
  Object.defineProperty(proto, "scrollHeight", { configurable: true, get: () => CONTENT_PX });
  Object.defineProperty(proto, "clientHeight", { configurable: true, get: () => VIEWPORT_PX });
  Object.defineProperty(proto, "scrollTop", {
    configurable: true,
    get(this: Element) {
      return scrollTops.get(this) ?? 0;
    },
    set(this: Element, value: number) {
      scrollTops.set(this, Math.max(0, Math.min(CONTENT_PX - VIEWPORT_PX, value)));
    },
  });
  const globals = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    Event: dom.window.Event,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
    __cmuxPaneStrings: paneTable,
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    IntersectionObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
  };
  for (const [key, value] of Object.entries(globals)) {
    saved.set(key, scope[key]);
    scope[key] = value;
  }
  const container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
  return container;
}

afterEach(async () => {
  if (root) act(() => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

function messageRow(seq: number, author: string): TimelineRow {
  const message: HomeMessage = {
    id: `m${seq}`,
    conversation: "c",
    seq,
    author,
    createdAt: 1_800_000_000_000 + seq * 1000,
    retracted: false,
    parts: [{ type: "text", text: `message ${seq}`, mentions: [] }],
    reactions: [],
  };
  return { kind: "message", key: message.id, message, head: true };
}

function history(count: number): TimelineRow[] {
  const rows: TimelineRow[] = [{ kind: "day", key: "day-1", at: 1_800_000_000_000 }];
  for (let seq = 1; seq <= count; seq += 1) rows.push(messageRow(seq, seq % 2 ? OTHER : ME));
  return rows;
}

async function render(rows: TimelineRow[]) {
  await act(async () =>
    root!.render(
      <Timeline
        conversation="c"
        rows={rows}
        people={new Map()}
        me={ME}
        strings={strings}
        loadingOlder={false}
        onLoadOlder={() => {}}
        onReact={() => {}}
        jumpShortcut
      />,
    ),
  );
}

async function scrollTo(container: HTMLElement, top: number) {
  const timeline = container.querySelector<HTMLElement>(".hc-timeline")!;
  await act(async () => {
    timeline.scrollTop = top;
    timeline.dispatchEvent(new dom.window.Event("scroll", { bubbles: true }));
  });
}

const jump = (container: HTMLElement) => container.querySelector<HTMLButtonElement>(".hc-jump-latest")!;
const badge = (container: HTMLElement) => container.querySelector(".hc-jump-latest-count")?.textContent ?? null;

test("the badge counts others' messages appended while scrolled up and resets on click, End and bottom", async () => {
  const container = installDom();
  let rows = history(20);
  let seq = 20;
  const append = async (author: string) => {
    seq += 1;
    rows = [...rows, messageRow(seq, author)];
    await render(rows);
  };
  await render(rows);
  expect(jump(container).hasAttribute("data-shown")).toBe(false);

  // Following the bottom: a new message is seen as it arrives, so nothing is counted.
  await append(OTHER);
  expect(badge(container)).toBeNull();

  await scrollTo(container, 0);
  expect(jump(container).hasAttribute("data-shown")).toBe(true);
  expect(badge(container)).toBeNull();

  await append(OTHER);
  expect(badge(container)).toBe("1");
  expect(jump(container).getAttribute("aria-label")).toContain("1");
  // My own message is not unread.
  await append(ME);
  expect(badge(container)).toBe("1");
  await append(OTHER);
  expect(badge(container)).toBe("2");

  // Clicking the button jumps to the newest message and clears the count.
  await act(async () => jump(container).click());
  expect(badge(container)).toBeNull();
  expect(jump(container).hasAttribute("data-shown")).toBe(false);
  expect(container.querySelector<HTMLElement>(".hc-timeline")!.scrollTop).toBe(CONTENT_PX - VIEWPORT_PX);

  // End / Cmd+Down (the Home page's shortcut) clears it the same way.
  await scrollTo(container, 0);
  await append(OTHER);
  expect(badge(container)).toBe("1");
  await act(async () => requestHomeJumpToLatest());
  expect(badge(container)).toBeNull();
  expect(jump(container).hasAttribute("data-shown")).toBe(false);

  // Scrolling back to the bottom by hand clears it too.
  await scrollTo(container, 0);
  await append(OTHER);
  expect(badge(container)).toBe("1");
  await scrollTo(container, CONTENT_PX - VIEWPORT_PX);
  expect(badge(container)).toBeNull();
  expect(jump(container).hasAttribute("data-shown")).toBe(false);
});
