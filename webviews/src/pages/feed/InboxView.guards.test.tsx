import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act, StrictMode } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import type { Strings } from "../shared/i18n";
import { GitHubActions } from "./InboxView";
import type { FeedSnapshot, FeedStore } from "./store";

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

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(window.HTMLInputElement.prototype, "value")?.set;
  setter?.call(input, value);
  input.dispatchEvent(new window.Event("input", { bubbles: true }));
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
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

describe("GitHubActions comment submit guards", () => {
  test("ignores IME/Shift+Enter, deduplicates same-tick submits, preserves comment draft on failure, and clears on success under StrictMode", async () => {
    const calls: Array<[string, string, string | undefined]> = [];
    let resolveAction!: (ok: boolean) => void;
    const store = {
      githubAction: (id: string, action: string, comment?: string) => {
        calls.push([id, action, comment]);
        return new Promise<boolean>((resolve) => {
          resolveAction = resolve;
        });
      },
    } as unknown as FeedStore;
    const snap = { github: { pending: false } } as unknown as FeedSnapshot;
    const item = { id: "gh-item-1", github_actions: ["comment"] } as unknown as Parameters<
      typeof GitHubActions
    >[0]["item"];
    const strings: Strings = { language: "en", t: (key) => key, format: (key) => key };

    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <StrictMode>
          <GitHubActions store={store} snap={snap} strings={strings} item={item} />
        </StrictMode>,
      );
    });

    const input = container.querySelector<HTMLInputElement>("input.feed-field")!;
    const button = container.querySelector<HTMLButtonElement>(".feed-reply-row button")!;
    await act(async () => {
      setInputValue(input, "Looks great!");
    });
    expect(input.value).toBe("Looks great!");

    // IME, Shift+Enter, and defaultPrevented Enter must not submit
    await act(async () => {
      const prevented = keyEvent("Enter");
      prevented.preventDefault();
      input.dispatchEvent(prevented);
      input.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      input.dispatchEvent(keyEvent("Enter", { metaKey: true }));
    });
    expect(calls).toEqual([]);

    // Same-tick double submit (Enter + click) submits only once
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
      button.click();
    });
    expect(calls).toEqual([["gh-item-1", "comment", "Looks great!"]]);

    // Failed submission keeps the user\x27s comment draft intact for retry
    await act(async () => {
      resolveAction(false);
      await Promise.resolve();
    });
    expect(input.value).toBe("Looks great!");

    // Retry succeeds and clears the comment input
    await act(async () => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(calls.length).toBe(2);
    await act(async () => {
      resolveAction(true);
      await Promise.resolve();
    });
    expect(input.value).toBe("");
  });
});
