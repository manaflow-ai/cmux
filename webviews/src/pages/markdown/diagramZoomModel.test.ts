import { afterEach, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import {
  DIAGRAM_FIT,
  DIAGRAM_MAX_SCALE,
  DIAGRAM_MIN_SCALE,
  parseViewBoxSize,
  prepareDiagramSvg,
  zoomDiagramAbout,
} from "./diagramZoomModel";

let dom: JSDOM | undefined;

afterEach(() => {
  dom?.window.close();
  dom = undefined;
});

test("zoomDiagramAbout clamps scale, anchors the pointer, and re-centers at 1x", () => {
  const zoomed = zoomDiagramAbout(DIAGRAM_FIT, 2, { x: 100, y: -50 });
  expect(zoomed).toEqual({ scale: 2, x: -100, y: 50 });

  const clampedMax = zoomDiagramAbout(zoomed, 99, { x: 0, y: 0 });
  expect(clampedMax.scale).toBe(DIAGRAM_MAX_SCALE);

  const reset = zoomDiagramAbout(zoomed, 0.25, { x: 100, y: -50 });
  expect(reset).toEqual(DIAGRAM_FIT);
  expect(reset.scale).toBe(DIAGRAM_MIN_SCALE);
});

test("parseViewBoxSize handles space and comma separators and rejects invalid boxes", () => {
  expect(parseViewBoxSize("0 0 800 320")).toEqual({ width: 800, height: 320 });
  expect(parseViewBoxSize("-10, -20, 640.5, 240.25")).toEqual({ width: 640.5, height: 240.25 });
  expect(parseViewBoxSize("0 0 0 100")).toBeNull();
  expect(parseViewBoxSize("bad")).toBeNull();
  expect(parseViewBoxSize(null)).toBeNull();
});

test("prepareDiagramSvg deduplicates ids, rewrites url/# and style selectors, and normalizes viewBox size", () => {
  dom = new JSDOM(
    `<!doctype html><body>
      <svg id="cmux-mermaid-1" width="100%" style="max-width: 480px; width: 100%;" viewBox="0 0 920 360">
        <style>#cmux-mermaid-1 .node { fill: url(#grad1); } #cmux-mermaid-10 { opacity: 0.5; }</style>
        <defs>
          <marker id="arrow"><path d="M0,0 L4,2 L0,4 Z"/></marker>
          <linearGradient id="grad1"></linearGradient>
        </defs>
        <path marker-end="url(#arrow)" fill="url('#grad1')" />
        <use href="#arrow" />
      </svg>
    </body>`,
  );
  const original = dom.window.document.querySelector("svg") as unknown as SVGSVGElement;
  const clone = prepareDiagramSvg(original, "dv-7-");

  // Original is untouched.
  expect(original.getAttribute("id")).toBe("cmux-mermaid-1");
  expect(original.getAttribute("width")).toBe("100%");

  // Clone ids and references are prefixed without colliding with longer prefixes.
  expect(clone.getAttribute("id")).toBe("dv-7-cmux-mermaid-1");
  expect(clone.querySelector("marker")?.getAttribute("id")).toBe("dv-7-arrow");
  expect(clone.querySelector("path[marker-end]")?.getAttribute("marker-end")).toBe("url(#dv-7-arrow)");
  expect(clone.querySelector("path[marker-end]")?.getAttribute("fill")).toBe("url('#dv-7-grad1')");
  expect(clone.querySelector("use")?.getAttribute("href")).toBe("#dv-7-arrow");

  const styleText = clone.querySelector("style")?.textContent ?? "";
  expect(styleText).toContain("#dv-7-cmux-mermaid-1 .node");
  expect(styleText).toContain("url(#dv-7-grad1)");
  expect(styleText).toContain("#cmux-mermaid-10 {");

  // Dimensions normalized from viewBox and cramped inline sizing removed.
  expect(clone.getAttribute("width")).toBe("920");
  expect(clone.getAttribute("height")).toBe("360");
  expect(clone.style.maxWidth).toBe("");
  expect(clone.style.width).toBe("");
});

test("prepareDiagramSvg falls back cleanly when an SVG id contains non-word characters", () => {
  const dom = new JSDOM(
    `<body>
      <svg id="node" viewBox="0 0 100 50">
        <defs><g id="node.a" /></defs>
        <style>#node.cls { fill: #ffffff; } #node.a { stroke: red; } #node-other { opacity: 1; }</style>
      </svg>
    </body>`,
  );
  const original = dom.window.document.querySelector("svg") as unknown as SVGSVGElement;
  const clone = prepareDiagramSvg(original, "dv-9-");
  const styleText = clone.querySelector("style")?.textContent ?? "";
  expect(styleText).toContain("#dv-9-node.cls { fill: #ffffff; }");
  expect(styleText).toContain("#dv-9-node.a { stroke: red; }");
  expect(styleText).toContain("#node-other { opacity: 1; }");
});
