import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { StrictMode, act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../../test/support/domTeardown";
import type { AcpmuxRow } from "../model";
import { QueuedMessageCard, type HeldAnswer } from "./QueuedMessageCard";
import { TurnActionsContext } from "./turnActions";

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

function deferred<T>() {
  let resolve!: (value: T) => void;
  let reject!: (error: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

function makeHeldRow(promptId: string): AcpmuxRow {
  return {
    id: `row-${promptId}`,
    kind: "incoming",
    queuedMessage: {
      promptId,
      held: true,
      revision: "1",
      updating: false,
      person: { id: "guest-1", name: "Guest" },
    },
    incoming: {
      kind: "message",
      message: {
        from: "Guest",
        text: "Please run the deploy",
        raw: "Please run the deploy",
      },
    },
    inlineParts: [],
  } as unknown as AcpmuxRow;
}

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
    requestAnimationFrame: (cb: FrameRequestCallback) => setTimeout(() => cb(Date.now()), 0) as unknown as number,
    cancelAnimationFrame: (id: number) => clearTimeout(id),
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

describe("QueuedMessageCard held approval guards", () => {
  test("ignores IME/defaultPrevented/modified Enter, deduplicates same-tick approve, and recovers on rejection", async () => {
    const first = deferred<HeldAnswer>();
    const second = deferred<HeldAnswer>();
    const calls: Array<[string, boolean]> = [];
    const answerHeld = (promptId: string, approve: boolean) => {
      calls.push([promptId, approve]);
      return calls.length === 1 ? first.promise : second.promise;
    };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);

    await act(async () => {
      root?.render(
        <StrictMode>
          <TurnActionsContext.Provider
            value={{
              queuedMessages: () => ({
                steer: async () => true,
                edit: async () => true,
                remove: async () => true,
                answerHeld,
              }),
            }}
          >
            <QueuedMessageCard row={makeHeldRow("p-1")} onOpen={() => {}} />
          </TurnActionsContext.Provider>
        </StrictMode>,
      );
    });

    const card = container.querySelector<HTMLDivElement>('[data-queued-message="p-1"]')!;
    expect(card).toBeTruthy();

    // IME, defaultPrevented, and modified Enter must NOT approve the held message.
    await act(async () => {
      card.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      card.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      card.dispatchEvent(keyEvent("Enter", { metaKey: true }));
      card.dispatchEvent(keyEvent("Enter", { ctrlKey: true }));
      card.dispatchEvent(keyEvent("Enter", { altKey: true }));
      card.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      card.dispatchEvent(prevented);
    });
    expect(calls).toEqual([]);

    // Same-tick double plain Enter only calls answerHeld once.
    await act(async () => {
      card.dispatchEvent(keyEvent("Enter"));
      card.dispatchEvent(keyEvent("Enter"));
    });
    expect(calls).toEqual([["p-1", true]]);

    // Rejection resets answering state cleanly so the user can retry without stuck disabled buttons.
    await act(async () => {
      first.reject(new Error("network down"));
      await Promise.resolve();
    });
    await settleReact();

    await act(async () => {
      card.dispatchEvent(keyEvent("Enter"));
    });
    expect(calls).toEqual([
      ["p-1", true],
      ["p-1", true],
    ]);

    // Unmount while second request is pending: late resolution must not throw or leak.
    await act(async () => {
      root?.unmount();
    });
    root = null;
    await act(async () => {
      second.resolve("stale");
      await Promise.resolve();
    });
  });
});
