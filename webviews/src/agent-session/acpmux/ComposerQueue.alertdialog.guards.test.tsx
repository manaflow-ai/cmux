import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { ComposerQueue } from "./ComposerQueue";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  for (const key of [
    "window",
    "document",
    "navigator",
    "Node",
    "HTMLElement",
    "Element",
    "KeyboardEvent",
    "getComputedStyle",
    "IS_REACT_ACT_ENVIRONMENT",
  ]) {
    saved.set(key, scope[key]);
  }
  Object.assign(scope, {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    HTMLElement: win.HTMLElement,
    Element: win.Element,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return win.document.getElementById("root")!;
}

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
  }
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

describe("ComposerQueue Cmd+Enter Stop & send alertdialog guard", () => {
  test("ignores Cmd+Enter dispatched inside role=alertdialog; runs outside dialogs", async () => {
    const container = installDom();
    let sentNow = 0;
    root = createRoot(container);

    await act(async () => {
      root!.render(
        <ComposerQueue
          queue={[{ id: "q-1", prompt: "follow up" }]}
          chat="c-1"
          running
          canSteer={false}
          t={(key) => key}
          onChange={async () => {
            sentNow += 1;
            return true;
          }}
          onRemove={async () => true}
        />,
      );
    });

    const alertDialog = document.createElement("div");
    alertDialog.setAttribute("role", "alertdialog");
    const confirmBtn = document.createElement("button");
    alertDialog.append(confirmBtn);
    document.body.append(alertDialog);

    await act(async () => {
      confirmBtn.dispatchEvent(
        new window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true, cancelable: true }),
      );
    });
    expect(sentNow).toBe(0);

    await act(async () => {
      document.body.dispatchEvent(
        new window.KeyboardEvent("keydown", { key: "Enter", metaKey: true, bubbles: true, cancelable: true }),
      );
    });
    expect(sentNow).toBe(1);
    alertDialog.remove();
  });
});
