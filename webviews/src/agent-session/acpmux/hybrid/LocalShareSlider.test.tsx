// This Mac's share (Leo, 2026-11-29: "minimum 1%, maximum 99%") and the place control at the top
// of Session Info: the slider clamps what it draws, reports only a release that changed the value,
// and without a plan never moves and hands its click to the plan's setup; a place pick reports the
// new place once, and a locked one goes to the setup instead.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { UiProvider } from "../../../ui/UiProvider";
import { settleReact } from "../../../../test/support/domTeardown";
import { LocalShareSlider, localShareShown } from "./LocalShareSlider";
import { SessionInfoPlaceSegments } from "./SessionInfoPlace";
import type { HybridPin } from "./hybridModel";

let dom: JSDOM | undefined;
let root: Root | undefined;
const scope = globalThis as Record<string, unknown>;
const saved = new Map<string, unknown>();
const KEYS = [
  "window",
  "document",
  "navigator",
  "Node",
  "HTMLElement",
  "Element",
  "Event",
  "KeyboardEvent",
  "MouseEvent",
  "getComputedStyle",
  "MutationObserver",
  "IS_REACT_ACT_ENVIRONMENT",
];

function installDom(): HTMLElement {
  dom = new JSDOM("<!doctype html><html><body><main id=root></main></body></html>", { url: "http://localhost/" });
  for (const key of KEYS) if (!saved.has(key)) saved.set(key, scope[key]);
  const w = dom.window;
  Object.assign(scope, {
    window: w,
    document: w.document,
    navigator: w.navigator,
    Node: w.Node,
    HTMLElement: w.HTMLElement,
    Element: w.Element,
    Event: w.Event,
    KeyboardEvent: w.KeyboardEvent,
    MouseEvent: w.MouseEvent,
    getComputedStyle: w.getComputedStyle,
    MutationObserver: w.MutationObserver,
    IS_REACT_ACT_ENVIRONMENT: true,
  });
  return w.document.getElementById("root")!;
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

async function draw(node: React.ReactNode): Promise<HTMLElement> {
  const container = installDom();
  root = createRoot(container);
  await act(async () => root!.render(<UiProvider container={container}>{node}</UiProvider>));
  return container;
}

/// Moves the range as a key press would: the value changes, then the key comes up.
async function slide(input: HTMLInputElement, value: number) {
  await act(async () => {
    const set = Object.getOwnPropertyDescriptor(dom!.window.HTMLInputElement.prototype, "value")!.set!;
    set.call(input, String(value));
    input.dispatchEvent(new dom!.window.Event("input", { bubbles: true }));
  });
}
const keyUp = (input: HTMLInputElement) =>
  act(async () => {
    input.dispatchEvent(new dom!.window.KeyboardEvent("keyup", { key: "ArrowRight", bubbles: true }));
  });

test("the shown share stays a whole number from 1 to 99", () => {
  expect(localShareShown(0)).toBe(1);
  expect(localShareShown(100)).toBe(99);
  expect(localShareShown(42.6)).toBe(43);
  expect(localShareShown(Number.NaN)).toBe(1);
});

test("a release reports the new share once, and an unchanged one reports nothing", async () => {
  const commits: number[] = [];
  const container = await draw(<LocalShareSlider control={{ value: 40, onCommit: (v) => commits.push(v) }} />);
  const input = container.querySelector<HTMLInputElement>('input[type="range"]')!;
  expect(input.min).toBe("1");
  expect(input.max).toBe("99");
  await keyUp(input);
  expect(commits).toEqual([]);
  await slide(input, 55);
  expect(commits).toEqual([]);
  await keyUp(input);
  expect(commits).toEqual([55]);
});

test("without a plan the slider is still and its button opens the setup", async () => {
  let setup = 0;
  const container = await draw(
    <LocalShareSlider control={{ value: 40, onCommit: () => undefined, locked: { onClick: () => setup++ } }} />,
  );
  const input = container.querySelector<HTMLInputElement>('input[type="range"]')!;
  expect(input.disabled).toBe(true);
  expect(container.querySelector("[data-locked]")).not.toBeNull();
  await act(async () => container.querySelector<HTMLButtonElement>("button")!.click());
  expect(setup).toBe(1);
});

test("a place pick reports the new place; the current one and a locked pick do not", async () => {
  const picks: HybridPin[] = [];
  let setup = 0;
  let container = await draw(<SessionInfoPlaceSegments control={{ pin: "auto", onChange: (p) => picks.push(p) }} />);
  let radios = [...container.querySelectorAll<HTMLButtonElement>('[role="radio"]')];
  expect(radios.map((r) => r.getAttribute("aria-checked"))).toEqual(["false", "true", "false"]);
  await act(async () => radios[1]!.click());
  await act(async () => radios[2]!.click());
  expect(picks).toEqual(["cloud"]);
  await act(async () => root!.unmount());
  root = undefined;
  container = await draw(
    <SessionInfoPlaceSegments
      control={{ pin: "local", onChange: (p) => picks.push(p), locked: { onClick: () => setup++ } }}
    />,
  );
  radios = [...container.querySelectorAll<HTMLButtonElement>('[role="radio"]')];
  await act(async () => radios[2]!.click());
  expect(picks).toEqual(["cloud"]);
  expect(setup).toBe(1);
});
