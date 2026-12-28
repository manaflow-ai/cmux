// l10n-allow-file: test fixture fork calls, not shipped UI.
import { afterEach, beforeEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { ForkButton } from "./MessageActions";
import { COPIED_MS } from "./copyButtonModel";

let dom: JSDOM | undefined;
let root: Root | undefined;
let container: HTMLElement;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

beforeEach(() => {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const replacements: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(replacements)) saved.set(key, scope[key]);
  Object.assign(scope, replacements);
  container = dom.window.document.getElementById("root")!;
  root = createRoot(container);
});

afterEach(async () => {
  jest.useRealTimers();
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

test("ForkButton resets state when throughSeq changes and ignores stale fork settlements", async () => {
  jest.useFakeTimers();
  const pending: Array<{ resolve: () => void; reject: (err: Error) => void }> = [];
  const onFork = () =>
    new Promise<void>((resolve, reject) => {
      pending.push({ resolve, reject });
    });

  act(() => root!.render(<ForkButton throughSeq={1} onFork={onFork} />));
  const btn = () => container.querySelector<HTMLButtonElement>(".cv-fork-button")!;

  // Start forking message 1, then reuse button for message 2.
  await act(async () => {
    btn().click();
  });
  expect(btn().dataset.forkState).toBe("pending");
  expect(btn().disabled).toBe(true);

  act(() => root!.render(<ForkButton throughSeq={2} onFork={onFork} />));
  expect(btn().dataset.forkState).toBe("idle");
  expect(btn().disabled).toBe(false);

  // Late rejection from message 1 must not mark message 2 as failed.
  await act(async () => {
    pending[0]!.reject(new Error("stale"));
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(btn().dataset.forkState).toBe("idle");

  // Message 2 forks cleanly and resets back to idle after COPIED_MS.
  await act(async () => {
    btn().click();
    btn().click();
  });
  expect(pending.length).toBe(2);
  await act(async () => {
    pending[1]!.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(btn().dataset.forkState).toBe("done");
  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS);
  });
  expect(btn().dataset.forkState).toBe("idle");
});
