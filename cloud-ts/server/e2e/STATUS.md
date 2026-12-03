# Real-VM verification: status

Updated 2026-12-02 16:40 PST by the lead, from the run logs. Merged on `cloud-ts-rewrite`.

## Done

- Image bake from the tip works (`server/image/build.ts`). Fixed: the compiled agent started itself again
  inside every harness (its host MCP entry named a script path a compiled binary ignores).
- Driver conformance on real VMs: 32 pass, 0 fail (`CLOUD_TS_REAL_VM_TESTS=1`, image r2).
- `e2e/smoke.ts --driver real` through `server/e2e/real-vm.ts`, image r6, run A: 25 pass, 0 fail, 5 skip
  in 214 s. The skips need fixtures only this computer has (fake harnesses, fake GitHub, moves, host
  call, edge simulator). The real Claude step passed: replies 42 and 84, a tool turn, no credential on the VM.
- Timing bench with the real model, before and after the loopback model relay
  (`bench/results/vm-claude-route-{before,after}.json`), and the current Cloud's warm and resume marks
  (`bench/results/current-{warm,resume}.json`).

## Not done

- Smoke green twice: run B (same image, an hour later) failed 7 steps, each after a wait of minutes, from the
  environment step on. Not diagnosed. The quick tunnels between this computer and the VMs dropped during
  the benches too, so a dropped tunnel is the first thing to rule out; rerun with a stable public origin.
- Cold boot is still about 8.6 s to machine ready. The paused-spare path is slower than a plain resume
  (about 2.1 s against 0.4-0.7 s to machine ready). Neither is explained.
- The current-Cloud numbers were taken on this computer under a load average above 100 and are not a fair
  comparison (see DESIGN.md).

## Resources

- Provider: no VM under the `cts2-` prefix. One image is kept: `cts2-image-r6-1202` (it has a deletion
  deadline; bake again with `bun server/image/build.ts --tag <tag>` when it is gone). r5 was deleted.
- Processes: no tunnel or control plane of this work is running.
