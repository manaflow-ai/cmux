import { afterAll, afterEach, beforeAll, describe, expect, jest, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { EditorPage, StatusStore } from "./EditorPage";
import type { EditorFind } from "./editorFind";
import type { EditorStore } from "./store";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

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
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  jest.useRealTimers();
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

describe("EditorPage auto-retry lifecycle guards", () => {
  test("recovers cleanly when store.start rejects and ignores post-unmount settlement under StrictMode", async () => {
    jest.useFakeTimers();
    let starts = 0;
    let rejectStart!: (err: Error) => void;
    const state = { phase: "disconnected", transient: true };
    const store = {
      subscribe: () => () => {},
      getState: () => state,
      start: () => {
        starts += 1;
        return new Promise<void>((_resolve, reject) => {
          rejectStart = reject;
        });
      },
    } as unknown as EditorStore;
    const status = new StatusStore();
    const find = {} as unknown as EditorFind;

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <EditorPage store={store} status={status} find={find} strings={strings} editorRef={() => {}} />
        </StrictMode>,
      );
    });

    await act(async () => {
      jest.advanceTimersByTime(5_000);
      await Promise.resolve();
    });
    expect(starts).toBe(1);

    // Rejecting first retry releases askingRef so auto-retry can schedule a second attempt
    await act(async () => {
      rejectStart(new Error("still down"));
      await Promise.resolve();
    });
    await act(async () => {
      jest.advanceTimersByTime(30_000);
      await Promise.resolve();
    });
    expect(starts).toBe(2);

    // Unmount while second attempt is pending -> rejection settles without error
    await act(async () => {
      root?.unmount();
    });
    root = null;
    await act(async () => {
      rejectStart(new Error("closed"));
      await Promise.resolve();
    });
  });
});
