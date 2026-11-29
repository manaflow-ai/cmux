# Lane-host heavy jobs

Above the `runs-on` of `cloud-journey-pr.yml`'s `journey` and `seed`, `cloudflare-relay.yml`'s relay job and
`migrate-journey-pr.yml`'s `migrate`.

leo-workspace `tools/lane_host_runners.py` starts ephemeral runners on the agent lane VMs' spare capacity
(`fs-agent-lane-N-lhr-*`) for every job queued on bare `cmux-fleet-linux-x64`. Its containers run in `lhr.slice` at
CPUWeight 20 so the VM's agents always win; a lane VM whose agents get busy mid-job starves a long cargo build until
the job timeout, which GitHub reports as cancelled. Controller timing feed, 2026-11-28 22:06Z (the first lhr job) to
2026-11-29 08:00Z: 65 jobs on lhr runners, 921 runner-min, 37 passed for 100 min; the rest failed or were cancelled.
In 06:35-07:35Z on 11-29 cloud-journey `seed` hit its 50 min timeout twice (53, 51 min, stuck in "Build the journey's
Linux cmux-tui"; the same job's median on the GCP pool is 13 min over 38 passes), `journey` once (51 min) and the
relay once (32 min; median 4 min elsewhere). These jobs build the cmux-tui workspace, so they ask for
`cmux-has-netem` beside the label, as note-206: every pool VM registers it, lhr runners register only
`cmux-fleet-linux-x64` and Freestyle `fsr-*` VMs do not, so neither starts them. Light jobs on the bare label (the
janitors, canaries) still use the lane VMs' spare capacity.

backend.yml's docker jobs (`preview`, `deploy-staging`, `deploy-development`, `promote-production`,
`chief-off-production`, `deploy-production`: buildx for wrangler's container builds) and `journey-staging` (the Linux
cmux-tui build) ask for the same pair. An lhr runner is a container with no docker, so on 2026-11-29 from 12:09Z
`deploy-development` failed "Unable to locate executable file: docker" at "Set up Docker Buildx" on
fs-agent-lane-38/-43/-46 lhr runners (runs 46261470087, 46264312851, 46270327448), and production got no promote.
`tests/test_ci_lane_host_heavy_jobs.py` fails any workflow job with a docker step on the bare label.
