import { describe, expect, test } from "bun:test";
import { previewPlacement, spreadMarkers } from "./markerLayout";

// A marker is 25 px wide; side by side, one starts 27 px (its width and a 2 px gap) after the other.
describe("spreadMarkers", () => {
  test("two annotations ending at one spot both stay readable", () => {
    const markers = [
      { x: 300, y: 100 },
      { x: 300, y: 100 },
    ];
    spreadMarkers(markers, 1000);
    expect(markers.map((marker) => marker.x)).toEqual([300, 327]);
  });

  test("a marker that would half cover the one before moves right of it", () => {
    const markers = [
      { x: 310, y: 102 },
      { x: 300, y: 100 },
    ];
    spreadMarkers(markers, 1000);
    expect(markers.map((marker) => marker.x)).toEqual([327, 300]);
  });

  test("three on one line form a row, markers on other lines stay", () => {
    const markers = [
      { x: 200, y: 100 },
      { x: 205, y: 100 },
      { x: 210, y: 100 },
      { x: 205, y: 140 },
    ];
    spreadMarkers(markers, 1000);
    expect(markers.map((marker) => marker.x)).toEqual([200, 227, 254, 205]);
  });

  test("none passes the page's right edge", () => {
    const markers = [
      { x: 980, y: 100 },
      { x: 980, y: 100 },
    ];
    spreadMarkers(markers, 1000);
    expect(markers[1]!.x).toBe(987.5);
  });
});

describe("previewPlacement", () => {
  test("centred on its marker at its own width, 12 px above it", () => {
    // A 120 px comment on a pin at x 400: from 340 to 460, its bottom 12 px over the pin's top.
    expect(previewPlacement({ x: 400, y: 200 }, 800, 294, 120)).toEqual({ left: 340, top: 143.5, maxWidth: 294 });
  });

  test("a pin at an edge: the preview moves in only as far as the edge needs", () => {
    expect(previewPlacement({ x: 790, y: 200 }, 800, 294, 120)).toEqual({ left: 664, top: 143.5, maxWidth: 294 });
    expect(previewPlacement({ x: 10, y: 200 }, 800, 294, 120).left).toBe(16);
  });

  test("at the page's top it goes below the pin; a long comment takes at most the editor's width", () => {
    expect(previewPlacement({ x: 400, y: 20 }, 800, 294, 600)).toEqual({ left: 253, top: 44.5, maxWidth: 294 });
    expect(previewPlacement({ x: 100, y: 200 }, 200, 294, 50).maxWidth).toBe(168);
  });
});
