import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { AnswerControls } from "./AnswerControls";
import { FeedRow } from "./parts";
import type { FeedStore } from "./store";
import type { ViewItem } from "./types";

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

const STRINGS: Strings = { language: "en", t: (key) => key, format: (key) => key };

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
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

describe("Feed AnswerControls and FeedRow Shift+Enter guards", () => {
  test("AnswerControls question field ignores Shift+Enter, IME, and defaultPrevented Enter; submits on plain Enter", async () => {
    const sent: string[] = [];
    const store = {
      setReply: () => {},
      sendReply: (id: string) => sent.push(id),
    } as unknown as FeedStore;
    const item = {
      id: "item-1",
      kind: "question",
      state: "open",
      created_at: 1700000000000,
      prompt: { suggestions: [] },
    } as unknown as ViewItem;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <AnswerControls
          item={item}
          store={store}
          strings={STRINGS}
          reply="Yes"
          disabled={false}
          pending={false}
          scope={undefined}
          choices={{}}
        />,
      );
    });

    const input = container.querySelector<HTMLInputElement>("input.feed-field")!;
    expect(input).toBeTruthy();

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      input.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      input.dispatchEvent(prevented);
    });
    expect(sent).toEqual([]);

    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(sent).toEqual(["item-1"]);
  });

  test("FeedRow ignores Shift+Enter, IME, and defaultPrevented Enter; opens on plain Enter", async () => {
    const opened: string[] = [];
    const item = {
      id: "item-2",
      kind: "question",
      state: "open",
      title: "Need input",
      created_at: 1700000000000,
      read: false,
      source: { kind: "local" },
      row: { headline: "Need input", who: "Agent", where: "repo", local: true },
    } as unknown as ViewItem;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <FeedRow
          line={
            {
              type: "row",
              id: "item-2",
              entry: { item },
              selected: false,
              threadCount: 1,
              pending: false,
            } as never
          }
          strings={STRINGS}
          time="now"
          onSelect={() => {}}
          onOpen={(id) => opened.push(id)}
        />,
      );
    });

    const row = container.querySelector<HTMLElement>('[role="row"]')!;
    expect(row).toBeTruthy();

    await act(async () => {
      row.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      row.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      row.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      row.dispatchEvent(prevented);
    });
    expect(opened).toEqual([]);

    await act(async () => {
      row.dispatchEvent(keyEvent("Enter"));
    });
    expect(opened).toEqual(["item-2"]);
  });
});
