import { describe, expect, test } from "bun:test";
import { gunzipSync } from "node:zlib";
import {
  AUTO_COMPRESS_THRESHOLD_BYTES,
  DEFAULT_MAX_HTML_BYTES,
  assembleCardHtml,
  buildGalleryCard,
  detectGalleryHost,
  discoverGalleryEntries,
  parseRenderCardArgs,
} from "../scripts/gallery/render-card";
import {
  buildCaptureScript,
  extractCapturedFrames,
  extractSavedImagePaths,
  parseViewport,
} from "../scripts/gallery/capture-card";

describe("gallery render-card CLI and HTML assembler", () => {
  test("parseRenderCardArgs parses entry/variant shorthand and flags", () => {
    const opts = parseRenderCardArgs([
      "pages.changelog.go-back/footer-open-scrolling",
      "--scheme",
      "light",
      "--width",
      "380",
      "--bare",
      "--out",
      "/tmp/card.html",
      "--json",
    ]);
    expect(opts.entry).toBe("pages.changelog.go-back");
    expect(opts.variant).toBe("footer-open-scrolling");
    expect(opts.scheme).toBe("light");
    expect(opts.width).toBe("380");
    expect(opts.bare).toBe(true);
    expect(opts.out).toBe("/tmp/card.html");
    expect(opts.json).toBe(true);
    expect(opts.compress).toBe("auto");
  });

  test("parseRenderCardArgs prefers explicit --variant over slash shorthand", () => {
    const opts = parseRenderCardArgs(["pages.changelog.go-back/footer", "--variant", "footer-open"]);
    expect(opts.entry).toBe("pages.changelog.go-back");
    expect(opts.variant).toBe("footer-open");
  });

  test("parseRenderCardArgs rejects invalid scheme or missing entry", () => {
    expect(() => parseRenderCardArgs([])).toThrow(/Missing gallery entry/);
    expect(() => parseRenderCardArgs(["pages.changelog.go-back", "--scheme", "sepia"])).toThrow(/--scheme/);
  });

  test("detectGalleryHost recognizes typed entry helpers and explicit hosts", () => {
    expect(detectGalleryHost('export default componentEntry<Props>({ id: "x" })')).toBe("component");
    expect(detectGalleryHost('export default changelogPageEntry({ id: "x" })')).toBe("changelog-page");
    expect(detectGalleryHost('export default agentPaneEntry({ id: "x" })')).toBe("agent-pane");
    expect(detectGalleryHost('export default nativeEntry({ id: "x" })')).toBe("native");
    expect(detectGalleryHost('export default { id: "x", host: "settings-page", variants: {} }')).toBe("settings-page");
  });

  test("assembleCardHtml produces self-contained offline HTML and escapes closing tags", () => {
    const { html, compressed, bytes, rawBytes } = assembleCardHtml({
      title: 'Go Back <script>"x"</script>',
      css: '.a::after{content:"</style>"}',
      js: 'console.log("</script><!--hi-->");',
      compress: "never",
    });
    expect(compressed).toBe(false);
    expect(bytes).toBe(rawBytes);
    expect(html).toStartWith("<!doctype html>");
    expect(html).toContain("<title>Go Back &lt;script&gt;&quot;x&quot;&lt;/script&gt;</title>");
    expect(html).toContain("<\\/script");
    expect(html).toContain("<\\/style");
    expect(html).not.toMatch(/<script[^>]+src=/i);
    expect(html).not.toMatch(/<link[^>]+href=/i);
  });

  test("assembleCardHtml auto-compresses large JS with DecompressionStream gzip round-trip", () => {
    const bigJs = `window.__big = ${JSON.stringify("alpha beta gamma delta ".repeat(30_000))};`;
    expect(Buffer.byteLength(bigJs, "utf8")).toBeGreaterThan(AUTO_COMPRESS_THRESHOLD_BYTES);
    const { html, compressed, bytes, rawBytes } = assembleCardHtml({
      title: "Big Card",
      css: ".card{color:inherit}",
      js: bigJs,
      compress: "auto",
    });
    expect(compressed).toBe(true);
    expect(bytes).toBeLessThan(rawBytes);
    expect(html).toContain('new DecompressionStream("gzip")');
    const b64 = /atob\("([^"]+)"\)/.exec(html)?.[1];
    expect(b64).toBeTruthy();
    const restored = JSON.parse(gunzipSync(Buffer.from(b64!, "base64")).toString("utf8")) as {
      css: string;
      js: string;
    };
    expect(restored.js).toBe(bigJs);
    expect(restored.css).toBe(".card{color:inherit}");
  });

  test("assembleCardHtml enforces maxBytes cap", () => {
    expect(() =>
      assembleCardHtml({
        title: "Too Big",
        css: "",
        js: "x".repeat(400),
        compress: "never",
        maxBytes: 120,
      }),
    ).toThrow(/exceeds --max-bytes/);
  });

  test("parseRenderCardArgs supports pairing, discovery, and screenshot/video capture flags", () => {
    const paired = parseRenderCardArgs([
      "annotations.overlay",
      "--pair-variants",
      "markers,editor-new",
      "--labels",
      "Before,After",
      "--screenshot",
      "/tmp/a.png",
      "--video",
      "/tmp/a.mp4",
      "--viewport",
      "960x480",
      "--fps",
      "12",
    ]);
    expect(paired.pairVariants).toEqual(["markers", "editor-new"]);
    expect(paired.labels).toEqual(["Before", "After"]);
    expect(paired.screenshot).toBe("/tmp/a.png");
    expect(paired.video).toBe("/tmp/a.mp4");
    expect(paired.viewport).toEqual({ width: 960, height: 480 });
    expect(paired.fps).toBe(12);

    const schemes = parseRenderCardArgs(["annotations.overlay/editor-new", "--pair-schemes"]);
    expect(schemes.pairSchemes).toBe(true);
    expect(() =>
      parseRenderCardArgs(["annotations.overlay", "--pair-schemes", "--pair-variants", "markers,editor-new"]),
    ).toThrow(/not both/);

    const discovery = parseRenderCardArgs(["--for", "webviews/src/annotations/AnnotationOverlay.tsx", "--json"]);
    expect(discovery.forFiles).toEqual(["webviews/src/annotations/AnnotationOverlay.tsx"]);
    expect(discovery.json).toBe(true);
  });

  test("discoverGalleryEntries matches edited source files against entry covers", () => {
    const matches = discoverGalleryEntries(["webviews/src/annotations/AnnotationOverlay.tsx"]);
    expect(matches.some((entry) => entry.id === "annotations.overlay")).toBe(true);
    const all = discoverGalleryEntries();
    expect(all.length).toBeGreaterThan(20);
  }, 30_000);

  test("capture-card helpers parse viewports, extract screenshot paths, and build capture scripts", () => {
    expect(parseViewport("800x450")).toEqual({ width: 800, height: 450 });
    expect(() => parseViewport("bad")).toThrow(/WxH/);
    expect(extractSavedImagePaths("[Image 720x420 png: /tmp/a.png]\n[Image 720x420 png: /tmp/b.png]\n")).toEqual([
      "/tmp/a.png",
      "/tmp/b.png",
    ]);
    expect(extractCapturedFrames('CMUX_CARD_FRAMES {"dir":"/tmp/d","frames":["/tmp/d/frame-0001.png"]}\n')).toEqual({
      dir: "/tmp/d",
      frames: ["/tmp/d/frame-0001.png"],
    });
    const script = buildCaptureScript({
      url: "http://127.0.0.1:4321/card.html",
      viewport: { width: 720, height: 420 },
      wantVideo: true,
    });
    expect(script).toContain("http://127.0.0.1:4321/card.html");
    expect(script).toContain('dataset.galleryCardReady === "1"');
    expect(script).toContain("screenshot(tab, { path: out })");
  });

  test("buildGalleryCard bundles a paired Dark/Light interactive card under 1 MiB", async () => {
    const result = await buildGalleryCard(parseRenderCardArgs(["pages.changelog.go-back", "--pair-schemes"]));
    expect(result.paired).toEqual({ kind: "schemes", labels: ["Dark", "Light"] });
    expect(result.bytes).toBeLessThanOrEqual(DEFAULT_MAX_HTML_BYTES);
    expect(result.html).toStartWith("<!doctype html>");
  }, 60_000);

  test("buildGalleryCard bundles a real component entry into a self-contained offline card under 1 MiB", async () => {
    const result = await buildGalleryCard(parseRenderCardArgs(["pages.changelog.go-back/footer-open"]));
    expect(result.entry).toBe("pages.changelog.go-back");
    expect(result.variant).toBe("footer-open");
    expect(result.host).toBe("component");
    expect(result.title).toContain("Go back to an earlier build");
    expect(result.bytes).toBeGreaterThan(20_000);
    expect(result.bytes).toBeLessThanOrEqual(DEFAULT_MAX_HTML_BYTES);
    expect(result.html).toStartWith("<!doctype html>");
    expect(result.html).not.toMatch(/<script[^>]+src=/i);
    expect(result.html).not.toMatch(/<link[^>]+href=/i);
  }, 60_000);
});
