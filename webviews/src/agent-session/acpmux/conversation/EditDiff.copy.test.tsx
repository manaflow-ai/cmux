// l10n-allow-file: test fixture diff text, not shipped UI.
import { afterEach, beforeEach, expect, jest, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import type { TurnFile } from "../diff";
import { COPIED_MS } from "./copyButtonModel";
import { EditDiffFrame } from "./EditDiff";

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
    ResizeObserver: class {
      observe() {}
      unobserve() {}
      disconnect() {}
    },
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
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

function makeFile(path: string, line: string): TurnFile {
  return {
    path,
    displayPath: path,
    created: false,
    additions: 1,
    deletions: 0,
    edits: [
      {
        toolId: `t-${path}`,
        numbered: true,
        hunks: [{ lines: [{ type: "add", text: line, newLine: 1 }] }],
      },
    ],
  };
}

test("EditDiff copy guards out-of-order completions, preserves expiry while pending, and resets on file switch", async () => {
  jest.useFakeTimers();
  const pending: Array<{ resolve: () => void; reject: (err: Error) => void }> = [];
  Object.defineProperty(dom!.window.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText: () =>
        new Promise<void>((resolve, reject) => {
          pending.push({ resolve, reject });
        }),
    },
  });

  const fileA = makeFile("src/a.ts", "const a = 1;");
  const fileB = makeFile("src/b.ts", "const b = 2;");
  act(() => root!.render(<EditDiffFrame file={fileA} hunks={() => <div />} />));
  const btn = () => container.querySelector<HTMLButtonElement>(".cv-edit-diff__copy")!;

  // Click #1 (slow, will fail) then #2 (fast, succeeds).
  await act(async () => {
    btn().click();
    btn().click();
  });
  expect(pending.length).toBe(2);

  await act(async () => {
    pending[1]!.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(btn().hasAttribute("data-copied")).toBe(true);

  // Late failure from #1 must not clear #2's Copied state.
  await act(async () => {
    pending[0]!.reject(new Error("stale"));
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(btn().hasAttribute("data-copied")).toBe(true);

  // Mid-timer start #3 (pending): #2's timer must still expire at COPIED_MS.
  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS / 2);
  });
  await act(async () => {
    btn().click();
  });
  expect(pending.length).toBe(3);
  await act(async () => {
    jest.advanceTimersByTime(COPIED_MS / 2);
  });
  expect(btn().hasAttribute("data-copied")).toBe(false);

  // Switching to fileB invalidates pending #3 from fileA.
  act(() => root!.render(<EditDiffFrame file={fileB} hunks={() => <div />} />));
  await act(async () => {
    pending[2]!.resolve();
    await Promise.resolve();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(btn().hasAttribute("data-copied")).toBe(false);
});
