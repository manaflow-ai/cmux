#!/usr/bin/env bun
// Re-measure the base image fingerprint and record drift (see web/scripts/cmux-vm-image/relock.ts). Run from web/:
//   bun ../images/cmux-vm/relock.ts measure [--lock P] [--out-dir D]   |   apply --kernel K --sha S --count N [--lock P]
const { main } = await import("../../web/scripts/cmux-vm-image/relock.ts");
process.exit(await main());
