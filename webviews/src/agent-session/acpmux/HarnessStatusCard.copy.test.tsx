// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import type { AcpmuxSnapshot } from "./model";
import { HarnessStatusCard } from "./HarnessStatusCard";
import { settleReact } from "../../../test/support/domTeardown";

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
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
    __cmuxPaneStrings: {
      en: {
        "turn.copy": "Copy",
        "turn.copied": "Copied",
        "status.copyAll": "Copy all",
        "status.title": "Status",
        "status.label": "Status",
      },
    },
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

const SUMMARY: NonNullable<AcpmuxSnapshot["summary"]> = {
  sessionId: "session-123",
  cwd: "/Users/leo/cmux",
  host: "build-box",
  model: "claude-sonnet-5-5",
  effort: "high",
};

test("HarnessStatusCard drops out-of-order field copy resolutions and post-unmount copy completions", async () => {
  const container = installDom();
  const pendingWrites: Array<{ resolve: () => void; reject: (err: Error) => void }> = [];
  Object.defineProperty(dom!.window.navigator, "clipboard", {
    configurable: true,
    value: {
      writeText: () =>
        new Promise<void>((resolve, reject) => {
          pendingWrites.push({ resolve, reject });
        }),
    },
  });
  let scheduledTimers = 0;
  const win = dom!.window;
  const origSetTimeout = win.setTimeout.bind(win);
  win.setTimeout = ((fn: TimerHandler, delay?: number, ...args: unknown[]) => {
    if (delay === 1200) scheduledTimers += 1;
    return origSetTimeout(fn, delay, ...args);
  }) as typeof win.setTimeout;

  await act(async () => {
    root = createRoot(container);
    root.render(<HarnessStatusCard summary={SUMMARY} onDismiss={() => undefined} />);
  });

  const rows = Array.from(container.querySelectorAll<HTMLButtonElement>(".acpmux-harness-status__value"));
  expect(rows.length).toBeGreaterThanOrEqual(2);
  const feedback = (row: HTMLElement) => row.querySelector(".acpmux-harness-status__copy-feedback")?.textContent ?? "";

  // Click row 0 then row 1 while both clipboard writes are pending.
  await act(async () => {
    rows[0]!.click();
    rows[1]!.click();
  });
  expect(pendingWrites).toHaveLength(2);

  // Resolve row 1 first, then stale row 0: row 1 must stay marked copied, not overwritten by row 0.
  await act(async () => {
    pendingWrites[1]!.resolve();
    await Promise.resolve();
  });
  expect(feedback(rows[1]!)).toBe("Copied");
  expect(feedback(rows[0]!)).toBe("");

  await act(async () => {
    pendingWrites[0]!.resolve();
    await Promise.resolve();
  });
  expect(feedback(rows[1]!)).toBe("Copied");
  expect(feedback(rows[0]!)).toBe("");

  // A subsequent failed copy while Copied is visible must clear Copied instead of leaving it stuck.
  await act(async () => {
    rows[1]!.click();
  });
  expect(pendingWrites).toHaveLength(3);
  await act(async () => {
    pendingWrites[2]!.reject(new Error("clipboard denied"));
    await Promise.resolve();
    await Promise.resolve();
  });
  expect(feedback(rows[1]!)).toBe("");

  // Trigger Copy all, unmount before clipboard resolves: must not schedule a leaked 1200ms timer.
  const copyAllBtn = container.querySelector<HTMLButtonElement>(".acpmux-harness-status__copy-all")!;
  await act(async () => {
    copyAllBtn.click();
  });
  expect(pendingWrites).toHaveLength(4);
  const timersBeforeUnmount = scheduledTimers;
  await act(async () => {
    root!.unmount();
    root = undefined;
  });
  await act(async () => {
    pendingWrites[3]!.resolve();
    await Promise.resolve();
  });
  expect(scheduledTimers).toBe(timersBeforeUnmount);
});
