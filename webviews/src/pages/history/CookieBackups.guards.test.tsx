import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { UiProvider } from "../../ui/UiProvider";
import type { Strings } from "../shared/i18n";
import { CookieBackupsPanel } from "./CookieBackups";
import type { HistorySnapshot, HistoryStore } from "./store";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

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
  const dialogProto = win.HTMLDialogElement?.prototype ?? win.HTMLElement.prototype;
  if (!("showModal" in dialogProto)) {
    Object.defineProperty(dialogProto, "showModal", {
      configurable: true,
      value(this: HTMLElement) {
        this.setAttribute("open", "");
      },
    });
  }
  if (!("close" in dialogProto)) {
    Object.defineProperty(dialogProto, "close", {
      configurable: true,
      value(this: HTMLElement) {
        this.removeAttribute("open");
      },
    });
  }
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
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

describe("CookieBackupsPanel Escape IME and modifier guards", () => {
  test("ignores IME, defaultPrevented, and modified Escape; closes on plain Escape", async () => {
    let hides = 0;
    const store = {
      hideCookieBackups: () => {
        hides += 1;
      },
      deleteCookieBackups: async () => {},
      deleteAllCookieBackups: async () => {},
    } as unknown as HistoryStore;
    const state: HistorySnapshot["cookieBackups"] = {
      open: true,
      loading: false,
      backups: [{ id: "b1", site: "example.com", created_at_ms: 1700000000000 }],
      error: undefined,
    };
    const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <UiProvider container={container!} dir="ltr">
          <CookieBackupsPanel store={store} state={state} strings={strings} />
        </UiProvider>,
      );
    });

    const dialog = container.querySelector<HTMLElement>("dialog");
    expect(dialog).toBeTruthy();

    await act(async () => {
      dialog!.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      dialog!.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      dialog!.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      dialog!.dispatchEvent(keyEvent("Escape", { metaKey: true }));
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      dialog!.dispatchEvent(prevented);
    });
    expect(hides).toBe(0);

    // A browser's native modal <dialog> `cancel` following an ignored Shift/IME Escape must also be suppressed.
    await act(async () => {
      dialog!.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      dialog!.dispatchEvent(new window.Event("cancel", { cancelable: true }));
      dialog!.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      dialog!.dispatchEvent(new window.Event("cancel", { cancelable: true }));
    });
    expect(hides).toBe(0);

    // A Shift+Escape that emits no `cancel` must not block a subsequent plain Escape's native `cancel`.
    await act(async () => {
      dialog!.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
      document.body.dispatchEvent(keyEvent("Escape"));
      dialog!.dispatchEvent(new window.Event("cancel", { cancelable: true }));
    });
    expect(hides).toBe(1);

    await act(async () => {
      dialog!.dispatchEvent(keyEvent("Escape"));
    });
    expect(hides).toBe(2);
  });
});
