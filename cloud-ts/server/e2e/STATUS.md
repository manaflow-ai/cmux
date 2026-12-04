# Real-VM verification: status

Updated 2026-12-03 22:20 PST, on `cloud-ts-rewrite`.

## How VMs reach a control plane on this computer

Through a private link (`server/bench/private-link.ts`): a provider private network every VM joins
and a WireGuard tunnel into it, dialed from this computer by `wireproxy` (userspace, no root). VMs
reach the plane at this computer's address in the network (10.x), with no public relay in between.
The quick tunnels used before are still there (`--tunnel`) but are not the default.

## Run B: root cause

Run B's seven failures were the quick tunnel, not the product. Its step log shows every failure is a
wait of minutes on something that crosses the tunnel (machine links, model route, MCP, the bridge),
and nothing failed that stays on this computer. (Run B left no plane logs, so this is inferred from
the pattern; the earlier benches logged quick-tunnel edge drops.) Seen tonight: with its tunnel
process stopped (a drop, simulated), the VMs' links went down, and starting a new quick tunnel was
refused with HTTP 429 for more than ten minutes; a smoke run could not even start for the same reason
(the service rate-limits new tunnels). A new tunnel also has a new name, which no running VM knew. Two product gaps kept it
from recovering: a link a relay dropped without a close stayed "up" on both ends (no ping), and a pool spare
whose create failed stayed in `creating` for ever, holding its pool place.

Fixed: links are pinged every 15 s and dropped on both ends after silence; a failed create deletes
the machine and its VM and the pool retries; a machine without a link for a minute gets its boot
rewritten (with a new address when it changed); a pool spare that never links is replaced; the
plane can take a new machine address while it runs (`CLOUD_TS_PUBLIC_WS_FILE`); and the private link
replaces the quick tunnel.

## Smoke (`e2e/smoke.ts --driver real` via `real-vm.ts --wireproxy`), image r7

- Run p1: 25 passed, 0 failed, 7 skipped in 206.2 s.
- Run p2: 25 passed, 0 failed, 7 skipped in 304.3 s.
- (Run s1, quick tunnels, same image: 25 passed, 0 failed, 7 skipped in 221.6 s.)

The skips need fixtures only this computer has (fake harnesses, fake GitHub, moves, host call, edge
simulator). The real Claude step passes each time: replies 42 and 84, a tool turn answering Linux,
no credential on the VM.

## Resources

- Images: `cts2-image-r7-1203` (sh-47a4d5be39af4d0c8e2f63a7a6ce60b0, 7-day deadline) and
  `cts2-image-r6-1202`. Bake again with `bun server/image/build.ts --tag <tag>`.
- A run's network and tunnel (`cts2-smoke-<run>-link-*`) are deleted at its end.
- The long-running plane (`server/e2e/vm-plane.ts`) keeps `cts2-plane-<port>-vpc` / `-tun` and its
  VMs under `cts2-plane-<port>-`; its header says how to stop and remove them.
