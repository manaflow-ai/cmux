// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ConnectCard } from "./ConnectCard";
import { CONNECT_IDLE } from "./claudeConnect";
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
    HTMLInputElement: dom.window.HTMLInputElement,
    Element: dom.window.Element,
    Event: dom.window.Event,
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

function setInputValue(input: HTMLInputElement, value: string) {
  const setter = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
  setter.call(input, value);
  input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
}

test("ConnectCard deduplicates same-tick begin clicks and recovers from sync begin throw", async () => {
  const container = installDom();
  let calls = 0;
  let throwSync = true;
  let resolveBegin!: () => void;
  const onBegin = () => {
    calls += 1;
    if (throwSync) {
      throwSync = false;
      throw new Error("sync begin boom");
    }
    return new Promise<void>((resolve) => {
      resolveBegin = resolve;
    });
  };

  await act(async () => {
    root = createRoot(container);
    root.render(<ConnectCard family="claude" progress={CONNECT_IDLE} onBegin={onBegin} />);
  });

  const button = () => container.querySelector<HTMLButtonElement>("[data-connect-action]")!;
  await act(async () => {
    button().click();
    await Promise.resolve();
  });
  expect(calls).toBe(1);
  expect(container.querySelector("[data-state='error']")?.textContent).toContain("sync begin boom");

  // Same-tick double-click only invokes onBegin once.
  await act(async () => {
    const el = button();
    el.click();
    el.click();
  });
  expect(calls).toBe(2);

  await act(async () => {
    resolveBegin();
    await Promise.resolve();
  });
});

test("ConnectCard PasteField deduplicates same-tick submits and recovers from sync onSave throw", async () => {
  const container = installDom();
  let calls = 0;
  let throwSync = true;
  let resolveSave!: () => void;
  const onApiKey = () => {
    calls += 1;
    if (throwSync) {
      throwSync = false;
      throw new Error("sync key boom");
    }
    return new Promise<void>((resolve) => {
      resolveSave = resolve;
    });
  };

  await act(async () => {
    root = createRoot(container);
    root.render(<ConnectCard family="claude" progress={CONNECT_IDLE} onApiKey={onApiKey} />);
  });

  const input = container.querySelector<HTMLInputElement>("input[name='key']")!;
  const form = input.closest("form")!;
  const submitButton = form.querySelector<HTMLButtonElement>("button[type='submit']")!;

  await act(async () => {
    setInputValue(input, "sk-ant-api03-test");
  });

  // First submit throws synchronously: input/button must not stay stuck disabled.
  await act(async () => {
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
    await Promise.resolve();
  });
  expect(calls).toBe(1);
  expect(input.disabled).toBe(false);
  expect(submitButton.disabled).toBe(false);
  expect(container.querySelector("[role='alert']")?.textContent).toContain("sync key boom");

  // Same-tick double submit invokes onApiKey only once.
  await act(async () => {
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
    form.dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  expect(calls).toBe(2);
  expect(input.disabled).toBe(true);

  await act(async () => {
    resolveSave();
    await Promise.resolve();
  });
  expect(input.disabled).toBe(false);
  expect(input.value).toBe("");
});
