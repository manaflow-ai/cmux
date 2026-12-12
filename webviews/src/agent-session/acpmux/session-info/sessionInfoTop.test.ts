import { describe, expect, test } from "bun:test";
import { FLOAT_MARGIN, nativeSessionInfoTop, sessionInfoTopOffset } from "./sessionInfoModel";

// Leo, 2026-12-09: "the 35 dev build's session info top side is trimmed off for some reason". Below the pane's native
// tab strip the page's top edge clipped the card's top; it now keeps one inset below it.
describe("Session Info's top", () => {
  test("in the shared tab row: under the row", () => {
    expect(sessionInfoTopOffset(36)).toBe("36px");
    expect(sessionInfoTopOffset(36, true)).toBe("36px");
    expect(nativeSessionInfoTop(0, 36, 0, true)).toBe(36);
  });

  test("under the web header: the header's height, as before", () => {
    expect(sessionInfoTopOffset(0)).toBe("var(--acpmux-header-height, 28px)");
    expect(nativeSessionInfoTop(10, 0, 44)).toBe(54);
    expect(nativeSessionInfoTop(0, 0, Number.NaN)).toBe(28);
  });

  test("below the native tab strip: one inset under the page's top, never at it", () => {
    expect(sessionInfoTopOffset(0, true)).toBe(
      "max(var(--acpmux-header-height, 0px), var(--acpmux-session-info-inset, 8px))",
    );
    // The collapsed header (0px) and an unmeasured one both keep the inset.
    expect(nativeSessionInfoTop(0, 0, 0, true)).toBe(FLOAT_MARGIN);
    expect(nativeSessionInfoTop(0, 0, Number.NaN, true)).toBe(FLOAT_MARGIN);
    // A web header that still shows (a status line) keeps its own height.
    expect(nativeSessionInfoTop(0, 0, 44, true)).toBe(44);
    // A shell scrolled above the page's top counts from the page's top.
    expect(nativeSessionInfoTop(-20, 0, 0, true)).toBe(FLOAT_MARGIN);
  });
});
