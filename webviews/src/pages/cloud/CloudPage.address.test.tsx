// The machine detail shows the machine's address on the cmux network (its overlay host), as the web
// Machines page does; a machine not bound to a host yet shows no address row (AutoCloud control panel
// parity, 2026-11-29).
import { act } from "react";
import { afterAll, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import table from "./generated/strings.json";
import { teardownDom } from "../../../test/support/domTeardown";

const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  url: "http://localhost/",
  pretendToBeVisual: true,
});
const globals = globalThis as Record<string, unknown>;
const replacements = {
  window: dom.window,
  document: dom.window.document,
  navigator: dom.window.navigator,
  HTMLElement: dom.window.HTMLElement,
  Element: dom.window.Element,
  Node: dom.window.Node,
  DocumentFragment: dom.window.DocumentFragment,
  getComputedStyle: dom.window.getComputedStyle.bind(dom.window),
  requestAnimationFrame: dom.window.requestAnimationFrame.bind(dom.window),
  cancelAnimationFrame: dom.window.cancelAnimationFrame.bind(dom.window),
  IS_REACT_ACT_ENVIRONMENT: true,
};
const saved = Object.keys(replacements).map((key) => [key, key in globals, globals[key]] as const);
Object.assign(globals, replacements);
// The machine list reveals its selected row; jsdom has no layout to scroll.
dom.window.HTMLElement.prototype.scrollIntoView = () => undefined;
const { createRoot } = await import("react-dom/client");
const { createStrings } = await import("../shared/i18n");
const { CloudPage } = await import("./CloudPage");
const { MockCloudProvider } = await import("./mockProvider");
const { CloudStore } = await import("./store");
const strings = createStrings(table);
const settle = async () => {
  for (let i = 0; i < 8; i++) await new Promise((resolve) => setTimeout(resolve, 0));
};

afterAll(async () => {
  await teardownDom(saved, { window: dom.window, scope: globals });
});

const addressOf = () =>
  [...document.querySelectorAll(".cloud-fields dt")]
    .find((dt) => dt.textContent === strings.t("field.address"))
    ?.nextElementSibling?.querySelector(".cloud-machine-address")?.textContent;
test("the detail shows a bound machine's address and no address for an unbound one", async () => {
  const provider = new MockCloudProvider({ unsupported: [] });
  const store = new CloudStore(provider);
  const rootElement = document.createElement("div");
  document.body.append(rootElement);
  const root = createRoot(rootElement);
  try {
    await act(async () => root.render(<CloudPage store={store} strings={strings} />));
    await act(settle);
    await act(async () => {
      await store.select("vm_a1");
      await settle();
    });
    expect(addressOf()).toBe("host_a1");
    const unbound = store.getSnapshot().machines.find((machine) => machine.host === null);
    expect(unbound).toBeDefined();
    await act(async () => {
      await store.select(unbound!.id);
      await settle();
    });
    expect(addressOf()).toBeUndefined();
  } finally {
    await act(async () => root.unmount());
    rootElement.remove();
  }
});
