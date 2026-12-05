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
  test("a marker in the right half: the preview's right edge on the marker's, above it", () => {
    // A pin at the page's right edge: a short comment stays beside it, not one editor width to its left.
    expect(previewPlacement({ x: 700, y: 200 }, 800, 294)).toEqual({ right: 87.5, top: 149.5, maxWidth: 294 });
  });

  test("a marker in the left half: the preview's left edge on the marker's", () => {
    expect(previewPlacement({ x: 40, y: 200 }, 800, 294)).toEqual({ left: 27.5, top: 149.5, maxWidth: 294 });
  });

  test("at the page's top the preview goes below the marker, and it never passes an edge", () => {
    expect(previewPlacement({ x: 795, y: 20 }, 800, 294)).toEqual({ right: 16, top: 38.5, maxWidth: 294 });
    expect(previewPlacement({ x: 100, y: 200 }, 200, 294).maxWidth).toBe(168);
  });
});
