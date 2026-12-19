import { describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { HALF } from "./markerLayout";
import { MAX_FROM_ANCHOR, coversText, markerSpot, textNear } from "./markerClearance";

const rect = (left: number, top: number, right: number, height = 26) => ({ left, top, right, bottom: top + height });

// The gallery's chat paragraph: a 14 px gap between paragraphs, 22.75 px lines, 26 px text rects.
const above = rect(32, 90, 390); // "A chunk ... starts." ends at 390
const first = rect(32, 126, 525); // "Retry ... reads the" (own paragraph, first line)
const second = rect(32, 148.75, 465); // "limit from ... build" (own paragraph, second line)
const lines = [above, first, second];

describe("markerSpot", () => {
  test("no text above: the marker stays at the end of its words, one half above their line", () => {
    const spot = markerSpot([second], [rect(342, 148.75, 465)], 465, 600);
    expect(spot).toEqual({ x: 465, y: 148.75 - HALF });
  });

  test("a line above with text under the marker never sends it far from its anchor", () => {
    // Words "three times" in the first line: the paragraph before is right above, ending at 390 > 140.
    const spot = markerSpot(lines, [rect(100, 126, 140)], 140, 600);
    expect(Math.abs(spot.x - 140)).toBeLessThanOrEqual(MAX_FROM_ANCHOR);
    // Its box top meets the line above's bottom rather than rising into its text.
    expect(spot.y - HALF).toBeGreaterThanOrEqual(above.bottom - 1 - MAX_FROM_ANCHOR);
    expect(spot.y).toBeGreaterThan(126 - HALF);
  });

  test("words ending a line sit the marker right after them, on that line", () => {
    // Words end the second line at 465 with the first line's text above them.
    const spot = markerSpot(lines, [rect(342, 148.75, 465)], 465, 600);
    expect(spot.x).toBeGreaterThan(465);
    expect(spot.x - 465).toBeLessThanOrEqual(MAX_FROM_ANCHOR);
    expect(spot.y).toBeCloseTo(148.75 + 13, 0);
  });

  test("with no room to the right it stays within reach of the anchor too", () => {
    const spot = markerSpot(lines, [rect(342, 148.75, 465)], 465, 470);
    expect(Math.abs(spot.x - 465)).toBeLessThanOrEqual(MAX_FROM_ANCHOR);
  });
});

describe("coversText", () => {
  test("the editor slot over text is covered; the empty slot is not", () => {
    expect(coversText(lines, { left: 40, right: 300, top: 100, bottom: 140 })).toBe(true);
    expect(coversText(lines, { left: 40, right: 300, top: 0, bottom: 60 })).toBe(false);
  });
});

describe("textNear", () => {
  test("reads the row of the words and the one before, never the whole transcript", () => {
    const { window } = new JSDOM("<!doctype html><body></body>");
    const document = window.document;
    const scroller = document.createElement("div");
    const rows = Array.from({ length: 50 }, (_, index) => {
      const row = document.createElement("div");
      row.className = "row";
      row.textContent = `row ${index}`;
      scroller.append(row);
      return row;
    });
    document.body.append(scroller);
    // jsdom lays nothing out: each text node reports one box, and the nodes measured are counted.
    const read: string[] = [];
    const proto = window.Range.prototype as unknown as {
      selectNodeContents(node: Node): void;
      getClientRects(): DOMRect[];
    };
    const select = proto.selectNodeContents;
    proto.selectNodeContents = function (this: Range, node: Node) {
      read.push(node.textContent ?? "");
      return select.call(this, node);
    };
    proto.getClientRects = () => [{ left: 0, right: 10, top: 0, bottom: 10, width: 10, height: 10 } as DOMRect];
    const range = document.createRange();
    range.selectNodeContents(rows[30]!);
    read.length = 0;
    expect(textNear(range, scroller, ".row")).toHaveLength(2);
    expect(read.sort()).toEqual(["row 29", "row 30"]);
    read.length = 0;
    textNear(range, scroller);
    expect(read.sort()).toEqual(["row 29", "row 30"]);
  });
});
