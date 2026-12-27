// Agent pane's split JS bundle must not leave stray `.css` or `.css.map` files under `chunks/`.
// Every stylesheet the pane imports is concatenated into `pane.css` by `build-agent-pane-web.sh`
// via `--css-inputs`, so any `.css` written beside lazy JS chunks is dead weight in the app bundle.
import { describe, expect, test } from "bun:test";
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import path from "node:path";

const webviewsDir = path.resolve(import.meta.dir, "..");

describe("agent-pane/bundle.mjs stray chunk CSS", () => {
  test("drops emitted .css and .css.map outputs for split chunks and omits them from metafile", () => {
    const dir = mkdtempSync(path.join(tmpdir(), "cmux-agent-pane-stray-css-"));
    try {
      writeFileSync(path.join(dir, "lazy.css"), ".lazy-panel { color: red; }\n");
      writeFileSync(path.join(dir, "lazy.ts"), 'import "./lazy.css";\nexport const label = "lazy";\n');
      writeFileSync(path.join(dir, "entry.ts"), 'export async function load() { return import("./lazy.ts"); }\n');

      const outJs = path.join(dir, "out", "pane.js");
      const cssInputs = path.join(dir, "css-inputs.txt");
      const metafile = path.join(dir, "metafile.json");
      const frameSites = path.join(dir, "out", "chunks", "frame-sites.js");

      const proc = Bun.spawnSync(
        [
          "bun",
          "scripts/agent-pane/bundle.mjs",
          path.join(dir, "entry.ts"),
          "-",
          outJs,
          "--split",
          "--classic",
          "--css-inputs",
          cssInputs,
          "--frame-sites",
          frameSites,
          "--metafile",
          metafile,
        ],
        { cwd: webviewsDir, stdout: "pipe", stderr: "pipe" },
      );
      expect(proc.exitCode).toBe(0);

      const outDir = path.dirname(outJs);
      const rootFiles = readdirSync(outDir);
      const chunkFiles = readdirSync(path.join(outDir, "chunks"));
      expect(rootFiles.filter((f) => f.endsWith(".css") || f.endsWith(".css.map"))).toEqual([]);
      expect(chunkFiles.filter((f) => f.endsWith(".css") || f.endsWith(".css.map"))).toEqual([]);

      const meta = JSON.parse(readFileSync(metafile, "utf8")) as { outputs: Record<string, unknown> };
      const metaCss = Object.keys(meta.outputs).filter((f) => f.endsWith(".css") || f.endsWith(".css.map"));
      expect(metaCss).toEqual([]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
