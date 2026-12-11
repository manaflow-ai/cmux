#!/usr/bin/env bun
/**
 * cx-kvmz: verifies the guest-shell exit contract shared between web
 * (web/services/vms/drivers/acpmuxPersonKey.ts) and the API Worker
 * (backend/apps/api/src/cloud-acpmux-guest.ts). The keyed acpmux start commands were removed
 * from the API Worker when Cloud v1 was retired (#76577); `ACPMUX_EXIT_NO_WORK_USER` remains
 * shared across Automations and Cloud Chief. Exit 0 when all match, 1 otherwise.
 *
 *   bun scripts/cmux-next/check-acpmux-guest-commands.ts
 */
import * as worker from "../../backend/apps/api/src/cloud-acpmux-guest.ts"
import * as web from "../../web/services/vms/drivers/acpmuxPersonKey.ts"

const pairs: Array<[string, unknown, unknown]> = [
  ["no work user exit", web.ACPMUX_EXIT_NO_WORK_USER, worker.ACPMUX_EXIT_NO_WORK_USER]
]

let failed = 0
for (const [name, a, b] of pairs) {
  const same = typeof a === "string" && typeof b === "string" ? Buffer.from(a, "utf8").equals(Buffer.from(b, "utf8")) : a === b
  if (!same) {
    failed++
    console.error(`DIFFERENT ${name}`)
    console.error(`  web ${JSON.stringify(a)} worker ${JSON.stringify(b)}`)
  } else console.log(`same ${name}`)
}
if (failed) {
  console.error(`${failed} of ${pairs.length} differ: change web/services/vms/drivers/acpmuxPersonKey.ts and backend/apps/api/src/cloud-acpmux-guest.ts together`)
  process.exit(1)
}
console.log(`all ${pairs.length} match byte for byte`)
