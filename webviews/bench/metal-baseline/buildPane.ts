// l10n-allow-file: benchmark tooling, not shipped UI.
// Builds the pane (with source maps) into DIR once, so several run.ts runs share it (`--pane-dir=DIR`) and
// callers.ts can map its profiles.
//
//   bun bench/metal-baseline/buildPane.ts DIR
import fs from "node:fs";
import { buildPane } from "./server";

const dir = process.argv[2];
if (!dir) {
  console.error("usage: bun bench/metal-baseline/buildPane.ts DIR");
  process.exit(2);
}
const out = await buildPane();
fs.rmSync(dir, { recursive: true, force: true });
fs.renameSync(out, dir);
console.log("built", dir);
process.exit(0);
