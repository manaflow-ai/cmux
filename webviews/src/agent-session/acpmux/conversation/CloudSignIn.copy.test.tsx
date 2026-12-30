import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import type { CloudSignIn as CloudSignInActions } from "../cloudAgentLogin";
import { CloudSignIn } from "./CloudSignIn";
import { COPIED_MS } from "./copyButtonModel";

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
  Object.defineProperty(dom!.window.document, "execCommand", {
    configurable: true,
    value: () => false,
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

function makeGrokSignIn(): CloudSignInActions {
  return {
    agent: "grok",
    start: async () => ({
      loginId: "login-1",
      url: "https://example.com/device",
      userCode: "GROK-42",
      needsCode: false,
    }),
    open: () => undefined,
    openOnMachine: async () => false,
    finish: () => new Promise<boolean>(() => undefined),
    apiKey: async () => false,
    gateway: async () => false,
    cancel: () => undefined,
    reserve: async () => undefined,
    resend: async () => undefined,
  };
}

test("device code Copy button resets after COPIED_MS, does not claim Copied on failure, and clears timer on cancel", async () => {
  const { container, timers } = installDom();
  let allowCopy = false;
  stubClipboard(async () => {
    if (!allowCopy) throw new Error("clipboard denied");
  });

  await act(async () => {
    root = createRoot(container);
    root.render(<CloudSignIn signIn={makeGrokSignIn()} rowId={undefined} prompt={undefined} />);
  });

  // Start sign-in while clipboard fails: Copy code must not falsely display "Copied".
  const startButton = container.querySelector<HTMLButtonElement>(".cv-turn-auth-action")!;
  await act(async () => startButton.click());
  await act(async () => {});

  const copyButton = () =>
    [...container.querySelectorAll<HTMLButtonElement>("button")].find(
      (b) => b.textContent === "Copy code" || b.textContent === "Copied",
    )!;
  expect(copyButton().textContent).toBe("Copy code");

  // Manual click while clipboard still fails must remain "Copy code".
  await act(async () => copyButton().click());
  await act(async () => {});
  expect(copyButton().textContent).toBe("Copy code");

  // Manual click once clipboard succeeds shows "Copied" and resets after COPIED_MS.
  allowCopy = true;
  await act(async () => copyButton().click());
  await act(async () => {});
  expect(copyButton().textContent).toBe("Copied");

  const firstTimer = timers.filter((entry) => entry.delay === COPIED_MS && !entry.cleared).at(-1);
  expect(firstTimer).toBeDefined();
  await act(async () => firstTimer!.fn());
  expect(copyButton().textContent).toBe("Copy code");

  // Copy again, then cancel: pending reset timer must be cleared.
  await act(async () => copyButton().click());
  await act(async () => {});
  const pendingTimer = timers.filter((entry) => entry.delay === COPIED_MS && !entry.cleared).at(-1);
  expect(pendingTimer).toBeDefined();

  const cancelButton = [...container.querySelectorAll<HTMLButtonElement>("button")].find(
    (b) => b.textContent === "Cancel",
  )!;
  await act(async () => cancelButton.click());
  expect(pendingTimer!.cleared).toBe(true);
});
