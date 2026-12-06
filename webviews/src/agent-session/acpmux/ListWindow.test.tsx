// The window of a long list (ListWindow.tsx) places every entry each time its list changes: a key of the
// compact menu's search over ten times Lawrence's router lists lists about 10,000 entries. An entry below
// the first draw counts the height kept for its key, else its estimate; asking each one whether it was made
// (to read its key) took half a millisecond of a key (cmux#74194), with no height kept for any key.
import { afterEach, expect, test } from "bun:test";
import { act } from "react";
import { createRoot, type Root } from "react-dom/client";
import { JSDOM } from "jsdom";
import { ListWindow, type WindowKeys } from "./ListWindow";
import { settleReact } from "../../../test/support/domTeardown";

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

const estimate = () => 20;

// With heights kept (a row two lines high), the keys that list their made entries are read only there.
test("places a long list's entries asking only the made ones for their keys, when the keys list them", async () => {
  const scroller = installDom();
  const count = 10_000;
  let asked = 0;
  const made = Array.from({ length: 60 }, (_, index) => index * 100);
  const keys: WindowKeys = {
    count,
    key: (index) => `entry ${index}`,
    known(index) {
      asked += 1;
      return index % 100 === 0 ? `entry ${index}` : undefined;
    },
    knownIndices: () => made,
  };
  // JSDOM lays nothing out: each drawn entry is given a height, an odd one taller than its estimate's
  // first measure, so heights are kept by key.
  Object.defineProperty(dom!.window.HTMLElement.prototype, "offsetHeight", {
    configurable: true,
    get(this: HTMLElement) {
      return this.getAttribute("aria-hidden") ? 0 : Number(this.textContent) % 2 ? 40 : 30;
    },
  });
  const props = { scroller, keys, active: -1, render: (index: number) => <div>{index}</div> };
  await act(async () => {
    root = createRoot(scroller);
    root.render(<ListWindow {...props} estimate={estimate} listKey="o" />);
  });
  // A new estimate places the list again with the heights kept, as a key's new list is.
  asked = 0;
  await act(async () => root!.render(<ListWindow {...props} estimate={() => 21} listKey="op" />));
  // Placed twice (the new estimate, then the heights its draw measured): the made entries each time.
  expect(asked, `entries of ${count} asked whether they were made`).toBeLessThanOrEqual(made.length * 3);
});

test("places a long list's entries without asking each one for its key when no height is kept", async () => {
  const scroller = installDom();
  const count = 10_000;
  let asked = 0;
  // The first entries are made (a search's drawn rows), the rest not.
  const keys: WindowKeys = {
    count,
    key: (index) => `entry ${index}`,
    known(index) {
      asked += 1;
      return index < 60 ? `entry ${index}` : undefined;
    },
  };
  await act(async () => {
    root = createRoot(scroller);
    root.render(
      <ListWindow
        scroller={scroller}
        keys={keys}
        estimate={estimate}
        active={-1}
        listKey="opus"
        render={(index) => <div>{index}</div>}
      />,
    );
  });
  const drawn = scroller.querySelectorAll("div:not([aria-hidden])").length;
  expect(drawn).toBeGreaterThan(0);
  expect(drawn).toBeLessThan(200);
  expect(asked, `entries of ${count} asked whether they were made`).toBeLessThan(count / 10);
});
