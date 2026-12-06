import { afterEach, expect, test } from "bun:test";
import routers from "../../../test/fixtures/lawrence-router-models.json";
import { namesKeyOf } from "./quickModelMenuModel";
import {
  sizeStore,
  fitEffortWidth,
  fitMenuHeight,
  MODEL_MENU_MIN_HEIGHT,
  MODEL_MENU_MIN_WIDTH,
  modelMenuHeight,
  modelMenuWidth,
  nameLineWidth,
  naturalMenuWidth,
  setModelMenuHeight,
  setModelMenuWidth,
} from "./modelMenuWidth";

afterEach(() => {
  setModelMenuWidth(undefined);
  setModelMenuHeight(undefined);
});

test("a dragged width is kept, never under the floor, and a reset goes back to the default", () => {
  expect(modelMenuWidth()).toBeUndefined();
  setModelMenuWidth(512.4);
  expect(modelMenuWidth()).toBe(512);
  setModelMenuWidth(40);
  expect(modelMenuWidth()).toBe(MODEL_MENU_MIN_WIDTH);
  setModelMenuWidth(undefined);
  expect(modelMenuWidth()).toBeUndefined();
});

test("a dragged height is kept apart from the width, never under its floor, and a reset goes back", () => {
  expect(modelMenuHeight()).toBeUndefined();
  setModelMenuHeight(301.6);
  expect(modelMenuHeight()).toBe(302);
  expect(modelMenuWidth()).toBeUndefined();
  expect(globalThis.localStorage?.getItem("cmux.acpmux.modelMenuHeight.v2") ?? "302").toBe("302");
  setModelMenuHeight(20);
  expect(modelMenuHeight()).toBe(MODEL_MENU_MIN_HEIGHT);
  setModelMenuHeight(undefined);
  expect(modelMenuHeight()).toBeUndefined();
});

test("the effort column fits every level and Fast whole, a provider up to its most, and the heading", () => {
  // A level wider than the most still fits whole: a level is never cut ("Extra ...").
  expect(fitEffortWidth({ levels: 130, providers: 0, padding: 30, head: 80, most: 120 })).toBe(162);
  // A long provider name is held to the most width.
  expect(fitEffortWidth({ levels: 60, providers: 300, padding: 30, head: 80, most: 150 })).toBe(152);
  // A heading wider than every row widens the column to it.
  expect(fitEffortWidth({ levels: 40, providers: 0, padding: 30, head: 100 })).toBe(102);
});

test("the default height is the tallest effort column whole, search row to Fast, nothing more", () => {
  const metrics = { head: 41, line: 1, padding: 8, row: 28, caption: 22, foot: 37, around: 0 };
  // Low, Medium, High, Extra High, Max, Ultracode and Fast.
  expect(fitMenuHeight({ rows: 6, captions: 0, fast: true }, metrics)).toBe(41 + 1 + 8 + 6 * 28 + 37);
  // No Fast anywhere: no footer.
  expect(fitMenuHeight({ rows: 6, captions: 0, fast: false }, metrics)).toBe(41 + 1 + 8 + 6 * 28);
  // Providers: their caption and rows, and an update strip under the columns.
  expect(fitMenuHeight({ rows: 5, captions: 1, fast: true }, { ...metrics, around: 30 })).toBe(
    41 + 1 + 8 + 5 * 28 + 22 + 37 + 30,
  );
});

test("a size kept under a retired key is dropped once; the new key keeps the next drag", () => {
  const items = new Map<string, string>([
    ["old.width", "900"],
    ["new.width", "500"],
  ]);
  const saved = Object.getOwnPropertyDescriptor(globalThis, "localStorage");
  Object.defineProperty(globalThis, "localStorage", {
    configurable: true,
    value: {
      getItem: (key: string) => items.get(key) ?? null,
      setItem: (key: string, value: string) => void items.set(key, value),
      removeItem: (key: string) => void items.delete(key),
    },
  });
  try {
    // The old default's drag is gone; the new key's size is the person's.
    const store = sizeStore("new.width", 260, ["old.width"]);
    expect(items.has("old.width")).toBe(false);
    expect(store.get()).toBe(500);
    // With nothing under the new key, the default (undefined) shows, and a drag is kept from then on.
    items.delete("new.width");
    const fresh = sizeStore("new.width", 260, ["old.width"]);
    expect(fresh.get()).toBeUndefined();
    fresh.set(420);
    expect(items.get("new.width")).toBe("420");
    expect(sizeStore("new.width", 260, ["old.width"]).get()).toBe(420);
    // A size kept under a floor raised since opens at the floor.
    items.set("new.width", "270");
    expect(sizeStore("new.width", 318).get()).toBe(318);
    items.set("new.width", "junk");
    expect(sizeStore("new.width", 318).get()).toBeUndefined();
  } finally {
    if (saved) Object.defineProperty(globalThis, "localStorage", saved);
    else delete (globalThis as { localStorage?: unknown }).localStorage;
  }
});

// The menu's default width fits its widest model name (QuickModelColumns menuSizeNames: every name of
// every tab). Blink keeps every text a canvas measured until the canvas goes (measureContext.ts), so a
// measure of each of a router's thousands of names held 6 MB of the page, and its first collection
// came on a key of the search (cmux#74194, the catalog ten times over). The widest is found measuring a
// few: the same width, from about a hundred measures, not one per name.
test("the default width fits the widest of thousands of names, measuring a few of them", () => {
  // A proportional font: each character its own width, a few pairs drawn closer (kerning).
  const advance = (char: string) =>
    /[mwMW@]/u.test(char)
      ? 11
      : /[A-Z]/u.test(char)
        ? 9
        : /[ilj.,:;'|!/-]/u.test(char)
          ? 3
          : /\d/u.test(char)
            ? 7
            : 6.5;
  let measures = 0;
  const context = {
    font: "",
    measureText(text: string) {
      measures += 1;
      let width = 0;
      for (let at = 0; at < text.length; at++) {
        width += advance(text[at]!);
        if (/^(?:AV|To|Wa|ry)$/u.test(text.slice(at - 1, at + 1))) width -= 1.5;
      }
      return { width };
    },
  };
  const box = (width: number) => ({ width, height: 20, top: 0, left: 0, right: width, bottom: 20 });
  const styles = new Map<object, Record<string, string>>();
  const view = {
    getComputedStyle: (element: object) =>
      styles.get(element) ?? { fontStyle: "normal", fontWeight: "400", fontSize: "13px", fontFamily: "system-ui" },
  };
  const doc = { defaultView: view, createElement: () => ({ getContext: () => context }) };
  const name = {
    ownerDocument: doc,
    closest: () => undefined,
    children: [],
    clientWidth: 200,
    getBoundingClientRect: () => box(200),
  };
  styles.set(name, {
    fontStyle: "normal",
    fontWeight: "400",
    fontSize: "13px",
    fontFamily: "system-ui",
    paddingLeft: "8px",
    paddingRight: "8px",
    columnGap: "6px",
  });
  const list = {
    ownerDocument: doc,
    querySelector: () => name,
    getBoundingClientRect: () => box(260),
    parentElement: { parentElement: {} as object },
  };
  styles.set(list.parentElement, { gridTemplateColumns: "48px 260px" });
  styles.set(list.parentElement.parentElement, { gridTemplateColumns: "308px 200px" });
  const names = Array.from({ length: 10 }, (_, copy) =>
    [...routers.opencode, ...routers.pi].map((id) => (copy === 0 ? id : `${id}-copy${copy}`)),
  ).flat();
  expect(names.length).toBeGreaterThan(4000);
  const width = naturalMenuWidth(names, list as unknown as HTMLElement);
  const used = measures;
  // Every name measured: the width the menu had.
  let longest = "";
  for (const each of names) if (context.measureText(each).width > context.measureText(longest).width) longest = each;
  expect(width).toBeGreaterThan(0);
  expect(naturalMenuWidth([longest], list as unknown as HTMLElement)).toBe(width!);
  expect(used, "texts measured for the menu's default width").toBeLessThanOrEqual(150);
});

// The menu measures its default width again when its names change (QuickModelColumns `namesKey`). That key
// joined every name into one string on each render, about 0.1 MB over a router's 11,000 models, and the
// menu's closures and effects kept several (cmux#74194, the catalog ten times over): a short key of their
// content tells the same.
test("the names' size key is short whatever the count, and tells their content apart", () => {
  const names = [
    ...routers.pi,
    ...Array.from({ length: 9 }, (_, copy) => routers.pi.map((id) => `${id}-copy${copy}`)).flat(),
  ]
    .slice()
    .sort();
  expect(names.length).toBeGreaterThan(4_000);
  const key = namesKeyOf(names);
  expect(key.length).toBeLessThan(32);
  expect(namesKeyOf([...names])).toBe(key);
  const renamed = [...names];
  renamed[names.length >> 1] += "x";
  expect(namesKeyOf(renamed)).not.toBe(key);
  expect(namesKeyOf(names.slice(1))).not.toBe(key);
  expect(namesKeyOf(["ab", "c"])).not.toBe(namesKeyOf(["a", "bc"]));
  expect(namesKeyOf([])).not.toBe(namesKeyOf([""]));
});

// A name's one-line width (the star check of each drawn row) and the menu's other measures share the
// document's one canvas. The width cache set its font only when it was not the last one it set itself, so a
// measure in another font between two of its misses (the effort column's heading) measured names in that font.
test("a name's one-line width is read in the name's font, whatever font the canvas was left in", () => {
  const context = {
    font: "",
    measureText(text: string) {
      return { width: text.length * (this.font.includes("13px") ? 7 : 5) };
    },
  };
  const view = {
    getComputedStyle: () => ({ fontStyle: "normal", fontWeight: "400", fontSize: "13px", fontFamily: "system-ui" }),
  };
  const doc = { defaultView: view, createElement: () => ({ getContext: () => context }) };
  const name = (text: string) => ({ ownerDocument: doc, scrollWidth: 0, textContent: text }) as unknown as HTMLElement;
  expect(nameLineWidth(name("Opus 5.5"))).toBe(56);
  // Another measure leaves the canvas in its own font.
  context.font = "normal 600 11px system-ui";
  expect(nameLineWidth(name("Fable 5.2 Pro"))).toBe(13 * 7);
});
