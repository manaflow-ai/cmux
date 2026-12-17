// The agent pane's bundle drops CSS: build-agent-pane-web.sh writes the page's one sheet (pane.css) from the
// sheets the dev server's entry imports (bundle.mjs --css-inputs, in import order). A sheet a
// component imports but the page leaves out ships no rules, so in the app the component renders
// unstyled while the dev server (which loads imports) looks right.
// That shipped New Tab's tools without their ghost-button geometry (cx-s6zvc), and the
// Harnesses, Replay and Add Project screens without theirs.
//
// The page is the built resource (CI builds the web bundles before this suite; locally run
// scripts/cmux-next/build-agent-pane-web.sh first).
import { describe, expect, setDefaultTimeout, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import postcss from "postcss";
import config from "../postcss.config.mjs";
import { snapshotCss } from "../scripts/agent-pane/snapshotCss.mjs";
import { withoutComments } from "../scripts/agent-pane/paneCssComments.mjs";

setDefaultTimeout(180_000);

const webviews = path.resolve(import.meta.dir, "..");
const page = path.resolve(
  webviews,
  "../Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/Resources/agent-pane/index.html",
);
/** The most the chat copy's sheet (pane-copy.css) may be: its 177.5 KB on 2026-11-28 and about a tenth more, well
 * under the 263 KB a tenth of the page sheet with its comments allowed. */
const COPY_SHEET_BUDGET_BYTES = 200_000;
/** The page's one sheet, linked beside it. */
const sheet = path.join(path.dirname(page), "pane.css");
const built = fs.existsSync(page);
if (!built && process.env.CI) throw new Error(`agent-pane-styles: ${page} is not built`);
if (!built) console.warn("agent-pane-styles: skipping (run scripts/cmux-next/build-agent-pane-web.sh)");

/** A source sheet as the page ships it: the build strips local `@import` lines (inlining the
 * imported sheet before it), runs gate-css.mjs over the joined sheets (the focus-ring gate, so
 * each `:focus-visible` carries it, the list-subject keys, then splitHasLists, so a selector list
 * with a `:has(...)` ships as one rule per selector, #59968), then drops comments and redundant
 * whitespace (scripts/agent-pane/paneCssComments.mjs). The plugins are the config's, as in
 * gate-css.mjs. */
const shipped = (file: string) =>
  withoutComments(
    postcss(config.plugins).process(fs.readFileSync(file, "utf8").replace(/^@import .*\n?/gm, ""), {
      from: undefined,
    }).css,
  );

/** Trailing spaces are stripped from the page, and a sheet's own @import lines (the page inlines
 * the imported sheet before it), so compare without them. */
const normalize = (css: string) =>
  css
    .replace(/^@import .*\n?/gm, "")
    .replace(/[ \t]+$/gm, "")
    .trim();

describe.skipIf(!built)("agent pane page", () => {
  test("ships the rules of every stylesheet the pane imports", () => {
    const work = fs.mkdtempSync(path.join(os.tmpdir(), "agent-pane-styles-"));
    try {
      const list = path.join(work, "sheets.txt");
      const bundle = spawnSync(
        "bun",
        [
          "scripts/agent-pane/bundle.mjs",
          "src/agent-session/acpmux/main.tsx",
          "src/agent-session/acpmux/shiki",
          path.join(work, "pane/pane.js"),
          "--split",
          "--css-inputs",
          list,
          "--css-inputs-only",
        ],
        { cwd: webviews, encoding: "utf8" },
      );
      expect(bundle.status, bundle.stderr).toBe(0);
      const sheets = fs.readFileSync(list, "utf8").split("\n").filter(Boolean);
      expect(sheets).toContain("src/ui/ghost.css");
      // Shared Button chrome must ship in the real pane, not only the gallery's ui.css.
      expect(sheets).toContain("src/ui/controls.css");
      const style = normalize(fs.readFileSync(sheet, "utf8"));
      const missing = sheets.filter((sheet) => !style.includes(normalize(shipped(path.join(webviews, sheet)))));
      expect(missing).toEqual([]);
    } finally {
      fs.rmSync(work, { recursive: true, force: true });
    }
  });

  // Each chat page of the renderer parsed its own copy of a 1.9 MB <style> and kept its text, and its
  // drawn copy parsed it once more: about 7 MB a chat page (bench/chat-pages-memory.bench.ts CSS=inline).
  // A linked file is parsed once a renderer and shared by every page that links it. The copy's own sheet
  // carries only the page's root rules, so it stays small (the size budget).
  test("links its sheet and the copy's, inlining only compact critical New Tab CSS", () => {
    const html = fs.readFileSync(page, "utf8");
    const inlineStyles = [...html.matchAll(/<style\b([^>]*)>([\s\S]*?)<\/style>/g)];
    expect(inlineStyles.length).toBe(1);
    expect(inlineStyles[0]![1]).toContain('id="cmux-nt-critical"');
    expect(Buffer.byteLength(inlineStyles[0]![2]!)).toBeLessThan(3_000);
    expect(html).toMatch(/style-src 'self' 'unsafe-inline'/);
    // Each linked by its content, so the page host lets Chromium keep it (cmux_page_path.h).
    const hash = (file: string) =>
      createHash("sha256")
        .update(fs.readFileSync(path.join(path.dirname(page), file)))
        .digest("hex")
        .slice(0, 16);
    expect(html).toContain(
      `<link rel="stylesheet" id="cmux-pane-styles" href="pane.css?h=${hash("pane.css")}" data-copy="pane-copy.css?h=${hash("pane-copy.css")}" />`,
    );
    const css = fs.readFileSync(sheet, "utf8");
    const copy = fs.readFileSync(path.join(path.dirname(page), "pane-copy.css"), "utf8");
    expect(copy).toBe(snapshotCss(css));
    // In bytes, not as a share of pane.css: the share was measured against a sheet with its source comments, and
    // paneCssComments.mjs now strips them (2.63 MB of sheet down to 1.74 MB, 2026-11-28) while the copy, minified
    // by esbuild either way, is byte for byte the same (177,514 bytes from either sheet). A tenth of the sheet
    // fell from 263 KB to 173 KB under an unchanged copy (cmux#64758's base red). A whole rewritten copy of the
    // sheet, what this guards against, was 1.9 MB.
    expect(Buffer.byteLength(copy)).toBeLessThan(COPY_SHEET_BUDGET_BYTES);
    expect(copy.length).toBeLessThan(css.length / 5);
  });

  // A WebKit pane reloaded onto other web kept the pane.js it had cached under the same name and ran it under
  // the new document: it imported chunks the new web does not have, and New Tab drew blank (cmux#64758). The
  // script is named by its content, as the sheets are, in both places the page names it.
  test("names its script by its content", () => {
    const html = fs.readFileSync(page, "utf8");
    const hash = createHash("sha256")
      .update(fs.readFileSync(path.join(path.dirname(page), "pane.js")))
      .digest("hex")
      .slice(0, 16);
    const bootHash = createHash("sha256")
      .update(fs.readFileSync(path.join(path.dirname(page), "nt-boot.js")))
      .digest("hex")
      .slice(0, 16);
    expect(html).toContain(`<link rel="preload" as="script" href="pane.js?h=${hash}" />`);
    expect(html).toContain(`<script defer src="pane.js?h=${hash}"></script>`);
    expect(html).toContain(`<script src="nt-boot.js?h=${bootHash}"></script>`);
    expect(html).not.toMatch(/["']pane\.js["']/);
  });

  // Source comments were a third of the sheet (638 KB of 1.96 MB), tokenized by every renderer before
  // the page's first style pass. Only a `/*!` notice (Tailwind's license) stays.
  test("ships no source comments", () => {
    const css = fs.readFileSync(sheet, "utf8");
    const comments: string[] = [];
    postcss.parse(css).walkComments((comment) => {
      if (!comment.text.startsWith("!")) comments.push(comment.text.slice(0, 60));
    });
    expect(comments).toEqual([]);
    expect(css).toContain("/*! tailwindcss");
  });

  // A sheet's own @import never loads in the page: mid-stylesheet the browser drops it (the page's
  // sheets are joined into one pane.css). changes.css imported git.css that way, so the changes view's
  // Commit, Push and commit form shipped unstyled.
  test("inlines what its sheets @import, and carries no @import of its own", () => {
    const style = normalize(fs.readFileSync(sheet, "utf8"));
    expect(style.match(/^@import .*$/gm) ?? []).toEqual([]);
    const git = normalize(shipped(path.join(webviews, "src/agent-session/acpmux/changes/git.css")));
    expect(style.includes(git)).toBe(true);
  });
});
