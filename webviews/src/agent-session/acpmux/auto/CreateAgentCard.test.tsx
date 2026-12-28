// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { CreateAgentCard } from "./CreateAgentCard";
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
    KeyboardEvent: dom.window.KeyboardEvent,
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

test("CreateAgentCard ignores IME/Alt-modified Cmd+Enter and stops propagation on handled Cmd+Enter", async () => {
  const container = installDom();
  let starts = 0;
  const parentKeys: string[] = [];

  await act(async () => {
    root = createRoot(container);
    root.render(
      <div role="presentation" onKeyDown={(event) => parentKeys.push(event.key)}>
        <CreateAgentCard
          task="Fix flaky tests"
          project="cmux"
          agent="Claude"
          placeButton={<button type="button">Local</button>}
          onTask={() => undefined}
          onProject={() => undefined}
          onAgent={() => undefined}
          onStart={() => {
            starts += 1;
          }}
        />
      </div>,
    );
  });

  const textarea = container.querySelector<HTMLTextAreaElement>("textarea.acpmux-create-task")!;
  await act(async () => {
    textarea.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, isComposing: true, bubbles: true }),
    );
    const kc229 = new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true });
    Object.defineProperty(kc229, "keyCode", { value: 229 });
    textarea.dispatchEvent(kc229);
    textarea.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, altKey: true, bubbles: true }),
    );
    textarea.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, shiftKey: true, bubbles: true }),
    );
    textarea.dispatchEvent(
      new dom!.window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, ctrlKey: true, bubbles: true }),
    );
  });
  expect(starts).toBe(0);

  parentKeys.length = 0;
  let prevented = false;
  await act(async () => {
    const ev = new dom!.window.KeyboardEvent("keydown", {
      key: "Enter",
      metaKey: true,
      bubbles: true,
      cancelable: true,
    });
    textarea.dispatchEvent(ev);
    prevented = ev.defaultPrevented;
  });
  expect(starts).toBe(1);
  expect(prevented).toBe(true);
  expect(parentKeys).toEqual([]);
});
