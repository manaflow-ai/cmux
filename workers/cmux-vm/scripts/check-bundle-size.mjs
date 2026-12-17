#!/usr/bin/env node
// Fails when the gzipped Worker bundle from `wrangler deploy --dry-run --outdir`
// exceeds the budget. Workers allow 3 MiB gzipped on the free plan and 10 MiB
// paid; this budget keeps cold starts small and catches accidental dependencies.
import { readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";
import { gzipSync } from "node:zlib";

// Agent keys, client sessions and the agent reaper measured 417.0 KiB (409.3 KiB before); no dependency was added.
// Mesh creations, the member read and the receiver policy read measured 424.4 KiB; no dependency was added.
// Device intents (claim, revoke, reconcile lease, attempt rows) and the orphan tunnel sweep measured 441.6 KiB
// (432.9 KiB before); no dependency was added.
// Atomic agent-key VM slots (limits/agent-slots.ts) and the no-count tenant policy measured 446.5 KiB; no dependency
// was added.
// The staging database fault switch (src/db/fault.ts) measured 450.7 KiB; no dependency was added.
// The vm_create and vm_start timing lines and a create that joins its mesh (meshId) measured 451.6 KiB; no dependency
// was added.
// The classic VM import (POST /v1/imports/classic-vm-snapshots, its proof and the upstream snapshot create) measured
// 451.5 KiB alone and 458.1 KiB with the mesh create; no dependency was added. One bundle file, so a dynamic import
// would not shrink it.
// The upstream server-timing tally with its body-read timing (src/upstream/timing.ts) measured 454.1 KiB; no
// dependency was added.
// Both together (the classic VM import and the server-timing tally) measured 459.7 KiB.
// A long exec as a provider background request (src/upstream/live-background.ts) measured 455.7 KiB (454.8 KiB
// before); no dependency was added.
// An image's large snapshot and a create with no provider read first add about 1.6 KiB on top of that (456.0 KiB
// over 454.4 KiB when measured alone in CI); no dependency was added.
// Dated API versions (src/api-version.ts, the Cmux-Api-Version pin) measured 460.6 KiB in CI; no dependency was
// added.
// Whole-tree search and the paused-read replica Durable Object (src/replica/, RFD 0144 piece 2) measured 469.2 KiB
// locally; no dependency was added.
// The provider create queue (src/limits/create-admission.ts) measured 473.8 KiB locally (470.7 KiB before); no
// dependency was added.
const BUDGET_GZIP_BYTES = 476 * 1024; // 298 KiB at S1
const dir = process.argv[2] ?? "dist";

const files = readdirSync(dir, { recursive: true })
  .map((entry) => join(dir, String(entry)))
  .filter((path) => statSync(path).isFile() && /\.(m?js|wasm)$/.test(path));
if (files.length === 0) {
  console.error(`no bundle output in ${dir}`);
  process.exit(1);
}
let raw = 0;
let gzip = 0;
for (const file of files) {
  const bytes = readFileSync(file);
  raw += bytes.length;
  gzip += gzipSync(bytes, { level: 9 }).length;
}
const kib = (n) => (n / 1024).toFixed(1);
console.log(`bundle: ${files.length} file(s), ${kib(raw)} KiB raw, ${kib(gzip)} KiB gzip (budget ${kib(BUDGET_GZIP_BYTES)} KiB gzip)`);
if (gzip > BUDGET_GZIP_BYTES) {
  console.error("bundle exceeds its gzip budget");
  process.exit(1);
}
