// l10n-allow-file: test fixture command names, not shipped UI.
import { afterEach, beforeEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { StopButton } from "./TasksSection";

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

test("TasksSection StopButton deduplicates same-tick clicks, recovers from sync throws, and resets on id change", async () => {
  const calls: string[] = [];
  let rejectFirst!: (err: Error) => void;
  const stop = (id: string) => {
    calls.push(id);
    if (calls.length === 1) {
      return new Promise<void>((_, reject) => {
        rejectFirst = reject;
      });
    }
    throw new Error("bridge offline");
  };

  act(() => root!.render(<StopButton id="task-1" name="bun test" stop={stop} />));
  const btn = () => container.querySelector<HTMLButtonElement>("button.acpmux-session-info-stop")!;

  // Same-tick double click fires stop() only once.
  await act(async () => {
    btn().click();
    btn().click();
  });
  expect(calls).toEqual(["task-1"]);
  expect(btn().disabled).toBe(true);
  expect(btn().dataset.state).toBe("stopping");

  // Switching to task-2 resets state immediately and drops task-1's late rejection.
  act(() => root!.render(<StopButton id="task-2" name="cargo check" stop={stop} />));
  expect(btn().disabled).toBe(false);
  expect(btn().dataset.state).toBe("idle");

  await act(async () => {
    rejectFirst(new Error("stale failure"));
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(btn().dataset.state).toBe("idle");

  // Synchronous throw on task-2 must transition to failed instead of staying stuck stopping.
  await act(async () => {
    btn().click();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(calls).toEqual(["task-1", "task-2"]);
  expect(btn().disabled).toBe(false);
  expect(btn().dataset.state).toBe("failed");
});
