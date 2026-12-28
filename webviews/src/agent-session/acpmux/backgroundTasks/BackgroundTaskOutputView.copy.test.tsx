// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { BackgroundTask } from "./backgroundTasks";
import { BackgroundTaskOutputView } from "./BackgroundTaskOutputView";
import { COPIED_MS } from "../conversation/copyButtonModel";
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

const taskA: BackgroundTask = {
  id: "task-a",
  kind: "command",
  title: "Build A",
  command: "cargo test",
  state: "running",
};

const taskB: BackgroundTask = {
  id: "task-b",
  kind: "command",
  title: "Build B",
  command: "bun test",
  state: "running",
};

test("BackgroundTaskOutputView resets copied state on task switch and drops late post-unmount copy completions", async () => {
  const container = installDom();
  const win = dom!.window;
  let scheduled = 0;
  const origSetTimeout = win.setTimeout.bind(win);
  win.setTimeout = ((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
    if (delay === COPIED_MS) scheduled += 1;
    return origSetTimeout(fn, delay, ...args);
  }) as typeof win.setTimeout;

  const writes: Array<() => void> = [];
  Object.defineProperty(win.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText: () =>
        new Promise<void>((resolve) => {
          writes.push(resolve);
        }),
    },
  });

  await act(async () => {
    root = createRoot(container);
    root.render(<BackgroundTaskOutputView task={taskA} readsOutput={false} />);
  });

  const copyBtn = () => container.querySelector<HTMLButtonElement>(".acpmux-bg-output__copy")!;
  await act(async () => {
    copyBtn().click();
  });
  expect(writes).toHaveLength(1);

  // Switch to taskB while taskA's copy is in flight: late completion must not mark taskB copied.
  await act(async () => {
    root!.render(<BackgroundTaskOutputView task={taskB} readsOutput={false} />);
  });
  await act(async () => {
    writes[0]!();
    await Promise.resolve();
  });
  expect(copyBtn().dataset.copied).toBeUndefined();

  // Start a copy on taskB, unmount before it resolves: must not schedule a COPIED_MS timer.
  await act(async () => {
    copyBtn().click();
  });
  expect(writes).toHaveLength(2);
  const beforeUnmount = scheduled;
  await act(async () => {
    root!.unmount();
    root = undefined;
  });
  await act(async () => {
    writes[1]!();
    await Promise.resolve();
  });
  expect(scheduled).toBe(beforeUnmount);
});

test("BackgroundTaskOutputView expires the first Copied timer on schedule while a second copy is still pending", async () => {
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

  const writes: Array<() => void> = [];
  Object.defineProperty(win.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText: () =>
        new Promise<void>((resolve) => {
          writes.push(resolve);
        }),
    },
  });

  await act(async () => {
    root = createRoot(container);
    root.render(<BackgroundTaskOutputView task={taskA} readsOutput={false} />);
  });

  const copyBtn = () => container.querySelector<HTMLButtonElement>(".acpmux-bg-output__copy")!;
  await act(async () => {
    copyBtn().click();
  });
  await act(async () => {
    writes[0]!();
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(copyBtn().dataset.copied).toBe("true");
  expect(timers).toHaveLength(1);

  // Start a second copy (still pending), then fire the first timer: Copied must expire cleanly.
  await act(async () => {
    copyBtn().click();
  });
  expect(writes).toHaveLength(2);
  await act(async () => {
    timers[0]!.fn();
  });
  expect(copyBtn().dataset.copied).toBeUndefined();
});
