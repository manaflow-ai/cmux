// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { CopyButton } from "./CopyButton";
import { COPIED_MS } from "./copyButtonModel";
import { settleReact } from "../../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const next: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(next)) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, next);
  return dom.window.document.getElementById("root")!;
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

test("CopyButton guards out-of-order copies, resets copied on text change, catches errors, and avoids post-unmount timers", async () => {
  const container = installDom();
  const win = dom!.window;
  let scheduled = 0;
  const origSetTimeout = win.setTimeout.bind(win);
  win.setTimeout = ((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
    if (delay === COPIED_MS) scheduled += 1;
    return origSetTimeout(fn, delay, ...args);
  }) as typeof win.setTimeout;

  const resolvers: Array<(ok: boolean) => void> = [];
  let rejectNext = false;
  const copy = () => {
    if (rejectNext) {
      rejectNext = false;
      return Promise.reject(new Error("clipboard refused"));
    }
    return new Promise<boolean>((resolve) => {
      resolvers.push(resolve);
    });
  };

  await act(async () => {
    root = createRoot(container);
    root.render(<CopyButton text="first" label="Copy" copy={copy} />);
  });

  const btn = () => container.querySelector<HTMLButtonElement>("button")!;

  // Rejected copy resolves cleanly to not-copied without unhandled rejection.
  rejectNext = true;
  await act(async () => {
    btn().click();
    await Promise.resolve();
  });
  expect(btn().dataset.copied).toBeUndefined();

  // Start copy #1 on "first", then change text to "second": stale copy #1 must not mark "second" copied.
  await act(async () => {
    btn().click();
  });
  await act(async () => {
    root!.render(<CopyButton text="second" label="Copy" copy={copy} />);
  });
  await act(async () => {
    resolvers[0]!(true);
    await Promise.resolve();
  });
  expect(btn().dataset.copied).toBeUndefined();

  // Start copy #2 on "second" then copy #3 (fails): resolving #2 late must not flip state back to copied.
  await act(async () => {
    btn().click();
    btn().click();
  });
  await act(async () => {
    resolvers[2]!(false);
    await Promise.resolve();
  });
  await act(async () => {
    resolvers[1]!(true);
    await Promise.resolve();
  });
  expect(btn().dataset.copied).toBeUndefined();

  // Start copy #4 and unmount before resolution: must not schedule a COPIED_MS timer.
  await act(async () => {
    btn().click();
  });
  const beforeUnmount = scheduled;
  await act(async () => {
    root!.unmount();
    root = undefined;
  });
  await act(async () => {
    resolvers[3]!(true);
    await Promise.resolve();
  });
  expect(scheduled).toBe(beforeUnmount);
});

test("CopyButton expires the first Copied timer on schedule while a second copy is still pending", async () => {
  const container = installDom();
  const win = dom!.window;
  const timers: Array<{ id: number; fn: () => void; cleared: boolean }> = [];
  let nextTimerId = 1;
  const origSetTimeout = win.setTimeout.bind(win);
  const origClearTimeout = win.clearTimeout.bind(win);
  win.setTimeout = ((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
    if (delay === COPIED_MS && typeof fn === "function") {
      const entry = { id: nextTimerId++, fn: () => fn(...args), cleared: false };
      timers.push(entry);
      return entry.id;
    }
    return origSetTimeout(fn, delay, ...args);
  }) as typeof win.setTimeout;
  win.clearTimeout = ((id?: number) => {
    const entry = timers.find((t) => t.id === id);
    if (entry) entry.cleared = true;
    else origClearTimeout(id);
  }) as typeof win.clearTimeout;

  const resolvers: Array<(ok: boolean) => void> = [];
  const copy = () =>
    new Promise<boolean>((resolve) => {
      resolvers.push(resolve);
    });

  await act(async () => {
    root = createRoot(container);
    root.render(<CopyButton text="hello" label="Copy" copy={copy} />);
  });

  const btn = () => container.querySelector<HTMLButtonElement>("button")!;
  await act(async () => {
    btn().click();
  });
  await act(async () => {
    resolvers[0]!(true);
    await Promise.resolve();
  });
  expect(btn().dataset.copied).toBe("true");
  expect(timers).toHaveLength(1);

  // Start a second copy (remains pending), then fire the first timer: Copied must expire cleanly.
  await act(async () => {
    btn().click();
  });
  expect(resolvers).toHaveLength(2);
  await act(async () => {
    timers[0]!.fn();
  });
  expect(btn().dataset.copied).toBeUndefined();
});
