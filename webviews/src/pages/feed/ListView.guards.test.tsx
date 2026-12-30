// l10n-allow-file: test fixture feed items, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { InboxView } from "./InboxView";
import { ListView } from "./ListView";
import type { FeedSnapshot, FeedStore } from "./store";
import type { ViewItem } from "./types";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit = {}) {
  return new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
}

function makeItem(id: string, title: string): ViewItem {
  return {
    id,
    home: "local:mac",
    kind: "notice",
    state: "unread",
    status: "unread",
    title,
    created_at: 1_700_000_000_000,
    poster: { kind: "agent", label: "Agent" },
    row: { headline: title, who: "Agent", where: "" },
    pending: false,
  } as unknown as ViewItem;
}

function makeSnap(groupId: "rest" | "today", query = ""): FeedSnapshot {
  const item1 = makeItem("item-1", "First item");
  const item2 = makeItem("item-2", "Second item");
  return {
    route: { view: "inbox", density: "comfortable" },
    filter: { connection: "feed", category: "all", query },
    link: "connected",
    selection: "item-1",
    inflight: new Set<string>(),
    now: 1_700_000_005_000,
    drafts: { scopes: {}, choices: {}, replies: {} },
    github: { pending: false },
    reports: [],
    reportsLoaded: true,
    reportSelection: undefined,
    reportDraft: "",
    reportSending: new Set<string>(),
    reportNotSent: undefined,
    view: {
      connection: { state: "connected" },
      counts: { badge: 0, unread: 2 },
      github: { enabled: false },
      reports: { available: false },
      groups: [
        {
          id: groupId,
          entries: [
            { id: "item-1", item: item1, members: [], unread: true },
            { id: "item-2", item: item2, members: [], unread: true },
          ],
        },
      ],
    },
  } as unknown as FeedSnapshot;
}

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  win.HTMLElement.prototype.scrollIntoView = () => undefined;
  const box = { x: 0, y: 0, top: 0, left: 0, right: 400, bottom: 4000, width: 400, height: 4000 };
  Object.defineProperties(win.HTMLElement.prototype, {
    getBoundingClientRect: { configurable: true, value: () => ({ ...box, toJSON: () => box }) },
    offsetHeight: { configurable: true, get: () => box.height },
    offsetWidth: { configurable: true, get: () => box.width },
    clientHeight: { configurable: true, get: () => box.height },
  });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    ResizeObserver: class {
      observe() {}
      disconnect() {}
    },
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("Feed ListView and InboxView Shift+key guards", () => {
  test("ListView ignores Shift+Enter bubbling from a FeedRow and Shift+Arrow keys; handles plain keys", async () => {
    const selected: Array<string | undefined> = [];
    const opened: string[] = [];
    const store = {
      select: (id: string | undefined) => selected.push(id),
      open: (id: string) => opened.push(id),
      selectReport: () => {},
      markAllRead: () => {},
    } as unknown as FeedStore;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<ListView store={store} snap={makeSnap("rest")} strings={strings} />);
    });

    const list = container.querySelector<HTMLElement>("[role=grid]")!;
    const row = container.querySelector<HTMLElement>("#feed-row-item-1")!;
    expect(list).toBeTruthy();
    expect(row).toBeTruthy();

    // Shift+Enter dispatched on a row bubbles through VirtualList -> FeedLines -> ListView.keys and must not open.
    const rowShiftEnter = keyEvent("Enter", { shiftKey: true });
    await act(async () => {
      row.dispatchEvent(rowShiftEnter);
    });
    expect(rowShiftEnter.defaultPrevented).toBe(false);
    expect(opened).toEqual([]);

    for (const key of ["ArrowDown", "ArrowUp", "Enter"]) {
      const event = keyEvent(key, { shiftKey: true });
      await act(async () => {
        list.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
    expect(selected).toEqual([]);
    expect(opened).toEqual([]);

    const down = keyEvent("ArrowDown");
    await act(async () => {
      list.dispatchEvent(down);
    });
    expect(down.defaultPrevented).toBe(true);
    expect(selected).toEqual(["item-2"]);

    const enter = keyEvent("Enter");
    await act(async () => {
      row.dispatchEvent(enter);
    });
    expect(enter.defaultPrevented).toBe(true);
    expect(opened).toEqual(["item-1"]);
  });

  test("InboxView ignores Shift+Enter bubbling from a FeedRow, Shift+Escape in filter field, and Shift+Arrow keys", async () => {
    const selected: Array<string | undefined> = [];
    const opened: string[] = [];
    const queries: string[] = [];
    const store = {
      select: (id: string | undefined) => selected.push(id),
      open: (id: string) => opened.push(id),
      selectReport: () => {},
      setQuery: (q: string) => queries.push(q),
      setConnection: () => {},
      setCategory: () => {},
      addConnection: () => {},
      markAllRead: () => {},
      markShownRead: () => {},
      refresh: () => {},
    } as unknown as FeedStore;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(<InboxView store={store} snap={makeSnap("today", "filter-text")} strings={strings} />);
    });

    const input = container.querySelector<HTMLInputElement>("input.feed-filter")!;
    const row = container.querySelector<HTMLElement>("#feed-row-item-1")!;
    expect(input).toBeTruthy();
    expect(row).toBeTruthy();

    // Shift+Enter on a FeedRow inside InboxView bubbles to InboxView.keys and must not open.
    const rowShiftEnter = keyEvent("Enter", { shiftKey: true });
    await act(async () => {
      row.dispatchEvent(rowShiftEnter);
    });
    expect(rowShiftEnter.defaultPrevented).toBe(false);
    expect(opened).toEqual([]);

    // Shift+Escape in filter field must not clear the query.
    const shiftEsc = keyEvent("Escape", { shiftKey: true });
    await act(async () => {
      input.dispatchEvent(shiftEsc);
    });
    expect(shiftEsc.defaultPrevented).toBe(false);
    expect(queries).toEqual([]);

    // Shift+ArrowDown / Shift+Enter in filter field (which forwards to onListKeys) must not navigate/open.
    for (const key of ["ArrowDown", "ArrowUp", "Enter"]) {
      const event = keyEvent(key, { shiftKey: true });
      await act(async () => {
        input.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
    expect(selected).toEqual([]);
    expect(opened).toEqual([]);

    // Plain Escape clears the filter query.
    const plainEsc = keyEvent("Escape");
    await act(async () => {
      input.dispatchEvent(plainEsc);
    });
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(queries).toEqual([""]);

    // Plain ArrowDown moves selection, plain Enter on row opens it.
    const plainDown = keyEvent("ArrowDown");
    await act(async () => {
      input.dispatchEvent(plainDown);
    });
    expect(plainDown.defaultPrevented).toBe(true);
    expect(selected).toEqual(["item-2"]);

    const plainEnter = keyEvent("Enter");
    await act(async () => {
      row.dispatchEvent(plainEnter);
    });
    expect(plainEnter.defaultPrevented).toBe(true);
    expect(opened).toEqual(["item-1"]);
  });
});
