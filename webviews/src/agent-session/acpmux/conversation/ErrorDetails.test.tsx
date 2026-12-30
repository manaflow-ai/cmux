import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { COPIED_MS } from "./copyButtonModel";
import { ErrorDetails } from "./ErrorDetails";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

type Scheduled = { id: number; fn: () => void; delay: number; cleared: boolean };

function installDom() {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "setTimeout",
    "clearTimeout",
    "IS_REACT_ACT_ENVIRONMENT",
  ])
    saved.set(key, scope[key]);

  const timers: Scheduled[] = [];
  let nextId = 1;
  const fakeSetTimeout = ((fn: () => void, delay = 0) => {
    const entry: Scheduled = { id: nextId++, fn, delay, cleared: false };
    timers.push(entry);
    return entry.id;
  }) as unknown as typeof setTimeout;
  const fakeClearTimeout = ((id: number) => {
    const entry = timers.find((item) => item.id === id);
    if (entry) entry.cleared = true;
  }) as unknown as typeof clearTimeout;

  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    setTimeout: fakeSetTimeout,
    clearTimeout: fakeClearTimeout,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  return { container: dom.window.document.getElementById("root")!, timers };
}

function stubClipboard(writeText: (text: string) => Promise<void>) {
  Object.defineProperty(dom!.window.navigator, "clipboard", {
    configurable: true,
    value: { writeText },
  });
}

afterEach(async () => {
  if (root) await act(async () => root!.unmount());
  root = undefined;
  await settleReact();
  dom?.window.close();
  dom = undefined;
  for (const [key, value] of saved) {
    if (value === undefined) delete scope[key];
    else scope[key] = value;
  }
  saved.clear();
});

test("Copy error shows Copied and resets back to Copy error after COPIED_MS", async () => {
  const { container, timers } = installDom();
  const copied: string[] = [];
  stubClipboard(async (text) => {
    copied.push(text);
  });

  await act(async () => {
    root = createRoot(container);
    root.render(<ErrorDetails text="stack trace line 1" />);
  });
  const button = () => container.querySelector<HTMLButtonElement>(".cv-turn-auth-action")!;
  expect(button().textContent).toBe("Copy error");

  await act(async () => button().click());
  await act(async () => {});
  expect(copied).toEqual(["stack trace line 1"]);
  expect(button().textContent).toBe("Copied");

  const resetTimer = timers.find((entry) => entry.delay === COPIED_MS && !entry.cleared);
  expect(resetTimer).toBeDefined();

  await act(async () => resetTimer!.fn());
  expect(button().textContent).toBe("Copy error");
});

test("changing error text clears Copied immediately and ignores late clipboard resolution from previous text", async () => {
  const { container, timers } = installDom();
  let resolveFirst!: () => void;
  let calls = 0;
  stubClipboard(() => {
    calls += 1;
    if (calls === 1) {
      return new Promise<void>((resolve) => {
        resolveFirst = resolve;
      });
    }
    return Promise.resolve();
  });

  await act(async () => {
    root = createRoot(container);
    root.render(<ErrorDetails text="first failure" />);
  });
  const button = () => container.querySelector<HTMLButtonElement>(".cv-turn-auth-action")!;

  await act(async () => button().click());
  await act(async () => root!.render(<ErrorDetails text="second failure" />));
  await act(async () => {
    resolveFirst();
    await Promise.resolve();
  });
  expect(button().textContent).toBe("Copy error");

  // Copy second failure, then switch to third failure: Copied clears immediately and timer is cancelled.
  await act(async () => button().click());
  await act(async () => {});
  expect(button().textContent).toBe("Copied");
  const activeTimer = timers.find((entry) => entry.delay === COPIED_MS && !entry.cleared);
  expect(activeTimer).toBeDefined();

  await act(async () => root!.render(<ErrorDetails text="third failure" />));
  expect(button().textContent).toBe("Copy error");
  expect(activeTimer!.cleared).toBe(true);
});

test("unmounting clears a pending copied reset timer", async () => {
  const { container, timers } = installDom();
  stubClipboard(async () => undefined);

  await act(async () => {
    root = createRoot(container);
    root.render(<ErrorDetails text="unmount error" />);
  });
  await act(async () => container.querySelector<HTMLButtonElement>(".cv-turn-auth-action")!.click());
  await act(async () => {});
  const activeTimer = timers.find((entry) => entry.delay === COPIED_MS && !entry.cleared);
  expect(activeTimer).toBeDefined();

  await act(async () => root!.unmount());
  root = undefined;
  expect(activeTimer!.cleared).toBe(true);
});
