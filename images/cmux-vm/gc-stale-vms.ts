#!/usr/bin/env bun
// Delete image-pipeline VMs (cmuxnp-dev-vmimg-*) a killed or cancelled run left on the account, before a bake.
// Run from web/: bun ../images/cmux-vm/gc-stale-vms.ts [--older-hours 6] [--dry-run]
// Implementation: web/scripts/cmux-vm-image/gc-stale-vms.ts.
const { main } = await import("../../web/scripts/cmux-vm-image/gc-stale-vms.ts");
process.exit(await main());
