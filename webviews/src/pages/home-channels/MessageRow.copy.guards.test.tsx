import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { MessageRow } from "./MessageRow";
import type { HomeMessage } from "./types";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const raf = (cb: FrameRequestCallback) => window.setTimeout(() => cb(Date.now()), 0);
  const caf = (id: number) => window.clearTimeout(id);
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    SVGElement: win.SVGElement,
    Event: win.Event,
    MouseEvent: win.MouseEvent,
    KeyboardEvent: win.KeyboardEvent,
    FocusEvent: win.FocusEvent,
    MutationObserver: win.MutationObserver,
    requestAnimationFrame: raf,
    cancelAnimationFrame: caf,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  Object.assign(win, { requestAnimationFrame: raf, cancelAnimationFrame: caf });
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

describe("MessageRow copy rejection guard", () => {
  test("swallows clipboard writeText rejection cleanly without unhandled rejection", async () => {
    let copiedText = "";
    const unhandled: unknown[] = [];
    const onUnhandled = (reason: unknown) => {
      unhandled.push(reason);
    };
    process.on("unhandledRejection", onUnhandled);
    try {
      Object.defineProperty(window.navigator, "clipboard", {
        configurable: true,
        value: {
          writeText: (text: string) => {
            copiedText = text;
            return Promise.reject(new Error("clipboard denied"));
          },
        },
      });

      const message: HomeMessage = {
        id: "m1",
        conversation: "c1",
        seq: 1,
        author: "u1",
        createdAt: 1700000000000,
        retracted: false,
        parts: [{ type: "text", text: "Hello world", mentions: [] }],
        reactions: [],
      };

      container = document.createElement("div");
      document.body.append(container);
      root = createRoot(container);
      await act(async () => {
        root?.render(
          <MessageRow
            message={message}
            head
            editing={false}
            me="u2"
            people={new Map([["u1", { id: "u1", name: "Alice", kind: "human", chief: false }]])}
            strings={strings}
            timeFormat={new Intl.DateTimeFormat("en")}
            onReact={() => {}}
          />,
        );
      });

      const moreBtn = container.querySelector<HTMLButtonElement>(
        'button[aria-label="action.more"], button[aria-label="message.actions"]',
      );
      let copyBtn = [...container.querySelectorAll<HTMLButtonElement>("button")].find(
        (b) => (b.getAttribute("aria-label") ?? b.textContent ?? "").trim() === "action.copy",
      );
      if (!copyBtn && moreBtn) {
        await act(async () => {
          moreBtn.click();
        });
        copyBtn = [...document.body.querySelectorAll<HTMLElement>('[role="menuitem"], button')].find(
          (b) => (b.getAttribute("aria-label") ?? b.textContent ?? "").trim() === "action.copy",
        ) as HTMLButtonElement | undefined;
      }
      expect(copyBtn).toBeDefined();
      await act(async () => {
        copyBtn!.click();
        await Promise.resolve();
      });
      await settleReact();
      expect(copiedText).toBe("Hello world");
      expect(unhandled).toHaveLength(0);
    } finally {
      process.off("unhandledRejection", onUnhandled);
    }
  });
});
