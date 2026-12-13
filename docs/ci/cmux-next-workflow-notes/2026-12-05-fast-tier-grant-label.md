# 2026-12-05-fast-tier-grant-label

Above `fast-tier:` and `fast-tier-fleet-mac:`'s `runs-on:` in `.github/workflows/cmux-next.yml`.

Kumquat (CI v2 lead, 2026-12-05): "make the controller place these jobs, with each workflow asking only for resources
and the controller choosing the host ... Then delete the pickers as each one is replaced." (hq docs/design/ci-v2.md,
RFD 0106 steps 8 and 9.)

Two pickers are gone:

- `fast-tier-rerun-placement` (side_lane_placement.rerun_fleet()) read the runners on a person's re-run to find an
  idle gateway Mac for `fast-tier-fleet-mac`. That job now names `mac-gateway`, the label every other build-fleet
  waiter in this file names (`release-compile-fleet`, the eval steps), and fetches the client with the fleet-client
  action. A re-run that macos-placement did not place again (its `placed_attempt` is an earlier attempt) reads the
  fleet's verdict as attempt 1 would; the controller's queue decides where the suites run.
- `fast-tier-handback-placement` (side_lane_placement.handback()) chose a Mac label for the fast tier when the fleet
  answered `queued`. The fast tier now names its own grant label, `cmux-<run_id>-<attempt>-mac`
  (hq build-fleet/internal/sched/grant.go GrantLabel), and the controller grants it a fleet Mac sized by the job's
  name (SizeOf: "fast tier", 3.8 cores and 11.4 GiB), so no job reads the runners first and no Mac is held whole.

Undo: revert the PR that added this note.
