// l10n-allow-file: test fixture PR URLs and review comments, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../test/support/domTeardown";
import { createStrings } from "../shared/i18n";
import table from "./generated/strings.json";
import { ReviewBox, ThreadActions } from "./ReviewBox";
import type { GitHubStore } from "./store";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  await settleReact();
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
  dom?.window.close();
  dom = undefined;
});

function createFakeStore(initialUrl: string) {
  let snapshot = {
    target: { url: initialUrl },
    write: { phase: "idle" as const },
  };
  const listeners = new Set<() => void>();
  const pendingReviews: Array<{ event: string; body: string; resolve: (ok: boolean) => void }> = [];
  const pendingReplies: Array<{ thread: string; body: string; resolve: (ok: boolean) => void }> = [];
  const store = {
    subscribe: (listener: () => void) => {
      listeners.add(listener);
      return () => void listeners.delete(listener);
    },
    getSnapshot: () => snapshot,
    submitReview: (event: string, body: string) =>
      new Promise<boolean>((resolve) => {
        pendingReviews.push({ event, body, resolve });
      }),
    replyThread: (thread: string, body: string) =>
      new Promise<boolean>((resolve) => {
        pendingReplies.push({ thread, body, resolve });
      }),
    resolveThread: async () => true,
  };
  const setTarget = (url: string) => {
    snapshot = { ...snapshot, target: { url } };
    for (const listener of listeners) listener();
  };
  return { store: store as unknown as GitHubStore, pendingReviews, pendingReplies, setTarget };
}

function setTextarea(textarea: HTMLTextAreaElement, value: string) {
  Object.getOwnPropertyDescriptor(dom!.window.HTMLTextAreaElement.prototype, "value")!.set!.call(textarea, value);
  textarea.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
}

test("ReviewBox resets draft on PR switch, deduplicates same-tick submit, and drops stale clears", async () => {
  const strings = createStrings(table, ["en"]);
  const { store, pendingReviews, setTarget } = createFakeStore("https://github.com/org/repo/pull/1");

  act(() => root!.render(<ReviewBox prState="open" store={store} strings={strings} />));
  const textarea = () => container.querySelector<HTMLTextAreaElement>("textarea")!;
  const approveBtn = () =>
    Array.from(container.querySelectorAll("button")).find((b) => b.textContent?.trim() === "Approve")!;

  act(() => setTextarea(textarea(), "Looks good on PR 1"));
  expect(textarea().value).toBe("Looks good on PR 1");

  // Same-tick double click invokes submitReview only once.
  await act(async () => {
    approveBtn().click();
    approveBtn().click();
  });
  expect(pendingReviews.length).toBe(1);

  // Navigating to PR 2 clears PR 1's draft and invalidates PR 1's in-flight submit.
  act(() => setTarget("https://github.com/org/repo/pull/2"));
  expect(textarea().value).toBe("");

  act(() => setTextarea(textarea(), "Fresh draft on PR 2"));
  await act(async () => {
    pendingReviews[0]!.resolve(true);
    await Promise.resolve();
    await Promise.resolve();
  });
  // PR 1's late resolution must not wipe PR 2's newly typed draft.
  expect(textarea().value).toBe("Fresh draft on PR 2");
});

test("ThreadActions resets draft when thread changes and ignores stale reply completion", async () => {
  const strings = createStrings(table, ["en"]);
  const { store, pendingReplies } = createFakeStore("https://github.com/org/repo/pull/1");

  act(() =>
    root!.render(<ThreadActions thread="t1" resolved={false} store={store} strings={strings} initialReplying />),
  );
  const textarea = () => container.querySelector<HTMLTextAreaElement>("textarea")!;
  const sendBtn = () => container.querySelector<HTMLButtonElement>("button.gh-button--primary")!;

  act(() => setTextarea(textarea(), "Reply to t1"));
  await act(async () => {
    sendBtn().click();
    sendBtn().click();
  });
  expect(pendingReplies.length).toBe(1);

  // Switching thread resets the reply draft and invalidates t1's pending reply.
  act(() =>
    root!.render(<ThreadActions thread="t2" resolved={false} store={store} strings={strings} initialReplying />),
  );
  expect(textarea().value).toBe("");
  act(() => setTextarea(textarea(), "Reply to t2"));

  await act(async () => {
    pendingReplies[0]!.resolve(true);
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(textarea().value).toBe("Reply to t2");
});
