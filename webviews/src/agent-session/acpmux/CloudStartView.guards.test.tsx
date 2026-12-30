import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { CloudStartProgress } from "./cloudStartProgress";
import { CloudStartView } from "./CloudStartView";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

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

describe("CloudStartView signIn lifecycle guards", () => {
  test("deduplicates same-tick sign-in clicks and recovers busy state on rejection or sync throw under StrictMode", async () => {
    let calls = 0;
    let rejectSignIn!: (err: Error) => void;
    let shouldThrowSync = false;

    const start: CloudStartProgress = {
      key: "k1",
      task: "t1",
      state: "failed",
      initialized: false,
      code: "not_signed_in",
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <CloudStartView
            start={start}
            onSignIn={() => {
              calls += 1;
              if (shouldThrowSync) throw new Error("sync boom");
              return new Promise<void>((_resolve, reject) => {
                rejectSignIn = reject;
              });
            }}
          />
        </StrictMode>,
      );
    });

    const btn = container.querySelector<HTMLButtonElement>('[data-action="sign-in"]')!;
    expect(btn).not.toBeNull();

    // Same-tick double click fires onSignIn once
    await act(async () => {
      btn.click();
      btn.click();
    });
    expect(calls).toBe(1);
    expect(btn.disabled).toBe(true);

    // Async rejection clears signingIn
    await act(async () => {
      rejectSignIn(new Error("sign in failed"));
      await Promise.resolve();
    });
    expect(btn.disabled).toBe(false);

    // Sync throw also clears signingIn instead of sticking disabled forever
    shouldThrowSync = true;
    await act(async () => {
      btn.click();
      await Promise.resolve();
    });
    expect(calls).toBe(2);
    expect(btn.disabled).toBe(false);
  });
});
