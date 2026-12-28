import { afterEach, describe, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../test/support/domTeardown";
import { importWithDom } from "../../test/support/importWithDom";

const { Combobox } = await importWithDom(() => import("./Combobox"));
const { UiProvider } = await importWithDom(() => import("./UiProvider"));

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { pretendToBeVisual: true });
  const globals: Record<string, unknown> = {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    HTMLElement: dom.window.HTMLElement,
    HTMLInputElement: dom.window.HTMLInputElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  for (const [key, value] of Object.entries(globals)) {
    saved.set(key, scope[key]);
    scope[key] = value;
  }
  return dom.window.document.getElementById("root")!;
}

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) Object.defineProperty(event, "keyCode", { value: init.keyCode });
  return event;
}

afterEach(async () => {
  if (root) act(() => root!.unmount());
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

describe("Combobox keyboard IME and Shift guards", () => {
  test("ignores IME and Shift-modified Enter/Escape/Tab; handles plain Enter and Escape", () => {
    const container = installDom();
    const submitted: string[] = [];
    let cancels = 0;
    const queries: string[] = [];
    const commands: string[] = [];
    root = createRoot(container);
    act(() => {
      root!.render(
        <UiProvider container={container}>
          <Combobox
            inline
            completeOnTab
            label="Projects"
            defaultValue="al"
            suggestions={["alpha", "beta"]}
            onCommand={(event) => commands.push(event.key)}
            onQuery={(q) => queries.push(q)}
            onSubmit={(v) => submitted.push(v)}
            onCancel={() => (cancels += 1)}
          />
        </UiProvider>,
      );
    });

    const input = container.querySelector<HTMLInputElement>("input")!;
    expect(input).toBeTruthy();

    act(() => {
      const prevented = keyEvent("Escape");
      prevented.preventDefault();
      input.dispatchEvent(prevented);
      input.dispatchEvent(keyEvent("Enter", { isComposing: true }));
      input.dispatchEvent(keyEvent("Enter", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Escape", { isComposing: true }));
      input.dispatchEvent(keyEvent("Escape", { keyCode: 229 }));
      input.dispatchEvent(keyEvent("Tab", { isComposing: true }));
      input.dispatchEvent(keyEvent("Tab", { keyCode: 229 }));
    });
    expect(commands).toEqual([]);

    act(() => {
      input.dispatchEvent(keyEvent("Enter", { shiftKey: true }));
      input.dispatchEvent(keyEvent("Escape", { shiftKey: true }));
    });
    expect(submitted).toEqual([]);
    expect(cancels).toBe(0);
    expect(queries).toEqual([]);

    act(() => {
      input.dispatchEvent(keyEvent("Tab"));
    });
    expect(queries).toEqual(["alpha"]);

    act(() => {
      input.dispatchEvent(keyEvent("Enter"));
    });
    expect(submitted).toEqual(["alpha"]);

    act(() => {
      input.dispatchEvent(keyEvent("Escape"));
    });
    expect(cancels).toBe(1);
  });
});
