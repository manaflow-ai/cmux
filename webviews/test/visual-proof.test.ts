import { describe, expect, test } from "bun:test";
import { PNG } from "pngjs";
import {
  compositeOver,
  contrastRatio,
  diffPngBuffers,
  evaluateClippedText,
  evaluateContrastSamples,
  evaluateCssVarParity,
  evaluateElementOverlaps,
  evaluateHorizontalOverflow,
  parseRgbaColor,
  summarizeFrameDeltas,
} from "../scripts/visual-proof/invariants";
import { parseCliArgs, runVisualProofCli } from "../scripts/visual-proof-daemon";

function makeSolidPng(
  width: number,
  height: number,
  rgba: [number, number, number, number],
  patch?: { x: number; y: number; w: number; h: number; rgba: [number, number, number, number] },
): Buffer {
  const png = new PNG({ width, height });
  for (let y = 0; y < height; y += 1) {
    for (let x = 0; x < width; x += 1) {
      const idx = (y * width + x) * 4;
      const inPatch =
        patch !== undefined && x >= patch.x && x < patch.x + patch.w && y >= patch.y && y < patch.y + patch.h;
      const color = inPatch ? patch.rgba : rgba;
      png.data[idx] = color[0];
      png.data[idx + 1] = color[1];
      png.data[idx + 2] = color[2];
      png.data[idx + 3] = color[3];
    }
  }
  return PNG.sync.write(png);
}

describe("visual-proof invariant evaluators", () => {
  test("computes exact WCAG 2.1 contrast ratios and alpha compositing", () => {
    const black = parseRgbaColor("rgb(0, 0, 0)")!;
    const white = parseRgbaColor("#ffffff")!;
    expect(contrastRatio(black, white)).toBeCloseTo(21, 2);
    expect(contrastRatio(white, white)).toBeCloseTo(1, 2);

    const semiBlack = parseRgbaColor("rgba(0, 0, 0, 0.5)")!;
    const blended = compositeOver(semiBlack, white);
    expect(Math.round(blended.r)).toBe(128);

    const fails = evaluateContrastSamples([
      {
        selector: "p.muted",
        text: "Barely legible label",
        color: "rgb(136, 136, 136)",
        backgroundColor: "rgb(153, 153, 153)",
        fontSizePx: 14,
        fontWeight: 400,
      },
      {
        selector: "p.crisp",
        text: "High contrast label",
        color: "rgb(245, 245, 247)",
        backgroundColor: "rgb(18, 18, 22)",
        fontSizePx: 14,
        fontWeight: 400,
      },
    ]);
    expect(fails).toHaveLength(1);
    expect(fails[0]?.kind).toBe("contrast-fail");
    expect(fails[0]?.selector).toBe("p.muted");
  });

  test("detects horizontal overflow, clipped text, element overlaps, and CSS custom-property drift", () => {
    const overflow = evaluateHorizontalOverflow(1420, 1280, [{ selector: "div.wide-card", right: 1420, width: 600 }]);
    expect(overflow).toHaveLength(2);
    expect(overflow.every((v) => v.kind === "horizontal-overflow")).toBe(true);

    const clipped = evaluateClippedText([
      {
        selector: "span.clipped",
        text: "Very long truncated title without ellipsis",
        scrollWidth: 240,
        clientWidth: 80,
        scrollHeight: 20,
        clientHeight: 20,
        overflowX: "hidden",
        overflowY: "visible",
        textOverflow: "clip",
        allowClip: false,
      },
      {
        selector: "span.ellipsized",
        text: "Intentional ellipsis",
        scrollWidth: 240,
        clientWidth: 80,
        scrollHeight: 20,
        clientHeight: 20,
        overflowX: "hidden",
        overflowY: "visible",
        textOverflow: "ellipsis",
        allowClip: false,
      },
    ]);
    expect(clipped).toHaveLength(1);
    expect(clipped[0]?.kind).toBe("clipped-text");
    expect(clipped[0]?.selector).toBe("span.clipped");

    const overlaps = evaluateElementOverlaps([
      { selector: ".btn", label: "button.save", rect: { x: 10, y: 10, width: 100, height: 32 } },
      { selector: ".btn", label: "button.cancel", rect: { x: 80, y: 14, width: 100, height: 32 } },
      { selector: ".btn", label: "button.help", rect: { x: 220, y: 10, width: 80, height: 32 } },
    ]);
    expect(overlaps).toHaveLength(1);
    expect(overlaps[0]?.kind).toBe("element-overlap");
    expect(overlaps[0]?.message).toContain("30x28px");

    const cssDiff = evaluateCssVarParity(
      { "--cmux-bg": "#121216", "--cmux-accent": "#ff0000" },
      { "--cmux-bg": "#121216", "--cmux-accent": "#007aff" },
    );
    expect(cssDiff).toHaveLength(1);
    expect(cssDiff[0]?.kind).toBe("css-var-mismatch");
    expect(cssDiff[0]?.selector).toBe(":root(--cmux-accent)");
  });

  test("summarizes 120Hz (8.33ms) and 60Hz (16.67ms) frame-budget deltas", () => {
    const stats = summarizeFrameDeltas([7.8, 8.1, 8.2, 8.3, 9.5, 18.4]);
    expect(stats.frameCount).toBe(6);
    expect(stats.frameDeltaP50Ms).toBe(8.2);
    expect(stats.frameDeltaMaxMs).toBe(18.4);
    expect(stats.framesOver8_33ms).toBe(2);
    expect(stats.framesOver16_67ms).toBe(1);
  });

  test("computes exact pixel-diff counts, bounding box, and handles dimension mismatches", () => {
    const base = makeSolidPng(64, 64, [20, 20, 24, 255]);
    const identical = diffPngBuffers(base, base);
    expect(identical.summary.changedPixels).toBe(0);
    expect(identical.summary.changedPercent).toBe(0);
    expect(identical.summary.diffBounds).toBeNull();
    expect(identical.summary.dimensionMismatch).toBe(false);

    const changed = makeSolidPng(64, 64, [20, 20, 24, 255], {
      x: 12,
      y: 20,
      w: 10,
      h: 8,
      rgba: [255, 64, 64, 255],
    });
    const diff = diffPngBuffers(base, changed, { includeDiffPng: true });
    expect(diff.summary.changedPixels).toBe(80);
    expect(diff.summary.totalPixels).toBe(4096);
    expect(diff.summary.diffBounds).toEqual({ x: 12, y: 20, width: 10, height: 8 });
    expect(diff.diffPngBuffer).toBeDefined();
    expect(diff.diffPngBuffer!.length).toBeGreaterThan(24);

    const resized = makeSolidPng(80, 64, [20, 20, 24, 255]);
    const mismatch = diffPngBuffers(base, resized);
    expect(mismatch.summary.dimensionMismatch).toBe(true);
    expect(mismatch.summary.changedPercent).toBe(100);
  });

  test("parses CLI commands and enforces Mac Playwright refusal", async () => {
    const parsedShot = parseCliArgs([
      "shot",
      "--url",
      "http://127.0.0.1:4210/gallery/",
      "--width",
      "1440",
      "--height",
      "900",
      "--scale",
      "2",
      "--theme",
      "tinted",
      "--selector",
      ".card",
      "--hit-test",
      ".toolbar",
      "--no-overlap",
      ".pill",
      "--css-var",
      "--bg",
      "--expect-css-var",
      "--bg=#111",
      "--hover",
      ".card",
      "--fail-on-violation",
      "--json",
    ]);
    expect(parsedShot.command).toBe("shot");
    if (parsedShot.command === "shot") {
      expect(parsedShot.json).toBe(true);
      expect(parsedShot.failOnViolation).toBe(true);
      expect(parsedShot.shot.width).toBe(1440);
      expect(parsedShot.shot.height).toBe(900);
      expect(parsedShot.shot.deviceScaleFactor).toBe(2);
      expect(parsedShot.shot.theme).toBe("tinted");
      expect(parsedShot.shot.selectors).toEqual([".card"]);
      expect(parsedShot.shot.hitTestSelectors).toEqual([".toolbar"]);
      expect(parsedShot.shot.noOverlapSelectors).toEqual([".pill"]);
      expect(parsedShot.shot.expectedCssVars).toEqual({ "--bg": "#111" });
      expect(parsedShot.shot.actions).toEqual([{ type: "hover", selector: ".card" }]);
    }

    const macExit = await runVisualProofCli(["start", "--foreground"], {}, "darwin");
    expect(macExit).toBe(2);
  });
});

test("a TCP daemon serves only CLI requests, never a web page or a rebound host", async () => {
  const { isCliRequest } = await import("../scripts/visual-proof/daemon");
  expect(isCliRequest({ headers: { host: "127.0.0.1:4100" } }, 4100)).toBe(true);
  expect(isCliRequest({ headers: { host: "localhost:4100" } }, 4100)).toBe(true);
  expect(isCliRequest({ headers: { host: "127.0.0.1:4100", origin: "https://evil.example" } }, 4100)).toBe(false);
  expect(isCliRequest({ headers: { host: "127.0.0.1:4100", "sec-fetch-site": "cross-site" } }, 4100)).toBe(false);
  expect(isCliRequest({ headers: { host: "evil.example:4100" } }, 4100)).toBe(false);
  expect(isCliRequest({ headers: { host: "127.0.0.1:9999" } }, 4100)).toBe(false);
  expect(isCliRequest({ headers: {} }, 4100)).toBe(false);
});

test("buildGalleryFrameUrl sets gallery/env.ts colorScheme for dark, light, and tinted themes", async () => {
  const { buildGalleryFrameUrl } = await import("../scripts/visual-proof/daemon");
  const lightUrl = new URL(
    buildGalleryFrameUrl(
      "http://127.0.0.1:4210",
      "agent-pane.thread-minimap",
      "src/agent-session/acpmux/threadMinimap/threadMinimap.gallery.ts",
      "light",
      "card-markdown",
    ),
  );
  expect(lightUrl.pathname).toBe("/gallery/frame.html");
  expect(lightUrl.searchParams.get("entry")).toBe("agent-pane.thread-minimap");
  expect(lightUrl.searchParams.get("variant")).toBe("card-markdown");
  expect(lightUrl.searchParams.get("colorScheme")).toBe("light");
  expect(lightUrl.searchParams.get("background")).toBeNull();

  const darkUrl = new URL(
    buildGalleryFrameUrl(
      "http://127.0.0.1:4210",
      "agent-pane.thread-minimap",
      "src/agent-session/acpmux/threadMinimap/threadMinimap.gallery.ts",
      "dark",
      "card-markdown",
    ),
  );
  expect(darkUrl.searchParams.get("colorScheme")).toBe("dark");
  expect(darkUrl.searchParams.get("background")).toBeNull();

  const tintedUrl = new URL(
    buildGalleryFrameUrl(
      "http://127.0.0.1:4210",
      "agent-pane.thread-minimap",
      "src/agent-session/acpmux/threadMinimap/threadMinimap.gallery.ts",
      "tinted",
    ),
  );
  expect(tintedUrl.searchParams.get("colorScheme")).toBe("dark");
  expect(tintedUrl.searchParams.get("background")).toBe("painting");
  expect(tintedUrl.searchParams.get("variant")).toBeNull();
});
