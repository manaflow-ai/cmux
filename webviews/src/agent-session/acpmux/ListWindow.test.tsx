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

// A search's list is a few headings, each followed by its rows: each key placed its 10,000 entries asking the
// estimate of each one (a call and a group lookup per entry, cmux#74194). With the places where an entry's
// kind can change, the estimate is read there and the list is placed the same.
test("places a long list reading the estimate only where an entry's kind can change, at the same places", async () => {
  const count = 10_000;
  const heading = (index: number) => index % 1_000 === 0;
  let asked = 0;
  const estimateOf = (index: number) => {
    asked += 1;
    return heading(index) ? 27 : 20;
  };
  const breaks = Array.from({ length: count / 1_000 }, (_, at) => [at * 1_000, at * 1_000 + 1]).flat();
  const page = installDom();
  const spacers = async (keys: WindowKeys) => {
    const scroller = page.ownerDocument.createElement("div");
    page.append(scroller);
    await act(async () => {
      root = createRoot(scroller);
      root.render(
        <ListWindow
          scroller={scroller}
          keys={keys}
          estimate={estimateOf}
          active={-1}
          listKey="op"
          render={(index) => <div>{index}</div>}
        />,
      );
    });
    const heights = [...scroller.children]
      .filter((child) => child.hasAttribute("aria-hidden"))
      .map((child) => (child as HTMLElement).style.height);
    await act(async () => root!.unmount());
    root = undefined;
    return heights;
  };
  const keys: WindowKeys = {
    count,
    key: (index) => `entry ${index}`,
    known: (index) => (index < 60 ? `entry ${index}` : undefined),
  };
  const each = await spacers(keys);
  asked = 0;
  const broken = await spacers({ ...keys, estimateBreaks: () => breaks });
  expect(asked, `estimates read for ${count} entries`).toBeLessThan(200);
  expect(broken, "the spacers' heights").toEqual(each);
});

/** A scroller whose scrollTop keeps what is written, and the writes. JSDOM lays nothing out: each entry is laid
 * out 20 px high (its estimate) and each spacer at its own height, from the scroller's top less its scroll,
 * so the window reads where its entries start as a browser gives it. */
function scrolling(scroller: HTMLElement, entryHeight: (text: string) => number = () => 20) {
  const writes: number[] = [];
  let top = 0;
  const proto = dom!.window.HTMLElement.prototype;
  const rect = (y: number, height: number) => ({
    top: y,
    bottom: y + height,
    height,
    left: 0,
    right: 200,
    width: 200,
    x: 0,
    y,
  });
  const heightOf = (node: Element) =>
    node.getAttribute("aria-hidden")
      ? Number.parseFloat((node as HTMLElement).style.height) || 0
      : entryHeight(node.textContent ?? "");
  Object.defineProperty(proto, "offsetHeight", {
    configurable: true,
    get(this: HTMLElement) {
      return this === scroller ? 600 : heightOf(this);
    },
  });
  Object.defineProperty(proto, "getBoundingClientRect", {
    configurable: true,
    value(this: HTMLElement) {
      if (this === scroller) return rect(0, 600);
      let y = 0;
      for (let node = this.previousElementSibling; node; node = node.previousElementSibling) y += heightOf(node);
      return rect(y - top, heightOf(this));
    },
  });
  Object.defineProperty(scroller, "clientHeight", { configurable: true, get: () => 600 });
  Object.defineProperty(scroller, "clientWidth", { configurable: true, get: () => 200 });
  Object.defineProperty(scroller, "scrollTop", {
    configurable: true,
    get: () => top,
    set(value: number) {
      top = value;
      writes.push(value);
    },
  });
  return writes;
}

const many = (count: number): WindowKeys => ({
  count,
  key: (index) => `entry ${index}`,
  known: (index) => `entry ${index}`,
});

// Each query of the menu's search is another list, shown from its top. A query that keeps the highlight on
// one row (the running model's, deep in the matches) showed the top with that row out of view; the menu
// before the window brought it into view on each query (cmux#74194 review).
test("another list keeps its active entry in view", async () => {
  const scroller = installDom();
  const writes = scrolling(scroller);
  const keys = many(10_000);
  const props = { scroller, keys, estimate, active: 5_000, render: (index: number) => <div>{index}</div> };
  await act(async () => {
    root = createRoot(scroller);
    root.render(<ListWindow {...props} listKey="o" />);
  });
  writes.length = 0;
  await act(async () => root!.render(<ListWindow {...props} listKey="op" />));
  expect(writes.length, "scrolls the new list asked for").toBeGreaterThan(0);
  expect(writes.at(-1), "where the new list was scrolled to").toBeGreaterThan(0);
  expect([...scroller.children].some((child) => child.textContent === "5000")).toBe(true);
});

// The search field names the active row as its active option (aria-activedescendant): a wheel that scrolls
// far from it must not take its element away (cmux#74194 review).
test("draws the active entry when the view is scrolled away from it", async () => {
  const scroller = installDom();
  scrolling(scroller);
  const keys = many(10_000);
  await act(async () => {
    root = createRoot(scroller);
    root.render(
      <ListWindow
        scroller={scroller}
        keys={keys}
        estimate={estimate}
        active={5_000}
        listKey="o"
        render={(index) => <div>{index}</div>}
      />,
    );
  });
  // The wheel takes the view back to the top.
  await act(async () => {
    scroller.scrollTop = 0;
    scroller.dispatchEvent(new dom!.window.Event("scroll"));
  });
  const drawn = [...scroller.children]
    .filter((child) => !child.hasAttribute("aria-hidden"))
    .map((child) => child.textContent);
  expect(drawn).toContain("0");
  expect(drawn).toContain("5000");
  expect(drawn.length).toBeLessThan(200);
});

// A drawn entry measured taller than counted (a model name that wraps to two lines) draws the list again,
// at the same place: that draw removed the last drawn entry, which no longer started in the window, and the
// removal restyled the page a second time on the key (cmux#74194: "p" after "o").
test("an entry measured taller than counted draws the list again removing no drawn entry", async () => {
  const scroller = installDom();
  scrolling(scroller, (text) => (text === "3" ? 60 : 20));
  const removed: string[] = [];
  const observer = new dom!.window.MutationObserver((records) => {
    for (const record of records)
      for (const node of record.removedNodes)
        if (node instanceof dom!.window.HTMLElement && !node.hasAttribute("aria-hidden"))
          removed.push(node.textContent ?? "");
  });
  observer.observe(scroller, { childList: true });
  await act(async () => {
    root = createRoot(scroller);
    root.render(
      <ListWindow
        scroller={scroller}
        keys={many(10_000)}
        estimate={estimate}
        active={-1}
        listKey="o"
        render={(index) => <div>{index}</div>}
      />,
    );
  });
  for (const record of observer.takeRecords())
    for (const node of record.removedNodes)
      if (node instanceof dom!.window.HTMLElement && !node.hasAttribute("aria-hidden"))
        removed.push(node.textContent ?? "");
  observer.disconnect();
  expect(removed, "entries removed by the draw after the measure").toEqual([]);
});
