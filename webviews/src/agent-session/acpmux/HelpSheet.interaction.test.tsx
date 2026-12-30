// l10n-allow-file: test fixtures, not shipped UI.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { HelpSheet } from "./HelpSheet";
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
    KeyboardEvent: dom.window.KeyboardEvent,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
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

test("HelpSheet ignores IME keyCode 229 and modified navigation/Enter/Escape keys, and stops propagation on handled Enter", async () => {
  const container = installDom();
  const inserted: string[] = [];
  let closes = 0;
  const parentKeys: string[] = [];

  await act(async () => {
    root = createRoot(container);
    root.render(
      <div role="presentation" onKeyDown={(event) => parentKeys.push(event.key)}>
        <HelpSheet
          commands={[
            { name: "plan", description: "Plan changes" },
            { name: "clear", description: "Clear transcript" },
          ]}
          onInsert={(cmd) => inserted.push(cmd.name)}
          onClose={() => {
            closes += 1;
          }}
        />
      </div>,
    );
  });

  const input = container.querySelector<HTMLInputElement>("input.acpmux-help-search")!;
  expect(input).not.toBeNull();
  const initialActive = input.getAttribute("aria-activedescendant");

  // IME keyCode 229 and modified keys must not move active row, insert, or close.
  await act(async () => {
    const kc229 = new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true });
    Object.defineProperty(kc229, "keyCode", { value: 229 });
    input.dispatchEvent(kc229);
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "ArrowDown", metaKey: true, bubbles: true }));
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", ctrlKey: true, bubbles: true }));
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", altKey: true, bubbles: true }));
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", shiftKey: true, bubbles: true }));
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", shiftKey: true, bubbles: true }));
  });
  expect(input.getAttribute("aria-activedescendant")).toBe(initialActive);
  expect(inserted).toEqual([]);
  expect(closes).toBe(0);

  // Plain Enter stops propagation to React ancestor.
  parentKeys.length = 0;
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Enter", bubbles: true, cancelable: true }));
  });
  expect(parentKeys).toEqual([]);
  expect(inserted).toEqual(["plan"]);

  // Plain Escape closes and stops propagation.
  await act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true }));
  });
  expect(closes).toBe(1);
  expect(parentKeys).toEqual([]);
});
