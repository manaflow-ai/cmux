import { mkdirSync, rmSync } from "node:fs";
import { resolve } from "node:path";

// The web app as static assets for the Worker (dist/web). Same sources as the Bun server's
// HTML import; here they are bundled ahead of time.

export const EDGE_DIR = resolve(import.meta.dir, "..");
export const WEB_ENTRY = resolve(EDGE_DIR, "../../apps/web/index.html");
export const WEB_OUT = resolve(EDGE_DIR, "dist/web");

export async function buildWeb(o: { minify?: boolean; out?: string } = {}) {
  const out = o.out ?? WEB_OUT;
  rmSync(out, { recursive: true, force: true });
  mkdirSync(out, { recursive: true });
  const r = await Bun.build({ entrypoints: [WEB_ENTRY], outdir: out, minify: o.minify ?? true, target: "browser", publicPath: "/" });
  if (!r.success) throw new Error(`web build failed:\n${r.logs.join("\n")}`);
  return r.outputs.map((f) => ({ path: f.path, bytes: f.size }));
}

if (import.meta.main) {
  for (const f of await buildWeb()) console.log(`${(f.bytes / 1024).toFixed(1).padStart(8)} KiB  ${f.path.slice(EDGE_DIR.length + 1)}`);
}
