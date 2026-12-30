// l10n-allow-file: test fixture pricing labels, not shipped UI.
import { afterAll, afterEach, beforeAll, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { settleReact } from "../../../test/support/domTeardown";
import { CloudPricingCards } from "./CloudPricingCards";

const scope = globalThis as Record<string, unknown>;
let dom: JSDOM;
let saved: Array<[string, boolean, unknown]> = [];
let root: Root | null = null;
let container: HTMLDivElement | null = null;

function keyEvent(key: string, init: KeyboardEventInit & { keyCode?: number } = {}) {
  const event = new window.KeyboardEvent("keydown", { key, bubbles: true, cancelable: true, ...init });
  if (init.keyCode !== undefined) {
    Object.defineProperty(event, "keyCode", { value: init.keyCode });
  }
  return event;
}

beforeAll(() => {
  dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
  const win = dom.window;
  const replacements: Record<string, unknown> = {
    window: win,
    document: win.document,
    navigator: win.navigator,
    Node: win.Node,
    Element: win.Element,
    HTMLElement: win.HTMLElement,
    HTMLButtonElement: win.HTMLButtonElement,
    Event: win.Event,
    KeyboardEvent: win.KeyboardEvent,
    getComputedStyle: win.getComputedStyle.bind(win),
    IS_REACT_ACT_ENVIRONMENT: true,
  };
  saved = Object.keys(replacements).map((key) => [key, key in scope, scope[key]]);
  Object.assign(scope, replacements);
});

afterEach(async () => {
  if (root) {
    await act(async () => {
      root?.unmount();
    });
    root = null;
  }
  container?.remove();
  container = null;
  await settleReact();
});

afterAll(() => {
  for (const [key, had, value] of saved) {
    if (had) scope[key] = value;
    else delete scope[key];
  }
  dom.window.close();
});

describe("CloudPricingCards keyboard guards", () => {
  test("ignores defaultPrevented and IME arrow keys; navigates on plain ArrowRight", async () => {
    container = document.createElement("div");
    document.body.append(container);
    root = createRoot(container);
    await act(async () => {
      root?.render(
        <CloudPricingCards
          title={<h2>Plans</h2>}
          description={<p>Pick a plan</p>}
          onSubscribe={() => {}}
          onSeeAll={() => {}}
          t={(key) => key}
          onClose={() => {}}
        />,
      );
    });

    const cards = Array.from(container.querySelectorAll<HTMLElement>(".acpmux-pricing-card"));
    expect(cards.length).toBeGreaterThan(1);
    const firstFeatured = container.querySelector<HTMLElement>(".acpmux-pricing-card[data-featured]")!;
    const initialPlan = firstFeatured.getAttribute("data-plan");

    const prevented = keyEvent("ArrowRight");
    prevented.preventDefault();
    await act(async () => {
      firstFeatured.dispatchEvent(prevented);
    });
    expect(container.querySelector<HTMLElement>(".acpmux-pricing-card[data-featured]")?.getAttribute("data-plan")).toBe(
      initialPlan,
    );

    for (const init of [{ isComposing: true }, { keyCode: 229 }]) {
      const event = keyEvent("ArrowRight", init);
      await act(async () => {
        firstFeatured.dispatchEvent(event);
      });
      expect(event.defaultPrevented).toBe(false);
    }
    expect(container.querySelector<HTMLElement>(".acpmux-pricing-card[data-featured]")?.getAttribute("data-plan")).toBe(
      initialPlan,
    );

    const plainRight = keyEvent("ArrowRight");
    await act(async () => {
      firstFeatured.dispatchEvent(plainRight);
    });
    expect(plainRight.defaultPrevented).toBe(true);
    expect(
      container.querySelector<HTMLElement>(".acpmux-pricing-card[data-featured]")?.getAttribute("data-plan"),
    ).not.toBe(initialPlan);
  });
});
