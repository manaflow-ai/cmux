import { describe, expect, test } from "bun:test";
import { createElement } from "react";
import { JSDOM } from "jsdom";
import { sameDrawn } from "../src/ui/listboxMath";
import { nativePopupRows, type NativePopupRow } from "../src/ui/popupProtocol";
import { contextDescription } from "../src/ui/popupDescriptors";
import { movedFrom, pointerPlace, slidUnderStillPointer, trackPointerRest } from "../src/ui/scrollHover";

describe("Wave 93 — listboxMath sameDrawn zero-Object.keys equality", () => {
  test("compares nested React elements, props, and arrays accurately", () => {
    const a = createElement("div", { className: "row", "data-id": "1" }, [
      createElement("span", { key: "k1" }, "hello"),
    ]);
    const b = createElement("div", { className: "row", "data-id": "1" }, [
      createElement("span", { key: "k1" }, "hello"),
    ]);
    const c = createElement("div", { className: "row", "data-id": "2" }, [
      createElement("span", { key: "k1" }, "hello"),
    ]);
    const d = createElement("div", { className: "row" }, [createElement("span", { key: "k1" }, "hello")]);
    expect(sameDrawn(a, b)).toBe(true);
    expect(sameDrawn(a, c)).toBe(false);
    expect(sameDrawn(a, d)).toBe(false);
  });
});

describe("Wave 93 — scrollHover zero-alloc 120Hz pointermove & immutable pointerPlace snapshot", () => {
  test("tracks pointer coordinates without mutating prior pointerPlace snapshots", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>");
    const doc = dom.window.document;
    trackPointerRest(doc);
    expect(pointerPlace()).toBeUndefined();

    const move = (x: number, y: number) => {
      const ev = new dom.window.Event("pointermove");
      Object.defineProperties(ev, {
        clientX: { value: x },
        clientY: { value: y },
        pointerType: { value: "mouse" },
      });
      doc.dispatchEvent(ev);
    };

    move(120, 240);
    const first = pointerPlace();
    expect(first).toEqual({ x: 120, y: 240 });
    expect(slidUnderStillPointer({ clientX: 120, clientY: 240, pointerType: "mouse" })).toBe(true);
    expect(slidUnderStillPointer({ clientX: 121, clientY: 240, pointerType: "mouse" })).toBe(false);

    move(300, 400);
    expect(first).toEqual({ x: 120, y: 240 });
    expect(movedFrom(first, { clientX: 300, clientY: 400 })).toBe(true);
    dom.window.close();
  });
});

describe("Wave 93 — popupDescriptors & popupProtocol single-pass builders", () => {
  test("contextDescription inserts separators and nativePopupRows flattens in order", () => {
    const desc = contextDescription([
      { id: "a", label: "Alpha" },
      { id: "b", label: "Beta", separatorBefore: true },
    ]);
    expect(desc.rows.length).toBe(3);
    expect(desc.rows[1]!.kind).toBe("separator");

    const row = (id: string): NativePopupRow => ({ kind: "action", id, label: id }) as unknown as NativePopupRow;
    const flat = nativePopupRows({
      rail: [row("r1")],
      searchAccessory: row("s1"),
      rows: [row("m1")],
      columns: [{ id: "c1", rows: [row("c1r1"), row("c1r2")] } as never],
      footer: [row("f1")],
    });
    expect(flat.map((item) => item.id)).toEqual(["r1", "s1", "m1", "c1r1", "c1r2", "f1"]);
  });
});
