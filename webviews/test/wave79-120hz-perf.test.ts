import { describe, expect, test } from "bun:test";
import { Window as HappyWindow } from "happy-dom";
import { readModelCatalog } from "../src/agent-session/acpmux/modelCatalogData";
import { dropTarget, rowBoxes, type RowBox } from "../src/pages/settings/menuDrag";
import { pageReleaseHold, webSwapHold } from "../src/pages/shared/webSwap";

describe("Wave 79 — menuDrag single-pass others, zero-slice unmoved, and rowBoxes", () => {
  const rows: RowBox[] = [
    { flat: 0, path: [0], depth: 0, top: 0, bottom: 30, folder: false, open: false, children: 0 },
    { flat: 1, path: [1], depth: 0, top: 30, bottom: 60, folder: true, open: false, children: 2 },
    { flat: 2, path: [2], depth: 0, top: 60, bottom: 90, folder: false, open: false, children: 0 },
  ];

  test("dropTarget computes moves and detects unmoved positions without slicing dragged path", () => {
    // Unmoved at original slot returns null
    expect(dropTarget(rows, [0], 30, 5, 0)).toBeNull();
    // Dropped into middle of closed folder [1]
    const into = dropTarget(rows, [0], 30, 15, 0);
    expect(into).toEqual({ parent: [1], index: 2, depth: 1, slot: null, into: [1] });
    // Dropped below [2]
    const below = dropTarget(rows, [0], 30, 55, 0);
    expect(below).toEqual({ parent: [], index: 3, depth: 0, slot: 2 });
  });

  test("rowBoxes parses dotted paths directly from NodeList without split/filter/map", () => {
    const dom = new HappyWindow({ url: "http://localhost/" });
    try {
      const doc = dom.document as unknown as Document;
      doc.body.innerHTML = `<div id="list"><div data-flat="0" data-path="0.2.1" data-depth="2" data-folder="" data-children="3"></div><div data-flat="1" data-path="" data-depth="0"></div></div>`;
      const list = doc.getElementById("list")!;
      const boxes = rowBoxes(list);
      expect(boxes.length).toBe(2);
      expect(boxes[0]!.path).toEqual([0, 2, 1]);
      expect(boxes[0]!.folder).toBe(true);
      expect(boxes[0]!.children).toBe(3);
      expect(boxes[1]!.path).toEqual([]);
      expect(boxes[1]!.folder).toBe(false);
    } finally {
      dom.close();
    }
  });
});

describe("Wave 79 — modelCatalogData single-pass parse & withoutDisabled fast path", () => {
  test("readModelCatalog preserves harness reference when no models are disabled and strips disabled models otherwise", () => {
    const cleanHarness = {
      id: "claude",
      name: "Claude",
      defaultModel: "m1",
      families: [],
      models: [{ id: "m1", name: "M1" }],
    };
    const withDisabled = {
      id: "codex",
      name: "Codex",
      defaultModel: "m-bad",
      families: [],
      models: [
        { id: "m-bad", name: "Bad", status: "disabled" },
        { id: "m-ok", name: "OK" },
      ],
    };
    const parsed = readModelCatalog({
      schemaVersion: 1,
      models: {},
      providers: {},
      harnesses: [cleanHarness, withDisabled, null],
      searchWords: {
        efforts: { high: ["deep", 42 as unknown as string] },
        models: { m1: ["opus"] },
      },
    });
    expect(parsed).toBeDefined();
    expect<unknown>(parsed!.harnesses.find((h) => h.id === "claude")).toBe(cleanHarness);
    const codex = parsed!.harnesses.find((h) => h.id === "codex");
    expect(codex?.models.map((m) => m.id)).toEqual(["m-ok"]);
    expect(codex?.defaultModel).toBeUndefined();
    expect(parsed!.searchWords?.efforts).toEqual({ high: ["deep"] });
    expect(parsed!.searchWords?.models).toEqual({ m1: ["opus"] });
  });
});

describe("Wave 79 — webSwap shared NO_CARRIED_HOLDS & indexed DOM loops", () => {
  test("webSwapHold and pageReleaseHold check fields and clean documents cleanly", () => {
    const dom = new HappyWindow({ url: "http://localhost/" });
    try {
      const doc = dom.document as unknown as Document;
      doc.body.innerHTML = `<div><input type="text" value=""></div>`;
      expect(webSwapHold(doc)).toBeNull();
      expect(pageReleaseHold(doc)).toBeNull();
      const input = doc.querySelector("input") as HTMLInputElement;
      input.value = "unsaved";
      expect(webSwapHold(doc)).toBe("field");
      expect(pageReleaseHold(doc)).toBe("field");
    } finally {
      dom.close();
    }
  });
});
