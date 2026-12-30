import { afterEach, describe, expect, test } from "bun:test";
import { JSDOM } from "jsdom";
import { previewDocument } from "../src/agent-session/acpmux/question/htmlPreviewModel";
import { sanitizeSVG } from "../src/icon-picker/svgSanitize";
import { githubHTML } from "../src/pages/github/githubHTML";
import { cleanSVG } from "../src/pages/markdown/diagrams";
import { htmlPreview } from "../src/pages/markdown/htmlPreview";
import { sharedDOMParser, sharedXMLSerializer } from "../src/ui/domParser";
import { compareLocale, resetCompareLocaleForTests } from "../src/ui/compareLocale";

const scope = globalThis as Record<string, unknown>;
const savedDOMParser = Object.getOwnPropertyDescriptor(globalThis, "DOMParser");
const savedXMLSerializer = Object.getOwnPropertyDescriptor(globalThis, "XMLSerializer");
const savedDocument = Object.getOwnPropertyDescriptor(globalThis, "document");

afterEach(() => {
  resetCompareLocaleForTests();
  if (savedDOMParser) Object.defineProperty(globalThis, "DOMParser", savedDOMParser);
  else delete scope.DOMParser;
  if (savedXMLSerializer) Object.defineProperty(globalThis, "XMLSerializer", savedXMLSerializer);
  else delete scope.XMLSerializer;
  if (savedDocument) Object.defineProperty(globalThis, "document", savedDocument);
  else delete scope.document;
});

describe("ui/domParser constructor-keyed singletons", () => {
  test("reuses one DOMParser and XMLSerializer across repeated sanitizer/preview calls and refreshes on constructor swap", () => {
    const dom = new JSDOM("<!doctype html><html><body></body></html>", { url: "http://localhost/" });
    let parserConstructs = 0;
    let serializerConstructs = 0;
    class CountingDOMParser extends dom.window.DOMParser {
      constructor() {
        super();
        parserConstructs += 1;
      }
    }
    class CountingXMLSerializer extends dom.window.XMLSerializer {
      constructor() {
        super();
        serializerConstructs += 1;
      }
    }
    Object.defineProperty(globalThis, "DOMParser", { value: CountingDOMParser, configurable: true, writable: true });
    Object.defineProperty(globalThis, "XMLSerializer", {
      value: CountingXMLSerializer,
      configurable: true,
      writable: true,
    });
    Object.defineProperty(globalThis, "document", { value: dom.window.document, configurable: true, writable: true });

    try {
      const p1 = sharedDOMParser();
      const p2 = sharedDOMParser();
      expect(p1).toBe(p2);
      const s1 = sharedXMLSerializer();
      const s2 = sharedXMLSerializer();
      expect(s1).toBe(s2);

      // Repeated calls across svgSanitize, githubHTML, htmlPreview, cleanSVG, and previewDocument reuse the same singletons.
      const svg = '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><path d="M0 0h16v16H0z"/></svg>';
      expect(sanitizeSVG(svg).ok).toBe(true);
      expect(sanitizeSVG(svg).ok).toBe(true);

      expect(githubHTML("<p>Hello <b>world</b></p>", () => {})).not.toBeNull();
      expect(htmlPreview("<p>Preview</p>", (src) => src)).not.toBeNull();

      const cleaned = cleanSVG(
        '<svg xmlns="http://www.w3.org/2000/svg"><a href=" \t java\nscript:alert(1)" onclick="bad()"><rect/></a></svg>',
      );
      const anchor = cleaned.querySelector("a")!;
      expect(anchor.getAttribute("href")).toBeNull();
      expect(anchor.getAttribute("onclick")).toBeNull();

      const docHtml = previewDocument('<a href="https://evil.test" onclick="x()" target="_blank">ok</a>', "");
      expect(docHtml).not.toContain("evil.test");
      expect(docHtml).not.toContain("onclick");
      expect(docHtml).not.toContain("target");

      expect(parserConstructs).toBe(1);
      expect(serializerConstructs).toBe(1);

      // Swapping global DOMParser constructor refreshes the singleton automatically.
      class SecondDOMParser extends dom.window.DOMParser {}
      Object.defineProperty(globalThis, "DOMParser", { value: SecondDOMParser, configurable: true, writable: true });
      expect(sharedDOMParser()).toBeInstanceOf(SecondDOMParser);
    } finally {
      dom.window.close();
    }
  });
});

describe("ui/intl compareLocale", () => {
  test("matches Intl.Collator ordering and handles equality fast path", () => {
    const oracle = new Intl.Collator();
    const words = ["alpha", "Alpha", "beta", "café", "cafe", "zebra", "10", "2", ""];
    for (const a of words) {
      expect(compareLocale(a, a)).toBe(0);
      for (const b of words) {
        expect(Math.sign(compareLocale(a, b))).toBe(Math.sign(oracle.compare(a, b)));
      }
    }
  });
});
