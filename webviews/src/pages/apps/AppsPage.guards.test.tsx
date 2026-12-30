import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { AppsPage } from "./AppsPage";
import generated from "./generated/strings.json";
import { MockAppsProvider, storeApps } from "./mockProvider";
import { AppsStore } from "./store";

const en = (generated as Record<string, Record<string, string>>).en!;
const strings: Strings = {
  language: "en",
  t: (key) => en[key] ?? key,
  format: (key, ...args) => args.reduce((text, arg) => text.replace("%@", arg), en[key] ?? key),
};

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;
let activeStore: AppsStore | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  Object.defineProperty(win, "matchMedia", {
    configurable: true,
    value: (query: string) => ({
      matches: false,
      media: query,
      onchange: null,
      addEventListener() {},
      removeEventListener() {},
      addListener() {},
      removeListener() {},
      dispatchEvent() {
        return false;
      },
    }),
  });
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLInputElement: win.HTMLInputElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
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
  activeStore?.stop();
  activeStore = null;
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

describe("AppsPage toolbar keyboard guards", () => {
  test("tab navigation and search Escape ignore IME, defaultPrevented, and modified keys", async () => {
    activeStore = new AppsStore(new MockAppsProvider(storeApps()), "#/discover?layout=grid");
    await activeStore.start();
    activeStore.setQuery("cloud");

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(<AppsPage store={activeStore!} strings={strings} />);
    });

    const tabs = Array.from(container.querySelectorAll<HTMLButtonElement>('[role="tab"]'));
    const search = container.querySelector<HTMLInputElement>("input.apps-search");
    expect(tabs.length).toBeGreaterThanOrEqual(2);
    expect(search).not.toBeNull();
    expect(activeStore.getSnapshot().tab).toBe("discover");
    expect(activeStore.getSnapshot().query).toBe("cloud");

    await act(async () => {
      const preventedTab = keyEvent("ArrowRight");
      preventedTab.preventDefault();
      tabs[0]!.dispatchEvent(preventedTab);
      tabs[0]!.dispatchEvent(keyEvent("ArrowRight", { isComposing: true }));
      tabs[0]!.dispatchEvent(keyEvent("ArrowRight", { keyCode: 229 }));
      tabs[0]!.dispatchEvent(keyEvent("ArrowRight", { metaKey: true }));
      tabs[0]!.dispatchEvent(keyEvent("ArrowRight", { ctrlKey: true }));
      tabs[0]!.dispatchEvent(keyEvent("ArrowRight", { altKey: true }));
      tabs[0]!.dispatchEvent(keyEvent("ArrowRight", { shiftKey: true }));
    });
    expect(activeStore.getSnapshot().tab).toBe("discover");

    await act(async () => {
      const preventedEsc = keyEvent("Escape");
      preventedEsc.preventDefault();
      search!.dispatchEvent(preventedEsc);
      search!.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      search!.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      search!.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      search!.dispatchEvent(keyEvent("Escape", { ctrlKey: true }));
      search!.dispatchEvent(keyEvent("Escape", { altKey: true }));
      search!.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(activeStore.getSnapshot().query).toBe("cloud");

    const plainArrow = keyEvent("ArrowRight");
    const plainEsc = keyEvent("Escape");
    await act(async () => {
      tabs[0]!.dispatchEvent(plainArrow);
      search!.dispatchEvent(plainEsc);
    });
    expect(plainArrow.defaultPrevented).toBe(true);
    expect(plainEsc.defaultPrevented).toBe(true);
    expect(activeStore.getSnapshot().tab).toBe("features");
    expect(activeStore.getSnapshot().query).toBe("");
  });
});
