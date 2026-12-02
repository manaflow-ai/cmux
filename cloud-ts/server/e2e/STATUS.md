# Real-VM verification: status

Updated 2026-12-02 03:50 PST. Branch `worktree-agent-af9cee64b65c35f9d`.

## Done

- Image bake from the tip works (`server/image/build.ts`). Found and fixed: the compiled agent started
  itself again inside every harness (its host MCP entry named a script path a compiled binary ignores).
- Driver conformance on real VMs: 32 pass, 0 fail (`CLOUD_TS_REAL_VM_TESTS=1`, image r2).
- A real Claude chat ran on a real VM through the model route (haiku): replies 42 and 84, three usage rows
  with credential `platform`. The VM's env held only the route token (`cmr_…`); no login file on the VM.
  Marks of that one run (new VM from the image): machine_ready 3003, session_ready 5611, first_text 6901 ms.
- `e2e/smoke.ts --driver real` and its launcher `server/e2e/real-vm.ts`. First run: 20 pass, 5 fail, 5 skip.
  Fixes for the 5 failures are in the tree (resume waits for the link, cancel during a start, card answers
  wait for the card to resolve, two exec exit codes in the smoke itself); not yet re-run to green.

## Not done

- Smoke green twice on real VMs.
- Timing bench with the real model (n>=5 per path), the v1 comparison, tuning.

## Resources

- Provider: no VM and no snapshot with the `cts2-` prefix exists now. Images r1 and r2 are gone (r1 deleted,
  r2 reached its 4 h deadline). The next bake is the one to keep.
- Processes: none of this work's tunnels or control planes are running.
