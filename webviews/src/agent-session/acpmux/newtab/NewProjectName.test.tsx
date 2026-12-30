import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import { NewProjectName } from "./NewProjectName";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"])
    saved.set(key, scope[key]);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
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

test("ignores IME keyCode 229 and modified Enter/Escape, while plain Enter/Escape calls onDone and stops propagation", async () => {
  const container = installDom();
  let doneCount = 0;
  const parentKeys: string[] = [];

  await act(async () => {
    root = createRoot(container);
    root.render(
      <div role="presentation" onKeyDown={(event) => parentKeys.push(event.key)}>
        <NewProjectName derived="my-app" onName={() => undefined} onDone={() => (doneCount += 1)} />
      </div>,
    );
  });

  const input = container.querySelector<HTMLInputElement>(".nt-project-name__field")!;

  // IME keyCode 229 must not call onDone.
  for (const key of ["Enter", "Escape"]) {
    const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
    Object.defineProperty(event, "keyCode", { value: 229 });
    await act(async () => void input.dispatchEvent(event));
    expect(event.defaultPrevented).toBe(false);
  }
  expect(doneCount).toBe(0);

  // Modified Enter and Escape chords must pass through untouched.
  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }]) {
    for (const key of ["Enter", "Escape"]) {
      const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...mod });
      await act(async () => void input.dispatchEvent(event));
      expect(event.defaultPrevented).toBe(false);
    }
  }
  expect(doneCount).toBe(0);

  // Plain Enter and Escape prevent default, stop propagation, and call onDone.
  parentKeys.length = 0;
  for (const key of ["Enter", "Escape"]) {
    const event = new dom!.window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true });
    await act(async () => void input.dispatchEvent(event));
    expect(event.defaultPrevented).toBe(true);
  }
  expect(doneCount).toBe(2);
  expect(parentKeys).toEqual([]);
});
