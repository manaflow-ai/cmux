// pack-pages.mjs (CMUX-570, app size): pages outside --keep get their entry moved into __shared and
// every script no kept page imports statically is stored raw-deflated; what Home's first paint loads stays as it was.
import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";
import { inflateRawSync } from "node:zlib";
import { moveEntry, PACKED_SUFFIX, packPages, packPagesAsync } from "../scripts/pages/pack-pages.mjs";

const BIG = "x".repeat(4096);
const CSS = `.banner { background-image: url("data:image/svg+xml,${BIG}"); }`;
const SHARED_STYLE = '<link rel="stylesheet" href="../__shared/page-base.css" />';

function tree() {
  const out = mkdtempSync(path.join(tmpdir(), "pack-pages-"));
  const file = (name: string, text: string) => {
    mkdirSync(path.dirname(path.join(out, name)), { recursive: true });
    writeFileSync(path.join(out, name), text);
  };
  const html = () => `<!doctype html>
<link rel="modulepreload" href="../__shared/chunk-common.js">
${SHARED_STYLE}
<style>
${CSS}
</style>
<script type="module">import "./app.js";</script>`;
  file("home/index.html", html());
  file("home/app.js", `import "../__shared/chunk-common.js"; import("../__shared/chunk-lazy.js"); // ${BIG}`);
  file("settings/index.html", html());
  file("settings/app.js", `import "../__shared/chunk-common.js"; import "../__shared/chunk-settings.js"; // ${BIG}`);
  file("__shared/chunk-common.js", `export const common = 1; // ${BIG}`);
  file("__shared/chunk-lazy.js", `export const lazy = 1; // ${BIG}`);
  file("__shared/chunk-settings.js", `export const settings = 1; // ${BIG}`);
  file("__shared/tiny.js", "1");
  const output = (imports: string[], dynamic: string[] = []) => ({
    imports: [
      ...imports.map((item) => ({ path: path.join(out, item), kind: "import-statement" })),
      ...dynamic.map((item) => ({ path: path.join(out, item), kind: "dynamic-import" })),
    ],
  });
  const metafile = {
    outputs: {
      [path.join(out, "home/app.js")]: output(["__shared/chunk-common.js"], ["__shared/chunk-lazy.js"]),
      [path.join(out, "settings/app.js")]: output(["__shared/chunk-common.js", "__shared/chunk-settings.js"]),
      [path.join(out, "__shared/chunk-common.js")]: output([]),
      [path.join(out, "__shared/chunk-lazy.js")]: output([]),
      [path.join(out, "__shared/chunk-settings.js")]: output([]),
      [path.join(out, "__shared/tiny.js")]: output([]),
    },
  };
  return { out, metafile };
}

describe("pack-pages", () => {
  test("packs what only other pages or Home's dynamic imports load and keeps what Home imports statically", () => {
    const { out, metafile } = tree();
    const settingsEntry = readFileSync(path.join(out, "settings/app.js"));
    const homeDocument = readFileSync(path.join(out, "home/index.html"));
    const result = packPages({ outdir: out, metafile, keep: ["home"], pages: ["home", "settings"] });
    expect(result.moved).toBe(1);
    expect(result.files).toBe(3);
    expect(result.stored).toBeLessThan(result.raw);

    // Home: untouched, and what it imports statically stays plain; its lazy chunk is packed.
    expect(readFileSync(path.join(out, "home/index.html")).equals(homeDocument)).toBe(true);
    expect(existsSync(path.join(out, "__shared/page-home.css" + PACKED_SUFFIX))).toBe(false);
    for (const name of ["home/app.js", "__shared/chunk-common.js"]) {
      expect(existsSync(path.join(out, name))).toBe(true);
    }
    expect(existsSync(path.join(out, "__shared/chunk-lazy.js"))).toBe(false);
    expect(existsSync(path.join(out, "__shared/chunk-lazy.js" + PACKED_SUFFIX))).toBe(true);
    // Settings: its document imports its entry from __shared, which is packed with its own chunk.
    expect(readFileSync(path.join(out, "settings/index.html"), "utf8")).toContain(
      'import "../__shared/page-settings.js";',
    );
    expect(existsSync(path.join(out, "settings/app.js"))).toBe(false);
    const packed = path.join(out, "__shared/page-settings.js" + PACKED_SUFFIX);
    expect(inflateRawSync(readFileSync(packed)).equals(settingsEntry)).toBe(true);
    expect(existsSync(path.join(out, "__shared/chunk-settings.js" + PACKED_SUFFIX))).toBe(true);
    // A file deflate cannot shrink stays plain.
    expect(existsSync(path.join(out, "__shared/tiny.js"))).toBe(true);
  });

  test("stores cold inline CSS byte-for-byte and preserves stylesheet order", () => {
    const { out, metafile } = tree();
    const result = packPages({ outdir: out, metafile, keep: ["home"], pages: ["home", "settings"] });
    const packed = readFileSync(path.join(out, "__shared/page-settings.css" + PACKED_SUFFIX));
    const link = '<link rel="stylesheet" href="../__shared/page-settings.css" />';
    const html = readFileSync(path.join(out, "settings/index.html"), "utf8");
    expect(inflateRawSync(packed).toString()).toBe(CSS);
    expect(html).toContain(`${SHARED_STYLE}\n${link}`);
    expect(html).not.toContain("<style>");
    expect(result.styleBytesSaved).toBe(Buffer.byteLength(`<style>\n${CSS}\n</style>`) - link.length - packed.length);
  });

  test.each([
    ".a{display:block}",
    `.a { background: url(./${BIG}.png); }`,
    `.a { background: image-set("./${BIG}.png" 1x); }`,
    `@import "./${BIG}.css";`,
    `@charset "utf-8"; .a { color: red; } /* ${BIG} */`,
  ])("keeps CSS inline when moving it would cost bytes or change a URL", (css) => {
    const { out, metafile } = tree();
    const file = path.join(out, "settings/index.html");
    writeFileSync(file, readFileSync(file, "utf8").replace(CSS, css));
    const result = packPages({ outdir: out, metafile, keep: ["home"], pages: ["home", "settings"] });
    expect(readFileSync(file, "utf8")).toContain(`<style>\n${css}\n</style>`);
    expect(result.styleBytesSaved).toBe(0);
    expect(existsSync(path.join(out, "__shared/page-settings.css" + PACKED_SUFFIX))).toBe(false);
  });

  test("refuses an entry that resolves a file beside itself", () => {
    const { out } = tree();
    writeFileSync(path.join(out, "settings/app.js"), 'import "./worker.js";');
    expect(() => moveEntry(out, "settings")).toThrow(/beside itself/);
    writeFileSync(path.join(out, "settings/app.js"), "new URL('x', import.meta.url);");
    expect(() => moveEntry(out, "settings")).toThrow(/beside itself/);
  });

  test("refuses a document that does not import its entry exactly once", () => {
    const { out } = tree();
    writeFileSync(path.join(out, "settings/index.html"), "<!doctype html>");
    expect(() => moveEntry(out, "settings")).toThrow(/exactly once/);
  });

  test("refuses a kept page the metafile does not know", () => {
    const { out, metafile } = tree();
    expect(() => packPages({ outdir: out, metafile, keep: ["home", "nope"], pages: ["home"] })).toThrow(
      /kept page nope/,
    );
  });

  test("packPagesAsync matches packPages byte-for-byte across scripts, inline CSS, and documents", async () => {
    const syncTree = tree();
    const asyncTree = tree();
    const syncResult = packPages({
      outdir: syncTree.out,
      metafile: syncTree.metafile,
      keep: ["home"],
      pages: ["home", "settings"],
    });
    const asyncResult = await packPagesAsync({
      outdir: asyncTree.out,
      metafile: asyncTree.metafile,
      keep: ["home"],
      pages: ["home", "settings"],
      concurrency: 4,
    });
    expect(asyncResult).toEqual(syncResult);
    const snapshot = (root: string) => {
      const files: Record<string, Buffer> = {};
      const walk = (dir: string) => {
        for (const entry of readdirSync(dir, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))) {
          const full = path.join(dir, entry.name);
          if (entry.isDirectory()) walk(full);
          else files[path.relative(root, full)] = readFileSync(full);
        }
      };
      walk(root);
      return files;
    };
    expect(snapshot(asyncTree.out)).toEqual(snapshot(syncTree.out));
  });
});
