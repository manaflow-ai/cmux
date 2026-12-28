import { describe, expect, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { createJsonParsePlugin } from "../scripts/agent-pane/jsonParsePlugin.mjs";
import { packedIconsPlugin, packIconsJsonModule } from "../scripts/pages/packedIconsPlugin.mjs";
import { unpackJson } from "../src/shiki-packed/unpackJson";

const ICONS_JSON_PATH = resolve(import.meta.dir, "../src/agent-session/acpmux/icons/cmuxIcons.json");

describe("packedIconsPlugin", () => {
  test("deflates cmuxIcons.json and inflates back identically", () => {
    const raw = readFileSync(ICONS_JSON_PATH, "utf8");
    const expected = JSON.parse(raw);
    const out = packIconsJsonModule(raw, ICONS_JSON_PATH);
    const match = out.match(/export default unpackJson\(("[A-Za-z0-9+/=]+")\);/);
    expect(match).not.toBeNull();
    expect(out.length).toBeLessThan(raw.length / 4);
    expect(unpackJson(JSON.parse(match![1]))).toEqual(expected);
  });

  test("rejects malformed or non-icon-pack JSON", () => {
    expect(() => packIconsJsonModule("[]", "bad.json")).toThrow(/does not hold an icon pack object/);
    expect(() => packIconsJsonModule("{not json", "bad.json")).toThrow();
  });

  test("esbuild pages bundle produces identical default export and shrinks chunk > 300 KiB", async () => {
    const { build } = await import("esbuild");
    const outdir = mkdtempSync(join(tmpdir(), "packed-icons-esbuild-"));
    try {
      const result = await build({
        stdin: {
          contents: 'export { default } from "./src/agent-session/acpmux/icons/cmuxIcons.json";',
          resolveDir: resolve(import.meta.dir, ".."),
          sourcefile: "entry.js",
        },
        bundle: true,
        splitting: true,
        format: "esm",
        platform: "browser",
        minify: true,
        outdir,
        entryNames: "entry",
        chunkNames: "__shared/[name]-[hash]",
        metafile: true,
        plugins: [packedIconsPlugin, createJsonParsePlugin({ settingsPageOnly: true })],
        logLevel: "silent",
      });
      const totalBytes = Object.values(result.metafile.outputs).reduce((sum, item) => sum + item.bytes, 0);
      const rawBytes = readFileSync(ICONS_JSON_PATH).length;
      expect(rawBytes - totalBytes).toBeGreaterThan(300 * 1024);
      const mod = await import(join(outdir, "entry.js"));
      expect(mod.default).toEqual(JSON.parse(readFileSync(ICONS_JSON_PATH, "utf8")));
    } finally {
      rmSync(outdir, { recursive: true, force: true });
    }
  }, 60_000);
});
