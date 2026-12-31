// Leo 2026-12-16 on the PR card's Open ▾ menu: "cmux browser" should just have the app icon. The
// host sends the running build's own icon with the browser list (`browser.list`'s `cmuxIcon`), and
// the menu's first row draws it instead of a globe; later opens draw it at once, never a globe first.
import { afterAll, afterEach, beforeAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import type { Root } from "react-dom/client";
import { teardownDom } from "./support/domTeardown";

const scope = globalThis as Record<string, unknown>;
const keys = [
  "window",
  "document",
  "navigator",
  "IS_REACT_ACT_ENVIRONMENT",
  "HTMLElement",
  "Element",
  "Node",
  "ShadowRoot",
  "MouseEvent",
  "KeyboardEvent",
  "Event",
  "CustomEvent",
  "customElements",
  "MutationObserver",
  "CSSStyleSheet",
  "DocumentFragment",
  "SVGElement",
  "HTMLTemplateElement",
  "localStorage",
  "getComputedStyle",
  "requestAnimationFrame",
  "cancelAnimationFrame",
] as const;
const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
let dom: JSDOM;
let root: Root | undefined;
let host: HTMLElement;

beforeAll(() => {
  dom = new JSDOM("<!doctype html><div class=acpmux-main><div id=root></div></div>", {
    pretendToBeVisual: true,
    url: "https://cmux.test/",
  });
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    IS_REACT_ACT_ENVIRONMENT: true,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    Node: dom.window.Node,
    ShadowRoot: dom.window.ShadowRoot,
    MouseEvent: dom.window.MouseEvent,
    KeyboardEvent: dom.window.KeyboardEvent,
    Event: dom.window.Event,
    CustomEvent: dom.window.CustomEvent,
    customElements: dom.window.customElements,
    MutationObserver: dom.window.MutationObserver,
    CSSStyleSheet: dom.window.CSSStyleSheet,
    DocumentFragment: dom.window.DocumentFragment,
    SVGElement: dom.window.SVGElement,
    HTMLTemplateElement: dom.window.HTMLTemplateElement,
    localStorage: dom.window.localStorage,
    getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
    requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
    cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  });
  host = dom.window.document.getElementById("root")!;
});

afterEach(async () => {
  act(() => root?.unmount());
  root = undefined;
  host.replaceChildren();
  for (const popup of dom.window.document.querySelectorAll(".acpmux-quick-menu")) popup.remove();
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
  setChipHost(undefined);
  const { resetOpenInMenuIcon } = await import("../src/agent-session/acpmux/previewCard/openInMenuIcon");
  resetOpenInMenuIcon();
});

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope });
});

const ICON = "data:image/png;base64,iVBORw0KGgo=";
const SAFARI = "data:image/png;base64,U0FGQVJJ";

const nextFrame = () =>
  act(async () => {
    await new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
    await new Promise<void>((resolve) => dom.window.requestAnimationFrame(() => resolve()));
  });

async function click(button: HTMLElement) {
  const View = dom.window as unknown as { PointerEvent?: typeof MouseEvent; MouseEvent: typeof MouseEvent };
  const pointer = (type: string) => {
    const event = new (View.PointerEvent ?? View.MouseEvent)(type, { bubbles: true, cancelable: true, button: 0 });
    for (const [key, value] of Object.entries({ pointerType: "mouse", pointerId: 1, isPrimary: true }))
      Object.defineProperty(event, key, { value });
    return event;
  };
  const mouse = (type: string, detail = 0) =>
    new View.MouseEvent(type, { bubbles: true, cancelable: true, button: 0, detail });
  await act(async () => void button.dispatchEvent(pointer("pointerdown")));
  await act(async () => void button.dispatchEvent(mouse("mousedown")));
  await act(async () => void button.dispatchEvent(pointer("pointerup")));
  await act(async () => void button.dispatchEvent(mouse("mouseup")));
  await act(async () => void button.dispatchEvent(mouse("click", 1)));
  await nextFrame();
}

async function openMenu(reply: Record<string, unknown>) {
  const { setChipHost } = await import("../src/agent-session/acpmux/chips/host");
  setChipHost(async (method) => (method === "browser.list" ? reply : undefined));
  const { createRoot } = await import("react-dom/client");
  const { UiProvider } = await import("../src/ui/UiProvider");
  const { OpenInMenu } = await import("../src/agent-session/acpmux/previewCard/OpenInMenu");
  root = createRoot(host);
  await act(async () =>
    root!.render(
      <UiProvider container={host}>
        <OpenInMenu url="https://github.com/manaflow-ai/cmux/pull/1" onOpenInPane={() => {}} />
      </UiProvider>,
    ),
  );
  await click(host.querySelector<HTMLElement>(".acpmux-open-in")!);
  const rows = [...dom.window.document.querySelectorAll<HTMLElement>(".acpmux-quick-item")];
  expect(rows.length).toBeGreaterThan(0);
  return rows;
}

test("the cmux browser row draws the app icon the host sends, not a globe", async () => {
  const rows = await openMenu({ browsers: [{ id: "a", name: "Safari", icon: SAFARI }], cmuxIcon: ICON });
  const cmux = rows[0]!;
  expect(cmux.textContent).toContain("cmux");
  expect(cmux.querySelector("img.acpmux-open-in__icon")?.getAttribute("src")).toBe(ICON);
  expect(cmux.querySelector("svg")).toBeNull();
  // The installed browsers keep their own icons.
  expect(rows[1]!.querySelector("img")?.getAttribute("src")).toBe(SAFARI);
});

test("a host that sends no app icon keeps the globe", async () => {
  const rows = await openMenu({ browsers: [] });
  expect(rows[0]!.querySelector("img")).toBeNull();
  expect(rows[0]!.querySelector("svg")).not.toBeNull();
});

test("an icon that is not an inline image is never drawn", async () => {
  const rows = await openMenu({ browsers: [], cmuxIcon: "https://evil.test/x.png" });
  expect(rows[0]!.querySelector("img")).toBeNull();
});
