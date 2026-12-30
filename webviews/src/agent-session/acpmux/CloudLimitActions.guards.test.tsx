// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { CloudLimitActions, type NativeLimit, type NativeLimitAnswer } from "./CloudLimitActions";
import { resetCloudLimitSheetsForTest } from "./cloudLimitSeen";
import { cloudLimit } from "./cloudLimit";
import type { CloudLimitHandlers } from "./cloudLimitHandlers";
import { setCloudPlanForTest } from "./cloudMachines";
import { createCloudPlanSubscribe } from "./cloudPlanSubscribe";
import { settleReact } from "../../../test/support/domTeardown";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", {
    url: "http://localhost/",
    pretendToBeVisual: true,
  });
  const w = dom.window as unknown as Record<string, unknown>;
  const next: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    KeyboardEvent: dom.window.KeyboardEvent,
    MutationObserver: dom.window.MutationObserver,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: w.requestAnimationFrame,
    cancelAnimationFrame: w.cancelAnimationFrame,
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const key of Object.keys(next)) if (!saved.has(key)) saved.set(key, scope[key]);
  Object.assign(scope, next);
  return dom.window.document.getElementById("root")!;
}

afterEach(async () => {
  resetCloudLimitSheetsForTest();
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
  setCloudPlanForTest();
});

test("CloudLimitActions deduplicates same-tick action clicks and recovers from synchronous handler throws", async () => {
  const container = installDom();
  const limit = cloudLimit("cloud_spend_cap")!;
  let calls = 0;
  let throwSync = true;
  let resolveSecond!: (value: { changed?: boolean }) => void;
  const handlers: CloudLimitHandlers = {
    run: () => {
      calls += 1;
      if (throwSync) {
        throwSync = false;
        throw new Error("sync billing boom");
      }
      return new Promise((resolve) => {
        resolveSecond = resolve;
      });
    },
  };

  await act(async () => {
    root = createRoot(container);
    root.render(<CloudLimitActions limit={limit} handlers={handlers} native={null} />);
  });

  const button = () =>
    document.querySelector<HTMLButtonElement>("[data-cloud-limit-actions] [data-action='manage-billing']");
  expect(button()).not.toBeNull();

  // First click throws synchronously: error appears and busy is released (not stuck disabled).
  await act(async () => {
    button()!.click();
    await Promise.resolve();
  });
  expect(calls).toBe(1);
  expect(button()!.disabled).toBe(false);
  expect(document.querySelector("[data-limit-error='true']")?.textContent).toContain("sync billing boom");

  // Same-tick double click invokes handlers.run only once.
  await act(async () => {
    const el = button()!;
    el.click();
    el.click();
  });
  expect(calls).toBe(2);
  expect(button()!.disabled).toBe(true);

  await act(async () => {
    resolveSecond({ changed: true });
    await Promise.resolve();
  });
  expect(button()!.disabled).toBe(false);
  expect(document.querySelector("[data-limit-changed='true']")).not.toBeNull();
});

test("CloudLimitActions recovers from sync native dialog throw and ignores late native replies after unmount", async () => {
  const container = installDom();
  const limit = cloudLimit("cloud_inference_limit", {
    limit: {
      kind: "inference_zdr",
      plan: "next_plus",
      used: 0.5,
      limit: 0.5,
      window_hours: 5,
      credits: { balance: 0, can_buy: true },
    },
  })!;
  let askCalls = 0;
  let runCalls = 0;
  let startCalls = 0;
  let resolveAsk!: (answer: NativeLimitAnswer) => void;
  const native: NativeLimit = () => {
    askCalls += 1;
    if (askCalls === 1) throw new Error("sync native fail");
    return new Promise((resolve) => {
      resolveAsk = resolve;
    });
  };
  const handlers: CloudLimitHandlers = {
    run: () => {
      runCalls += 1;
      return Promise.resolve({ changed: true });
    },
  };
  const planStore = createCloudPlanSubscribe({
    call: () => {
      startCalls += 1;
      return Promise.resolve({ url: "https://example.com" });
    },
    readPlan: () => Promise.resolve({ state: "active", id: "next_plus", maxSize: "md" }),
  });

  await act(async () => {
    root = createRoot(container);
    root.render(<CloudLimitActions limit={limit} handlers={handlers} planStore={planStore} native={native} />);
    await Promise.resolve();
  });

  // Auto-open on mount threw synchronously: asking flag reset and page fallback dialog opened.
  expect(askCalls).toBe(1);
  expect(document.querySelector("[data-cloud-limit-actions] [data-action]")).not.toBeNull();

  // Clicking Options opens native dialog again (asking was not left stuck true).
  const options = container.querySelector<HTMLButtonElement>("[data-action='options']")!;
  await act(async () => {
    options.click();
  });
  expect(askCalls).toBe(2);

  // Unmount while native dialog is pending, then resolve with "credits": must not call handlers.run or subscriber.
  await act(async () => {
    root!.unmount();
    root = undefined;
  });
  await act(async () => {
    resolveAsk({ answer: "credits" });
    await Promise.resolve();
  });
  expect(runCalls).toBe(0);
  expect(startCalls).toBe(0);
});
