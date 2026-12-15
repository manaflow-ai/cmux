import { describe, expect, test } from "bun:test";
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { gunzipSync } from "node:zlib";
import {
  AUTO_COMPRESS_THRESHOLD_BYTES,
  DEFAULT_MAX_HTML_BYTES,
  assembleCardHtml,
  buildGalleryCard,
  detectGalleryHost,
  parseRenderCardArgs,
  resolveHostModulePath,
  snapshotLook,
  readCardSourceState,
} from "../scripts/gallery/render-card";

describe("gallery render-card CLI and HTML assembler", () => {
  test("snapshot applies exported appearance before filtering settings for the pane", () => {
    const look = {
      id: "test",
      title: "Test",
      note: "",
      source: "test",
      setupDir: "/private/setup",
      settings: {
        "appearance.appTheme": "followTerminal",
        "appearance.theme": "light:Day,dark:Night",
        "appearance.accent": "blue",
        "appearance.surfaces.agentPane.color": "#123456",
        "agentPane.composerLook": "auto",
        "unrelated.setting": "private",
      },
      schemes: { light: {}, dark: { theme: "File", accent: "theme", surfaces: { sidebar: "#abcdef" } } },
    };
    const preview = snapshotLook(look);
    expect(preview.schemes.light).toMatchObject({ theme: "Day", accent: "blue" });
    expect(preview.schemes.dark).toMatchObject({ theme: "File", accent: "theme", surfaces: { agentPane: "#123456" } });
    expect(preview.settings).toEqual({ "agentPane.composerLook": "auto" });
    expect(preview.setupDir).toBeUndefined();
    look.settings["appearance.appTheme"] = "light:Paper,dark:Ink";
    expect(snapshotLook(look).schemes.dark.theme).toBe("Ink");
  });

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

  test("setup data is restricted to still previews, never included in an interactive card", () => {
    const args = ["agent-pane.streaming-thought/gemini", "--setup", "my-look"];
    expect(() => parseRenderCardArgs(args)).toThrow(/requires --snapshot/);
    expect(() => parseRenderCardArgs(["agent-pane.streaming-thought", "--setup", "--snapshot"])).toThrow(/directory/);
    expect(parseRenderCardArgs([...args, "--snapshot"])).toMatchObject({
      bare: true,
      snapshot: true,
      setup: "my-look",
      variant: "gemini",
      maxBytes: DEFAULT_MAX_HTML_BYTES,
    });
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

  test("source provenance distinguishes unavailable, clean and dirty Git checkouts", () => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), "gallery-card-provenance-"));
    const git = (...args: string[]) =>
      execFileSync("git", ["-C", dir, ...args], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] });
    try {
      expect(readCardSourceState(dir)).toEqual({ head: null, worktreeAtStart: "unknown" });
      git("init", "-q");
      fs.writeFileSync(path.join(dir, "fixture.txt"), "first");
      git("add", "fixture.txt");
      git(
        "-c",
        "user.name=Gallery Test",
        "-c",
        "user.email=gallery@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "commit",
        "-qm",
        "fixture",
      );
      const head = git("rev-parse", "HEAD").trim();
      expect(readCardSourceState(dir)).toEqual({ head, worktreeAtStart: "clean" });

      fs.writeFileSync(path.join(dir, "fixture.txt"), "second");
      expect(readCardSourceState(dir)).toEqual({ head, worktreeAtStart: "dirty" });
      git("restore", "fixture.txt");
      fs.writeFileSync(path.join(dir, "new-fixture.txt"), "untracked");
      expect(readCardSourceState(dir)).toEqual({ head, worktreeAtStart: "dirty" });
    } finally {
      fs.rmSync(dir, { recursive: true, force: true });
    }
  });

  test("buildGalleryCard bundles a real component entry into a self-contained offline card under 1 MiB", async () => {
    const result = await buildGalleryCard(parseRenderCardArgs(["pages.changelog.go-back/footer-open"]));
    expect(result.entry).toBe("pages.changelog.go-back");
    expect(result.variant).toBe("footer-open");
    expect(result.host).toBe("component");
    expect(result.sha256).toBe(createHash("sha256").update(result.html, "utf8").digest("hex"));
    expect(result.source.entryPath).toBe("src/pages/changelog/goBack.gallery.tsx");
    const fixture = fs.readFileSync(new URL("../src/pages/changelog/goBack.gallery.tsx", import.meta.url), "utf8");
    expect(result.source.entrySha256).toBe(createHash("sha256").update(fixture, "utf8").digest("hex"));
    expect(result.presentation.requestedLocale).toBe("en");
    expect(result.presentation.requestedScheme).toBe("auto");
    expect(result.presentation.width).toBeNull();
    expect(result.title).toContain("Go back to an earlier build");
    expect(result.bytes).toBeGreaterThan(20_000);
    expect(result.bytes).toBeLessThanOrEqual(DEFAULT_MAX_HTML_BYTES);
    expect(result.html).toStartWith("<!doctype html>");
    expect(result.html).not.toMatch(/<script[^>]+src=/i);
    expect(result.html).not.toMatch(/<link[^>]+href=/i);
  }, 30_000);

  test("resolveHostModulePath resolves every non-component host module inside webviews/src", () => {
    expect(resolveHostModulePath("component")).toBeNull();
    const hosts = [
      "agent-pane",
      "settings-page",
      "passwords-page",
      "history-page",
      "keybindings-page",
      "icon-picker-page",
      "markdown-page",
      "diff-page",
      "apps-page",
      "cloud-page",
      "editor-page",
      "changelog-page",
    ] as const;
    for (const host of hosts) {
      const resolved = resolveHostModulePath(host);
      expect(resolved).toBeTruthy();
      expect(fs.existsSync(`${resolved}.ts`) || fs.existsSync(`${resolved}.tsx`)).toBe(true);
    }
  });
});
