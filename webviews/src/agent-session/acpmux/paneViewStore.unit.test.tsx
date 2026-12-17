import { expect, test } from "bun:test";
import { act, createElement } from "react";
import { createRoot } from "react-dom/client";
import { JSDOM } from "jsdom";
import { PaneViewContext, viewStore } from "./paneViewStore";
import { teardownDom } from "../../../test/support/domTeardown";

test("explicit default-valued views retain membership without waking snapshot readers", () => {
  const store = viewStore(0);
  const seen: Array<[string | null, number]> = [];
  store.subscribe(() => seen.push(["a", store.get("a")]), "a");
  store.subscribe(() => seen.push(["b", store.get("b")]), "b");
  store.subscribe(() => seen.push([null, store.get()]));
  for (let i = 0; i < 20; i += 1) {
    store.set(0, "a");
    expect(store.views()).toEqual(["a"]);
    store.drop("a");
    expect(store.views()).toEqual([]);
  }
  expect(seen).toEqual([]);
  store.set(0, "a");
  store.set(-0, "b");
  store.set(0);
  expect(store.views()).toEqual(["a", "b", null]);
  expect(seen).toEqual([["b", -0]]);
  store.reset();
  expect(store.views()).toEqual([]);
  expect(seen).toEqual([
    ["b", -0],
    ["b", 0],
  ]);
  store.set(1, "a");
  store.set(0, "a");
  store.drop("a");
  expect(seen).toEqual([
    ["b", -0],
    ["b", 0],
    ["a", 1],
    ["a", 0],
  ]);
});

test("parent renders keep the subscription and switching views rebinds it", async () => {
  const dom = new JSDOM("<!doctype html><main id=root></main>", { url: "http://localhost/" });
  const scope = globalThis as Record<string, unknown>;
  const keys = ["window", "document", "navigator", "Node", "HTMLElement", "Element", "IS_REACT_ACT_ENVIRONMENT"];
  const saved = keys.map((key) => [key, key in scope, scope[key]] as const);
  Object.assign(scope, {
    window: dom.window,
    document: dom.window.document,
    navigator: dom.window.navigator,
    Node: dom.window.Node,
    HTMLElement: dom.window.HTMLElement,
    Element: dom.window.Element,
    IS_REACT_ACT_ENVIRONMENT: true,
  });

  const store = viewStore(0);
  const a = "pane-view-subscription-fixture-a";
  const b = "pane-view-subscription-fixture-b";
  const buckets: string[] = [];
  // A single mounted consumer owns the only subscription in each view. Each re-subscribe
  // creates another listener bucket. Restrict the observation to this store's fixture keys.
  const set = Map.prototype.set;
  Map.prototype.set = function (this: Map<unknown, unknown>, key: unknown, value: unknown) {
    if ((key === a || key === b) && value instanceof Set) buckets.push(key);
    return set.call(this, key, value);
  };
  const container = dom.window.document.getElementById("root")!;
  const root = createRoot(container);
  const Reader = ({ revision }: { revision: number }) => createElement("p", null, `${revision}:${store.use()}`);
  const render = (view: string, revision: number) =>
    act(async () =>
      root.render(createElement(PaneViewContext.Provider, { value: view }, createElement(Reader, { revision }))),
    );
  try {
    await render(a, 0);
    for (let i = 1; i <= 20; i += 1) await render(a, i);
    expect(container.textContent).toBe("20:0");
    expect(buckets).toEqual([a]);
    await act(async () => store.set(3, a));
    expect(container.textContent).toBe("20:3");
    await render(b, 21);
    expect(container.textContent).toBe("21:0");
    expect(buckets).toEqual([a, b]);
    await act(async () => store.set(4, a));
    expect(container.textContent).toBe("21:0");
    await act(async () => store.set(5, b));
    expect(container.textContent).toBe("21:5");
    expect(buckets).toEqual([a, b]);
    await render(a, 22);
    expect(container.textContent).toBe("22:4");
    expect(buckets).toEqual([a, b, a]);
  } finally {
    Map.prototype.set = set;
    try {
      await act(async () => root.unmount());
    } finally {
      await teardownDom(saved, { window: dom.window, scope });
    }
  }
});
