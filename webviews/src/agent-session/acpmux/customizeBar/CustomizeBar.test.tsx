import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { settleReact } from "../../../../test/support/domTeardown";
import type { CustomizeBarState, CustomizeVerb } from "./customizeBarModel";
import { CustomizeBar, type CustomizeBarOutcome } from "./CustomizeBar";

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

const PREVIEW: CustomizeBarState = {
  kind: "preview",
  wish: "Warmer palette",
  parts: ["themes"],
  files: 1,
  byHand: false,
  problems: [],
  canApply: true,
};

test("inline profile-name input ignores IME/modified Escape, stops plain Escape propagation, and blocks Enter submit while busy", async () => {
  const container = installDom();
  const runs: Array<[CustomizeVerb, string | undefined]> = [];
  const ancestorEscapes: string[] = [];

  const draw = (outcome: CustomizeBarOutcome) =>
    act(async () => {
      root!.render(
        <div
          role="presentation"
          onKeyDown={(event) => {
            if (event.key === "Escape") ancestorEscapes.push(event.key);
          }}
        >
          <CustomizeBar state={PREVIEW} outcome={outcome} look="strip" run={(verb, arg) => runs.push([verb, arg])} />
        </div>,
      );
    });

  root = createRoot(container);
  await draw({ kind: "none" });

  // Open the inline Save as profile form.
  const saveAsButton = [...container.querySelectorAll("button")].find((b) =>
    b.textContent?.toLowerCase().includes("save"),
  )!;
  await act(async () => saveAsButton.click());

  const input = () => container.querySelector<HTMLInputElement>(".acpmux-customize-bar-name input");
  expect(input()).not.toBeNull();

  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input()!), "value")!.set!.call(input()!, "warm-theme");
    input()!.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });

  // Submitting the form while busy must be blocked even if triggered via Enter.
  await draw({ kind: "busy", verb: "apply" });
  await act(async () => {
    container
      .querySelector("form.acpmux-customize-bar-name")!
      .dispatchEvent(new dom!.window.Event("submit", { bubbles: true, cancelable: true }));
  });
  expect(runs).toEqual([]);
  expect(input()).not.toBeNull();

  await draw({ kind: "none" });

  // IME keyCode 229 and modified Escape must not close the inline name input.
  const imeEsc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  Object.defineProperty(imeEsc, "keyCode", { value: 229 });
  await act(async () => void input()!.dispatchEvent(imeEsc));
  expect(input()).not.toBeNull();

  for (const mod of [{ metaKey: true }, { ctrlKey: true }, { altKey: true }]) {
    const modEsc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true, ...mod });
    await act(async () => void input()!.dispatchEvent(modEsc));
    expect(modEsc.defaultPrevented).toBe(false);
    expect(input()).not.toBeNull();
  }

  // Plain Escape closes the inline field and stops propagation to ancestors.
  ancestorEscapes.length = 0;
  const plainEsc = new dom!.window.KeyboardEvent("keydown", { key: "Escape", bubbles: true, cancelable: true });
  await act(async () => void input()!.dispatchEvent(plainEsc));
  expect(plainEsc.defaultPrevented).toBe(true);
  expect(ancestorEscapes.length).toBe(0);
  expect(input()).toBeNull();
});

test("closing the chip popover resets inline profile-name state", async () => {
  const container = installDom();
  await act(async () => {
    root = createRoot(container);
    root.render(
      <CustomizeBar
        state={PREVIEW}
        outcome={{ kind: "none" }}
        look="chip"
        initiallyOpen={true}
        run={() => undefined}
      />,
    );
  });
  const saveAsButton = [...container.querySelectorAll("button")].find((b) =>
    b.textContent?.toLowerCase().includes("save"),
  )!;
  await act(async () => saveAsButton.click());
  const input = container.querySelector<HTMLInputElement>(".acpmux-customize-bar-name input")!;
  await act(async () => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(input), "value")!.set!.call(input, "stale-draft");
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });

  // Close and reopen the chip popover: the inline naming form must be closed and cleared.
  const chip = container.querySelector<HTMLButtonElement>(".acpmux-customize-bar-chip")!;
  await act(async () => chip.click());
  await act(async () => chip.click());
  expect(container.querySelector(".acpmux-customize-bar-name")).toBeNull();
});
